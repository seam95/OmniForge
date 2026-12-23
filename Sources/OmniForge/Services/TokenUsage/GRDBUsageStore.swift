import Foundation
import GRDB

/// GRDB 用量存储 — `~/Library/Application Support/app.omniforge/TokenUsage/usage.sqlite`。
///
/// 表：
/// - `usage_buckets`：主键 (provider, model, bucket_start)，累计快照 INSERT OR REPLACE（幂等）。
/// - `message_seen`：已见去重 key（LRU 封顶）。
/// - `file_cursors`：文件 {inode, offset} 字节游标。
/// 隐私红线：表内只有 token 数字、时间与 key 哈希字符串，绝无会话正文。
final class GRDBUsageStore: UsageStoring {
    /// 生产默认根目录：`~/Library/Application Support/app.omniforge`。
    static let defaultApplicationSupportDirectory: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("app.omniforge", isDirectory: true)
    }()

    static let relativeDirectory = "TokenUsage"
    static let databaseFileName = "usage.sqlite"

    static var defaultDatabaseURL: URL {
        defaultApplicationSupportDirectory
            .appendingPathComponent(relativeDirectory, isDirectory: true)
            .appendingPathComponent(databaseFileName, isDirectory: false)
    }

    private let databaseQueue: DatabaseQueue?
    private let maxSeenKeys: Int

    /// - Parameters:
    ///   - databaseURL: SQLite 文件位置；父目录自动创建（0700），文件权限 0600。
    ///   - maxSeenKeys: 已见去重集合容量上限（LRU 淘汰）。
    init(
        databaseURL: URL,
        maxSeenKeys: Int = UsageStorePolicy.maxSeenKeys,
        fileManager: FileManager = .default
    ) {
        self.maxSeenKeys = maxSeenKeys
        do {
            let directory = databaseURL.deletingLastPathComponent()
            try fileManager.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            let queue = try DatabaseQueue(path: databaseURL.path)
            try Self.makeMigrator().migrate(queue)
            // 隐私红线：数据落盘权限 0600。
            try fileManager.setAttributes(
                [.posixPermissions: 0o600],
                ofItemAtPath: databaseURL.path
            )
            self.databaseQueue = queue
        } catch {
            print("[GRDBUsageStore] Failed to initialize database: \(error)")
            self.databaseQueue = nil
        }
    }

    // MARK: - 桶

    func upsertBucket(_ state: UsageBucketState) {
        guard let databaseQueue else { return }
        let key = state.key
        let usage = state.usage
        do {
            try databaseQueue.write { db in
                try db.execute(
                    sql: """
                    INSERT OR REPLACE INTO usage_buckets
                        (provider, model, bucket_start, input_tokens, cached_input_tokens,
                         cache_creation_input_tokens, output_tokens, reasoning_output_tokens,
                         total_tokens, conversation_count)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                    arguments: [
                        key.provider.rawValue, key.model, key.bucketStart.timeIntervalSince1970,
                        usage.inputTokens, usage.cachedInputTokens, usage.cacheCreationInputTokens,
                        usage.outputTokens, usage.reasoningOutputTokens, usage.totalTokens,
                        state.conversationCount,
                    ]
                )
            }
        } catch {
            print("[GRDBUsageStore] upsertBucket failed: \(error)")
        }
    }

    func loadBucket(_ key: UsageBucketKey) -> UsageBucketState? {
        guard let databaseQueue else { return nil }
        do {
            return try databaseQueue.read { db in
                let row = try Row.fetchOne(
                    db,
                    sql: """
                    SELECT * FROM usage_buckets
                    WHERE provider = ? AND model = ? AND bucket_start = ?
                    """,
                    arguments: [key.provider.rawValue, key.model, key.bucketStart.timeIntervalSince1970]
                )
                return row.map(Self.makeBucketState)
            }
        } catch {
            print("[GRDBUsageStore] loadBucket failed: \(error)")
            return nil
        }
    }

    func loadBuckets(
        from start: Date,
        to end: Date,
        providers: Set<TokenUsageProvider>?
    ) -> [UsageBucketState] {
        guard let databaseQueue else { return [] }
        do {
            return try databaseQueue.read { db in
                let rows: [Row]
                if let providers, !providers.isEmpty {
                    let placeholders = Array(repeating: "?", count: providers.count).joined(separator: ",")
                    let arguments: StatementArguments = StatementArguments(
                        [start.timeIntervalSince1970, end.timeIntervalSince1970]
                    ) + StatementArguments(providers.map(\.rawValue))
                    rows = try Row.fetchAll(
                        db,
                        sql: """
                        SELECT * FROM usage_buckets
                        WHERE bucket_start >= ? AND bucket_start < ? AND provider IN (\(placeholders))
                        ORDER BY bucket_start
                        """,
                        arguments: arguments
                    )
                } else {
                    rows = try Row.fetchAll(
                        db,
                        sql: """
                        SELECT * FROM usage_buckets
                        WHERE bucket_start >= ? AND bucket_start < ?
                        ORDER BY bucket_start
                        """,
                        arguments: [start.timeIntervalSince1970, end.timeIntervalSince1970]
                    )
                }
                return rows.map(Self.makeBucketState)
            }
        } catch {
            print("[GRDBUsageStore] loadBuckets failed: \(error)")
            return []
        }
    }

    // MARK: - 聚合查询（仪表盘重设计）

    /// 按本地日 × provider 聚合（`GROUP BY day, provider`）。
    /// 本地日界用 `date(bucket_start,'unixepoch','localtime')`（与 Swift 侧
    /// `calendar.startOfDay` 口径一致）；行少（每活跃日×provider 一行），
    /// 避免把整年半小时桶读进内存。解析失败的日串行丢弃。
    func loadDailyAggregates(
        from start: Date,
        to end: Date,
        providers: Set<TokenUsageProvider>?
    ) -> [UsageDayProviderAggregate] {
        guard let databaseQueue else { return [] }
        do {
            return try databaseQueue.read { db in
                let rows: [Row]
                if let providers, !providers.isEmpty {
                    let placeholders = Array(repeating: "?", count: providers.count).joined(separator: ",")
                    let arguments: StatementArguments = StatementArguments(
                        [start.timeIntervalSince1970, end.timeIntervalSince1970]
                    ) + StatementArguments(providers.map(\.rawValue))
                    rows = try Row.fetchAll(
                        db,
                        sql: """
                        SELECT date(bucket_start, 'unixepoch', 'localtime') AS day,
                               provider,
                               SUM(total_tokens) AS total_tokens,
                               SUM(conversation_count) AS conversation_count
                        FROM usage_buckets
                        WHERE bucket_start >= ? AND bucket_start < ? AND provider IN (\(placeholders))
                        GROUP BY day, provider
                        ORDER BY day
                        """,
                        arguments: arguments
                    )
                } else {
                    rows = try Row.fetchAll(
                        db,
                        sql: """
                        SELECT date(bucket_start, 'unixepoch', 'localtime') AS day,
                               provider,
                               SUM(total_tokens) AS total_tokens,
                               SUM(conversation_count) AS conversation_count
                        FROM usage_buckets
                        WHERE bucket_start >= ? AND bucket_start < ?
                        GROUP BY day, provider
                        ORDER BY day
                        """,
                        arguments: [start.timeIntervalSince1970, end.timeIntervalSince1970]
                    )
                }
                return rows.compactMap(Self.makeDayAggregate)
            }
        } catch {
            print("[GRDBUsageStore] loadDailyAggregates failed: \(error)")
            return []
        }
    }

    /// 按模型聚合（`GROUP BY model`，按总量降序）。
    func loadModelAggregates(
        from start: Date,
        to end: Date,
        providers: Set<TokenUsageProvider>?
    ) -> [UsageModelAggregate] {
        guard let databaseQueue else { return [] }
        do {
            return try databaseQueue.read { db in
                let rows: [Row]
                if let providers, !providers.isEmpty {
                    let placeholders = Array(repeating: "?", count: providers.count).joined(separator: ",")
                    let arguments: StatementArguments = StatementArguments(
                        [start.timeIntervalSince1970, end.timeIntervalSince1970]
                    ) + StatementArguments(providers.map(\.rawValue))
                    rows = try Row.fetchAll(
                        db,
                        sql: """
                        SELECT model, SUM(total_tokens) AS sum_total_tokens
                        FROM usage_buckets
                        WHERE bucket_start >= ? AND bucket_start < ? AND provider IN (\(placeholders))
                        GROUP BY model
                        ORDER BY sum_total_tokens DESC
                        """,
                        arguments: arguments
                    )
                } else {
                    rows = try Row.fetchAll(
                        db,
                        sql: """
                        SELECT model, SUM(total_tokens) AS sum_total_tokens
                        FROM usage_buckets
                        WHERE bucket_start >= ? AND bucket_start < ?
                        GROUP BY model
                        ORDER BY sum_total_tokens DESC
                        """,
                        arguments: [start.timeIntervalSince1970, end.timeIntervalSince1970]
                    )
                }
                return rows.map(Self.makeModelAggregate)
            }
        } catch {
            print("[GRDBUsageStore] loadModelAggregates failed: \(error)")
            return []
        }
    }

    /// 按 app（provider）聚合（`GROUP BY provider`，按总量降序）。
    /// 返回复用 `UsageModelAggregate`：`model` 字段承载 provider rawValue（分组键语义）。
    func loadProviderAggregates(
        from start: Date,
        to end: Date,
        providers: Set<TokenUsageProvider>?
    ) -> [UsageModelAggregate] {
        guard let databaseQueue else { return [] }
        do {
            return try databaseQueue.read { db in
                let rows: [Row]
                if let providers, !providers.isEmpty {
                    let placeholders = Array(repeating: "?", count: providers.count).joined(separator: ",")
                    let arguments: StatementArguments = StatementArguments(
                        [start.timeIntervalSince1970, end.timeIntervalSince1970]
                    ) + StatementArguments(providers.map(\.rawValue))
                    rows = try Row.fetchAll(
                        db,
                        sql: """
                        SELECT provider, SUM(total_tokens) AS sum_total_tokens
                        FROM usage_buckets
                        WHERE bucket_start >= ? AND bucket_start < ? AND provider IN (\(placeholders))
                        GROUP BY provider
                        ORDER BY sum_total_tokens DESC
                        """,
                        arguments: arguments
                    )
                } else {
                    rows = try Row.fetchAll(
                        db,
                        sql: """
                        SELECT provider, SUM(total_tokens) AS sum_total_tokens
                        FROM usage_buckets
                        WHERE bucket_start >= ? AND bucket_start < ?
                        GROUP BY provider
                        ORDER BY sum_total_tokens DESC
                        """,
                        arguments: [start.timeIntervalSince1970, end.timeIntervalSince1970]
                    )
                }
                return rows.map(Self.makeProviderAggregate)
            }
        } catch {
            print("[GRDBUsageStore] loadProviderAggregates failed: \(error)")
            return []
        }
    }

    // MARK: - 已见 key

    func loadSeenKeys() -> Set<String> {
        guard let databaseQueue else { return [] }
        do {
            return try databaseQueue.read { db in
                Set(try String.fetchAll(db, sql: "SELECT key FROM message_seen"))
            }
        } catch {
            print("[GRDBUsageStore] loadSeenKeys failed: \(error)")
            return []
        }
    }

    func loadSeenKeys(prefixes: [String]) -> Set<String> {
        guard !prefixes.isEmpty else { return loadSeenKeys() }
        guard let databaseQueue else { return [] }
        do {
            return try databaseQueue.read { db in
                var result = Set<String>()
                for prefix in prefixes where !prefix.isEmpty {
                    if let upper = Self.prefixUpperBound(for: prefix) {
                        let keys = try String.fetchAll(
                            db,
                            sql: "SELECT key FROM message_seen WHERE key >= ? AND key < ?",
                            arguments: [prefix, upper]
                        )
                        result.formUnion(keys)
                    } else {
                        let escaped = prefix
                            .replacingOccurrences(of: "\\", with: "\\\\")
                            .replacingOccurrences(of: "%", with: "\\%")
                            .replacingOccurrences(of: "_", with: "\\_")
                        let keys = try String.fetchAll(
                            db,
                            sql: "SELECT key FROM message_seen WHERE key LIKE ? ESCAPE '\\'",
                            arguments: [escaped + "%"]
                        )
                        result.formUnion(keys)
                    }
                }
                return result
            }
        } catch {
            print("[GRDBUsageStore] loadSeenKeys(prefixes:) failed: \(error)")
            return []
        }
    }

    /// 构造 UTF-8 字典序上的排他上界字符串（走 `message_seen(key)` 主键 B-Tree 范围扫描）。
    private static func prefixUpperBound(for prefix: String) -> String? {
        var bytes = Array(prefix.utf8)
        while let last = bytes.last {
            if last < 0xFF {
                bytes[bytes.count - 1] = last + 1
                // 仅在仍为合法 UTF-8 标量序列时使用范围查询，否则回退 LIKE。
                return String(bytes: bytes, encoding: .utf8)
            }
            bytes.removeLast()
        }
        return nil
    }

    func storeSeenKeys(_ keys: Set<String>, asOf date: Date) {
        guard let databaseQueue else { return }
        do {
            try databaseQueue.write { db in
                for key in keys {
                    try db.execute(
                        sql: """
                        INSERT OR REPLACE INTO message_seen (key, seen_at) VALUES (?, ?)
                        """,
                        arguments: [key, date.timeIntervalSince1970]
                    )
                }
                try trimSeenKeys(db)
            }
        } catch {
            print("[GRDBUsageStore] storeSeenKeys failed: \(error)")
        }
    }

    private func trimSeenKeys(_ db: Database) throws {
        let count = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM message_seen") ?? 0
        let excess = count - maxSeenKeys
        guard excess > 0 else { return }
        // 保护长期跨源互斥键与会话计数标记不被普通消息键挤出淘汰。
        try db.execute(
            sql: """
            DELETE FROM message_seen WHERE key IN (
                SELECT key FROM message_seen
                WHERE key NOT LIKE 'xsrc:%' AND key NOT LIKE '%:session%'
                ORDER BY seen_at ASC, key ASC
                LIMIT ?
            )
            """,
            arguments: [excess]
        )
    }

    // MARK: - 游标

    func loadCursors() -> [String: JSONLCursor] {
        guard let databaseQueue else { return [:] }
        do {
            let rows = try databaseQueue.read { db in
                try Row.fetchAll(db, sql: "SELECT path, inode, offset, model, upstream_provider FROM file_cursors")
            }
            var cursors: [String: JSONLCursor] = [:]
            for row in rows {
                cursors[row["path"] as String] = JSONLCursor(
                    inode: UInt64(row["inode"] as Int64),
                    offset: UInt64(row["offset"] as Int64),
                    model: row["model"] as? String,
                    upstreamProvider: row["upstream_provider"] as? String
                )
            }
            return cursors
        } catch {
            print("[GRDBUsageStore] loadCursors failed: \(error)")
            return [:]
        }
    }

    func storeCursor(path: String, cursor: JSONLCursor) {
        guard let databaseQueue else { return }
        do {
            try databaseQueue.write { db in
                try db.execute(
                    sql: """
                    INSERT OR REPLACE INTO file_cursors (path, inode, offset, model, upstream_provider)
                    VALUES (?, ?, ?, ?, ?)
                    """,
                    arguments: [path, Int64(cursor.inode), Int64(cursor.offset), cursor.model, cursor.upstreamProvider]
                )
            }
        } catch {
            print("[GRDBUsageStore] storeCursor failed: \(error)")
        }
    }

    func removeCursor(path: String) {
        guard let databaseQueue else { return }
        do {
            try databaseQueue.write { db in
                try db.execute(sql: "DELETE FROM file_cursors WHERE path = ?", arguments: [path])
            }
        } catch {
            print("[GRDBUsageStore] removeCursor failed: \(error)")
        }
    }

    func clearCursors() {
        guard let databaseQueue else { return }
        do {
            try databaseQueue.write { db in
                try db.execute(sql: "DELETE FROM file_cursors")
            }
        } catch {
            print("[GRDBUsageStore] clearCursors failed: \(error)")
        }
    }

    // MARK: - 文件版本指纹

    func loadFileSignatures(provider: TokenUsageProvider) -> [String: UsageFileSignature] {
        guard let databaseQueue else { return [:] }
        do {
            let rows = try databaseQueue.read { db in
                try Row.fetchAll(
                    db,
                    sql: "SELECT path, size, modified_at FROM file_signatures WHERE provider = ?",
                    arguments: [provider.rawValue]
                )
            }
            var signatures: [String: UsageFileSignature] = [:]
            for row in rows {
                signatures[row["path"] as String] = UsageFileSignature(
                    size: row["size"] as Int64,
                    modifiedAt: Date(timeIntervalSince1970: row["modified_at"] as Double)
                )
            }
            return signatures
        } catch {
            print("[GRDBUsageStore] loadFileSignatures failed: \(error)")
            return [:]
        }
    }

    func storeFileSignatures(_ signatures: [String: UsageFileSignature], provider: TokenUsageProvider) {
        guard let databaseQueue else { return }
        do {
            try databaseQueue.write { db in
                try Self.insertFileSignatures(signatures, provider: provider, in: db)
            }
        } catch {
            print("[GRDBUsageStore] storeFileSignatures failed: \(error)")
        }
    }

    /// 指纹 upsert（单事务内复用，也供 commitScan 调用）。
    private static func insertFileSignatures(
        _ signatures: [String: UsageFileSignature],
        provider: TokenUsageProvider,
        in db: Database
    ) throws {
        for (path, signature) in signatures {
            try db.execute(
                sql: """
                INSERT OR REPLACE INTO file_signatures (provider, path, size, modified_at)
                VALUES (?, ?, ?, ?)
                """,
                arguments: [
                    provider.rawValue, path, signature.size,
                    signature.modifiedAt.timeIntervalSince1970,
                ]
            )
        }
    }

    // MARK: - 提供者消息级状态（SQLite 差分采集）


    func loadProviderMessageState(_ provider: TokenUsageProvider) -> [String: String] {
        guard let databaseQueue else { return [:] }
        do {
            return try databaseQueue.read { db in
                let rows = try Row.fetchAll(
                    db,
                    sql: "SELECT message_key, payload FROM provider_message_state WHERE provider = ?",
                    arguments: [provider.rawValue]
                )
                var state: [String: String] = [:]
                for row in rows {
                    state[row["message_key"] as String] = row["payload"] as String
                }
                return state
            }
        } catch {
            print("[GRDBUsageStore] loadProviderMessageState failed: \(error)")
            return [:]
        }
    }

    /// 只写传入条目（调用方只提交 dirty 变更，审查 R15）。
    /// 消息状态账本是差分计数基线：源（opencode/zcode 等）每轮全量重读，
    /// 被淘汰的基线会被当作首次贡献重新整行计入（重计）——因此**不做容量淘汰**。
    func storeProviderMessageState(_ provider: TokenUsageProvider, entries: [String: String]) {
        guard let databaseQueue, !entries.isEmpty else { return }
        do {
            try databaseQueue.write { db in
                let now = Date().timeIntervalSince1970
                for (key, payload) in entries {
                    try db.execute(
                        sql: """
                        INSERT OR REPLACE INTO provider_message_state (provider, message_key, payload, updated_at)
                        VALUES (?, ?, ?, ?)
                        """,
                        arguments: [provider.rawValue, key, payload, now]
                    )
                }
            }
        } catch {
            print("[GRDBUsageStore] storeProviderMessageState failed: \(error)")
        }
    }

    // MARK: - 扫描原子提交（审查 R14）

    /// 一轮扫描的全部写入在同一写事务内完成：桶、游标、新见 key、消息状态
    /// 任一失败则整体回滚 —— 游标推进不可能先于桶写入成功，中断后可安全重扫。
    func commitScan(_ commit: ScanCommit) throws {
        guard let databaseQueue else {
            throw UsageStoreError.databaseUnavailable
        }
        try databaseQueue.write { db in
            for state in commit.buckets {
                try Self.insertBucket(state, in: db)
            }
            for delta in commit.bucketDeltas {
                try Self.applyBucketDelta(delta, in: db)
            }
            var wroteSeenKey = false
            for item in commit.crossSourceGuardedDeltas {
                try db.execute(
                    sql: "INSERT OR IGNORE INTO message_seen (key, seen_at) VALUES (?, ?)",
                    arguments: [item.guardKey, commit.seenAt.timeIntervalSince1970]
                )
                guard db.changesCount == 1 else { continue }
                wroteSeenKey = true
                for extraKey in item.additionalSeenKeys {
                    try db.execute(
                        sql: "INSERT OR IGNORE INTO message_seen (key, seen_at) VALUES (?, ?)",
                        arguments: [extraKey, commit.seenAt.timeIntervalSince1970]
                    )
                }
                try Self.applyBucketDelta(item.delta, in: db)
            }
            for (path, cursor) in commit.cursors {
                try db.execute(
                    sql: """
                    INSERT OR REPLACE INTO file_cursors (path, inode, offset, model, upstream_provider)
                    VALUES (?, ?, ?, ?, ?)
                    """,
                    arguments: [path, Int64(cursor.inode), Int64(cursor.offset), cursor.model, cursor.upstreamProvider]
                )
            }
            if !commit.newSeenKeys.isEmpty {
                wroteSeenKey = true
                for key in commit.newSeenKeys {
                    try db.execute(
                        sql: "INSERT OR REPLACE INTO message_seen (key, seen_at) VALUES (?, ?)",
                        arguments: [key, commit.seenAt.timeIntervalSince1970]
                    )
                }
            }
            if wroteSeenKey {
                try trimSeenKeys(db)
            }
            for (provider, entries) in commit.messageStateUpdates {
                let now = Date().timeIntervalSince1970
                for (key, payload) in entries {
                    try db.execute(
                        sql: """
                        INSERT OR REPLACE INTO provider_message_state (provider, message_key, payload, updated_at)
                        VALUES (?, ?, ?, ?)
                        """,
                        arguments: [provider.rawValue, key, payload, now]
                    )
                }
            }
            for (provider, signatures) in commit.fileSignatureUpdates {
                try Self.insertFileSignatures(signatures, provider: provider, in: db)
            }
        }
    }

    private static func applyBucketDelta(_ delta: UsageBucketState, in db: Database) throws {
        let row = try Row.fetchOne(
            db,
            sql: """
            SELECT * FROM usage_buckets
            WHERE provider = ? AND model = ? AND bucket_start = ?
            """,
            arguments: [
                delta.key.provider.rawValue,
                delta.key.model,
                delta.key.bucketStart.timeIntervalSince1970,
            ]
        )
        let current = row.map(Self.makeBucketState) ?? .empty(delta.key)
        let merged = UsageBucketState(
            key: delta.key,
            usage: current.usage.clampedAdding(delta.usage),
            conversationCount: max(0, current.conversationCount + delta.conversationCount)
        )
        try Self.insertBucket(merged, in: db)
    }

    private static func insertBucket(_ state: UsageBucketState, in db: Database) throws {
        let key = state.key
        let usage = state.usage
        try db.execute(
            sql: """
            INSERT OR REPLACE INTO usage_buckets
                (provider, model, bucket_start, input_tokens, cached_input_tokens,
                 cache_creation_input_tokens, output_tokens, reasoning_output_tokens,
                 total_tokens, conversation_count)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """,
            arguments: [
                key.provider.rawValue, key.model, key.bucketStart.timeIntervalSince1970,
                usage.inputTokens, usage.cachedInputTokens, usage.cacheCreationInputTokens,
                usage.outputTokens, usage.reasoningOutputTokens, usage.totalTokens,
                state.conversationCount,
            ]
        )
    }

    // MARK: - Schema

    private static func makeMigrator() -> DatabaseMigrator {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("createUsageBuckets") { db in
            try db.create(table: "usage_buckets") { t in
                t.column("provider", .text).notNull()
                t.column("model", .text).notNull()
                t.column("bucket_start", .double).notNull()
                t.column("input_tokens", .integer).notNull()
                t.column("cached_input_tokens", .integer).notNull()
                t.column("cache_creation_input_tokens", .integer).notNull()
                t.column("output_tokens", .integer).notNull()
                t.column("reasoning_output_tokens", .integer).notNull()
                t.column("total_tokens", .integer).notNull()
                t.column("conversation_count", .integer).notNull()
                t.primaryKey(["provider", "model", "bucket_start"])
            }
        }
        migrator.registerMigration("createSeenKeys") { db in
            try db.create(table: "message_seen") { t in
                t.column("key", .text).notNull().primaryKey()
                t.column("seen_at", .double).notNull()
            }
        }
        migrator.registerMigration("createFileCursors") { db in
            try db.create(table: "file_cursors") { t in
                t.column("path", .text).notNull().primaryKey()
                t.column("inode", .integer).notNull()
                t.column("offset", .integer).notNull()
            }
        }
        // Kimi Code 增量续读的模型归属（config.update 可能在游标偏移之下）。
        migrator.registerMigration("addFileCursorModel") { db in
            try db.alter(table: "file_cursors") { t in
                t.add(column: "model", .text)
            }
        }
        // Gemini → Antigravity 替换：清理 gemini 历史桶行，避免聚合口径出现幽灵 provider。
        migrator.registerMigration("removeGeminiBuckets") { db in
            _ = try db.execute(sql: "DELETE FROM usage_buckets WHERE provider = ?", arguments: ["gemini"])
        }
        // 多供应商接入（2026-08-24，期 3）：SQLite 差分采集的消息级状态账本。
        migrator.registerMigration("createProviderMessageState") { db in
            try db.create(table: "provider_message_state") { t in
                t.column("provider", .text).notNull()
                t.column("message_key", .text).notNull()
                t.column("payload", .text).notNull()
                t.column("updated_at", .double).notNull()
                t.primaryKey(["provider", "message_key"])
            }
        }
        // 总量口径切换（2026-09-02）：total = input + output + reasoning，缓存读写
        // 不再计入。历史桶行与差分账本内嵌的 totalTokens 一并重算，保证：
        // 1) 桶累计快照与新口径增量同构（否则新旧份额混加失真）；
        // 2) 差分回退判定（current.total < previous.total → 重记整行）不因旧口径
        //    total 偏大而恒触发——否则每条已见消息都会被重复计数一遍。
        migrator.registerMigration("recalculateTotalsExcludingCache") { db in
            try db.execute(sql: """
                UPDATE usage_buckets
                SET total_tokens = input_tokens + output_tokens + reasoning_output_tokens
                """)
            // 状态账本 payload 内嵌 TokenUsage 有两种形态（键名不同）：
            // - SQLite 差分系（opencode/zcode/qoder）MessageState：{lastTotals: {...}}
            // - TraeCn 会话对账 SessionState：{model, bucketStart, totals: {...}}
            // 两者都重算 totalTokens；其余字段（fingerprint 等）原样保留。
            let rows = try Row.fetchAll(
                db,
                sql: "SELECT provider, message_key, payload FROM provider_message_state"
            )
            for row in rows {
                let provider = row["provider"] as String
                let messageKey = row["message_key"] as String
                let payload = row["payload"] as String
                guard let updatedPayload = Self.recalculatedMessageStatePayload(payload) else {
                    continue
                }
                try db.execute(
                    sql: "UPDATE provider_message_state SET payload = ? WHERE provider = ? AND message_key = ?",
                    arguments: [updatedPayload, provider, messageKey]
                )
            }
        }
        // Codex reasoning 拆分（2026-09-18）：归一化改为 output 存净额（raw 已含
        // reasoning）、total = input + 净 output + reasoning。存量 codex 桶行的
        // output_tokens 列仍是含 reasoning 的原值，且上一迁移按 i+o+r 重算 total 时
        // 把 reasoning 重复计入了——修正为 total = input + output（reasoning 已含于
        // 原 output 内）。codex 走游标+seen keys，无 provider_message_state 账本需改。
        // 本迁移只处理存量；其后新行走新归一化，两者 total 口径一致（=真实总量）。
        migrator.registerMigration("recalculateCodexTotalsAfterReasoningSplit") { db in
            try db.execute(sql: """
                UPDATE usage_buckets
                SET total_tokens = input_tokens + output_tokens
                WHERE provider = 'codex'
                """)
        }
        // 文件版本指纹持久化：DSH / Antigravity 的文件指纹原先只在内存，
        // 每次冷启动都会全量重解析历史会话，造成启动期内存峰值。
        migrator.registerMigration("createFileSignatures") { db in
            try db.create(table: "file_signatures") { t in
                t.column("provider", .text).notNull()
                t.column("path", .text).notNull()
                t.column("size", .integer).notNull()
                t.column("modified_at", .double).notNull()
                t.primaryKey(["provider", "path"])
            }
        }
        // 2026-12-23：总量口径统一恢复含缓存 + 接入 Magpie + 修复 ZCode/Antigravity/Qoder/Pi 等
        // 历史偏差，一次性清空 5 张用量表，升级后由各采集器按新口径全量重算重建干净账本。
        migrator.registerMigration("resetForInclusiveCacheAndMagpieRebuild_20261223") { db in
            try db.execute(sql: "DELETE FROM usage_buckets")
            try db.execute(sql: "DELETE FROM message_seen")
            try db.execute(sql: "DELETE FROM file_cursors")
            try db.execute(sql: "DELETE FROM provider_message_state")
            try db.execute(sql: "DELETE FROM file_signatures")
        }
        // 2026-12-23 复核加固：为 seen_at 建索引加速 LRU 淘汰，并为 file_cursors 补齐 upstream_provider 列
        // 供 Codex/Pi 增量续读时保持 Magpie 防双计上下文。
        migrator.registerMigration("addSeenAtIndexAndCursorUpstreamProvider_20261223") { db in
            try db.execute(sql: "CREATE INDEX IF NOT EXISTS idx_message_seen_seen_at ON message_seen (seen_at)")
            try db.alter(table: "file_cursors") { t in
                t.add(column: "upstream_provider", .text)
            }
        }
        return migrator
    }

    /// 重算消息状态 payload 内嵌 TokenUsage 的 totalTokens（口径迁移用）。
    /// payload 结构宽松解析：对顶层 `lastTotals` / `totals` 键下的六列对象重算；
    /// 无该结构或解析失败 → 原样返回 nil（调用方跳过该行）。
    private static func recalculatedMessageStatePayload(_ payload: String) -> String? {
        guard let data = payload.data(using: .utf8),
              var object = try? JSONDecoder().decode([String: JSONValue].self, from: data) else {
            return nil
        }
        var changed = false
        for key in ["lastTotals", "totals"] {
            guard case .object(var usage)? = object[key] else { continue }
            func int(_ name: String) -> Int {
                guard case .number(let value)? = usage[name], value.isFinite else { return 0 }
                return Int(value)
            }
            let recalculated = int("inputTokens") + int("outputTokens") + int("reasoningOutputTokens")
            guard case .number(let oldTotal)? = usage["totalTokens"], oldTotal != Double(recalculated) else {
                continue
            }
            usage["totalTokens"] = .number(Double(recalculated))
            object[key] = .object(usage)
            changed = true
        }
        guard changed else { return nil }
        return String(data: (try? JSONEncoder().encode(object)) ?? Data(), encoding: .utf8)
    }

    private static func makeBucketState(from row: Row) -> UsageBucketState {
        guard let provider = TokenUsageProvider(rawValue: row["provider"] as String) else {
            return UsageBucketState(
                key: UsageBucketKey(provider: .claude, model: "unknown", bucketStart: Date()),
                usage: .zero,
                conversationCount: 0
            )
        }
        let key = UsageBucketKey(
            provider: provider,
            model: row["model"] as String,
            bucketStart: Date(timeIntervalSince1970: row["bucket_start"] as Double)
        )
        let usage = TokenUsage(
            inputTokens: Int(row["input_tokens"] as Int64),
            cachedInputTokens: Int(row["cached_input_tokens"] as Int64),
            cacheCreationInputTokens: Int(row["cache_creation_input_tokens"] as Int64),
            outputTokens: Int(row["output_tokens"] as Int64),
            reasoningOutputTokens: Int(row["reasoning_output_tokens"] as Int64),
            totalTokens: Int(row["total_tokens"] as Int64)
        )
        return UsageBucketState(
            key: key,
            usage: usage,
            conversationCount: Int(row["conversation_count"] as Int64)
        )
    }

    private static func makeDayAggregate(from row: Row) -> UsageDayProviderAggregate? {
        guard let provider = TokenUsageProvider(rawValue: row["provider"] as String) else { return nil }
        return UsageDayProviderAggregate(
            localDay: row["day"] as String,
            provider: provider,
            totalTokens: Int(row["total_tokens"] as Int64),
            conversations: Int(row["conversation_count"] as Int64)
        )
    }

    private static func makeModelAggregate(from row: Row) -> UsageModelAggregate {
        UsageModelAggregate(
            model: row["model"] as String,
            totalTokens: Int(row["sum_total_tokens"] as Int64)
        )
    }

    /// provider 聚合行解析：rawValue 填入 `model` 字段（分组键语义，见 `loadProviderAggregates`）。
    private static func makeProviderAggregate(from row: Row) -> UsageModelAggregate {
        UsageModelAggregate(
            model: row["provider"] as String,
            totalTokens: Int(row["sum_total_tokens"] as Int64)
        )
    }
}

// MARK: - 迁移用宽松 JSON 值（口径重算专用）

/// 迁移内部使用的宽松 JSON 值树 — 仅服务于 `recalculatedMessageStatePayload`
/// 的结构无关重写；业务代码请使用强类型模型。
private enum JSONValue: Codable, Equatable {
    case object([String: JSONValue])
    case array([JSONValue])
    case string(String)
    case number(Double)
    case bool(Bool)
    case null

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Double.self) {
            self = .number(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([JSONValue].self) {
            self = .array(value)
        } else {
            let object = try container.decode([String: JSONValue].self)
            self = .object(object)
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .object(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .number(let value): try container.encode(value)
        case .bool(let value): try container.encode(value)
        case .null: try container.encodeNil()
        }
    }
}
