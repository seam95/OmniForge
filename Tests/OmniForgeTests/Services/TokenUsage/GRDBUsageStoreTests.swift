import Foundation
import GRDB
import XCTest
@testable import OmniForge

/// GRDB 用量存储：主键 upsert 幂等/last-writer-wins、窗口查询、已见 key 持久化 + LRU、文件游标。
final class GRDBUsageStoreTests: XCTestCase {
    private var databaseURL: URL!
    private var store: GRDBUsageStore!
    private let provider: TokenUsageProvider = .claude

    override func setUpWithError() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("GRDBUsageStoreTests_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        databaseURL = root.appendingPathComponent("usage.sqlite")
        store = GRDBUsageStore(databaseURL: databaseURL)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: databaseURL.deletingLastPathComponent())
    }

    private func state(
        model: String = "claude-sonnet-4-5",
        bucket: Date = Date(timeIntervalSince1970: 1_784_700_000),
        total: Int = 100,
        conversations: Int = 0,
        provider: TokenUsageProvider? = nil
    ) -> UsageBucketState {
        UsageBucketState(
            key: UsageBucketKey(provider: provider ?? self.provider, model: model, bucketStart: bucket),
            usage: TokenUsage(
                inputTokens: total,
                cachedInputTokens: total / 2,
                cacheCreationInputTokens: total / 4,
                outputTokens: total / 8,
                reasoningOutputTokens: 0,
                totalTokens: total
            ),
            conversationCount: conversations
        )
    }

    // MARK: - 桶 upsert

    // MARK: - 扫描原子提交与账本保留（审查 R14/R15）

    /// commitScan 在一个事务内落桶/游标/新见 key/消息状态，读回全部一致。
    func test_commitScan_appliesAllTablesAtomically() throws {
        let store = GRDBUsageStore(databaseURL: databaseURL)
        let bucketKey = UsageBucketKey(
            provider: .claude, model: "m",
            bucketStart: Date(timeIntervalSince1970: 1_784_502_000)
        )
        var commit = ScanCommit()
        commit.buckets = [UsageBucketState(key: bucketKey, usage: TokenUsage(inputTokens: 10, cachedInputTokens: 0, cacheCreationInputTokens: 0, outputTokens: 5, reasoningOutputTokens: 0, totalTokens: 15), conversationCount: 2)]
        commit.cursors = ["/tmp/a.jsonl": JSONLCursor(inode: 7, offset: 99)]
        commit.newSeenKeys = ["k1"]
        commit.messageStateUpdates = [(.opencode, ["s1|m1": "{\"x\":1}"])]

        try store.commitScan(commit)

        XCTAssertEqual(store.loadBucket(bucketKey)?.usage.totalTokens, 15)
        XCTAssertEqual(store.loadCursors()["/tmp/a.jsonl"]?.offset, 99)
        XCTAssertTrue(store.loadSeenKeys().contains("k1"))
        XCTAssertEqual(store.loadProviderMessageState(.opencode)["s1|m1"], "{\"x\":1}")
    }

    /// 消息状态账本不再容量淘汰：差分计数基线被保留（审查 R15 止血），
    /// 源全量重读不会把旧基线当首次贡献重计。
    func test_messageState_notTrimmed() throws {
        let store = GRDBUsageStore(databaseURL: databaseURL)
        var entries: [String: String] = [:]
        for index in 0..<1000 {
            entries["s1|m\(index)"] = "{\"lastTotals\":{\"totalTokens\":\(index)}}"
        }
        store.storeProviderMessageState(.opencode, entries: entries)

        // 后续轮次只更新部分条目：旧条目不得被淘汰。
        store.storeProviderMessageState(.opencode, entries: ["s2|mX": "{}"])

        XCTAssertEqual(store.loadProviderMessageState(.opencode).count, 1001, "账本基线不淘汰")
    }

    func test_upsertBucket_idempotent() {
        let s = state(total: 160, conversations: 2)
        store.upsertBucket(s)
        store.upsertBucket(s)
        XCTAssertEqual(store.loadBucket(s.key), s, "重复写同一累计快照结果一致")
    }

    func test_upsertBucket_lastWriterWins() {
        let early = state(total: 100, conversations: 1)
        let latest = state(total: 260, conversations: 2)
        store.upsertBucket(early)
        store.upsertBucket(latest)
        let loaded = store.loadBucket(latest.key)
        XCTAssertEqual(loaded?.usage.totalTokens, 260)
        XCTAssertEqual(loaded?.conversationCount, 2)
        // 仍是单行
        XCTAssertEqual(store.loadBuckets(from: .distantPast, to: .distantFuture, providers: nil).count, 1)
    }

    func test_upsertBucket_separatesModelAndProvider() {
        store.upsertBucket(state(model: "a", total: 1))
        store.upsertBucket(state(model: "b", total: 2))
        store.upsertBucket(state(model: "a", total: 3, provider: .codex))
        XCTAssertEqual(store.loadBuckets(from: .distantPast, to: .distantFuture, providers: nil).count, 3)
    }

    func test_loadBuckets_windowFilter() {
        let base = Date(timeIntervalSince1970: 1_784_700_000)
        store.upsertBucket(state(bucket: base, total: 10))
        store.upsertBucket(state(bucket: base.addingTimeInterval(1800), total: 20))
        store.upsertBucket(state(bucket: base.addingTimeInterval(-7200), total: 30))
        let inWindow = store.loadBuckets(from: base.addingTimeInterval(-3600), to: base.addingTimeInterval(3600), providers: nil)
        XCTAssertEqual(inWindow.map { $0.usage.totalTokens }.sorted(), [10, 20])
        let providerFiltered = store.loadBuckets(from: .distantPast, to: .distantFuture, providers: [.codex])
        XCTAssertTrue(providerFiltered.isEmpty)
    }

    // MARK: - 聚合查询（仪表盘重设计）

    func test_loadDailyAggregates_groupsByLocalDayAndProvider() {
        let base = Date(timeIntervalSince1970: 1_784_700_000)
        store.upsertBucket(state(model: "a", bucket: base, total: 100, conversations: 2))
        store.upsertBucket(state(model: "b", bucket: base.addingTimeInterval(1800), total: 200, conversations: 1))
        store.upsertBucket(state(model: "c", bucket: base.addingTimeInterval(3600), total: 300, conversations: 0, provider: .codex))

        let daily = store.loadDailyAggregates(from: .distantPast, to: .distantFuture, providers: nil)
        XCTAssertEqual(daily.count, 2, "同日两家各聚合一行")
        let claude = daily.first { $0.provider == .claude }
        XCTAssertEqual(claude?.totalTokens, 300, "同 provider 同日桶求和")
        XCTAssertEqual(claude?.conversations, 3)
        let codex = daily.first { $0.provider == .codex }
        XCTAssertEqual(codex?.totalTokens, 300)
    }

    func test_loadDailyAggregates_spansLocalDaysAndWindow() {
        let base = Date(timeIntervalSince1970: 1_784_700_000)
        store.upsertBucket(state(bucket: base, total: 100))
        store.upsertBucket(state(bucket: base.addingTimeInterval(26 * 3600), total: 200))
        let all = store.loadDailyAggregates(from: .distantPast, to: .distantFuture, providers: nil)
        XCTAssertEqual(all.count, 2, "跨两天 → 两行")
        let dayOnly = store.loadDailyAggregates(
            from: base.addingTimeInterval(-3600),
            to: base.addingTimeInterval(3600),
            providers: nil
        )
        XCTAssertEqual(dayOnly.map(\.totalTokens).reduce(0, +), 100, "窗口只覆盖第一天")
    }

    func test_loadDailyAggregates_filtersByProvider() {
        let base = Date(timeIntervalSince1970: 1_784_700_000)
        store.upsertBucket(state(bucket: base, total: 100))
        store.upsertBucket(state(bucket: base, total: 200, provider: .codex))
        let claude = store.loadDailyAggregates(from: .distantPast, to: .distantFuture, providers: [.claude])
        XCTAssertEqual(claude.map(\.totalTokens), [100])
        let none = store.loadDailyAggregates(from: .distantPast, to: .distantFuture, providers: [.antigravity])
        XCTAssertTrue(none.isEmpty)
    }

    func test_loadModelAggregates_groupsByModelSortedDesc() {
        let base = Date(timeIntervalSince1970: 1_784_700_000)
        store.upsertBucket(state(model: "sonnet", bucket: base, total: 300))
        store.upsertBucket(state(model: "sonnet", bucket: base.addingTimeInterval(1800), total: 200))
        store.upsertBucket(state(model: "opus", bucket: base.addingTimeInterval(3600), total: 400))
        store.upsertBucket(state(model: "opus", bucket: base, total: 200, provider: .codex))

        let models = store.loadModelAggregates(from: .distantPast, to: .distantFuture, providers: nil)
        XCTAssertEqual(models.map(\.model), ["opus", "sonnet"], "按总量降序")
        XCTAssertEqual(models.map(\.totalTokens), [600, 500])
        let claudeOnly = store.loadModelAggregates(from: .distantPast, to: .distantFuture, providers: [.claude])
        XCTAssertEqual(claudeOnly.map(\.model), ["sonnet", "opus"])
        XCTAssertEqual(claudeOnly.map(\.totalTokens), [500, 400])
    }

    func test_loadProviderAggregates_groupsByProviderSortedDesc() {
        XCTAssertTrue(store.loadProviderAggregates(from: .distantPast, to: .distantFuture, providers: nil).isEmpty)
        let base = Date(timeIntervalSince1970: 1_784_700_000)
        // 同 app 跨模型、跨桶累计；同模型跨 app 分属各自 app。
        store.upsertBucket(state(model: "sonnet", bucket: base, total: 300))
        store.upsertBucket(state(model: "opus", bucket: base.addingTimeInterval(1800), total: 200))
        store.upsertBucket(state(model: "sonnet", bucket: base, total: 500, provider: .codex))
        store.upsertBucket(state(model: "gpt", bucket: base.addingTimeInterval(3600), total: 100, provider: .codex))
        store.upsertBucket(state(model: "k2", bucket: base, total: 50, provider: .zcode))

        let providers = store.loadProviderAggregates(from: .distantPast, to: .distantFuture, providers: nil)
        XCTAssertEqual(providers.map(\.model), ["codex", "claude", "zcode"], "model 字段承载 provider rawValue，按总量降序")
        XCTAssertEqual(providers.map(\.totalTokens), [600, 500, 50], "同 app 跨模型累计")
        let claudeOnly = store.loadProviderAggregates(from: .distantPast, to: .distantFuture, providers: [.claude])
        XCTAssertEqual(claudeOnly.map(\.model), ["claude"])
        XCTAssertEqual(claudeOnly.map(\.totalTokens), [500])
    }

    func test_loadProviderAggregates_filtersByTimeWindow() {
        let base = Date(timeIntervalSince1970: 1_784_700_000)
        store.upsertBucket(state(bucket: base, total: 100))
        store.upsertBucket(state(bucket: base.addingTimeInterval(86_400), total: 200))
        let window = store.loadProviderAggregates(
            from: base, to: base.addingTimeInterval(3_600), providers: nil
        )
        XCTAssertEqual(window.map(\.totalTokens), [100], "窗口只覆盖第一个桶")
    }

    // MARK: - 已见 key

    func test_seenKeys_roundTrip() {
        let now = Date(timeIntervalSince1970: 1_784_700_000)
        XCTAssertTrue(store.loadSeenKeys().isEmpty)
        store.storeSeenKeys(["msg:a", "msg:b", "u:line1"], asOf: now)
        XCTAssertEqual(store.loadSeenKeys(), ["msg:a", "msg:b", "u:line1"])
        store.storeSeenKeys(["msg:c"], asOf: now.addingTimeInterval(1))
        XCTAssertEqual(store.loadSeenKeys().count, 4)
    }

    func test_seenKeys_lruTrimKeepsNewest() {
        let store = GRDBUsageStore(databaseURL: databaseURL, maxSeenKeys: 3)
        let now = Date(timeIntervalSince1970: 1_784_700_000)
        store.storeSeenKeys(["k1", "k2"], asOf: now)
        store.storeSeenKeys(["k3"], asOf: now.addingTimeInterval(1))
        store.storeSeenKeys(["k4"], asOf: now.addingTimeInterval(2))
        XCTAssertEqual(store.loadSeenKeys(), ["k2", "k3", "k4"], "超出上限淘汰最旧")
    }

    // MARK: - 游标

    func test_cursors_roundTripAndClear() {
        let cursor = JSONLCursor(inode: 123, offset: 456)
        XCTAssertNil(store.loadCursors()["/tmp/a.jsonl"])
        store.storeCursor(path: "/tmp/a.jsonl", cursor: cursor)
        XCTAssertEqual(store.loadCursors()["/tmp/a.jsonl"], cursor)
        XCTAssertNil(store.loadCursors()["/tmp/b.jsonl"])
        let all = store.loadCursors()
        XCTAssertEqual(all["/tmp/a.jsonl"], cursor)
        store.clearCursors()
        XCTAssertTrue(store.loadCursors().isEmpty)
    }

    func test_fileSignatures_roundTripAndCommitScan() throws {
        let signatures: [String: UsageFileSignature] = [
            "/tmp/a.jsonl": UsageFileSignature(
                size: 100, modifiedAt: Date(timeIntervalSince1970: 1_700_000_000)
            ),
            "/tmp/b.jsonl": UsageFileSignature(
                size: 200, modifiedAt: Date(timeIntervalSince1970: 1_700_000_100)
            ),
        ]
        store.storeFileSignatures(signatures, provider: provider)
        XCTAssertEqual(store.loadFileSignatures(provider: provider), signatures)

        let committed: [String: UsageFileSignature] = [
            "/tmp/c.jsonl": UsageFileSignature(
                size: 300, modifiedAt: Date(timeIntervalSince1970: 1_700_000_200)
            ),
        ]
        var commit = ScanCommit()
        commit.fileSignatureUpdates = [.codex: committed]
        try store.commitScan(commit)

        XCTAssertEqual(store.loadFileSignatures(provider: .codex), committed)
        XCTAssertEqual(
            store.loadFileSignatures(provider: provider), signatures,
            "指纹按 provider 隔离"
        )
    }

    func test_filePermissions_0600() throws {
        // 隐私红线：落盘文件权限 0600。
        let attrs = try FileManager.default.attributesOfItem(atPath: databaseURL.path)
        let permissions = (attrs[.posixPermissions] as? NSNumber)?.uint16Value
        XCTAssertNotNil(permissions)
        XCTAssertEqual(permissions! & 0o777, 0o600, "数据库文件须 0600")
    }

    // MARK: - 总量口径迁移（total 不含缓存）

    /// 模拟既有用户库：抹掉口径迁移的已应用记录，使下次初始化重新执行该迁移。
    private func unapplyTotalRecalculationMigration() throws {
        let queue = try DatabaseQueue(path: databaseURL.path)
        // 总量口径切换（2026-09-02）历史测试；跳过 2026-12-23 全量清库迁移，
        // 避免验证旧迁移重算结果时被新迁移清空。
        try queue.write { db in
            try db.execute(
                sql: "DELETE FROM grdb_migrations WHERE identifier = ?",
                arguments: ["recalculateTotalsExcludingCache"]
            )
            try db.execute(
                sql: "INSERT OR IGNORE INTO grdb_migrations (identifier) VALUES (?)",
                arguments: ["resetForInclusiveCacheAndMagpieRebuild_20261223"]
            )
        }
    }

    func test_migration_recalculatesBucketTotalsExcludingCache() throws {
        // 旧口径行：total = 四列之和（含缓存读写）。
        let legacy = UsageBucketState(
            key: UsageBucketKey(
                provider: .zcode,
                model: "GLM-5.3",
                bucketStart: Date(timeIntervalSince1970: 1_784_700_000)
            ),
            usage: TokenUsage(
                inputTokens: 1000,
                cachedInputTokens: 800,
                cacheCreationInputTokens: 50,
                outputTokens: 200,
                reasoningOutputTokens: 30,
                totalTokens: 2080
            ),
            conversationCount: 1
        )
        store.upsertBucket(legacy)
        try unapplyTotalRecalculationMigration()
        // 重新初始化触发迁移（migrator 在 init 执行）。
        store = GRDBUsageStore(databaseURL: databaseURL)
        let migrated = try XCTUnwrap(store.loadBucket(legacy.key))
        XCTAssertEqual(migrated.usage.totalTokens, 1230, "total = input + output + reasoning")
        XCTAssertEqual(migrated.usage.inputTokens, 1000, "分项列不受迁移影响")
        XCTAssertEqual(migrated.usage.cachedInputTokens, 800)
        XCTAssertEqual(migrated.usage.cacheCreationInputTokens, 50)
        XCTAssertEqual(migrated.usage.outputTokens, 200)
        XCTAssertEqual(migrated.usage.reasoningOutputTokens, 30)
        XCTAssertEqual(migrated.conversationCount, 1)
        // 幂等：迁移是重算而非增量，重复初始化结果不变。
        store = GRDBUsageStore(databaseURL: databaseURL)
        XCTAssertEqual(store.loadBucket(legacy.key)?.usage.totalTokens, 1230)
    }

    func test_migration_recalculatesMessageStateTotals() throws {
        // SQLite 差分系 MessageState 形态（lastTotals，opencode/zcode/qoder）。
        let messageState = """
        {"lastTotals":{"inputTokens":1000,"cachedInputTokens":800,"cacheCreationInputTokens":50,"outputTokens":200,"reasoningOutputTokens":0,"totalTokens":2050},"fingerprint":"fp-1","dedupedForkCopy":true}
        """
        // TraeCn 会话对账 SessionState 形态（totals）。
        let sessionState = """
        {"model":"doubao-1.5","bucketStart":1784700000,"totals":{"inputTokens":660,"cachedInputTokens":300,"cacheCreationInputTokens":40,"outputTokens":200,"reasoningOutputTokens":0,"totalTokens":1200}}
        """
        store.storeProviderMessageState(.zcode, entries: ["sess_1|msg_1": messageState])
        store.storeProviderMessageState(.traeCN, entries: ["sess_2": sessionState])
        try unapplyTotalRecalculationMigration()
        store = GRDBUsageStore(databaseURL: databaseURL)

        let migratedZcode = store.loadProviderMessageState(.zcode)
        let payload = try XCTUnwrap(migratedZcode["sess_1|msg_1"])
        XCTAssertTrue(payload.contains("\"totalTokens\":1200"), "lastTotals.totalTokens 重算为 input + output")
        XCTAssertTrue(payload.contains("\"fingerprint\":\"fp-1\""), "指纹等其他字段原样保留")
        XCTAssertTrue(payload.contains("\"dedupedForkCopy\":true"), "tombstone 标记原样保留")

        let migratedTraeCN = store.loadProviderMessageState(.traeCN)
        let traePayload = try XCTUnwrap(migratedTraeCN["sess_2"])
        XCTAssertTrue(traePayload.contains("\"totalTokens\":860"), "totals.totalTokens 重算为 input + output")
        XCTAssertTrue(traePayload.contains("\"model\":\"doubao-1.5\""), "模型与桶字段原样保留")
    }

    // MARK: - 原子增量提交 / 前缀查询 / 2026-12-23 清库重算迁移

    func test_commitScan_bucketDeltas_accumulatesAtomicallyAndClampsNegative() throws {
        let key = UsageBucketKey(
            provider: .pi,
            model: "deepseek-v4.1-flash",
            bucketStart: Date(timeIntervalSince1970: 1_784_700_000)
        )
        var first = ScanCommit()
        first.bucketDeltas = [
            UsageBucketState(
                key: key,
                usage: TokenUsage(
                    inputTokens: 100,
                    cachedInputTokens: 900,
                    cacheCreationInputTokens: 0,
                    outputTokens: 50,
                    reasoningOutputTokens: 20,
                    totalTokens: 1070
                ),
                conversationCount: 1
            ),
        ]
        try store.commitScan(first)

        var second = ScanCommit()
        second.bucketDeltas = [
            UsageBucketState(
                key: key,
                usage: TokenUsage(
                    inputTokens: 40,
                    cachedInputTokens: 100,
                    cacheCreationInputTokens: 10,
                    outputTokens: 15,
                    reasoningOutputTokens: 5,
                    totalTokens: 170
                ),
                conversationCount: 2
            ),
        ]
        try store.commitScan(second)

        let merged = try XCTUnwrap(store.loadBucket(key))
        XCTAssertEqual(merged.usage.inputTokens, 140)
        XCTAssertEqual(merged.usage.cachedInputTokens, 1000)
        XCTAssertEqual(merged.usage.cacheCreationInputTokens, 10)
        XCTAssertEqual(merged.usage.outputTokens, 65)
        XCTAssertEqual(merged.usage.reasoningOutputTokens, 25)
        XCTAssertEqual(merged.usage.totalTokens, 1240)
        XCTAssertEqual(merged.conversationCount, 3)

        // 负增量 clamp 到 0，不出现负数桶。
        var rollback = ScanCommit()
        rollback.bucketDeltas = [
            UsageBucketState(
                key: key,
                usage: TokenUsage(
                    inputTokens: -500,
                    cachedInputTokens: -200,
                    cacheCreationInputTokens: 0,
                    outputTokens: -20,
                    reasoningOutputTokens: 0,
                    totalTokens: -720
                ),
                conversationCount: -10
            ),
        ]
        try store.commitScan(rollback)
        let afterRollback = try XCTUnwrap(store.loadBucket(key))
        XCTAssertEqual(afterRollback.usage.inputTokens, 0)
        XCTAssertEqual(afterRollback.usage.cachedInputTokens, 800)
        XCTAssertEqual(afterRollback.usage.outputTokens, 45)
        XCTAssertEqual(afterRollback.usage.reasoningOutputTokens, 25)
        XCTAssertEqual(afterRollback.usage.totalTokens, 880)
        XCTAssertEqual(afterRollback.conversationCount, 0)
    }

    func test_loadSeenKeys_prefixesFiltersAccurately() {
        let now = Date(timeIntervalSince1970: 1_784_700_000)
        store.storeSeenKeys(["pi:1", "pi:2", "dsh:1", "magpie:route:1", "xsrc:resp:r1", "raw-claude-id"], asOf: now)
        XCTAssertEqual(store.loadSeenKeys(prefixes: ["pi:"]), ["pi:1", "pi:2"])
        XCTAssertEqual(store.loadSeenKeys(prefixes: ["magpie:", "xsrc:"]), ["magpie:route:1", "xsrc:resp:r1"])
        XCTAssertEqual(store.loadSeenKeys(prefixes: []).count, 6)
    }

    func test_migration_resetForInclusiveCacheAndMagpieRebuild_clearsAllFiveTablesOnce() throws {
        let key = UsageBucketKey(
            provider: .zcode,
            model: "GLM-5.3",
            bucketStart: Date(timeIntervalSince1970: 1_784_700_000)
        )
        store.upsertBucket(state(model: "GLM-5.3", total: 999, conversations: 5, provider: .zcode))
        store.storeSeenKeys(["k1"], asOf: Date())
        store.storeCursor(path: "/tmp/a.jsonl", cursor: JSONLCursor(inode: 1, offset: 10))
        store.storeProviderMessageState(.zcode, entries: ["s1|m1": "{}"])
        store.storeFileSignatures(["/tmp/b.db": UsageFileSignature(size: 10, modifiedAt: Date())], provider: .antigravity)

        // 模拟老库尚未执行 2026-12-23 清库迁移。
        let queue = try DatabaseQueue(path: databaseURL.path)
        try queue.write { db in
            try db.execute(
                sql: "DELETE FROM grdb_migrations WHERE identifier = ?",
                arguments: ["resetForInclusiveCacheAndMagpieRebuild_20261223"]
            )
        }

        store = GRDBUsageStore(databaseURL: databaseURL)
        XCTAssertNil(store.loadBucket(key))
        XCTAssertTrue(store.loadSeenKeys().isEmpty)
        XCTAssertTrue(store.loadCursors().isEmpty)
        XCTAssertTrue(store.loadProviderMessageState(.zcode).isEmpty)
        XCTAssertTrue(store.loadFileSignatures(provider: .antigravity).isEmpty)

        // 幂等：重建后再次初始化不会再次清空新数据。
        store.upsertBucket(state(model: "GLM-5.3", total: 123, conversations: 1, provider: .zcode))
        store = GRDBUsageStore(databaseURL: databaseURL)
        XCTAssertEqual(store.loadBucket(key)?.usage.totalTokens, 123)
    }

    func test_cursorPersistsUpstreamProvider() {
        let cursor = JSONLCursor(inode: 99, offset: 512, model: "gpt-6", upstreamProvider: "magpie-proxy")
        store.storeCursor(path: "/tmp/codex.jsonl", cursor: cursor)

        let reloaded = store.loadCursors()["/tmp/codex.jsonl"]
        XCTAssertEqual(reloaded, cursor)
    }

    func test_commitScan_crossSourceGuardedDeltaAppliesOnce() throws {
        let key = UsageBucketKey(
            provider: .claude,
            model: "claude-sonnet-5",
            bucketStart: Date(timeIntervalSince1970: 1_784_700_000)
        )
        let delta = UsageBucketState(
            key: key,
            usage: TokenUsage(
                inputTokens: 100,
                cachedInputTokens: 0,
                cacheCreationInputTokens: 0,
                outputTokens: 50,
                reasoningOutputTokens: 0,
                totalTokens: 150
            ),
            conversationCount: 1
        )
        var commit = ScanCommit()
        commit.crossSourceGuardedDeltas = [
            CrossSourceGuardedDelta(guardKey: "xsrc:resp:r1", delta: delta)
        ]

        try store.commitScan(commit)
        try store.commitScan(commit) // 模拟另一采集器并发提交同一 response_id

        XCTAssertEqual(store.loadBucket(key)?.usage.totalTokens, 150)
        XCTAssertEqual(store.loadBucket(key)?.conversationCount, 1)
    }
}
