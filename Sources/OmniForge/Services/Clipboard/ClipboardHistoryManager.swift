import AppKit
import Combine
import CoreGraphics
import ImageIO
import Foundation
import os
import UniformTypeIdentifiers

/// 剪贴板历史可配置范围与默认值（UI Stepper 与 Manager 共用）。
enum ClipboardHistoryLimits {
    static let minRetentionDays = 1
    static let maxRetentionDays = 30
    static let defaultRetentionDays = 7

    static let minMaxEntries = 50
    static let maxMaxEntries = 1500
    static let defaultMaxEntries = 250
    static let maxEntriesStep = 10

    static func clampRetentionDays(_ value: Int) -> Int {
        min(max(value, minRetentionDays), maxRetentionDays)
    }

    static func clampMaxEntries(_ value: Int) -> Int {
        min(max(value, minMaxEntries), maxMaxEntries)
    }
}

@MainActor
final class ClipboardHistoryManager: ObservableObject {
    @Published private(set) var entries: [ClipboardEntry] {
        didSet { entriesRevision &+= 1 }
    }
    /// 存储层错误（nil = 健康）：数据库不可用时界面据此提示，
    /// 不得伪装为空历史继续静默丢弃写入（审查 R19，对齐 QuickPhraseManager）。
    @Published private(set) var storageError: String?
    @Published var retentionDays: Int {
        didSet {
            let normalized = ClipboardHistoryLimits.clampRetentionDays(retentionDays)
            if normalized != retentionDays {
                retentionDays = normalized
                return
            }
            guard retentionDays != oldValue else { return }
            userDefaults.set(retentionDays, forKey: UserDefaultsKeys.clipboardRetentionDays)
            pruneAndPersist()
        }
    }
    @Published var maxEntries: Int {
        didSet {
            let normalized = ClipboardHistoryLimits.clampMaxEntries(maxEntries)
            if normalized != maxEntries {
                maxEntries = normalized
                return
            }
            guard maxEntries != oldValue else { return }
            userDefaults.set(maxEntries, forKey: UserDefaultsKeys.clipboardMaxEntries)
            pruneAndPersist()
        }
    }

    nonisolated private static let logger = Logger(subsystem: "com.omniforge.clipboard", category: "history")
    nonisolated private static let slowCaptureThresholdSeconds: TimeInterval = 0.5

    nonisolated private static let maxRetainedFailedPendingEntries = 30
    nonisolated private static let maxRetainedFailedPendingBytes = 20 * 1024 * 1024

    private struct PendingContentState {
        var nextSequence: UInt64 = 0
        var revision: UInt64 = 0
        var entries: [UUID: (sequence: UInt64, content: ClipboardContent, failed: Bool, bytes: Int)] = [:]
    }

    private struct SearchCache {
        let query: String
        let entriesRevision: UInt64
        let pendingRevision: UInt64
        let result: Set<UUID>?
    }

    private var entriesRevision: UInt64 = 0
    private var searchCache: SearchCache?

    private let store: ClipboardStore
    private let userDefaults: UserDefaults
    private let pasteboard: PasteboardClient
    private let captureQueue = DispatchQueue(label: "com.omniforge.clipboard.capture", qos: .utility)
    private let persistenceQueue = DispatchQueue(label: "com.omniforge.clipboard.persistence", qos: .utility)
    /// 异步落库期间的正文缓冲：避免新条目以 lightweight 入列后、后台写库尚未完成时，
    /// 同步 `fullContent(for:)` 或详情图片加载读不到正文（写库完成后即刻释放）。
    private let pendingContentLock = OSAllocatedUnfairLock<PendingContentState>(initialState: PendingContentState())
    private let persistSynchronouslyOverride: Bool?
    private var pollTimer: Timer?
    private var lastChangeCount: Int?
    /// 防堆积标志：同一时刻最多允许一轮后台剪贴板采集在途。
    private(set) var isCaptureInFlight = false
    /// 代际号：每次 suspend / resume / stop 递增，用于丢弃跨越暂停窗口或停用边界的迟到后台结果。
    private var captureEpoch: UInt64 = 0
    /// 监控意图标志 — startMonitoring 被调用且未被 stopMonitoring 清除时为 true。
    /// 与 pollTimer 解耦：测试环境下 pollTimer 不会创建，但意图仍可观测。
    private var isMonitoringActive = false
    /// 历史采集暂停计数（>0 时 pollPasteboard 直接跳过）。
    /// 供「模拟 ⌘C 取词」等临时剪贴板操作开辟零污染窗口，可重入。
    private var captureSuspensionCount = 0

    /// 基线对齐中的代际号。变更基线在后台队列对齐，完成前新一轮轮询会以旧基线启动，
    /// 把刚写入 / 刚恢复的内容采回来；对齐期间轮询一律跳过。以代际号为钥匙：
    /// stopMonitoring 或新的暂停窗口会推进代际号使其自动失效，不会造成永久跳过。
    private var baselineSyncingEpoch: UInt64?

    /// 变更基线是否正在后台对齐（供运行时诊断与测试同步）。
    var isPasteboardBaselineSyncing: Bool {
        baselineSyncingEpoch == captureEpoch
    }

    var isCaptureSuspended: Bool { captureSuspensionCount > 0 }

    /// 执行一次「本应用自己写剪贴板」的操作：期间暂停采集，结束后把基线对齐到写入后的值。
    /// 暂停必须包住写入本身：写入链路会先关面板，关面板可能跑 runloop 让在途采集回流，
    /// 写完之后再暂停就来不及了。
    func performSelfInitiatedPasteboardWrite(_ write: () -> Void) {
        suspendCapture()
        defer { resumeCapture() }
        write()
    }

    /// 暂停历史采集：临时操作期间的剪贴板变化不进历史。
    func suspendCapture() {
        captureSuspensionCount += 1
        captureEpoch &+= 1
    }

    /// 恢复历史采集；把变更基线拉平到当前值，暂停期间的一切变化被整体丢弃。
    func resumeCapture() {
        captureSuspensionCount = max(0, captureSuspensionCount - 1)
        captureEpoch &+= 1
        guard captureSuspensionCount == 0 else { return }
        realignPasteboardBaseline()
    }

    /// 把变更基线拉平到当前值：读取在后台串行队列完成，主线程不触碰 NSPasteboard。
    /// 由于 captureQueue 串行，本次读取必然先于其后调度的后台采集。
    private func realignPasteboardBaseline() {
        let expectedEpoch = captureEpoch
        baselineSyncingEpoch = expectedEpoch
        nonisolated(unsafe) let pasteboard = self.pasteboard
        captureQueue.async { [weak self] in
            let currentCount = pasteboard.changeCount
            Task { @MainActor [weak self] in
                guard let self, self.captureEpoch == expectedEpoch, self.captureSuspensionCount == 0 else {
                    return
                }
                self.lastChangeCount = currentCount
                self.baselineSyncingEpoch = nil
            }
        }
    }

    /// 当前是否正在监控剪贴板（供 FeatureRuntime binding 和测试使用）
    var isMonitoring: Bool {
        isMonitoringActive
    }

    deinit {
        pollTimer?.invalidate()
        pollTimer = nil
    }

    init(
        store: ClipboardStore = ClipboardHistoryManager.makeDefaultStore(),
        userDefaults: UserDefaults = .standard,
        pasteboard: PasteboardClient = SystemPasteboardClient(),
        persistSynchronously: Bool? = nil
    ) {
        self.store = store
        self.userDefaults = userDefaults
        self.pasteboard = pasteboard
        self.persistSynchronouslyOverride = persistSynchronously

        let savedRetention = userDefaults.integer(forKey: UserDefaultsKeys.clipboardRetentionDays)
        let initialRetention = savedRetention > 0
            ? ClipboardHistoryLimits.clampRetentionDays(savedRetention)
            : ClipboardHistoryLimits.defaultRetentionDays

        let savedMax = userDefaults.integer(forKey: UserDefaultsKeys.clipboardMaxEntries)
        let initialMaxEntries = savedMax > 0
            ? ClipboardHistoryLimits.clampMaxEntries(savedMax)
            : ClipboardHistoryLimits.defaultMaxEntries

        self.retentionDays = initialRetention
        self.maxEntries = initialMaxEntries

        let loaded = store.loadEntries()
        let pruned = ClipboardHistoryManager.pruneEntries(
            loaded,
            retentionDays: initialRetention,
            maxEntries: initialMaxEntries
        )
        self.entries = pruned
        self.storageError = store.storageErrorMessage

        // 增量删除被裁剪的条目
        let removedIDs = Set(loaded.map(\.id)).subtracting(Set(pruned.map(\.id)))
        if !removedIDs.isEmpty {
            store.deleteEntries(ids: removedIDs)
        }
    }

    /// 存储错误态的重试入口：尝试重新建连并加载历史、按保留策略裁剪，同时刷新错误标记。
    func retryLoading() {
        let loaded = store.retryLoading()
        let pruned = ClipboardHistoryManager.pruneEntries(
            loaded,
            retentionDays: retentionDays,
            maxEntries: maxEntries
        )
        entries = pruned
        storageError = store.storageErrorMessage
        let validIDs = Set(pruned.map(\.id))
        pendingContentLock.withLock { state in
            let previousCount = state.entries.count
            state.entries = state.entries.filter { validIDs.contains($0.key) }
            if state.entries.count != previousCount {
                state.revision &+= 1
            }
        }

        let removedIDs = Set(loaded.map(\.id)).subtracting(Set(pruned.map(\.id)))
        if !removedIDs.isEmpty {
            persistDeletions(removedIDs)
        }
    }

    func startMonitoring(interval: TimeInterval = 0.4) {
        guard pollTimer == nil else { return }
        isMonitoringActive = true
        // 重启监控不带着旧的「对齐中」状态：若上次对齐因采集队列被慢读取占住而未完成，
        // 残留状态会让采集一直停扑。
        baselineSyncingEpoch = nil
        guard !isRunningUnitTests else { return }
        let expectedEpoch = captureEpoch
        nonisolated(unsafe) let pasteboard = self.pasteboard
        captureQueue.async { [weak self] in
            let initialCount = pasteboard.changeCount
            Task { @MainActor [weak self] in
                guard let self, self.isMonitoringActive, self.captureEpoch == expectedEpoch else { return }
                if self.lastChangeCount == nil {
                    self.lastChangeCount = initialCount
                }
            }
        }
        pollTimer = Timer.scheduledTimer(
            timeInterval: interval,
            target: self,
            selector: #selector(handleTimerTick),
            userInfo: nil,
            repeats: true
        )
    }

    func stopMonitoring() {
        isMonitoringActive = false
        captureEpoch &+= 1
        pollTimer?.invalidate()
        pollTimer = nil
    }

    func releaseMemory() {
        store.releaseMemory()
    }

    func addEntry(_ entry: ClipboardEntry) {
        // 全量去重：内容相同则移到首位，不新增
        if let existingIndex = entries.firstIndex(where: { $0.type == entry.type && isContentEqual($0, entry) }) {
            let existing = entries[existingIndex]
            if existingIndex == 0 { return }
            let moved = ClipboardEntry(
                id: existing.id,
                createdAt: Date(),
                type: entry.type,
                preview: entry.preview,
                sourceAppBundleID: entry.sourceAppBundleID,
                sourceAppName: entry.sourceAppName,
                content: entry.content,
                thumbnailData: entry.thumbnailData,
                blobSize: entry.blobSize,
                imageWidth: entry.imageWidth,
                imageHeight: entry.imageHeight,
                contentHash: entry.contentHash,
                lastUsedAt: existing.lastUsedAt
            )
            entries.remove(at: existingIndex)
            entries.insert(moved.lightweight(), at: 0)
            persistEntry(moved)
            return
        }
        persistEntry(entry)                          // 完整写入 DB
        entries.insert(entry.lightweight(), at: 0)   // 内存只存轻量版
        pruneAndPersist()
    }

    /// 记录条目被使用（从历史面板粘贴）：置顶，复制时间与来源保持原值。
    func markEntryUsed(_ entryID: UUID, at date: Date = Date()) {
        guard let index = entries.firstIndex(where: { $0.id == entryID }) else { return }
        entries[index] = entries[index].markingUsed(at: date)
        pruneAndPersist()
        // 只更新最近使用时间：内存中的是轻量条目，整行写入会清掉图片本体。
        persist { $0.touchEntry(id: entryID, lastUsedAt: date) }
    }

    /// 同步轮询入口（保留供单元测试直接驱动验证采集与分类逻辑）。
    func pollPasteboard() {
        guard captureSuspensionCount == 0, !isPasteboardBaselineSyncing else { return }
        let app = NSWorkspace.shared.frontmostApplication
        let outcome = Self.performCapture(
            pasteboard: pasteboard,
            expectedLastChangeCount: lastChangeCount,
            sourceAppBundleID: app?.bundleIdentifier,
            sourceAppName: app?.localizedName
        )
        applyCaptureOutcome(outcome)
    }

    /// 后台异步轮询入口：生产定时器使用此路径，主线程零剪贴板/图像/DB 阻塞。
    func scheduleBackgroundPoll(onComplete: (() -> Void)? = nil) {
        guard isMonitoringActive, captureSuspensionCount == 0, !isCaptureInFlight, !isPasteboardBaselineSyncing else {
            onComplete?()
            return
        }
        isCaptureInFlight = true
        let scheduledEpoch = captureEpoch
        let expectedLastChangeCount = lastChangeCount
        let app = NSWorkspace.shared.frontmostApplication
        let sourceAppBundleID = app?.bundleIdentifier
        let sourceAppName = app?.localizedName
        nonisolated(unsafe) let pasteboard = self.pasteboard

        captureQueue.async { [weak self] in
            let outcome = Self.performCapture(
                pasteboard: pasteboard,
                expectedLastChangeCount: expectedLastChangeCount,
                sourceAppBundleID: sourceAppBundleID,
                sourceAppName: sourceAppName
            )
            Task { @MainActor [weak self] in
                defer { onComplete?() }
                guard let self else { return }
                self.isCaptureInFlight = false
                guard self.isMonitoringActive,
                      self.captureSuspensionCount == 0,
                      self.captureEpoch == scheduledEpoch else {
                    return
                }
                self.applyCaptureOutcome(outcome)
            }
        }
    }

    private func applyCaptureOutcome(_ outcome: CaptureOutcome) {
        switch outcome {
        case .unchanged:
            return
        case .skipped(let changeCount):
            lastChangeCount = changeCount
        case .captured(let changeCount, let entry):
            lastChangeCount = changeCount
            if let entry {
                addEntry(entry)
            }
        }
    }

    private var shouldPersistSynchronously: Bool {
        persistSynchronouslyOverride ?? isRunningUnitTests
    }

    /// 存储写入统一出口：单元测试默认同步执行保证确定性；生产环境在后台串行队列执行，
    /// 主线程不等待数据库。写入后的错误经 storageError 透出。
    private func persist(_ write: @escaping @Sendable (any ClipboardStore) -> Void) {
        if shouldPersistSynchronously {
            write(store)
            storageError = store.storageErrorMessage
            return
        }
        nonisolated(unsafe) let store = self.store
        persistenceQueue.async { [weak self] in
            write(store)
            let errorMessage = store.storageErrorMessage
            Task { @MainActor [weak self] in
                self?.storageError = errorMessage
            }
        }
    }

    private func persistEntry(_ entry: ClipboardEntry) {
        if shouldPersistSynchronously {
            let saved = store.saveEntry(entry)
            if !saved {
                bufferFailedPendingEntry(entry)
            } else {
                pendingContentLock.withLock { state in
                    if state.entries.removeValue(forKey: entry.id) != nil {
                        state.revision &+= 1
                    }
                }
            }
            storageError = store.storageErrorMessage
            return
        }
        let estimatedBytes = Self.estimatedByteSize(of: entry.content)
        let sequence = pendingContentLock.withLock { state -> UInt64 in
            state.nextSequence &+= 1
            state.revision &+= 1
            let seq = state.nextSequence
            state.entries[entry.id] = (seq, entry.content, false, estimatedBytes)
            return seq
        }
        let pendingLock = self.pendingContentLock
        nonisolated(unsafe) let store = self.store
        persistenceQueue.async { [weak self] in
            let saved = store.saveEntry(entry)
            pendingLock.withLock { state in
                guard let current = state.entries[entry.id], current.sequence == sequence else {
                    return
                }
                if saved {
                    state.entries.removeValue(forKey: entry.id)
                } else {
                    state.entries[entry.id] = (current.sequence, current.content, true, current.bytes)
                    Self.trimFailedPendingEntries(in: &state)
                }
                state.revision &+= 1
            }
            let errorMessage = store.storageErrorMessage
            Task { @MainActor [weak self] in
                self?.storageError = errorMessage
            }
        }
    }

    private func bufferFailedPendingEntry(_ entry: ClipboardEntry) {
        let estimatedBytes = Self.estimatedByteSize(of: entry.content)
        pendingContentLock.withLock { state in
            state.nextSequence &+= 1
            state.revision &+= 1
            state.entries[entry.id] = (state.nextSequence, entry.content, true, estimatedBytes)
            Self.trimFailedPendingEntries(in: &state)
        }
    }

    nonisolated private static func trimFailedPendingEntries(in state: inout PendingContentState) {
        var failed = state.entries
            .filter { $0.value.failed }
            .sorted { $0.value.sequence < $1.value.sequence }
        var totalBytes = failed.reduce(0) { $0 + $1.value.bytes }
        while failed.count > maxRetainedFailedPendingEntries || totalBytes > maxRetainedFailedPendingBytes {
            guard let oldest = failed.first else { break }
            failed.removeFirst()
            totalBytes -= oldest.value.bytes
            state.entries.removeValue(forKey: oldest.key)
        }
    }

    nonisolated private static func estimatedByteSize(of content: ClipboardContent) -> Int {
        switch content {
        case .text(let text?): return text.utf8.count
        case .url(let url): return url.absoluteString.utf8.count
        case .files(let urls): return urls.reduce(0) { $0 + $1.path.utf8.count }
        case .image(let data?), .rtf(let data?), .unknown(let data?): return data.count
        default: return 0
        }
    }

    private func persistDeletions(_ ids: Set<UUID>) {
        pendingContentLock.withLock { state in
            var removed = false
            for id in ids where state.entries.removeValue(forKey: id) != nil {
                removed = true
            }
            if removed {
                state.revision &+= 1
            }
        }
        persist { $0.deleteEntries(ids: ids) }
    }

    /// 获取条目的完整内容（按需从待落库缓冲或 DB 加载正文/blob）。
    func fullContent(for entryID: UUID) -> ClipboardContent? {
        // 已加载文本与 url/files 类型可直接返回。
        if let entry = entries.first(where: { $0.id == entryID }) {
            switch entry.content {
            case .text(let text?):
                return .text(text)
            case .url, .files:
                return entry.content
            default:
                break
            }
        }
        if let pending = pendingContentLock.withLock({ $0.entries[entryID]?.content }) {
            return pending
        }
        return store.loadFullContent(for: entryID)
    }

    /// 后台图片加载通道（SPEC §9.3.2）：返回按 entry ID 的**只读**加载闭包，
    /// 视图不持有存储对象（含写能力的 `ClipboardStore` 不出 Services 层）。
    /// 优先命中尚未落盘的内存缓冲，未命中再读取数据库（GRDB 串行队列保证线程安全）。
    func imagePayloadLoader() -> (UUID) -> ClipboardContent? {
        let store = self.store
        let pendingLock = self.pendingContentLock
        return { entryID in
            if let pending = pendingLock.withLock({ $0.entries[entryID]?.content }) {
                return pending
            }
            return store.loadFullContent(for: entryID)
        }
    }

    /// 检索命中关键字的条目 ID（覆盖完整文本、链接、文件名和待落库缓冲）。
    /// 按 `(query, entriesRevision, pendingRevision)` 缓存结果，消除方向键/回车重复扫库。
    func matchingEntryIDs(for query: String) -> Set<UUID>? {
        guard !query.isEmpty else { return nil }
        let pendingSnapshot = pendingContentLock.withLock { state in
            (revision: state.revision, entries: state.entries)
        }
        if let cache = searchCache,
           cache.query == query,
           cache.entriesRevision == entriesRevision,
           cache.pendingRevision == pendingSnapshot.revision {
            return cache.result
        }

        let dbMatched = store.searchEntryIDs(matching: query)
        let pendingMatched = pendingSnapshot.entries.compactMap { id, item in
            Self.content(item.content, matches: query) ? id : nil
        }

        let resolved: Set<UUID>?
        if var matched = dbMatched {
            matched.formUnion(pendingMatched)
            for entry in entries where !matched.contains(entry.id) {
                if entry.preview.localizedCaseInsensitiveContains(query)
                    || Self.content(entry.content, matches: query) {
                    matched.insert(entry.id)
                }
            }
            resolved = matched
        } else if !pendingMatched.isEmpty {
            var matched = Set(pendingMatched)
            for entry in entries where !matched.contains(entry.id) {
                if entry.preview.localizedCaseInsensitiveContains(query)
                    || Self.content(entry.content, matches: query) {
                    matched.insert(entry.id)
                }
            }
            resolved = matched
        } else {
            resolved = nil
        }

        searchCache = SearchCache(
            query: query,
            entriesRevision: entriesRevision,
            pendingRevision: pendingSnapshot.revision,
            result: resolved
        )
        return resolved
    }

    nonisolated private static func content(_ content: ClipboardContent, matches query: String) -> Bool {
        switch content {
        case .text(let text?):
            return text.localizedCaseInsensitiveContains(query)
        case .url(let url):
            return url.absoluteString.localizedCaseInsensitiveContains(query)
        case .files(let urls):
            return urls.contains {
                $0.lastPathComponent.localizedCaseInsensitiveContains(query)
                    || $0.path.localizedCaseInsensitiveContains(query)
            }
        default:
            return false
        }
    }

    static func pruneEntries(
        _ entries: [ClipboardEntry],
        retentionDays: Int,
        maxEntries: Int,
        now: Date = Date()
    ) -> [ClipboardEntry] {
        let cutoff = now.addingTimeInterval(-TimeInterval(retentionDays) * 24 * 60 * 60)
        // 排序与保留期都以最近活动时间为准：用过的条目置顶，并随使用延长保留。
        let filtered = entries.filter { $0.sortDate >= cutoff }
            .sorted { $0.sortDate > $1.sortDate }
        if maxEntries <= 0 {
            return filtered
        }
        return Array(filtered.prefix(maxEntries))
    }

    private func pruneAndPersist() {
        let before = entries
        entries = ClipboardHistoryManager.pruneEntries(
            entries,
            retentionDays: retentionDays,
            maxEntries: maxEntries
        )
        // 增量删除被裁剪的条目
        let removedIDs = Set(before.map(\.id)).subtracting(Set(entries.map(\.id)))
        if !removedIDs.isEmpty {
            persistDeletions(removedIDs)
        }
    }

    /// 内容相等比较：text/url/files 直接比较值，blob 类型比较 contentHash
    private func isContentEqual(_ lhs: ClipboardEntry, _ rhs: ClipboardEntry) -> Bool {
        lhs.type == rhs.type
            && lhs.contentHash != nil
            && lhs.contentHash == rhs.contentHash
    }

    private enum CaptureOutcome {
        case unchanged
        case skipped(changeCount: Int)
        case captured(changeCount: Int, entry: ClipboardEntry?)
    }

    nonisolated private static func performCapture(
        pasteboard: PasteboardClient,
        expectedLastChangeCount: Int?,
        sourceAppBundleID: String?,
        sourceAppName: String?
    ) -> CaptureOutcome {
        let changeCount = pasteboard.changeCount
        if let expectedLastChangeCount, expectedLastChangeCount == changeCount {
            return .unchanged
        }

        let startTime = CFAbsoluteTimeGetCurrent()
        let declaredTypes = pasteboard.declaredTypes

        // 敏感/瞬态/自动生成内容拦截：按 nspasteboard.org 联盟约定，
        // 密码管理器或临时生成内容会声明对应标记，剪贴板工具不得记录。
        // 检查必须发生在读取任何剪贴板内容之前（连明文都不进内存）；
        // 命中时仅推进 lastChangeCount 基线并返回，后续同一变更不再重复判定。
        if pasteboard.shouldSkipCapture(forTypes: declaredTypes) {
            return .skipped(changeCount: changeCount)
        }

        let entry = captureEntry(
            from: pasteboard,
            declaredTypes: declaredTypes,
            sourceAppBundleID: sourceAppBundleID,
            sourceAppName: sourceAppName
        )

        let elapsed = CFAbsoluteTimeGetCurrent() - startTime
        if elapsed >= slowCaptureThresholdSeconds {
            let typeSummary = declaredTypes?.map(\.rawValue).joined(separator: ",") ?? "unknown"
            logger.warning(
                "slow pasteboard capture: \(String(format: "%.2f", elapsed), privacy: .public)s, types=[\(typeSummary, privacy: .public)]"
            )
        }

        return .captured(changeCount: changeCount, entry: entry)
    }

    nonisolated private static func captureEntry(
        from pasteboard: PasteboardClient,
        declaredTypes: [NSPasteboard.PasteboardType]?,
        sourceAppBundleID: String?,
        sourceAppName: String?
    ) -> ClipboardEntry? {
        let probeAll = (declaredTypes == nil)
        let typeSet = declaredTypes.map { Set($0) } ?? []

        let hasImageType = probeAll || declaredTypes?.contains { type in
            type == .png || type == .tiff || UTType(type.rawValue)?.conforms(to: .image) == true
        } == true
        let hasFileURLType = probeAll
            || typeSet.contains(.fileURL)
            || typeSet.contains(NSPasteboard.PasteboardType("NSFilenamesPboardType"))
        let hasURLType = probeAll || typeSet.contains(.URL)
        let hasTextType = probeAll
            || typeSet.contains(.string)
            || typeSet.contains(NSPasteboard.PasteboardType("public.text"))
            || typeSet.contains(NSPasteboard.PasteboardType("NSStringPboardType"))
        let hasRTFType = probeAll || typeSet.contains(.rtf)

        // 图片数据优先于文件 URL：截图工具常见「PNG 数据 + 文件 URL」双写，
        // 按图片归档才有缩略图与图片详情（按文件归档两者皆失，且只能粘回文件引用）。
        // 纯文件复制（无图片数据，如访达里的 .png/.pdf）仍走 .file。
        if hasImageType,
           let imageData = pasteboard.readImageData(forTypes: declaredTypes),
           ClipboardImageDownsampler.isDecodable(imageData) {
            return makeEntry(
                type: .image,
                preview: "Image",
                content: .image(imageData),
                thumbnailData: makeImageThumbnailData(from: imageData),
                sourceAppBundleID: sourceAppBundleID,
                sourceAppName: sourceAppName
            )
        }

        if hasFileURLType {
            let fileURLs = pasteboard.readFileURLs()
            if !fileURLs.isEmpty {
                return makeEntry(
                    type: .file,
                    preview: previewForFiles(fileURLs),
                    content: .files(fileURLs),
                    sourceAppBundleID: sourceAppBundleID,
                    sourceAppName: sourceAppName
                )
            }
        }

        // 纯文本优先于 public.url：浏览器/文档工具复制带超链接的文字或中文网址时，
        // 常同时写入纯文本（原文字/未编码中文）与 public.url（已百分号编码的链接）。
        // 优先走纯文本分支可保住原文字，且纯 ASCII 标准网址仍会被识别为 .url。
        if hasTextType, let text = pasteboard.readText(), !text.isEmpty {
            if let url = parseWhitelistedURL(text) {
                return makeEntry(
                    type: .url,
                    preview: text,
                    content: .url(url),
                    sourceAppBundleID: sourceAppBundleID,
                    sourceAppName: sourceAppName
                )
            }
            return makeEntry(
                type: .text,
                preview: previewForText(text),
                content: .text(text),
                sourceAppBundleID: sourceAppBundleID,
                sourceAppName: sourceAppName
            )
        }

        // 仅在无纯文本槽位（或纯文本为空）时读取 public.url，且同样过严格白名单校验：
        // 源应用（如 Otty）可能把非标准内容塞进该槽位；缓存读取结果供后续兜底复用，
        // 避免同一槽位二次 XPC 往返。
        var cachedURLString: String?
        if hasURLType {
            cachedURLString = pasteboard.readURLString()
            if let urlString = cachedURLString,
               let url = parseWhitelistedURL(urlString) {
                return makeEntry(
                    type: .url,
                    preview: urlString,
                    content: .url(url),
                    sourceAppBundleID: sourceAppBundleID,
                    sourceAppName: sourceAppName
                )
            }
        }

        if hasRTFType, let rtfData = pasteboard.readRTFData() {
            return makeEntry(
                type: .rtf,
                preview: "RTF",
                content: .rtf(rtfData),
                sourceAppBundleID: sourceAppBundleID,
                sourceAppName: sourceAppName
            )
        }

        // 兜底：剪贴板只有 public.url 槽位且内容非标准 URL（无纯文本槽位可回退），
        // 直接复用前面缓存的槽位原始串按纯文本归档，不丢内容且不重读剪贴板。
        if let urlString = cachedURLString, !urlString.isEmpty {
            return makeEntry(
                type: .text,
                preview: previewForText(urlString),
                content: .text(urlString),
                sourceAppBundleID: sourceAppBundleID,
                sourceAppName: sourceAppName
            )
        }

        return nil
    }

    /// 严格 URL 解析与白名单校验：仅无空白、无需转码、结构合法的白名单 URL 才按 .url 归档。
    /// 坑：macOS 14 起 `URL(string:)` 默认开启 `encodingInvalidCharacters: true`，
    /// 会把空格、换行、中文字符和中文标点自动转成 `%20`/`%0A`/`%E4%B8%AD` 或 Punycode（`xn--...`），
    /// 导致原文在入库/展示/粘贴时变成编码串。这里显式关闭自动编码并断言 `absoluteString == raw`，
    /// 凡是需要改写原文的串一律归 `.text` 原样保存。
    nonisolated private static func parseWhitelistedURL(_ raw: String) -> URL? {
        guard !raw.isEmpty,
              raw.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              let url = URL(string: raw, encodingInvalidCharacters: false),
              url.absoluteString == raw,
              let scheme = url.scheme?.lowercased() else {
            return nil
        }

        let lowered = raw.lowercased()
        switch scheme {
        case "https", "http":
            guard lowered.hasPrefix("\(scheme)://"),
                  let host = url.host,
                  !host.isEmpty else {
                return nil
            }
            return url
        case "file":
            guard lowered.hasPrefix("file://"),
                  !url.path.isEmpty else {
                return nil
            }
            return url
        case "mailto":
            let recipient = raw.dropFirst("mailto:".count)
            guard let atIndex = recipient.firstIndex(of: "@"),
                  atIndex > recipient.startIndex,
                  recipient.index(after: atIndex) < recipient.endIndex else {
                return nil
            }
            return url
        default:
            return nil
        }
    }

    @objc private func handleTimerTick() {
        scheduleBackgroundPoll()
    }

    nonisolated private static func makeEntry(
        type: ClipboardContentType,
        preview: String,
        content: ClipboardContent,
        thumbnailData: Data? = nil,
        sourceAppBundleID: String?,
        sourceAppName: String?
    ) -> ClipboardEntry {
        ClipboardEntry(
            id: UUID(),
            createdAt: Date(),
            type: type,
            preview: preview,
            sourceAppBundleID: sourceAppBundleID,
            sourceAppName: sourceAppName,
            content: content,
            thumbnailData: thumbnailData
        )
    }

    nonisolated private static func makeImageThumbnailData(from imageData: Data) -> Data? {
        let options: [CFString: Any] = [
            kCGImageSourceShouldCache: false
        ]
        guard let source = CGImageSourceCreateWithData(imageData as CFData, options as CFDictionary) else {
            return nil
        }

        let maxPixelSize = 44
        let thumbnailOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ]

        guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions as CFDictionary) else {
            return nil
        }

        let destinationData = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(destinationData, UTType.png.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(destination, thumbnail, nil)
        guard CGImageDestinationFinalize(destination) else {
            return nil
        }
        return destinationData as Data
    }

    nonisolated private static func previewForText(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.count <= 80 {
            return trimmed
        }
        let index = trimmed.index(trimmed.startIndex, offsetBy: 80)
        return String(trimmed[..<index]) + "…"
    }

    nonisolated private static func previewForFiles(_ urls: [URL]) -> String {
        guard let first = urls.first else { return "Files" }
        if urls.count == 1 {
            return first.lastPathComponent
        }
        return "\(first.lastPathComponent) 等 \(urls.count) 个文件"
    }

    private var isRunningUnitTests: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
            || ProcessInfo.processInfo.processName == "xctest"
            || NSClassFromString("XCTestCase") != nil
    }

    nonisolated static func makeDefaultStore() -> ClipboardStore {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        let root = (base ?? FileManager.default.temporaryDirectory)
        let directory = root
            .appendingPathComponent("OmniForge")
            .appendingPathComponent("ClipboardHistory")
        // 一次性迁移：老版本数据位于 `InputLock/ClipboardHistory`，改名后搬迁到 `OmniForge/ClipboardHistory`。
        let legacyDirectory = root
            .appendingPathComponent("InputLock")
            .appendingPathComponent("ClipboardHistory")
        LegacyDataMigrator.migrateDirectory(from: legacyDirectory, to: directory)
        let databaseURL = directory.appendingPathComponent("entries.sqlite")
        let removeLegacyStoreFiles = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil
        return GRDBClipboardStore(
            databaseURL: databaseURL,
            legacyStoreDirectoryURL: directory,
            removeLegacyStoreFiles: removeLegacyStoreFiles
        )
    }
}
