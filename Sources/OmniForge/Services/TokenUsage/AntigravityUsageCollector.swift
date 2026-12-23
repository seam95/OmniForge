import Foundation
import GRDB

/// Antigravity（CLI + IDE 扩展）用量采集器。
///
/// 数据源：两个目录下的会话库 `<uuid>.db`（SQLite，同 schema）：
/// - CLI：`~/.gemini/antigravity-cli/conversations`；
/// - IDE：`~/.gemini/antigravity/conversations`。
///
/// 采集语义：
/// - 每轮枚举两个目录的 `*.db`，用内存 `(size, mtime)` 指纹跳过未变化库；
/// - 只读打开（`Configuration.readonly = true`），解析 `gen_metadata` / `steps` /
///   `trajectory_metadata_blob` 的 protobuf blob，按字段号取 token/时间/模型/responseId；
/// - 每库解析结果先在内存聚合，本轮全部库解析完后用 `store.commitScan` **一次事务**提交；
/// - 去重 key 持久化在 `message_seen`：同一 responseId 跨扫描只计一次；
/// - 任何库解析失败（坏库/缺表/坏列/坏 blob）静默跳过：不写库、不报错、不打印内容。
///
/// 调度骨架（定时兜底、信号合并、回填标记、通知）复用 `JSONLUsageCollectorBase`；
/// 本类只覆盖 `performScan`（指纹跳过 + 无游标语义）。
///
/// 隐私红线（SPEC 2.6）：生成 blob 含对话正文；本采集器只按字段号读取数值字段，
/// blob 永不落库、永不打印。
final class AntigravityUsageCollector: JSONLUsageCollectorBase {
    /// CLI 会话库默认目录。
    static var defaultCLIConversationsDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".gemini/antigravity-cli/conversations", isDirectory: true)
    }

    /// IDE 扩展会话库默认目录。
    static var defaultIDEConversationsDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".gemini/antigravity/conversations", isDirectory: true)
    }

    /// 实际打开解析的库文件数（指纹未变的库被跳过；测试断言）。
    private(set) var parsedFileCount = 0
    /// 库文件 → (size, mtime) 指纹；持久化后跨进程跳过未变化文件。
    private var fileSignatures: [String: FileSignature] = [:]
    private var signaturesLoaded = false
    private let cliConversationsDirectory: URL
    private let ideConversationsDirectory: URL

    /// 单个库文件的版本指纹（与用量库 `file_signatures` 表同构）。
    typealias FileSignature = UsageFileSignature

    init(
        store: UsageStoring,
        cliConversationsDirectory: URL = AntigravityUsageCollector.defaultCLIConversationsDirectory,
        ideConversationsDirectory: URL = AntigravityUsageCollector.defaultIDEConversationsDirectory,
        scheduler: RepeatingScheduling = TimerRepeatingScheduler(),
        scanInterval: TimeInterval = AntigravityUsageCollector.defaultScanInterval,
        fileManager: FileManager = .default
    ) {
        self.cliConversationsDirectory = cliConversationsDirectory
        self.ideConversationsDirectory = ideConversationsDirectory
        super.init(
            provider: .antigravity,
            store: store,
            scanInterval: scanInterval,
            fileManager: fileManager,
            scheduler: scheduler
        )
    }

    // MARK: - 测试进程守护

    /// 是否以默认（真实用户）目录构造。
    override var usesRealDirectories: Bool {
        cliConversationsDirectory.standardizedFileURL == Self.defaultCLIConversationsDirectory.standardizedFileURL
            || ideConversationsDirectory.standardizedFileURL == Self.defaultIDEConversationsDirectory.standardizedFileURL
    }

    // MARK: - 扫描

    /// 全量一轮：枚举 → 指纹跳过未变库 → 只读解析 → 内存聚合 → 单事务提交。
    @discardableResult
    override func performScan() -> Bool {
        let files = enumerateDatabaseFiles()
        guard !files.isEmpty else { return true }
        loadPersistedSignaturesIfNeeded()

        var changedFiles: [(file: DatabaseFile, signature: FileSignature?)] = []
        for file in files {
            let signature = fileSignature(for: file.url)
            if let signature, fileSignatures[file.url.path] == signature {
                continue // 未变化：跳过解析（回填后的常态路径，不触碰 seenKeys 表）
            }
            changedFiles.append((file, signature))
        }
        guard !changedFiles.isEmpty else { return true }

        let scan = ScanContext(
            provider: provider,
            aggregator: UsageAggregator { [store] key in
                store.loadBucket(key)
            },
            seen: store.loadSeenKeys(prefixes: ["antigravity:"])
        )
        var pendingSignatures: [String: FileSignature] = [:]

        for (file, signature) in changedFiles {
            parsedFileCount += 1
            guard let loaded = loadGenerations(from: file) else {
                continue // 坏库/缺表/被锁：静默跳过，不缓存指纹 → 下轮重试
            }
            let sessionID = file.url.deletingPathExtension().lastPathComponent
            let sessionMarker = "antigravity:session:\(file.client.rawValue):\(sessionID)"
            for generation in loaded.generations {
                guard scan.markSeen(generation.deduplicationKey) else { continue }
                let conversationDelta = scan.markSeen(sessionMarker) ? 1 : 0
                scan.ingest(
                    dedupKey: nil,
                    usage: generation.usage,
                    conversationDelta: conversationDelta,
                    model: generation.model,
                    bucketStart: generation.bucketStart
                )
            }
            // 若走 immutable=1 降级且存在非空 -wal，主库快照忽略了未 checkpoint 的增量，
            // 不固化含 -wal 的指纹，留待下轮重试。
            let hasNonEmptyWAL = Self.hasNonEmptyWAL(for: file.url, fileManager: fileManager)
            if let signature, !(loaded.usedImmutableFallback && hasNonEmptyWAL) {
                pendingSignatures[file.url.path] = signature
            }
        }

        let bucketDeltas = scan.aggregator.drainDeltas()
        let newSeenKeys = scan.drainNewSeen()
        guard !bucketDeltas.isEmpty || !newSeenKeys.isEmpty || !pendingSignatures.isEmpty else {
            return true // 无任何变化：不写空事务，保持定时扫描轻量
        }

        // 即使本轮无新增桶，也提交指纹：否则首次回填后重启仍会全量重解析。
        var commit = ScanCommit()
        commit.bucketDeltas = bucketDeltas
        commit.newSeenKeys = newSeenKeys
        commit.seenAt = Date()
        if !pendingSignatures.isEmpty {
            commit.fileSignatureUpdates = [provider: pendingSignatures]
        }
        do {
            try store.commitScan(commit)
            fileSignatures.merge(pendingSignatures) { _, latest in latest }
            return true
        } catch {
            // 提交失败：不推进指纹与去重进度，下一轮重扫重算。
            print("[AntigravityUsageCollector] commitScan failed, will retry next scan: \(error)")
            return false
        }
    }

    /// 首次扫描前加载持久化指纹；此后只维护内存快照。
    private func loadPersistedSignaturesIfNeeded() {
        guard !signaturesLoaded else { return }
        signaturesLoaded = true
        fileSignatures.merge(store.loadFileSignatures(provider: provider)) { _, persisted in persisted }
    }

    // MARK: - 文件枚举

    /// 单个待扫描库文件及其来源客户端。
    private struct DatabaseFile {
        let url: URL
        let client: AntigravityClientKind
    }

    /// 枚举两个目录下的 `*.db`（跳过 -wal/-shm、目录、隐藏文件），按路径稳定排序。
    private func enumerateDatabaseFiles() -> [DatabaseFile] {
        let directories: [(URL, AntigravityClientKind)] = [
            (cliConversationsDirectory, .cli),
            (ideConversationsDirectory, .ide),
        ]
        var files: [DatabaseFile] = []
        for (directory, client) in directories {
            guard let entries = try? fileManager.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [.isRegularFileKey],
                options: [.skipsHiddenFiles]
            ) else {
                continue // 目录不存在/不可读：静默跳过（该客户端未安装）
            }
            for url in entries where url.pathExtension.lowercased() == "db" {
                let resourceValues = try? url.resourceValues(forKeys: [.isRegularFileKey])
                guard resourceValues?.isRegularFile ?? false else { continue }
                files.append(DatabaseFile(url: url.standardizedFileURL, client: client))
            }
        }
        return files.sorted { $0.url.path < $1.url.path }
    }

    /// 读取主 `.db` 与 `-wal` / `-shm` 侧文件的综合 `(size, mtime)` 指纹；
    /// 主文件属性缺失 → nil（不参与跳过缓存，每轮都尝试解析）。
    private func fileSignature(for url: URL) -> FileSignature? {
        guard let attributes = try? fileManager.attributesOfItem(atPath: url.path),
              let mainSize = (attributes[.size] as? NSNumber)?.int64Value,
              let mainDate = attributes[.modificationDate] as? Date else {
            return nil
        }
        var totalSize = mainSize
        var latestDate = mainDate
        for suffix in ["-wal", "-shm"] {
            guard let sideAttrs = try? fileManager.attributesOfItem(atPath: url.path + suffix) else {
                continue
            }
            if let sideSize = (sideAttrs[.size] as? NSNumber)?.int64Value {
                totalSize += sideSize
            }
            if let sideDate = sideAttrs[.modificationDate] as? Date, sideDate > latestDate {
                latestDate = sideDate
            }
        }
        return FileSignature(size: totalSize, modifiedAt: latestDate)
    }

    // MARK: - 只读解析

    /// 只读打开一个会话库并组装生成列表。
    ///
    /// - 表缺失 / 列缺失 / 坏库 → nil（跳过该文件，下轮重试）；
    /// - steps / trajectory 解析失败只降级为空（时间回退链继续走下一级）。
    private static func hasNonEmptyWAL(for url: URL, fileManager: FileManager) -> Bool {
        let walURL = URL(fileURLWithPath: url.path + "-wal")
        guard let attrs = try? fileManager.attributesOfItem(atPath: walURL.path),
              let size = (attrs[.size] as? NSNumber)?.int64Value else {
            return false
        }
        return size > 0
    }

    private func loadGenerations(from file: DatabaseFile) -> (generations: [AntigravityGeneration], usedImmutableFallback: Bool)? {
        let attributes = try? fileManager.attributesOfItem(atPath: file.url.path)
        let sessionID = file.url.deletingPathExtension().lastPathComponent
        let fileModificationDate = attributes?[.modificationDate] as? Date

        if let databaseQueue = Self.readOnlyQueue(at: file.url) {
            if let inputs = try? readInputs(from: databaseQueue) {
                let generations = AntigravityUsageProcessing.makeGenerations(
                    generationRows: inputs.generationRows,
                    stepRows: inputs.stepRows,
                    trajectoryData: inputs.trajectoryData,
                    client: file.client,
                    sessionID: sessionID,
                    fileModificationDate: fileModificationDate
                )
                return (generations, false)
            }
        }
        // Antigravity 退出后 SQLite 会清理 -shm，WAL 库的只读打开随之失败；
        // 用 immutable 快照读取主库，覆盖「应用未运行」这一常态。
        guard let snapshot = AntigravityReadOnlyDatabase(url: file.url),
              let generationRows = snapshot.generationRows() else {
            return nil
        }
        let generations = AntigravityUsageProcessing.makeGenerations(
            generationRows: generationRows,
            stepRows: snapshot.stepRows(),
            trajectoryData: snapshot.trajectoryData(),
            client: file.client,
            sessionID: sessionID,
            fileModificationDate: fileModificationDate
        )
        return (generations, true)
    }

    /// GRDB 只读路径的三段查询（steps / trajectory 失败只降级为空，时间链继续）。
    private func readInputs(
        from databaseQueue: DatabaseQueue
    ) throws -> (generationRows: [(sequence: Int, data: Data)], stepRows: [Data], trajectoryData: Data?) {
        let generationRows: [(sequence: Int, data: Data)] = try databaseQueue.read { db in
            try Row.fetchAll(
                db,
                sql: "SELECT idx, data FROM gen_metadata WHERE data IS NOT NULL ORDER BY idx"
            ).compactMap { row in
                guard let data = row["data"] as? Data else { return nil }
                return (sequence: Int(row["idx"] as Int64), data: data)
            }
        }
        let stepRows: [Data] = (try? databaseQueue.read { db in
            try Data.fetchAll(
                db,
                sql: "SELECT metadata FROM steps WHERE step_type = 15 AND metadata IS NOT NULL"
            )
        }) ?? []
        let trajectoryData: Data? = try? databaseQueue.read { db in
            try Data.fetchOne(
                db,
                sql: "SELECT data FROM trajectory_metadata_blob WHERE id = 'main' AND data IS NOT NULL"
            )
        }
        return (generationRows, stepRows, trajectoryData)
    }

    /// GRDB 只读打开（`Configuration.readonly = true`）；失败 → nil。
    private static func readOnlyQueue(at url: URL) -> DatabaseQueue? {
        var configuration = Configuration()
        configuration.readonly = true
        return try? DatabaseQueue(path: url.path, configuration: configuration)
    }
}
