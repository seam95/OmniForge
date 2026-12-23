import Foundation
import XCTest
import zlib
@testable import OmniForge

final class MagpieUsageCollectorTests: XCTestCase {
    private var root: URL!
    private var archiveDir: URL!
    private var store: FakeUsageStore!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("MagpieUsageCollectorTests_\(UUID().uuidString)", isDirectory: true)
        archiveDir = root.appendingPathComponent("usage-archive", isDirectory: true)
        try FileManager.default.createDirectory(at: archiveDir, withIntermediateDirectories: true)
        store = FakeUsageStore()
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func writeGzip(_ lines: [String], name: String) throws {
        let url = archiveDir.appendingPathComponent(name)
        let data = Data((lines.joined(separator: "\n") + "\n").utf8)
        guard let gz = url.path.withCString({ gzopen($0, "wb") }) else {
            throw NSError(domain: "MagpieUsageCollectorTests", code: 1)
        }
        defer { _ = gzclose(gz) }
        _ = data.withUnsafeBytes { raw in
            gzwrite(gz, raw.baseAddress, UInt32(raw.count))
        }
    }

    private func writeLive(_ lines: [String]) throws -> URL {
        let url = root.appendingPathComponent("usage.jsonl")
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: url)
        return url
    }

    func test_scansArchiveAndLive_attributesBy1AAndDedupesAcrossSources() throws {
        let archiveLine = """
        {"route_id":1,"t":"2026-12-22T10:15:00.000+08:00","agent":"claude-desktop","provider":"codex","req":"codex/gpt-6.3","served":"gpt-6.3","in":100,"out":50,"cache_read":900,"cache_write":0,"reasoning":10,"response_id":"resp_cd_1","session":"cd-s1"}
        """
        try writeGzip([archiveLine], name: "usage-000001.jsonl.gz")

        let liveLines = [
            // 与归档重复 route_id，必须去重
            archiveLine,
            // pialo → .pi
            """
            {"route_id":2,"t":"2026-12-23T14:05:00.000+08:00","agent":"pialo","provider":"opencode-go","req":"group/ds","served":"deepseek-v4.1-flash","in":200,"out":100,"cache_read":800,"cache_write":0,"reasoning":20,"response_id":"resp_pi_1","native_session":"ses_pi"}
            """,
            // 同一 session 第二条：对话数不重复 +1
            """
            {"route_id":3,"t":"2026-12-23T14:06:00.000+08:00","agent":"pialo","provider":"opencode-go","req":"group/ds","served":"deepseek-v4.1-flash","in":100,"out":50,"cache_read":400,"cache_write":0,"reasoning":0,"response_id":"resp_pi_2","native_session":"ses_pi"}
            """,
            // trestle → .magpie
            """
            {"route_id":4,"t":"2026-12-23T14:07:00.000+08:00","agent":"trestle","provider":"zcode","req":"zcode/GLM-5.4","served":"GLM-5.4","in":50,"out":25,"cache_read":200,"cache_write":0,"reasoning":0,"response_id":"resp_tr_1","session":"ses_tr"}
            """,
            // probe 全零行跳过
            """
            {"t":"2026-12-23T14:08:00.000+08:00","agent":"magpie","in":0,"out":0,"cache_read":0,"cache_write":0}
            """,
        ]
        _ = try writeLive(liveLines)

        let collector = MagpieUsageCollector(
            store: store,
            configDirectory: root,
            scheduler: FakeRepeatingScheduler(),
            watcher: FakeDirectoryWatcher()
        )
        collector.performScan()

        let allBuckets = store.loadBuckets(from: .distantPast, to: .distantFuture, providers: nil)
        let claudeBucket = allBuckets.first { $0.key.provider == .claude }
        XCTAssertEqual(claudeBucket?.usage.totalTokens, 1050)
        XCTAssertEqual(claudeBucket?.conversationCount, 1)

        let piBucket = allBuckets.first { $0.key.provider == .pi }
        XCTAssertEqual(piBucket?.usage.totalTokens, 1100 + 550)
        XCTAssertEqual(piBucket?.conversationCount, 1)

        let magpieBucket = allBuckets.first { $0.key.provider == .magpie }
        XCTAssertEqual(magpieBucket?.usage.totalTokens, 275)
        XCTAssertEqual(magpieBucket?.conversationCount, 1)

        XCTAssertTrue(store.loadSeenKeys().contains("xsrc:resp:resp_cd_1"))
        XCTAssertTrue(store.loadSeenKeys().contains("xsrc:resp:resp_pi_1"))

        // 幂等：重复扫描不翻倍
        collector.performScan()
        let againBuckets = store.loadBuckets(from: .distantPast, to: .distantFuture, providers: nil)
        XCTAssertEqual(againBuckets.first { $0.key.provider == .pi }?.usage.totalTokens, 1650)
    }

    func test_crossSourceWithClaudeCollector_skipsMagpieResponseID() throws {
        let live = """
        {"route_id":10,"t":"2026-12-23T14:05:00Z","agent":"claude-desktop","provider":"codex","served":"gpt-6.3","in":100,"out":50,"cache_read":850,"cache_write":0,"response_id":"msg_shared_1","session":"s1"}
        """
        _ = try writeLive([live])

        let magpie = MagpieUsageCollector(
            store: store,
            configDirectory: root,
            scheduler: FakeRepeatingScheduler(),
            watcher: FakeDirectoryWatcher()
        )
        magpie.performScan()

        let claudeDir = root.appendingPathComponent("claude-projects", isDirectory: true)
        try FileManager.default.createDirectory(at: claudeDir, withIntermediateDirectories: true)
        let claudeJSONL = """
        {"type":"assistant","timestamp":"2026-12-23T14:05:00Z","message":{"id":"msg_shared_1","model":"gpt-6.3","usage":{"input_tokens":100,"cache_read_input_tokens":850,"output_tokens":50}}}
        {"type":"assistant","timestamp":"2026-12-23T14:06:00Z","message":{"id":"msg_direct_2","model":"claude-sonnet-5","usage":{"input_tokens":10,"cache_read_input_tokens":90,"output_tokens":20}}}
        """
        try Data((claudeJSONL + "\n").utf8).write(to: claudeDir.appendingPathComponent("sess.jsonl"))

        let claude = ClaudeUsageCollector(
            store: store,
            projectsDirectory: claudeDir,
            skipMagpieProxied: true,
            scheduler: FakeRepeatingScheduler(),
            watcher: FakeDirectoryWatcher()
        )
        claude.performScan()

        let claudeTotal = store.loadBuckets(from: .distantPast, to: .distantFuture, providers: [.claude])
            .reduce(0) { $0 + $1.usage.totalTokens }
        XCTAssertEqual(claudeTotal, 1000 + 120, "msg_shared_1 只计一次，msg_direct_2 正常计入")
    }

    func test_performScan_ingestsRecordOmittingZeroInKey() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("MagpieOmitIn.\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let line = #"{"t":"2026-12-23T14:05:00Z","agent":"claude","served":"claude-sonnet-5","cache_read":900,"out":100,"response_id":"resp_omit_in"}"#
        try Data((line + "\n").utf8).write(to: root.appendingPathComponent("usage.jsonl"))

        let store = FakeUsageStore()
        let magpie = MagpieUsageCollector(
            store: store,
            configDirectory: root,
            scheduler: FakeRepeatingScheduler(),
            watcher: FakeDirectoryWatcher()
        )
        XCTAssertTrue(magpie.performScan())
        let total = store.loadBuckets(from: .distantPast, to: .distantFuture, providers: [.claude])
            .reduce(0) { $0 + $1.usage.totalTokens }
        XCTAssertEqual(total, 1000, "省略零值 in 键的纯缓存命中记录必须正常入账")
        XCTAssertTrue(store.loadSeenKeys().contains("xsrc:resp:resp_omit_in"))
    }
}
