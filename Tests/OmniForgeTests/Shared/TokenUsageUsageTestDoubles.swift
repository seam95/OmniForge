import Foundation
import XCTest
@testable import OmniForge

/// 测试辅助：用量存储/采集器/目录监听的替身；仅安全测试用。
/// 真实等价物：GRDBUsageStore / ClaudeUsageCollector / DispatchSourceDirectoryWatcher。

/// 内存版用量存储 — 镜像 GRDB 语义（主键 upsert last-writer-wins / seen 集合 / 游标字典）。
/// 非 final：允许用例覆写单方法注入边界（如未知 rawValue 兜底）。
class FakeUsageStore: UsageStoring {
    var bucketsByKey: [UsageBucketKey: UsageBucketState] = [:]
    var seenKeys: Set<String> = []
    var cursors: [String: JSONLCursor] = [:]
    /// provider → path → 文件版本指纹（镜像 GRDB `file_signatures` 表）。
    var fileSignatures: [TokenUsageProvider: [String: UsageFileSignature]] = [:]
    var maxSeenKeys = 100_000
    /// 非零时每次 upsert 挂起（并发/合并测试用）。
    var upsertDelay: TimeInterval = 0
    private(set) var upsertCount = 0
    /// 置非 nil 时 commitScan 抛错（原子提交失败注入，审查 R14 测试）。
    var commitError: Error?
    private(set) var commitCallCount = 0

    func upsertBucket(_ state: UsageBucketState) {
        if upsertDelay > 0 { Thread.sleep(forTimeInterval: upsertDelay) }
        upsertCount += 1
        bucketsByKey[state.key] = state
    }

    func loadBucket(_ key: UsageBucketKey) -> UsageBucketState? {
        bucketsByKey[key]
    }

    func loadBuckets(from start: Date, to end: Date, providers: Set<TokenUsageProvider>?) -> [UsageBucketState] {
        bucketsByKey.values.filter { state in
            state.key.bucketStart >= start && state.key.bucketStart < end
        }.filter { state in
            providers?.contains(state.key.provider) ?? true
        }
    }

    /// 镜像 GRDB 聚合语义：按本地日 × provider 归并半小时桶。
    func loadDailyAggregates(
        from start: Date,
        to end: Date,
        providers: Set<TokenUsageProvider>?
    ) -> [UsageDayProviderAggregate] {
        var byDay: [Date: [TokenUsageProvider: (tokens: Int, conversations: Int)]] = [:]
        for state in bucketsByKey.values {
            guard state.key.bucketStart >= start, state.key.bucketStart < end else { continue }
            guard providers?.contains(state.key.provider) ?? true else { continue }
            let day = Calendar.current.startOfDay(for: state.key.bucketStart)
            var entry = byDay[day, default: [:]][state.key.provider, default: (0, 0)]
            entry.tokens += state.usage.totalTokens
            entry.conversations += state.conversationCount
            byDay[day, default: [:]][state.key.provider] = entry
        }
        return byDay
            .flatMap { day, providersDict in
                providersDict.map { provider, entry in
                    UsageDayProviderAggregate(
                        dayStart: day,
                        provider: provider,
                        totalTokens: entry.tokens,
                        conversations: entry.conversations
                    )
                }
            }
            .sorted { $0.dayStart < $1.dayStart }
    }

    /// 镜像 GRDB 聚合语义：按模型归并窗口内半小时桶。
    func loadModelAggregates(
        from start: Date,
        to end: Date,
        providers: Set<TokenUsageProvider>?
    ) -> [UsageModelAggregate] {
        var totals: [String: Int] = [:]
        for state in bucketsByKey.values {
            guard state.key.bucketStart >= start, state.key.bucketStart < end else { continue }
            guard providers?.contains(state.key.provider) ?? true else { continue }
            totals[state.key.model, default: 0] += state.usage.totalTokens
        }
        return totals
            .map { UsageModelAggregate(model: $0.key, totalTokens: $0.value) }
            .sorted { $0.totalTokens > $1.totalTokens }
    }

    /// 镜像 GRDB 聚合语义：按 app（provider）归并窗口内半小时桶。
    /// 返回复用 `UsageModelAggregate`：`model` 字段承载 provider rawValue（分组键语义）。
    func loadProviderAggregates(
        from start: Date,
        to end: Date,
        providers: Set<TokenUsageProvider>?
    ) -> [UsageModelAggregate] {
        var totals: [TokenUsageProvider: Int] = [:]
        for state in bucketsByKey.values {
            guard state.key.bucketStart >= start, state.key.bucketStart < end else { continue }
            guard providers?.contains(state.key.provider) ?? true else { continue }
            totals[state.key.provider, default: 0] += state.usage.totalTokens
        }
        return totals
            .map { UsageModelAggregate(model: $0.key.rawValue, totalTokens: $0.value) }
            .sorted { $0.totalTokens > $1.totalTokens }
    }

    func loadSeenKeys() -> Set<String> {
        seenKeys
    }

    func storeSeenKeys(_ keys: Set<String>, asOf date: Date) {
        // 镜像 GRDB 语义：按 key 逐条 upsert（合并），不是整体替换。
        seenKeys.formUnion(keys)
        if seenKeys.count > maxSeenKeys {
            let excess = seenKeys.count - maxSeenKeys
            let dropped = seenKeys.sorted().prefix(excess)
            for key in dropped { seenKeys.remove(key) }
        }
    }

    func loadCursors() -> [String: JSONLCursor] {
        cursors
    }

    func storeCursor(path: String, cursor: JSONLCursor) {
        cursors[path] = cursor
    }

    func removeCursor(path: String) {
        cursors.removeValue(forKey: path)
    }

    func clearCursors() {
        cursors.removeAll()
    }

    func loadFileSignatures(provider: TokenUsageProvider) -> [String: UsageFileSignature] {
        fileSignatures[provider] ?? [:]
    }

    func storeFileSignatures(_ signatures: [String: UsageFileSignature], provider: TokenUsageProvider) {
        var merged = fileSignatures[provider] ?? [:]
        merged.merge(signatures) { _, latest in latest }
        fileSignatures[provider] = merged
    }

    // MARK: - 提供者消息级状态（SQLite 差分采集镜像）

    var messageState: [TokenUsageProvider: [String: String]] = [:]

    func loadProviderMessageState(_ provider: TokenUsageProvider) -> [String: String] {
        messageState[provider] ?? [:]
    }

    func storeProviderMessageState(_ provider: TokenUsageProvider, entries: [String: String]) {
        var state = messageState[provider] ?? [:]
        state.merge(entries) { _, new in new }
        messageState[provider] = state
    }

    /// 窗口内会话数（断言辅助）。
    /// 失败注入版原子提交：commitError 置位时整体不生效（游标/桶/seen 均不推进）。
    func commitScan(_ commit: OmniForge.ScanCommit) throws {
        commitCallCount += 1
        if let commitError {
            throw commitError
        }
        for bucket in commit.buckets {
            upsertBucket(bucket)
        }
        for delta in commit.bucketDeltas {
            let current = loadBucket(delta.key) ?? .empty(delta.key)
            upsertBucket(UsageBucketState(
                key: delta.key,
                usage: current.usage.clampedAdding(delta.usage),
                conversationCount: max(0, current.conversationCount + delta.conversationCount)
            ))
        }
        for item in commit.crossSourceGuardedDeltas {
            guard seenKeys.insert(item.guardKey).inserted else { continue }
            seenKeys.formUnion(item.additionalSeenKeys)
            let current = loadBucket(item.delta.key) ?? .empty(item.delta.key)
            upsertBucket(UsageBucketState(
                key: item.delta.key,
                usage: current.usage.clampedAdding(item.delta.usage),
                conversationCount: max(0, current.conversationCount + item.delta.conversationCount)
            ))
        }
        for (path, cursor) in commit.cursors {
            cursors[path] = cursor
        }
        seenKeys.formUnion(commit.newSeenKeys)
        for (provider, entries) in commit.messageStateUpdates {
            var merged = messageState[provider] ?? [:]
            for (key, payload) in entries {
                merged[key] = payload
            }
            messageState[provider] = merged
        }
        for (provider, signatures) in commit.fileSignatureUpdates {
            storeFileSignatures(signatures, provider: provider)
        }
    }

    func totalConversations() -> Int {
        bucketsByKey.values.reduce(0) { $0 + $1.conversationCount }
    }

    func totalTokens(in window: (start: Date, end: Date)? = nil) -> Int {
        bucketsByKey.values
            .filter { state in
                guard let window else { return true }
                return state.key.bucketStart >= window.start && state.key.bucketStart < window.end
            }
            .reduce(0) { $0 + $1.usage.totalTokens }
    }

    func conversations(in window: (start: Date, end: Date)? = nil) -> Int {
        bucketsByKey.values
            .filter { state in
                guard let window else { return true }
                return state.key.bucketStart >= window.start && state.key.bucketStart < window.end
            }
            .reduce(0) { $0 + $1.conversationCount }
    }
}

/// 测试用用量采集器替身 — 记录启停并可手动触发回馈。
final class FakeUsageCollector: UsageCollecting {
    let provider: TokenUsageProvider
    private(set) var startCount = 0
    private(set) var stopCount = 0
    var hasCompletedBackfill = true
    var onUsageDidChange: ((TokenUsageProvider) -> Void)?
    var onBackfillStateChange: ((Bool) -> Void)?

    init(provider: TokenUsageProvider) {
        self.provider = provider
    }

    func start() { startCount += 1 }
    func stop() { stopCount += 1 }

    func simulateUsageChanged() {
        onUsageDidChange?(provider)
    }

    func simulateBackfill(_ value: Bool) {
        onBackfillStateChange?(value)
    }
}

/// 测试用目录监听替身 — 记录监视目录并可手动触发变更信号。
final class FakeDirectoryWatcher: DirectoryWatching {
    private(set) var watchedURL: URL?
    private(set) var isWatching = false
    private var onChange: (() -> Void)?

    func startWatching(url: URL, onChange: @escaping () -> Void) {
        watchedURL = url
        isWatching = true
        self.onChange = onChange
    }

    func stopWatching() {
        isWatching = false
        watchedURL = nil
        onChange = nil
    }

    func simulateChange() {
        onChange?()
    }
}
