import Foundation

/// 聚合桶写入策略（参考 02 queue.jsonl 约定）。
enum UsageStorePolicy {
    /// 已见 key 容量上限，超出做 LRU 淘汰（含 Magpie 历史归档与多采集器，扩至 100 万防挤爆）。
    static let maxSeenKeys = 1_000_000
}

/// 用量存储错误（原子提交路径）。
enum UsageStoreError: Error, LocalizedError {
    /// 数据库初始化失败降级后所有写路径的统一失败。
    case databaseUnavailable

    var errorDescription: String? {
        switch self {
        case .databaseUnavailable: return "用量数据库不可用"
        }
    }
}

/// 用量存储边界 — GRDB 实现 + 测试替身（协议在 Services 层）。
///
/// 隐私红线（SPEC 2.6）：只存 token 数字与时间戳；上游解析永不写入
/// prompt/消息正文/会话内容。
protocol UsageStoring: AnyObject {
    // 半小时桶：主键 (provider, model, bucket_start)，last-writer-wins。
    func upsertBucket(_ state: UsageBucketState)
    func loadBucket(_ key: UsageBucketKey) -> UsageBucketState?
    func loadBuckets(
        from start: Date,
        to end: Date,
        providers: Set<TokenUsageProvider>?
    ) -> [UsageBucketState]

    // 聚合查询（仪表盘重设计）：SQL 侧聚合，避免把整年半小时桶物化进内存。
    /// 按本地日 × provider 聚合（`GROUP BY day, provider`），用于汇总卡 / 热力图 / 趋势。
    func loadDailyAggregates(
        from start: Date,
        to end: Date,
        providers: Set<TokenUsageProvider>?
    ) -> [UsageDayProviderAggregate]
    /// 按模型聚合（`GROUP BY model`，按总量降序）。
    func loadModelAggregates(
        from start: Date,
        to end: Date,
        providers: Set<TokenUsageProvider>?
    ) -> [UsageModelAggregate]
    /// 按 app（provider）聚合（`GROUP BY provider`，按总量降序）。
    /// 返回复用 `UsageModelAggregate`：`model` 字段承载 provider rawValue（分组键语义）。
    func loadProviderAggregates(
        from start: Date,
        to end: Date,
        providers: Set<TokenUsageProvider>?
    ) -> [UsageModelAggregate]

    // 已见消息 id 集合（跨 sync 持久化；容量上限 LRU 截断）。
    func loadSeenKeys() -> Set<String>
    /// 按前缀子集加载已见 key（空前缀数组等价全量加载；供默认实现兼容测试替身）。
    func loadSeenKeys(prefixes: [String]) -> Set<String>
    func storeSeenKeys(_ keys: Set<String>, asOf date: Date)

    // 文件游标 {inode, offset}。
    func loadCursors() -> [String: JSONLCursor]
    func storeCursor(path: String, cursor: JSONLCursor)
    func removeCursor(path: String)
    func clearCursors()

    // 文件版本指纹（size + mtime）：非游标型采集器跳过未变化文件，跨进程重启保持。
    func loadFileSignatures(provider: TokenUsageProvider) -> [String: UsageFileSignature]
    func storeFileSignatures(_ signatures: [String: UsageFileSignature], provider: TokenUsageProvider)

    // 提供者消息级状态账本（SQLite 差分采集：lastTotals/指纹/会话归属等；按 provider 隔离）。
    func loadProviderMessageState(_ provider: TokenUsageProvider) -> [String: String]
    func storeProviderMessageState(_ provider: TokenUsageProvider, entries: [String: String])

    /// 一轮扫描的原子提交（审查 R14）：桶贡献、文件游标、新见 key、消息状态变更
    /// 在同一事务内读改写落库。任何一部分失败时整体不生效，调用方保留旧进度
    /// （下轮从旧游标重读重算，配合去重/差分天然幂等）。
    /// GRDB 实现为真事务；默认实现按序组合旧方法（内存替身语义等价）。
    func commitScan(_ commit: ScanCommit) throws
}

/// 跨源事务级互斥增量（如 Magpie 与直连采集器共享 `xsrc:resp:`）：
/// 写事务内先 `INSERT OR IGNORE INTO message_seen`，仅 `changesCount == 1` 时累加 delta。
struct CrossSourceGuardedDelta {
    let guardKey: String
    let delta: UsageBucketState
    /// 可选附加的跨源标记（如 Codex 的 `xsrc:codex-session:`）；仅在 guardKey 首次写入成功时落库。
    var additionalSeenKeys: [String] = []
}

/// 单轮扫描的原子提交载荷（审查 R14：游标推进必须后于桶写入成功）。
struct ScanCommit {
    var buckets: [UsageBucketState] = []
    /// 本轮待事务内原子累加的桶增量（正负均支持，最终逐列 clamp >= 0）。
    /// 与 `buckets`（快照覆盖）并存：跨采集器可共享同一桶（如 Magpie 与直连源）时必须使用本字段。
    var bucketDeltas: [UsageBucketState] = []
    /// 需要按 `guardKey` 在事务内原子互斥累加的增量，消除并行扫描的 TOCTOU 双计竞态。
    var crossSourceGuardedDeltas: [CrossSourceGuardedDelta] = []
    /// 本次推进的文件游标（path → cursor）。
    var cursors: [String: JSONLCursor] = [:]
    /// 本次新见的去重 key。
    var newSeenKeys: Set<String> = []
    var seenAt: Date = Date()
    /// 消息级状态账本变更（provider → 变更条目；只含 dirty 条目）。
    var messageStateUpdates: [(provider: TokenUsageProvider, entries: [String: String])] = []
    /// 本轮推进的文件版本指纹（provider → path → 签名）。
    var fileSignatureUpdates: [TokenUsageProvider: [String: UsageFileSignature]] = [:]
}

extension UsageStoring {
    func loadSeenKeys(prefixes: [String]) -> Set<String> {
        let all = loadSeenKeys()
        guard !prefixes.isEmpty else { return all }
        return all.filter { key in
            prefixes.contains { key.hasPrefix($0) }
        }
    }

    /// 默认组合实现：内存替身或未实现原子事务的存储按序应用（无中断语义下等价）。
    func commitScan(_ commit: ScanCommit) throws {
        for bucket in commit.buckets {
            upsertBucket(bucket)
        }
        for delta in commit.bucketDeltas {
            let current = loadBucket(delta.key) ?? .empty(delta.key)
            let merged = UsageBucketState(
                key: delta.key,
                usage: current.usage.clampedAdding(delta.usage),
                conversationCount: max(0, current.conversationCount + delta.conversationCount)
            )
            upsertBucket(merged)
        }
        if !commit.crossSourceGuardedDeltas.isEmpty {
            var known = loadSeenKeys(prefixes: ["xsrc:"])
            var acquired: Set<String> = []
            for item in commit.crossSourceGuardedDeltas {
                guard !known.contains(item.guardKey) else { continue }
                known.insert(item.guardKey)
                acquired.insert(item.guardKey)
                acquired.formUnion(item.additionalSeenKeys)
                let current = loadBucket(item.delta.key) ?? .empty(item.delta.key)
                let merged = UsageBucketState(
                    key: item.delta.key,
                    usage: current.usage.clampedAdding(item.delta.usage),
                    conversationCount: max(0, current.conversationCount + item.delta.conversationCount)
                )
                upsertBucket(merged)
            }
            if !acquired.isEmpty {
                storeSeenKeys(acquired, asOf: commit.seenAt)
            }
        }
        for (path, cursor) in commit.cursors {
            storeCursor(path: path, cursor: cursor)
        }
        if !commit.newSeenKeys.isEmpty {
            storeSeenKeys(commit.newSeenKeys, asOf: commit.seenAt)
        }
        for (provider, entries) in commit.messageStateUpdates {
            storeProviderMessageState(provider, entries: entries)
        }
        for (provider, signatures) in commit.fileSignatureUpdates {
            storeFileSignatures(signatures, provider: provider)
        }
    }
}
