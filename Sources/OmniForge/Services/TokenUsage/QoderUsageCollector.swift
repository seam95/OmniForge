import Combine
import Foundation
import GRDB

/// qoder 用量采集器（混合：旧版 SQLite `local.db` + 新版 Claude 兼容 JSONL）。
///
/// 数据源：
/// 1. 旧版 SQLite：`~/Library/Application Support/Qoder/SharedClientCache/cache/db/local.db`
///    （`$QODER_HOME` / `$QODER_DB_PATH` 覆盖）；
/// 2. 新版 JSONL：`~/.qoder/projects/**/*.jsonl`（`$QODER_CONFIG_DIR/projects` 覆盖），
///    其 `input_tokens` 已含 `cache_read_input_tokens`，归一化时须先减法拆净再计含缓存总量。
///
/// 隐私红线（SPEC 2.6）：DB 只读打开；JSONL 只声明身份/模型/时间/用量与内容块 `type`，正文永不物化。
final class QoderUsageCollector: SQLiteUsageCollectorBase {
    static func defaultDatabaseURL(
        homePath: String = FileManager.default.homeDirectoryForCurrentUser.path,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        if let override = environment["QODER_DB_PATH"], !override.isEmpty {
            return URL(fileURLWithPath: override)
        }
        let root: URL
        if let override = environment["QODER_HOME"], !override.isEmpty {
            root = URL(fileURLWithPath: override)
        } else {
            root = URL(fileURLWithPath: homePath + "/Library/Application Support/Qoder")
        }
        return root.appendingPathComponent("SharedClientCache/cache/db/local.db")
    }

    static func defaultProjectsDirectory(
        homePath: String = FileManager.default.homeDirectoryForCurrentUser.path,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        if let override = environment["QODER_CONFIG_DIR"], !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
                .appendingPathComponent("projects", isDirectory: true)
        }
        return URL(fileURLWithPath: homePath, isDirectory: true)
            .appendingPathComponent(".qoder/projects", isDirectory: true)
    }

    private static let qoderUsageSQL = """
    SELECT
      cm.rowid AS row_id,
      cm.id,
      cm.session_id,
      cm.request_id,
      cm.token_info,
      cm.model_info,
      cm.gmt_create,
      cr.extra AS record_extra,
      cs.preferred_model_info
    FROM chat_message AS cm
    LEFT JOIN chat_record AS cr ON cr.request_id = cm.request_id
    LEFT JOIN chat_session AS cs ON cs.session_id = cm.session_id
    WHERE cm.role = 'assistant'
      AND cm.token_info IS NOT NULL
      AND trim(cm.token_info) NOT IN ('', '{}')
    ORDER BY cm.gmt_create, cm.rowid
    """

    private let configuredDatabaseURL: URL
    private let projectsDirectory: URL
    private let skipMagpieProxiedProvider: @Sendable () -> Bool
    private var skipMagpieProxied: Bool { skipMagpieProxiedProvider() }

    init(
        store: UsageStoring,
        databaseURL: URL = QoderUsageCollector.defaultDatabaseURL(),
        projectsDirectory: URL = QoderUsageCollector.defaultProjectsDirectory(),
        skipMagpieProxied: Bool = false,
        skipMagpieProxiedProvider: (@Sendable () -> Bool)? = nil,
        fileManager: FileManager = .default,
        scheduler: RepeatingScheduling = TimerRepeatingScheduler(),
        watcher: DirectoryWatching = DispatchSourceDirectoryWatcher(),
        scanInterval: TimeInterval = JSONLUsageCollectorBase.defaultScanInterval
    ) {
        self.configuredDatabaseURL = databaseURL
        self.projectsDirectory = projectsDirectory
        self.skipMagpieProxiedProvider = skipMagpieProxiedProvider ?? { skipMagpieProxied }
        super.init(
            provider: .qoder,
            store: store,
            scanInterval: scanInterval,
            fileManager: fileManager,
            scheduler: scheduler,
            watcher: watcher
        )
    }

    override var databaseURL: URL? { configuredDatabaseURL }

    private var isUsingRealDatabase: Bool {
        configuredDatabaseURL.standardizedFileURL == Self.defaultDatabaseURL().standardizedFileURL
    }

    private var isUsingRealProjects: Bool {
        projectsDirectory.standardizedFileURL == Self.defaultProjectsDirectory().standardizedFileURL
    }

    override var primaryWatchDirectory: URL? {
        if !(isRunningUnitTests && isUsingRealProjects),
           fileManager.fileExists(atPath: projectsDirectory.path) {
            return projectsDirectory
        }
        if !(isRunningUnitTests && isUsingRealDatabase) {
            return configuredDatabaseURL.deletingLastPathComponent()
        }
        return nil
    }

    override var seenKeyPrefixes: [String] {
        skipMagpieProxied ? ["qoder:", "xsrc:resp:"] : ["qoder:"]
    }

    override var usesRealDirectories: Bool {
        isUsingRealDatabase && isUsingRealProjects
    }

    override func enumerateFiles() -> [URL] {
        var files: [URL] = []
        if !(isRunningUnitTests && isUsingRealDatabase) {
            files.append(contentsOf: super.enumerateFiles())
        }
        if !(isRunningUnitTests && isUsingRealProjects) {
            let jsonlFiles = JSONLUsageCollectorBase.enumerateFiles(
                in: projectsDirectory,
                fileManager: fileManager
            ) { $0.pathExtension == "jsonl" }
            files.append(contentsOf: jsonlFiles)
        }
        return files
    }

    override func visit(
        file: URL,
        previous: JSONLCursor?,
        decoder: JSONDecoder,
        scan: ScanContext
    ) -> JSONLCursor? {
        if file.pathExtension == "jsonl" {
            return visitJSONL(file: file, previous: previous, decoder: decoder, scan: scan)
        }
        return super.visit(file: file, previous: previous, decoder: decoder, scan: scan)
    }

    private func visitJSONL(
        file: URL,
        previous: JSONLCursor?,
        decoder: JSONDecoder,
        scan: ScanContext
    ) -> JSONLCursor? {
        var state = newFileState(file: file, cursor: previous)
        guard let cursor = JSONLStreamReader.forEachLine(
            fileURL: file,
            previous: previous,
            fileManager: fileManager,
            consumeWithOffset: { line, lineStartOffset in
                processJSONLLine(
                    line,
                    lineOffset: lineStartOffset,
                    decoder: decoder,
                    file: file,
                    state: &state,
                    scan: scan
                )
            }
        ) else {
            return nil
        }
        return JSONLCursor(inode: cursor.inode, offset: cursor.offset, model: state.model)
    }

    private func scanStartOffset(for file: URL, previous: JSONLCursor?) -> UInt64 {
        guard let previous,
              let attrs = try? fileManager.attributesOfItem(atPath: file.path),
              let inode = (attrs[.systemFileNumber] as? NSNumber)?.uint64Value,
              let size = (attrs[.size] as? NSNumber)?.uint64Value,
              inode == previous.inode,
              previous.offset <= size else {
            return 0
        }
        return previous.offset
    }

    private func processJSONLLine(
        _ line: String,
        lineOffset: UInt64,
        decoder: JSONDecoder,
        file: URL,
        state: inout FileScanState,
        scan: ScanContext
    ) {
        guard line.contains("usage") else { return }
        guard let entry = try? decoder.decode(QoderCNTranscriptEntry.self, from: Data(line.utf8)) else {
            return
        }
        guard entry.type == "assistant",
              let usage = QoderCNUsageProcessing.tokenUsage(
                  from: entry,
                  inputIncludesCacheRead: true
              ), let bucketStart = QoderCNUsageProcessing.bucketStart(from: entry.timestamp) else {
            return
        }
        let messageID = entry.message?.id
        let crossSourceKey = messageID.flatMap { id -> String? in
            id.isEmpty ? nil : "xsrc:resp:\(id)"
        }
        let skipMagpie = self.skipMagpieProxied
        if skipMagpie, let crossSourceKey, scan.isSeen(crossSourceKey) {
            return
        }
        let sessionID = QoderCNUsageProcessing.sessionID(from: entry, file: file)
        let dedupKey = QoderCNUsageProcessing.deduplicationKey(
            prefix: "qoder",
            sessionID: sessionID,
            messageID: messageID,
            requestID: entry.requestId ?? entry.message?.usage?.requestIdSnake ?? entry.usage?.requestIdSnake,
            file: file,
            lineOffset: lineOffset
        )
        guard scan.markSeen(dedupKey) else { return }
        let conversationDelta = scan.markSeen("qoder:session:\(sessionID)") ? 1 : 0
        let model = QoderCNUsageProcessing.modelName(
            messageModel: entry.message?.model,
            entryModel: entry.model
        )
        let resolvedModel = model == QoderCNUsageProcessing.defaultModel ? "qoder-unknown" : model
        if skipMagpie, let crossSourceKey {
            scan.ingestCrossSourceGuarded(
                guardKey: crossSourceKey,
                usage: usage,
                conversationDelta: conversationDelta,
                model: resolvedModel,
                bucketStart: bucketStart
            )
            return
        }
        scan.ingest(
            dedupKey: nil,
            usage: usage,
            conversationDelta: conversationDelta,
            model: resolvedModel,
            bucketStart: bucketStart
        )
    }

    override func readMessages() -> [SQLiteMessageRecord]? {
        guard let queue = SQLiteUsageCollectorBase.readOnlyQueue(at: configuredDatabaseURL) else {
            return nil
        }
        do {
            return try queue.read { db in
                let rows = try Row.fetchAll(db, sql: Self.qoderUsageSQL)
                var records: [SQLiteMessageRecord] = []
                // 请求级归属：完整有序快照里第一条消息拥有该 request 的会话计数。
                var requestOwners: [String: String] = [:]
                for row in rows {
                    let id = row["id"] as String?
                    let sessionID = row["session_id"] as String?
                    let requestID = row["request_id"] as String?
                    let rowID = row["row_id"] as Int64?
                    guard let key = QoderUsageProcessing.messageKey(
                        id: id,
                        sessionID: sessionID,
                        rowID: rowID
                    ), let totals = QoderUsageProcessing.normalizedTotals(
                        from: row["token_info"] as String?
                    ) else {
                        continue
                    }
                    let requestKey = QoderUsageProcessing.requestKey(
                        requestID: requestID,
                        sessionID: sessionID,
                        messageKey: key
                    )
                    if requestOwners[requestKey] == nil {
                        requestOwners[requestKey] = key
                    }
                    let gmtCreate = Self.numericDouble(row, "gmt_create")
                    records.append(SQLiteMessageRecord(
                        key: key,
                        timestampMs: SQLiteUsageCollectorBase.toEpochMilliseconds(gmtCreate),
                        totals: totals,
                        model: QoderUsageProcessing.modelName(
                            modelInfo: row["model_info"] as String?,
                            recordExtra: row["record_extra"] as String?,
                            preferredModelInfo: row["preferred_model_info"] as String?
                        ),
                        conversationCount: requestOwners[requestKey] == key ? 1 : 0
                    ))
                }
                return records
            }
        } catch {
            return nil // 锁/格式/权限：静默跳过本轮（错误处理表）
        }
    }

    /// gmt_create 可能存 INTEGER（毫秒）或 REAL：统一取 Double。
    private static func numericDouble(_ row: Row, _ column: String) -> Double? {
        if let int = row[column] as? Int64 {
            return Double(int)
        }
        return row[column] as? Double
    }

    override func processMessage(
        _ message: SQLiteMessageRecord,
        state: inout [String: String],
        fingerprintIndex: FingerprintIndex,
        scan: ScanContext
    ) -> Bool {
        guard let totals = message.totals,
              let timestampMs = message.timestampMs,
              let bucketStart = Self.bucketStart(fromMilliseconds: timestampMs) else {
            return false
        }
        let key = message.key
        var entry = Self.entry(for: key, state: state)

        // 未变化（totals/bucket/model/会话归属全同）→ 不动账本。
        let unchanged = entry.lastTotals == totals
            && entry.bucketStart == bucketStart.timeIntervalSince1970
            && entry.model == message.model
            && entry.conversationCount == message.conversationCount
        if unchanged {
            return false
        }

        // 减旧：从上次入桶的旧桶扣掉旧 totals 与会话。
        if let oldTotals = entry.lastTotals, let oldStart = entry.bucketStart {
            let oldModel = entry.model ?? message.model
            scan.aggregator.ingest(
                usage: Self.negated(oldTotals),
                conversationDelta: -entry.conversationCount,
                key: UsageBucketKey(provider: provider, model: oldModel, bucketStart: Date(timeIntervalSince1970: oldStart))
            )
        }
        // 加新：当前 totals 入当前桶。
        scan.aggregator.ingest(
            usage: totals,
            conversationDelta: message.conversationCount,
            key: UsageBucketKey(provider: provider, model: message.model, bucketStart: bucketStart)
        )
        entry.lastTotals = totals
        entry.bucketStart = bucketStart.timeIntervalSince1970
        entry.model = message.model
        entry.conversationCount = message.conversationCount
        state[key] = entry.encode()
        return true
    }
}