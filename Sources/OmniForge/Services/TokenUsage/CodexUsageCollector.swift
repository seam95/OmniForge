import Combine
import Foundation

/// Codex 用量采集器（A 类本地 JSONL）。
///
/// 管线：目录监听信号 + 5 分钟定时兜底 → 串行队列扫描 →
/// rollout JSONL 增量读（inode/offset 游标）→ 行解码（只取事件身份/用量/限额数值字段）→
/// (session, timestamp, 用量签名) 去重 key → cached 减法归一化 →
/// 半小时桶聚合（累计快照 upsert，共用 GRDB store）→ 通知管理器刷新快照；
/// 同一轮里把采集时间最新的服务端限额快照（token_count 事件的 rate_limits）交给 `rateLimitSink`。
///
/// 数据源（参考 01/08）：`~/.codex/sessions/**/rollout-*.jsonl` + `archived_sessions/`；
/// `CODEX_HOME` 可覆盖。
///
/// 隐私红线（SPEC 2.6）：行解码只接触 type/timestamp/payload 的身份、usage 与限额数值字段；
/// prompt、消息正文与会话内容从不读取、绝不落盘。
final class CodexUsageCollector: UsageCollecting {
    let provider: TokenUsageProvider = .codex

    var onUsageDidChange: ((TokenUsageProvider) -> Void)?
    var onBackfillStateChange: ((Bool) -> Void)?
    /// 每轮扫描结束提交一次「采集时间最新的服务端限额快照」；在扫描串行队列上调用，
    /// 未设置时不提交。生产接线把它交给限额缓存，作为主动请求失败时的回退兜底。
    var rateLimitSink: ((ProviderUsageLimits) -> Void)?

    /// 定时兜底间隔（SPEC 5.6：5 分钟）。
    static let defaultScanInterval: TimeInterval = 5 * 60

    /// `CODEX_HOME` 覆盖默认 `~/.codex`（参考 01/08）。
    static func defaultCodexHomeURL(
        homePath: String = FileManager.default.homeDirectoryForCurrentUser.path,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        if let override = environment["CODEX_HOME"], !override.isEmpty {
            return URL(fileURLWithPath: override)
        }
        return URL(fileURLWithPath: homePath + "/.codex")
    }

    static func defaultSessionsDirectory(
        homePath: String = FileManager.default.homeDirectoryForCurrentUser.path,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        defaultCodexHomeURL(homePath: homePath, environment: environment)
            .appendingPathComponent("sessions", isDirectory: true)
    }

    static func defaultArchivedDirectory(
        homePath: String = FileManager.default.homeDirectoryForCurrentUser.path,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        defaultCodexHomeURL(homePath: homePath, environment: environment)
            .appendingPathComponent("archived_sessions", isDirectory: true)
    }

    /// 扫描计数（测试断言）。
    private(set) var scanCount = 0

    private let store: UsageStoring
    private let sessionsDirectory: URL
    private let archivedDirectory: URL
    private let skipMagpieProxiedProvider: @Sendable () -> Bool
    private var skipMagpieProxied: Bool { skipMagpieProxiedProvider() }
    private let fileManager: FileManager
    private let scheduler: RepeatingScheduling
    private let watcher: DirectoryWatching
    private let scanInterval: TimeInterval
    private let queue = DispatchQueue(label: "omniForge.tokenUsage.codexCollector", qos: .utility)
    private let triggerLock = NSLock()
    private var timer: AnyCancellable?
    private var started = false
    /// 扫描信号合并：scanning = 已排队/正在执行的扫描；扫描中收到的信号置 rescanRequested。
    private var scanning = false
    private var rescanRequested = false
    private var backfillCompleted = false

    init(
        store: UsageStoring,
        sessionsDirectory: URL = CodexUsageCollector.defaultSessionsDirectory(),
        archivedDirectory: URL = CodexUsageCollector.defaultArchivedDirectory(),
        skipMagpieProxied: Bool = false,
        skipMagpieProxiedProvider: (@Sendable () -> Bool)? = nil,
        fileManager: FileManager = .default,
        scheduler: RepeatingScheduling = TimerRepeatingScheduler(),
        watcher: DirectoryWatching = DispatchSourceDirectoryWatcher(),
        scanInterval: TimeInterval = CodexUsageCollector.defaultScanInterval
    ) {
        self.store = store
        self.sessionsDirectory = sessionsDirectory
        self.archivedDirectory = archivedDirectory
        self.skipMagpieProxiedProvider = skipMagpieProxiedProvider ?? { skipMagpieProxied }
        self.fileManager = fileManager
        self.scheduler = scheduler
        self.watcher = watcher
        self.scanInterval = scanInterval
    }

    // MARK: - UsageCollecting

    /// 测试环境检测（仓库既有约定：参考 AppState / ClipboardHistoryManager）。
    ///
    /// `swift test`（本仓库标准命令）下 `XCTestConfigurationFilePath` 并不存在，
    /// 故以进程名 `xctest` 兜底（Xcode 运行器与 SwiftPM 运行器均可命中）。
    ///
    /// 单元测试进程里 `FeatureRuntime` 的 bootstrap 会按生产接线构建并启动
    /// `TokenUsageManager`；若此处对**真实用户目录**（默认 `~/.codex`）做扫描，
    /// 测试进程会读到用户正在写入的 rollout 文件、并与真实应用争用同一 GRDB
    /// 库（游标写入失败 → 反复全量重扫）。生产环境不受影响；
    /// 注入临时目录的单元测试也不受影响。
    private var isRunningUnitTests: Bool {
        let hasXCTestEnvironment = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        return hasXCTestEnvironment || ProcessInfo.processInfo.processName == "xctest"
    }

    /// 是否以默认（真实用户）目录构造。
    private var usesRealUserDirectories: Bool {
        sessionsDirectory == CodexUsageCollector.defaultSessionsDirectory()
    }

    func start() {
        guard !started else { return }
        started = true
        guard !(isRunningUnitTests && usesRealUserDirectories) else { return }
        // 只监听 sessions 根（新会话/归档目录的深层写入由定时兜底覆盖）。
        watcher.startWatching(url: sessionsDirectory) { [weak self] in
            self?.triggerScan()
        }
        timer = scheduler.schedule(every: scanInterval) { [weak self] in
            self?.triggerScan()
        }
        triggerScan()
    }

    func stop() {
        guard started else { return }
        started = false
        watcher.stopWatching()
        timer?.cancel()
        timer = nil
    }

    /// 线程安全：等待串行队列排空（测试用）。
    func waitForIdle() {
        queue.sync {}
    }

    // MARK: - 扫描调度（信号与解析分离 + 信号合并）

    private func triggerScan() {
        triggerLock.lock()
        if scanning {
            rescanRequested = true
            triggerLock.unlock()
            return
        }
        scanning = true
        triggerLock.unlock()
        queue.async { [weak self] in
            self?.performScanCycle()
        }
    }

    private func performScanCycle() {
        scanCount += 1
        let isBackfill = !backfillCompleted
        if isBackfill {
            notifyBackfill(true)
        }

        performScan()

        if isBackfill {
            backfillCompleted = true
            notifyBackfill(false)
        }
        notifyUsageChanged()

        // 锁内直接续跑 rescan：避免 scanning=false 到再次触发之间的空隙产生双触发竞态。
        triggerLock.lock()
        scanning = false
        let again = rescanRequested && started
        rescanRequested = false
        if again {
            scanning = true
        }
        triggerLock.unlock()
        if again {
            queue.async { [weak self] in
                self?.performScanCycle()
            }
        }
    }

    // MARK: - 扫描

    private func performScan() {
        let files = Self.enumerateRolloutFiles(in: sessionsDirectory, fileManager: fileManager)
            + Self.enumerateRolloutFiles(in: archivedDirectory, fileManager: fileManager)
        guard !files.isEmpty else { return }

        var cursors = store.loadCursors()
        var zstSignatures = store.loadFileSignatures(provider: .codex)
        var pendingSignatures: [String: UsageFileSignature] = [:]

        // 快速预检：无新增/变化文件时直接短路，不加载 seenKeys。
        let hasPendingWork = files.contains { fileURL in
            if fileURL.pathExtension.lowercased() == "zst" {
                guard let sig = Self.fileSignature(of: fileURL, fileManager: fileManager) else { return true }
                return zstSignatures[fileURL.path] != sig
            }
            guard let cursor = cursors[fileURL.path] else { return true }
            guard let attrs = try? fileManager.attributesOfItem(atPath: fileURL.path),
                  let inode = (attrs[.systemFileNumber] as? NSNumber)?.uint64Value,
                  let size = (attrs[.size] as? NSNumber)?.uint64Value else {
                return true
            }
            return cursor.inode != inode || cursor.offset != size
        }
        guard hasPendingWork else { return }

        var seen = store.loadSeenKeys()
        var newSeen = Set<String>()
        let aggregator = UsageAggregator { [store] key in
            store.loadBucket(key)
        }
        let decoder = JSONDecoder()
        // 原子提交（审查 R14）：桶增量/游标/新见 key/zst 指纹同一事务落库。
        var commit = ScanCommit()
        // 本轮扫描到的、采集时间最新的服务端限额快照（与文件扫描顺序无关）。
        var latestRateLimit: ProviderUsageLimits?

        for fileURL in files {
            if fileURL.pathExtension.lowercased() == "zst" {
                let signature = Self.fileSignature(of: fileURL, fileManager: fileManager)
                if let signature, zstSignatures[fileURL.path] == signature {
                    continue
                }
                guard let data = try? Data(contentsOf: fileURL, options: .mappedIfSafe),
                      data.count <= ZstdFrameDecoder.maxCompressedBytes else {
                    continue
                }
                let decoded = ZstdFrameDecoder.decodeIncrement(data, maxDecodedBytes: 128 * 1024 * 1024)
                if decoded.text.isEmpty {
                    // 合法但解压为空的归档正常记录指纹，避免每 5 分钟重复解压空文件。
                    if let signature, !decoded.stoppedOnError {
                        pendingSignatures[fileURL.path] = signature
                    }
                    continue
                }
                var state = FileScanState(
                    model: "",
                    sessionID: Self.sessionIDFromPath(fileURL),
                    filePath: fileURL.path,
                    isStreamStart: true
                )
                for line in decoded.text.split(separator: "\n", omittingEmptySubsequences: false) {
                    processLine(
                        String(line),
                        decoder: decoder,
                        aggregator: aggregator,
                        seen: &seen,
                        newSeen: &newSeen,
                        state: &state,
                        latestRateLimit: &latestRateLimit
                    )
                }
                if let signature, !decoded.stoppedOnError {
                    pendingSignatures[fileURL.path] = signature
                }
                continue
            }

            let cursor = cursors[fileURL.path]
            let isStreamStart: Bool = {
                guard let cursor,
                      let attrs = try? fileManager.attributesOfItem(atPath: fileURL.path),
                      let inode = (attrs[.systemFileNumber] as? NSNumber)?.uint64Value,
                      let size = (attrs[.size] as? NSNumber)?.uint64Value else {
                    return true
                }
                return cursor.inode != inode || cursor.offset > size
            }()
            // 模型与上游 provider 状态跨扫描恢复：turn_context / session_meta 在文件头部，
            // 增量续读只读游标之后的新行，不恢复会丢模型归属或令 skipMagpieProxied 失效。
            var state = FileScanState(
                model: isStreamStart ? "" : (cursor?.model ?? ""),
                fallbackModel: isStreamStart ? nil : cursor?.upstreamProvider,
                sessionID: Self.sessionIDFromPath(fileURL),
                filePath: fileURL.path,
                isStreamStart: isStreamStart
            )
            guard let rawCursor = JSONLStreamReader.forEachLine(
                fileURL: fileURL,
                previous: cursor,
                fileManager: fileManager,
                consume: { line in
                    processLine(
                        line,
                        decoder: decoder,
                        aggregator: aggregator,
                        seen: &seen,
                        newSeen: &newSeen,
                        state: &state,
                        latestRateLimit: &latestRateLimit
                    )
                }
            ) else { continue }
            var updatedCursor = rawCursor
            updatedCursor.model = state.currentModel == CodexUsageProcessing.defaultModel ? nil : state.currentModel
            updatedCursor.upstreamProvider = state.fallbackModel
            cursors[fileURL.path] = updatedCursor
            commit.cursors[fileURL.path] = updatedCursor
        }

        // 快照提交放在落库之前：即使本次 commitScan 失败，服务端下发的限额数字也不该丢。
        if let latestRateLimit, let rateLimitSink {
            rateLimitSink(latestRateLimit)
        }

        commit.bucketDeltas = aggregator.drainDeltas()
        commit.newSeenKeys = newSeen
        // seen_at = 首次实际看见时间；只写新见 key，避免每次扫描把全量
        // key 的 seen_at 整体重写——否则截断退化、LRU 语义失真（参考 #09 评审 H4）。
        commit.seenAt = Date()
        if !pendingSignatures.isEmpty {
            commit.fileSignatureUpdates = [.codex: pendingSignatures]
        }

        do {
            try store.commitScan(commit)
            seen.formUnion(newSeen)
            zstSignatures.merge(pendingSignatures) { _, latest in latest }
        } catch {
            // 提交失败：内存进度随本轮丢弃，下轮重扫重算。
            print("[UsageCollector] codex commitScan failed, will rescan from last committed cursors: \(error)")
        }
    }

    /// 单行处理：坏行跳过；身份/用量/限额字段解码；token_count → 增量入桶（去重 + cached 减法），
    /// 并记住本轮采集时间最新的限额快照。
    private func processLine(
        _ line: String,
        decoder: JSONDecoder,
        aggregator: UsageAggregator,
        seen: inout Set<String>,
        newSeen: inout Set<String>,
        state: inout FileScanState,
        latestRateLimit: inout ProviderUsageLimits?
    ) {
        // 预筛：无关事件（正文/工具调用等）不触碰解码器（隐私最小化 + 性能）。
        guard line.contains("token_count") || line.contains("turn_context") || line.contains("session_meta") else {
            return
        }
        guard let entry = try? decoder.decode(CodexRolloutEntry.self, from: Data(line.utf8)) else {
            return // 坏行/无关行：逐行 try/catch 跳过（错误处理表）
        }

        switch entry.type {
        case "session_meta":
            if let id = entry.payload?.id, !id.isEmpty { state.sessionID = id }
            if let provider = entry.payload?.modelProvider, !provider.isEmpty {
                state.fallbackModel = provider
            }
        case "turn_context":
            if let model = entry.payload?.model, !model.isEmpty {
                state.model = model
            }
        case "event_msg":
            guard entry.isTokenCountEvent else { return }
            // 限额快照只依赖事件类型，不依赖用量信息（官方事件里 info 是可选项），且先于去重判断提取：
            // 已见事件里也可能带着更新的服务端数字。
            if let snapshot = CodexUsageProcessing.rateLimitSnapshot(from: entry),
               latestRateLimit.map({ snapshot.capturedAt > $0.capturedAt }) ?? true {
                latestRateLimit = snapshot
            }
            guard let resource = entry.tokenCountResource else { return }
            let delta = CodexUsageProcessing.delta(
                last: resource.lastTokenUsage,
                total: resource.totalTokenUsage,
                previousTotal: state.previousTotal,
                isStreamStart: state.isStreamStart
            )
            guard let bucketStart = CodexUsageProcessing.bucketStart(from: entry.timestamp) else {
                state.advanceTotal(resource.totalTokenUsage)
                return
            }
            // 无 last 且无本文件上一轮累计（增量半流切入）：无法确定差值 → 保守跳过，
            // 但累计基线照常推进，避免后续事件把整段累计当增量重复计费。
            guard let delta else {
                state.advanceTotal(resource.totalTokenUsage)
                return
            }
            let key = CodexUsageProcessing.eventKey(
                sessionID: state.sessionID,
                timestamp: entry.timestamp,
                last: resource.lastTokenUsage,
                total: resource.totalTokenUsage
            )
            state.advanceTotal(resource.totalTokenUsage)
            // 若启用 Magpie 优先且该会话已由 Magpie 记账（或 model_provider 含 magpie），
            // 仅跳过 token 入桶（限额快照已在上方提前提取，不受影响）。
            if skipMagpieProxied {
                if (state.fallbackModel ?? "").lowercased().contains("magpie") {
                    return
                }
                if let sessionID = state.sessionID, !sessionID.isEmpty {
                    let crossKey = "xsrc:codex-session:\(sessionID)"
                    if seen.contains(crossKey) || newSeen.contains(crossKey) {
                        return
                    }
                }
            }
            if let key {
                guard !seen.contains(key), !newSeen.contains(key) else {
                    return // 已见事件：不重复计数
                }
                newSeen.insert(key)
            }
            let sessionMarker = "codex:session:\(state.sessionID ?? state.filePath)"
            let conversationDelta: Int
            if !seen.contains(sessionMarker) && !newSeen.contains(sessionMarker) {
                newSeen.insert(sessionMarker)
                conversationDelta = 1
            } else {
                conversationDelta = 0
            }
            aggregator.ingest(
                usage: delta,
                conversationDelta: conversationDelta,
                key: UsageBucketKey(
                    provider: provider,
                    model: CodexUsageProcessing.modelName(state.currentModel),
                    bucketStart: bucketStart
                )
            )
        default:
            return
        }
    }

    // MARK: - 文件枚举

    /// 递归收集 `rollout-*.jsonl` 与 `rollout-*.jsonl.zst`（sessions / archived_sessions 深目录），按路径稳定排序。
    static func enumerateRolloutFiles(in directory: URL, fileManager: FileManager) -> [URL] {
        guard let enumerator = fileManager.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }
        var files: [URL] = []
        for case let url as URL in enumerator {
            let name = url.lastPathComponent
            guard name.hasPrefix("rollout-"),
                  name.hasSuffix(".jsonl") || name.hasSuffix(".jsonl.zst") else {
                continue
            }
            // 统一解析符号链接前缀（/var → /private/var），保证游标 key 稳定。
            files.append(url.standardizedFileURL)
        }
        return files.sorted { $0.path < $1.path }
    }

    private static func fileSignature(of url: URL, fileManager: FileManager) -> UsageFileSignature? {
        guard let attrs = try? fileManager.attributesOfItem(atPath: url.path),
              let size = (attrs[.size] as? NSNumber)?.int64Value,
              let modifiedAt = attrs[.modificationDate] as? Date else {
            return nil
        }
        return UsageFileSignature(size: size, modifiedAt: modifiedAt)
    }

    /// 文件名中的会话 uuid 兜底（对齐 rolloutSessionIdFromPath；session_meta 通常优先）。
    static func sessionIDFromPath(_ fileURL: URL) -> String? {
        let name = fileURL.lastPathComponent
        let pattern = "[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let match = regex.firstMatch(
                  in: name,
                  range: NSRange(location: 0, length: (name as NSString).length)
              ) else {
            return nil
        }
        return (name as NSString).substring(with: match.range)
    }

    // MARK: - 通知

    private func notifyUsageChanged() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.onUsageDidChange?(self.provider)
        }
    }

    private func notifyBackfill(_ value: Bool) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.onBackfillStateChange?(value)
        }
    }
}

// MARK: - 每文件扫描状态（模型/会话归属与累计基线）

extension CodexUsageCollector {
    struct FileScanState {
        /// turn_context 最近值（空 = 未见；currentModel 依次回退 session_meta.model_provider → unknown）。
        /// 增量扫描时以游标持久化的 currentModel 终态初始化——turn_context 在偏移
        /// 之下不会重读，不恢复则新增 token_count 全部落入 unknown 桶。
        var model: String
        /// turn_context 未见时的模型兜底（session_meta.model_provider）。
        var fallbackModel: String?
        var sessionID: String?
        /// 文件路径兜底（无 sessionID 时用于会话计数 key）。
        var filePath: String = ""
        /// 本次扫描是否从文件头部开始（无游标 / inode 变化 / 截断重读）。
        var isStreamStart: Bool
        /// 本文件内最近一次 token_count 的 total_token_usage（差值基线）。
        var previousTotal: CodexTokenCounts?

        var currentModel: String {
            model.isEmpty ? (fallbackModel ?? CodexUsageProcessing.defaultModel) : model
        }

        mutating func advanceTotal(_ total: CodexTokenCounts?) {
            if let total { previousTotal = total }
        }
    }
}
