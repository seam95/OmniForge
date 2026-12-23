import Combine
import Foundation

/// DeepSeek Harness（DSH）用量采集器 — A 类本地 JSONL（含 zstd 压缩）。
///
/// 数据源：<DSH_HOME>/sessions/<encoded-cwd>/<session-id>/session(.vN)?.jsonl(.zstd)?
/// - 每轮扫描对每个会话文件做全量解析，用内存 (size, mtime) 指纹跳过未变化文件；
/// - 压缩文件由 ZstdFrameDecoder 只解压完整帧，torn tail 丢弃（下一轮重读）；
/// - 事件级去重键写入 message_seen，桶为累计快照，重复扫描幂等；
/// - fork 会话按 seedLength / end-seed 继承边界跳过父会话复制的事件。
///
/// 隐私红线：只解析 token 数字、事件时间、模型/provider 名与身份字段；
/// prompt、正文、工具输出从不物化，压缩数据只在内存中解压。
final class DshUsageCollector: JSONLUsageCollectorBase {
    /// DSH 会话根目录（DSH_HOME 覆盖，默认 ~/.dsh/sessions）。
    static var defaultSessionsDirectory: URL {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let base: URL
        if let override = ProcessInfo.processInfo.environment["DSH_HOME"], !override.isEmpty {
            base = URL(fileURLWithPath: override)
        } else {
            base = home.appendingPathComponent(".dsh", isDirectory: true)
        }
        return base.appendingPathComponent("sessions", isDirectory: true)
    }

    /// 会话日志文件名匹配：session.jsonl(.zstd) 与带版本号的 session.vN.jsonl(.zstd)。
    static func isSessionLog(_ url: URL) -> Bool {
        let name = url.lastPathComponent
        if name == "session.jsonl" || name == "session.jsonl.zstd" { return true }
        return name.range(
            of: "^session\\.v[0-9]+\\.jsonl(\\.zstd)?$",
            options: .regularExpression
        ) != nil
    }

    /// 文件版本指纹：大小 + 修改时间；未变化则跳过解析。
    /// 随 `commitScan` 持久化到用量库，进程重启后仍可跳过未变化文件。
    typealias FileSignature = UsageFileSignature

    private let sessionsDirectory: URL
    private let skipMagpieProxiedProvider: @Sendable () -> Bool
    private var skipMagpieProxied: Bool { skipMagpieProxiedProvider() }
    /// 文件 → 指纹（持久化加载 + 本进程已提交结果）。
    private var fileSignatures: [String: FileSignature] = [:]
    /// 本轮新解析成功、待随 commitScan 原子提交的指纹。
    private var stagedSignatures: [String: FileSignature] = [:]
    private var signaturesLoaded = false
    /// 实际解析的文件数（被持久化指纹跳过的不计；测试断言）。
    private(set) var parsedFileCount = 0

    init(
        store: UsageStoring,
        sessionsDirectory: URL = DshUsageCollector.defaultSessionsDirectory,
        skipMagpieProxied: Bool = false,
        skipMagpieProxiedProvider: (@Sendable () -> Bool)? = nil,
        fileManager: FileManager = .default,
        scheduler: RepeatingScheduling = TimerRepeatingScheduler(),
        watcher: DirectoryWatching = DispatchSourceDirectoryWatcher(),
        scanInterval: TimeInterval = JSONLUsageCollectorBase.defaultScanInterval
    ) {
        self.sessionsDirectory = sessionsDirectory
        self.skipMagpieProxiedProvider = skipMagpieProxiedProvider ?? { skipMagpieProxied }
        super.init(
            provider: .dsh,
            store: store,
            scanInterval: scanInterval,
            fileManager: fileManager,
            scheduler: scheduler,
            watcher: watcher
        )
    }

    /// 是否以默认（真实用户）目录构造（测试进程守卫）。
    override var usesRealDirectories: Bool {
        sessionsDirectory.standardizedFileURL == Self.defaultSessionsDirectory.standardizedFileURL
    }

    /// 监听根目录（会话文件在两层子目录内，追加写入不触发，靠 5 分钟兜底）。
    override var primaryWatchDirectory: URL? { sessionsDirectory }

    override var seenKeyPrefixes: [String] {
        skipMagpieProxied ? ["dsh:", "xsrc:resp:"] : ["dsh:"]
    }

    @discardableResult
    override func performScan() -> Bool {
        stagedSignatures.removeAll()
        let files = enumerateFiles()
        guard !files.isEmpty else { return true }
        loadPersistedSignaturesIfNeeded()
        // 快速预检：全部文件指纹均未变化时直接短路，避免常态加载 seenKeys 表。
        let hasChanged = files.contains { fileURL in
            guard let sig = signature(of: fileURL) else { return true }
            return fileSignatures[fileURL.path] != sig
        }
        guard hasChanged else { return true }
        return super.performScan()
    }

    override func enumerateFiles() -> [URL] {
        JSONLUsageCollectorBase.enumerateFiles(in: sessionsDirectory, fileManager: fileManager) {
            Self.isSessionLog($0)
        }
    }

    /// 全量解析一个会话文件；返回 nil = 不推进游标（本采集器每次全量、靠消息级去重幂等）。
    override func visit(
        file: URL,
        previous: JSONLCursor?,
        decoder: JSONDecoder,
        scan: ScanContext
    ) -> JSONLCursor? {
        loadPersistedSignaturesIfNeeded()
        guard let signature = signature(of: file) else { return nil }
        if fileSignatures[file.path] == signature { return nil }
        guard let text = readText(from: file) else { return nil }

        parsedFileCount += 1
        let lines = text.split(separator: "\n", omittingEmptySubsequences: true)
        var state = DshFileState()
        // 第一遍只定位 fork 继承边界：end-seed 可能出现在继承前缀的末尾，
        // 必须在其之前的事件被处理前就知道边界，否则父会话复制的事件会被重复计费。
        prescanForkBoundary(lines, state: &state)
        // 第二遍处理全部事件（header/end-seed 重复设置同一值，幂等）。
        for line in lines {
            process(line: String(line), state: &state, scan: scan)
        }
        // 指纹只在 commitScan 成功后合并进内存与持久库（失败则下轮重解析，不漏计）。
        stagedSignatures[file.path] = signature
        return nil
    }

    /// 预扫描：会话头（seedLength/isSeeded）与最后一个 inherited end-seed 的 seq。
    private func prescanForkBoundary(_ lines: [Substring], state: inout DshFileState) {
        for line in lines {
            // 低成本预筛：只有会话头 / end-seed 行需要 JSON 解析。
            // 正文恰好含该文本只会多解析一行，`type` 判断保证结果不变。
            guard line.contains("\"session") else { continue }
            guard let event = DshUsageProcessing.parseEvent(String(line)) else { continue }
            if !state.hasHeader, let header = DshUsageProcessing.sessionHeader(event) {
                state.hasHeader = true
                state.sessionID = header.id
                state.seedLength = header.seedLength
                state.isSeeded = header.isSeeded
            }
            if let cut = DshUsageProcessing.inheritedCut(event) {
                state.inheritedCut = cut
            }
        }
    }

    // MARK: - 读取

    /// 首次访问时加载持久化指纹；此后只维护内存快照。
    private func loadPersistedSignaturesIfNeeded() {
        guard !signaturesLoaded else { return }
        signaturesLoaded = true
        fileSignatures.merge(store.loadFileSignatures(provider: provider)) { _, persisted in persisted }
    }

    override var pendingFileSignatureUpdates: [TokenUsageProvider: [String: UsageFileSignature]] {
        stagedSignatures.isEmpty ? [:] : [provider: stagedSignatures]
    }

    override func didCommitFileSignatureUpdates() {
        fileSignatures.merge(stagedSignatures) { _, latest in latest }
        stagedSignatures.removeAll()
    }

    private func signature(of file: URL) -> FileSignature? {
        guard let attributes = try? fileManager.attributesOfItem(atPath: file.path) else { return nil }
        let size = (attributes[.size] as? NSNumber)?.int64Value ?? 0
        let modified = (attributes[.modificationDate] as? Date) ?? .distantPast
        return FileSignature(size: size, modifiedAt: modified)
    }

    /// 读取为文本：压缩文件只解压完整帧（torn tail 留给下一轮），未压缩直接解码。
    private func readText(from file: URL) -> String? {
        guard let data = try? Data(contentsOf: file, options: .mappedIfSafe) else { return nil }
        if file.lastPathComponent.hasSuffix(".zstd") {
            guard data.count <= ZstdFrameDecoder.maxCompressedBytes else { return nil }
            return ZstdFrameDecoder.decodeIncrement(data).text
        }
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: - 事件处理

    private func process(line: String, state: inout DshFileState, scan: ScanContext) {
        guard let event = DshUsageProcessing.parseEvent(line),
              let type = DshUsageProcessing.eventType(event) else {
            return
        }
        switch type {
        case "session":
            guard !state.hasHeader, let header = DshUsageProcessing.sessionHeader(event) else { return }
            state.hasHeader = true
            state.sessionID = header.id
            state.seedLength = header.seedLength
            state.isSeeded = header.isSeeded
        case "session/end-seed":
            if let cut = DshUsageProcessing.inheritedCut(event) {
                state.inheritedCut = cut
            }
        case "request/header":
            if let config = DshUsageProcessing.requestConfig(event) {
                if let model = config.model { state.fallbackModel = model }
                if let provider = config.provider { state.fallbackProvider = provider }
            }
        case "llm/retry-started":
            if let slot = DshUsageProcessing.retrySlot(event) {
                // 重试开启新调用：清空该槽位的旧 settlement，后续作为新调用计数。
                state.lastSettlement.removeValue(forKey: settlementKey(slot))
            }
        case "user/message":
            state.pendingUserTurn = true
        case "assistant/message", "assistant/attempt", "compaction/summary":
            handleUsageEvent(event, type: type, state: &state, scan: scan)
        default:
            break
        }
    }

    private func handleUsageEvent(
        _ event: [String: Any],
        type: String,
        state: inout DshFileState,
        scan: ScanContext
    ) {
        // fork 继承前缀过滤：父会话复制的事件不得重复计费。
        if let seq = DshUsageProcessing.seq(event) {
            if state.seedLength > 0, seq < state.seedLength { return }
            if let cut = state.inheritedCut, seq < cut { return }
        }

        guard let usageEvent = DshUsageProcessing.usageEvent(
            event,
            sessionID: state.sessionID,
            fallbackModel: state.fallbackModel,
            fallbackProvider: state.fallbackProvider
        ), let bucketStart = DshUsageProcessing.bucketStart(fromMilliseconds: usageEvent.timestampMs) else {
            return
        }

        let bucketKey = UsageBucketKey(provider: provider, model: usageEvent.model, bucketStart: bucketStart)
        let crossSourceKey = usageEvent.responseID.map { "xsrc:resp:\($0)" }
        let skipMagpie = self.skipMagpieProxied
        let isMagpieProvider = usageEvent.provider.lowercased().hasPrefix("magpie")
        let isCrossSourceDuplicate = skipMagpie && (isMagpieProvider || (crossSourceKey.map(scan.isSeen) ?? false))
        let slot = settlementKey(turn: usageEvent.turn, step: usageEvent.step)
        if isCrossSourceDuplicate {
            // 若该槽位此前有已入桶的 attempt，扣回/撤销后必须立即移除槽位，防止后续事件重复负扣减。
            if let slot, let previous = state.lastSettlement[slot], previous.ingested {
                revertPreviousSettlement(previous, in: scan)
                state.lastSettlement.removeValue(forKey: slot)
            }
            return
        }

        // turn 起点 = 会话计数：仅在确认非跨源跳过后再消耗 turnStarted / pendingUserTurn。
        var conversationDelta = 0
        if type == "assistant/message" {
            if let turn = usageEvent.turn {
                if state.turnStarted.insert(turn).inserted {
                    conversationDelta = 1
                }
            } else if state.pendingUserTurn {
                state.pendingUserTurn = false
                conversationDelta = 1
            }
        }

        // 同一 (turn, step) 的后到 settlement 替换前一条：仅当本轮确实入过桶才扣回/撤销。
        if let slot, let previous = state.lastSettlement[slot], previous.ingested {
            revertPreviousSettlement(previous, in: scan)
        }

        let isNew = scan.markSeen(usageEvent.dedupKey)
        var guardedID: UUID?
        if isNew {
            if skipMagpie, let crossSourceKey {
                guardedID = scan.ingestCrossSourceGuarded(
                    guardKey: crossSourceKey,
                    usage: usageEvent.usage,
                    conversationDelta: conversationDelta,
                    model: usageEvent.model,
                    bucketStart: bucketStart
                )
            } else {
                scan.aggregator.ingest(
                    usage: usageEvent.usage,
                    conversationDelta: conversationDelta,
                    key: bucketKey
                )
            }
        }
        if let slot {
            state.lastSettlement[slot] = DshSettlement(
                bucketKey: bucketKey,
                usage: usageEvent.usage,
                conversationDelta: conversationDelta,
                ingested: isNew,
                guardedID: guardedID
            )
        }
    }

    // MARK: - 小工具

    private func revertPreviousSettlement(_ previous: DshSettlement, in scan: ScanContext) {
        if let guardedID = previous.guardedID {
            scan.cancelCrossSourceGuarded(guardedID)
        } else {
            scan.aggregator.ingest(
                usage: negated(previous.usage),
                conversationDelta: -previous.conversationDelta,
                key: previous.bucketKey
            )
        }
    }

    private func settlementKey(_ slot: (turn: Int64, step: Int64)) -> String {
        settlementKey(turn: slot.turn, step: slot.step) ?? ""
    }

    private func settlementKey(turn: Int64?, step: Int64?) -> String? {
        guard let turn, let step else { return nil }
        return "\(turn):\(step)"
    }

    private func negated(_ usage: TokenUsage) -> TokenUsage {
        TokenUsage(
            inputTokens: -usage.inputTokens,
            cachedInputTokens: -usage.cachedInputTokens,
            cacheCreationInputTokens: -usage.cacheCreationInputTokens,
            outputTokens: -usage.outputTokens,
            reasoningOutputTokens: -usage.reasoningOutputTokens,
            totalTokens: -usage.totalTokens
        )
    }
}

// MARK: - 单文件解析状态

/// 一个会话文件内的解析状态（fork 边界、路由兜底、turn/settlement 记账）。
private struct DshFileState {
    var hasHeader = false
    var sessionID: String?
    var seedLength: Int64 = 0
    var isSeeded = false
    var inheritedCut: Int64?
    var fallbackProvider: String?
    var fallbackModel: String?
    var lastSettlement: [String: DshSettlement] = [:]
    var turnStarted: Set<Int64> = []
    var pendingUserTurn = false
}

/// 已入桶 settlement（用于同一槽位后到样本的替换）。
private struct DshSettlement {
    var bucketKey: UsageBucketKey
    var usage: TokenUsage
    var conversationDelta: Int
    /// 本轮是否真正入过桶（历史已见事件被去重时为 false，不得扣回）。
    var ingested: Bool
    /// 走事务内跨源互斥路径时记录待提交项 ID，替换/取消时直接移除避免误写负增量。
    var guardedID: UUID? = nil
}
