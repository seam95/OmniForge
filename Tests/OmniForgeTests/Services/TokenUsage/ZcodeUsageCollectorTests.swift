import Foundation
import GRDB
import XCTest
@testable import OmniForge

/// zcode 用量采集器：providerID 黑名单过滤（子代理剔除、自定义 provider 保留）。
final class ZcodeUsageCollectorTests: XCTestCase {
    private var tempDir: URL!
    private var store: FakeUsageStore!
    private var watcher: FakeDirectoryWatcher!
    private var scheduler: FakeRepeatingScheduler!
    private var collector: ZcodeUsageCollector!
    private var databaseURL: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ZcodeUsageCollectorTests_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        databaseURL = tempDir.appendingPathComponent("db.sqlite")
        store = FakeUsageStore()
        watcher = FakeDirectoryWatcher()
        scheduler = FakeRepeatingScheduler()
        collector = ZcodeUsageCollector(
            store: store,
            databaseURL: databaseURL,
            scheduler: scheduler,
            watcher: watcher
        )
    }

    override func tearDownWithError() throws {
        collector.stop()
        try? FileManager.default.removeItem(at: tempDir)
    }

    private func pumpUntil(
        timeout: TimeInterval = 2,
        _ condition: @escaping () -> Bool
    ) {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertTrue(condition(), "pumpUntil timed out")
    }

    private func createDb(providerIDs: [String]) throws {
        let queue = try DatabaseQueue(path: databaseURL.path)
        try queue.write { db in
            try db.execute(sql: """
                CREATE TABLE message (
                    id TEXT NOT NULL, session_id TEXT NOT NULL,
                    time_created INTEGER, time_updated INTEGER, data TEXT
                )
            """)
            for (index, providerID) in providerIDs.enumerated() {
                let dict: [String: Any] = [
                    "role": "assistant",
                    "modelID": "glm-4.6",
                    "providerID": providerID,
                    "time": ["created": 1_784_502_000_000 + Double(index) * 1000, "completed": 1_784_502_000_000 + Double(index) * 1000],
                    "tokens": ["input": 100, "output": 10, "reasoning": 0, "cache": ["read": 0, "write": 0]],
                ]
                let data = String(data: try! JSONSerialization.data(withJSONObject: dict), encoding: .utf8)!
                try db.execute(
                    sql: "INSERT INTO message (id, session_id, time_created, time_updated, data) VALUES (?, ?, ?, ?, ?)",
                    arguments: ["m\(index)", "s1", 1_784_500_000, 1_784_500_000, data]
                )
            }
        }
    }

    /// 新 schema 行（2026-09-14 起）：仅 `modelId`，无 providerID / modelID / model。
    private func createDb(modelIds: [String]) throws {
        let queue = try DatabaseQueue(path: databaseURL.path)
        try queue.write { db in
            try db.execute(sql: """
                CREATE TABLE message (
                    id TEXT NOT NULL, session_id TEXT NOT NULL,
                    time_created INTEGER, time_updated INTEGER, data TEXT
                )
            """)
            for (index, modelId) in modelIds.enumerated() {
                let dict: [String: Any] = [
                    "role": "assistant",
                    "modelId": modelId,
                    "time": ["created": 1_784_502_000_000 + Double(index) * 1000, "completed": 1_784_502_000_000 + Double(index) * 1000],
                    "tokens": ["input": 100, "output": 10, "reasoning": 0, "cache": ["read": 0, "write": 0]],
                ]
                let data = String(data: try! JSONSerialization.data(withJSONObject: dict), encoding: .utf8)!
                try db.execute(
                    sql: "INSERT INTO message (id, session_id, time_created, time_updated, data) VALUES (?, ?, ?, ?, ?)",
                    arguments: ["m\(index)", "s1", 1_784_500_000, 1_784_500_000, data]
                )
            }
        }
    }

    func test_scan_blacklistsSubagentProviders() throws {
        // anthropic/openai/google 子代理由 Claude/Codex/Gemini 独立采集 → 剔除；
        // Z.ai 计划 provider 与自定义 UUID provider 保留。
        try createDb(providerIDs: [
            "builtin:zai-start-plan",
            "265956bf-8f2a-4b61-9c9a-aa5c7d0c3d11",
            "anthropic",
            "openai",
            "google",
        ])
        collector.start()
        collector.waitForIdle()
        pumpUntil { self.collector.scanCount == 1 }

        let buckets = store.bucketsByKey.filter { $0.key.provider == .zcode }
        XCTAssertEqual(buckets.count, 1)
        XCTAssertEqual(buckets.first?.value.conversationCount, 1, "同会话按 session 计 1 次")
        XCTAssertEqual(buckets.first?.value.usage.totalTokens, 220)
    }

    func test_scan_deductsCacheFromInputAndSkipsMagpieFromModelUsage() throws {
        let queue = try DatabaseQueue(path: databaseURL.path)
        try queue.write { db in
            try db.execute(sql: """
                CREATE TABLE message (
                    id TEXT NOT NULL, session_id TEXT NOT NULL,
                    time_created INTEGER, time_updated INTEGER, data TEXT
                )
            """)
            try db.execute(sql: """
                CREATE TABLE model_usage (
                    assistant_message_id TEXT, provider_id TEXT
                )
            """)
            // ZCode 原生消息：input(1000) 已含 cache.read(900)，output(100) 已含 reasoning(30)。
            // 净 input=100, cached=900, net output=70, reasoning=30 → total=1100（绝非 2000+）
            let native = #"{"role":"assistant","modelID":"GLM-5.4","time":{"created":1784502000000,"completed":1784502000000},"tokens":{"input":1000,"output":100,"reasoning":30,"cache":{"read":900,"write":0}}}"#
            let magpie = #"{"role":"assistant","modelID":"group/deepseek-v4.1","time":{"created":1784502001000,"completed":1784502001000},"tokens":{"input":500,"output":50,"reasoning":0,"cache":{"read":400,"write":0}}}"#
            try db.execute(
                sql: "INSERT INTO message (id, session_id, time_created, time_updated, data) VALUES (?, ?, ?, ?, ?)",
                arguments: ["m_native", "s_native", 1_784_500_000, 1_784_500_000, native]
            )
            try db.execute(
                sql: "INSERT INTO message (id, session_id, time_created, time_updated, data) VALUES (?, ?, ?, ?, ?)",
                arguments: ["m_magpie", "s_magpie", 1_784_500_000, 1_784_500_000, magpie]
            )
            try db.execute(sql: "INSERT INTO model_usage VALUES ('m_native', 'account:bigmodel-individual-coding-plan')")
            try db.execute(sql: "INSERT INTO model_usage VALUES ('m_magpie', 'magpie')")
        }

        let filteredCollector = ZcodeUsageCollector(
            store: store,
            databaseURL: databaseURL,
            skipMagpieProxied: true,
            scheduler: FakeRepeatingScheduler(),
            watcher: FakeDirectoryWatcher()
        )
        filteredCollector.start()
        filteredCollector.waitForIdle()
        pumpUntil { filteredCollector.scanCount == 1 }

        let buckets = store.bucketsByKey.filter { $0.key.provider == .zcode }
        XCTAssertEqual(buckets.count, 1, "magpie 消息应被跳过")
        let usage = try XCTUnwrap(buckets.first?.value.usage)
        XCTAssertEqual(usage.inputTokens, 100)
        XCTAssertEqual(usage.cachedInputTokens, 900)
        XCTAssertEqual(usage.outputTokens, 70)
        XCTAssertEqual(usage.reasoningOutputTokens, 30)
        XCTAssertEqual(usage.totalTokens, 1100)
        filteredCollector.stop()
    }

    func test_scan_emptyProviderID_fallsBackToModelUsage() throws {
        let queue = try DatabaseQueue(path: databaseURL.path)
        try queue.write { db in
            try db.execute(sql: """
                CREATE TABLE message (
                    id TEXT NOT NULL, session_id TEXT NOT NULL,
                    time_created INTEGER, time_updated INTEGER, data TEXT
                )
            """)
            try db.execute(sql: """
                CREATE TABLE model_usage (
                    assistant_message_id TEXT, provider_id TEXT
                )
            """)
            let magpieEmptyProvider = #"{"role":"assistant","modelID":"GLM-5.4","providerID":"","time":{"created":1784502000000,"completed":1784502000000},"tokens":{"input":500,"output":50,"reasoning":0,"cache":{"read":0,"write":0}}}"#
            let directEmptyProvider = #"{"role":"assistant","modelID":"GLM-5.4","providerID":"","time":{"created":1784502001000,"completed":1784502001000},"tokens":{"input":100,"output":20,"reasoning":0,"cache":{"read":0,"write":0}}}"#
            try db.execute(
                sql: "INSERT INTO message (id, session_id, time_created, time_updated, data) VALUES (?, ?, ?, ?, ?)",
                arguments: ["m_empty_magpie", "s1", 1_784_500_000, 1_784_500_000, magpieEmptyProvider]
            )
            try db.execute(
                sql: "INSERT INTO message (id, session_id, time_created, time_updated, data) VALUES (?, ?, ?, ?, ?)",
                arguments: ["m_empty_direct", "s2", 1_784_500_000, 1_784_500_000, directEmptyProvider]
            )
            try db.execute(sql: "INSERT INTO model_usage VALUES ('m_empty_magpie', 'magpie-zcode')")
            try db.execute(sql: "INSERT INTO model_usage VALUES ('m_empty_direct', 'account:bigmodel')")
        }

        let filtered = ZcodeUsageCollector(
            store: store,
            databaseURL: databaseURL,
            skipMagpieProxied: true,
            scheduler: FakeRepeatingScheduler(),
            watcher: FakeDirectoryWatcher()
        )
        filtered.start()
        filtered.waitForIdle()
        pumpUntil { filtered.scanCount == 1 }
        XCTAssertEqual(store.totalTokens(), 120, "空串 providerID 必须回退查 model_usage 并跳过 magpie-zcode")
        filtered.stop()
    }

    func test_scan_newSchemaWithoutProvider_keepsNativeAndFiltersSubagentByModelPrefix() throws {
        // 2026-09-14 起 fork 只落 modelId、provider 字段缺失：原生模型照常采集并
        // 以真实模型名归桶；子代理模型（claude/gpt 系）按前缀剔除，防重复计数。
        try createDb(modelIds: [
            "GLM-5.3",
            "deepseek-flash",
            "k3-256k",
            "gpt-5.2",
            "claude-sonnet-4.5",
            "gemini-2.5-pro",
        ])
        collector.start()
        collector.waitForIdle()
        pumpUntil { self.collector.scanCount == 1 }

        let buckets = store.bucketsByKey.filter { $0.key.provider == .zcode }
        XCTAssertEqual(buckets.count, 3, "三个原生模型各成一桶，子代理模型零桶")
        let models = Set(buckets.map(\.key.model))
        XCTAssertEqual(models, ["GLM-5.3", "deepseek-flash", "k3-256k"])
        for bucket in buckets.values {
            XCTAssertEqual(bucket.usage.totalTokens, 110, "每模型一条消息 100+10")
        }
        XCTAssertFalse(models.contains("unknown"), "原生消息不得因 provider 缺失落入 unknown")
    }
}