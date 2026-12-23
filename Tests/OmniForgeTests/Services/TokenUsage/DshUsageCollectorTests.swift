import Foundation
import XCTest
import libzstd
@testable import OmniForge

/// DSH 采集器：未压缩/多帧压缩解析、重复扫描幂等、torn tail 重读、fork 继承过滤与回填通知。
final class DshUsageCollectorTests: XCTestCase {
    private var sessionsDir: URL!
    private var store: FakeUsageStore!
    private var watcher: FakeDirectoryWatcher!
    private var scheduler: FakeRepeatingScheduler!
    private var collector: DshUsageCollector!
    private var backfillStates: [Bool] = []

    override func setUpWithError() throws {
        sessionsDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DshUsageCollectorTests_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: sessionsDir, withIntermediateDirectories: true)
        store = FakeUsageStore()
        watcher = FakeDirectoryWatcher()
        scheduler = FakeRepeatingScheduler()
        collector = DshUsageCollector(
            store: store,
            sessionsDirectory: sessionsDir,
            scheduler: scheduler,
            watcher: watcher
        )
        backfillStates = []
        collector.onBackfillStateChange = { [weak self] value in
            self?.backfillStates.append(value)
        }
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: sessionsDir)
    }

    // MARK: - 未压缩 JSONL

    func test_uncompressedSession_parsesUsageSessionsAndModels() throws {
        let file = try writeSessionLog(
            project: "proj",
            session: "session-a",
            fileName: "session.jsonl",
            content: [
                sessionHeaderLine(sessionID: "session-a"),
                userLine(turn: 1, seq: 2, time: 1_792_205_211_000),
                assistantLine(id: "m-1", turn: 1, seq: 3, time: 1_792_205_215_000, input: 100, output: 20),
                userLine(turn: 2, seq: 4, time: 1_792_205_220_000),
                assistantLine(id: "m-2", turn: 2, seq: 5, time: 1_792_205_225_000, input: 200, output: 30),
            ].joined(separator: "\n")
        )
        XCTAssertNotNil(file)

        collector.start()
        collector.waitForIdle()
        pumpUntil { self.collector.scanCount == 1 }

        XCTAssertEqual(store.totalTokens(), 350)
        XCTAssertEqual(store.conversations(), 2, "每个 turn 首条消息计一次会话")
        XCTAssertEqual(store.bucketsByKey.keys.filter { $0.provider == .dsh }.map(\.model).first, "deepseek-v4.1-flash")
        pumpUntil { self.backfillStates.count == 2 }
        XCTAssertEqual(backfillStates, [true, false], "首次扫描为回填")
    }

    func test_secondScan_isIdempotent() throws {
        _ = try writeSessionLog(
            project: "proj",
            session: "session-a",
            fileName: "session.jsonl",
            content: [
                sessionHeaderLine(sessionID: "session-a"),
                assistantLine(id: "m-1", turn: 1, seq: 3, time: 1_792_205_215_000, input: 100, output: 20),
            ].joined(separator: "\n")
        )
        collector.start()
        collector.waitForIdle()
        pumpUntil { self.collector.scanCount == 1 }
        XCTAssertEqual(store.totalTokens(), 120)

        // 文件内容变化触发重扫（mtime/size 变化），事件级去重保证不重复计。
        let url = try sessionURL(project: "proj", session: "session-a")
        let handle = try FileHandle(forWritingTo: url.appendingPathComponent("session.jsonl"))
        try handle.seekToEnd()
        try handle.write(Data("\n".utf8))
        try handle.close()

        watcher.simulateChange()
        collector.waitForIdle()
        pumpUntil { self.collector.scanCount == 2 }
        XCTAssertEqual(store.totalTokens(), 120, "重复扫描不得重复计费")
        XCTAssertEqual(store.conversations(), 1)
    }

    // MARK: - 持久化指纹

    /// 进程重启（新实例 + 同一存储）后，未变化文件不再重解析。
    func test_persistedSignatures_skipReparseAfterRestart() throws {
        _ = try writeSessionLog(
            project: "proj",
            session: "session-a",
            fileName: "session.jsonl",
            content: [
                sessionHeaderLine(sessionID: "session-a"),
                assistantLine(id: "m-1", turn: 1, seq: 3, time: 1_792_205_215_000, input: 100, output: 20),
            ].joined(separator: "\n")
        )
        collector.start()
        collector.waitForIdle()
        pumpUntil { self.collector.scanCount == 1 }

        XCTAssertEqual(collector.parsedFileCount, 1)
        XCTAssertEqual(
            store.loadFileSignatures(provider: .dsh).count, 1,
            "首次扫描应把文件指纹持久化到用量库"
        )

        // 模拟进程重启：新实例共享同一存储与目录。
        let restarted = DshUsageCollector(
            store: store,
            sessionsDirectory: sessionsDir,
            scheduler: FakeRepeatingScheduler(),
            watcher: FakeDirectoryWatcher()
        )
        restarted.start()
        restarted.waitForIdle()
        pumpUntil { restarted.scanCount == 1 }

        XCTAssertEqual(restarted.parsedFileCount, 0, "持久化指纹命中 → 不重解析")
        XCTAssertEqual(store.totalTokens(), 120, "重启后不得重复计数")
    }

    // MARK: - zstd 多帧与 torn tail

    func test_zstdMultiFrame_incrementalAndTornTail() throws {
        let firstLine = assistantLine(id: "m-1", turn: 1, seq: 3, time: 1_792_205_215_000, input: 100, output: 20)
        let secondLine = assistantLine(id: "m-2", turn: 1, seq: 12, time: 1_792_205_225_000, input: 200, output: 30)
        let directory = try sessionURL(project: "proj", session: "session-b")
        let file = directory.appendingPathComponent("session.v4.jsonl.zstd")
        var data = Data()
        data.append(zstdFrame(sessionHeaderLine(sessionID: "session-b") + "\n"))
        data.append(zstdFrame(firstLine + "\n"))
        try data.write(to: file)

        collector.start()
        collector.waitForIdle()
        pumpUntil { self.collector.scanCount == 1 }
        XCTAssertEqual(store.totalTokens(), 120)

        // 追加第二个完整帧：新增用量计入。
        var appended = zstdFrame(secondLine + "\n")
        let half = appended.count / 2
        let tail = appended.subdata(in: half..<appended.count)
        appended = appended.subdata(in: 0..<half)
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(appended)
        try handle.close()
        watcher.simulateChange()
        collector.waitForIdle()
        pumpUntil { self.collector.scanCount == 2 }
        XCTAssertEqual(store.totalTokens(), 120, "torn 尾帧不消费，不产生新计数")

        // 补齐剩余半帧：完整帧解压后新事件计入。
        let handle2 = try FileHandle(forWritingTo: file)
        try handle2.seekToEnd()
        try handle2.write(tail)
        try handle2.close()
        watcher.simulateChange()
        collector.waitForIdle()
        pumpUntil { self.collector.scanCount == 3 }
        XCTAssertEqual(store.totalTokens(), 350)
    }

    // MARK: - fork 继承过滤

    func test_forkSeedLengthSkipsInheritedEvents() throws {
        var lines: [String] = []
        lines.append(sessionHeaderLine(sessionID: "session-child", seedLength: 5))
        // seq < 5：父会话复制事件，必须跳过。
        lines.append(assistantLine(id: "m-parent", turn: 1, seq: 3, time: 1_792_205_215_000, input: 999, output: 999))
        // seq >= 5：子会话自己的事件，计入。
        lines.append(assistantLine(id: "m-child", turn: 2, seq: 10, time: 1_792_205_225_000, input: 10, output: 5))
        _ = try writeSessionLog(
            project: "proj",
            session: "session-child",
            fileName: "session.jsonl",
            content: lines.joined(separator: "\n")
        )
        collector.start()
        collector.waitForIdle()
        pumpUntil { self.collector.scanCount == 1 }
        XCTAssertEqual(store.totalTokens(), 15, "继承前缀不得重复计费")
    }

    func test_taggedEndSeedBoundarySkipsInheritedEvents() throws {
        var lines: [String] = []
        lines.append(sessionHeaderLine(sessionID: "session-child", isSeeded: true))
        lines.append(assistantLine(id: "m-parent", turn: 1, seq: 3, time: 1_792_205_215_000, input: 999, output: 999))
        lines.append("{\"type\":\"session/end-seed\",\"seq\":8,\"time\":1792205216000,\"data\":{\"inherited\":true}}")
        lines.append(assistantLine(id: "m-child", turn: 2, seq: 9, time: 1_792_205_225_000, input: 10, output: 5))
        _ = try writeSessionLog(
            project: "proj",
            session: "session-child",
            fileName: "session.jsonl",
            content: lines.joined(separator: "\n")
        )
        collector.start()
        collector.waitForIdle()
        pumpUntil { self.collector.scanCount == 1 }
        XCTAssertEqual(store.totalTokens(), 15)
    }

    func test_skipMagpieProxied_skipsMagpieProviderAndMatchedResponseID_keepsDirect() throws {
        store.storeSeenKeys(["xsrc:resp:upstream-hit"], asOf: Date())
        let lines = [
            sessionHeaderLine(sessionID: "session-mix"),
            #"{"type":"assistant/message","seq":1,"time":1792205215000,"data":{"turn":1,"step":1,"message":{"id":"loc-1","source":{"provider":"magpie","model":"deepseek-v4.1-flash","replayState":{"response":{"responseId":"upstream-magpie"}}}},"usage":{"inputTokens":500,"outputTokens":50,"cacheReadTokens":0}}}"#,
            #"{"type":"assistant/message","seq":2,"time":1792205216000,"data":{"turn":2,"step":1,"message":{"id":"loc-2","source":{"provider":"magpie-anthropic","model":"claude-sonnet-4","replayState":{"response":{"responseId":"upstream-anth"}}}},"usage":{"inputTokens":400,"outputTokens":40,"cacheReadTokens":0}}}"#,
            #"{"type":"assistant/message","seq":3,"time":1792205217000,"data":{"turn":3,"step":1,"message":{"id":"loc-3","source":{"provider":"deepseek-account","model":"deepseek-v4.1-flash","replayState":{"response":{"responseId":"upstream-hit"}}}},"usage":{"inputTokens":300,"outputTokens":30,"cacheReadTokens":0}}}"#,
            #"{"type":"assistant/message","seq":4,"time":1792205218000,"data":{"turn":4,"step":1,"message":{"id":"loc-4","source":{"provider":"deepseek-account","model":"deepseek-v4.1-flash"}},"usage":{"inputTokens":100,"outputTokens":20,"cacheReadTokens":50}}}"#,
        ]
        _ = try writeSessionLog(
            project: "proj",
            session: "session-mix",
            fileName: "session.jsonl",
            content: lines.joined(separator: "\n")
        )
        let filtered = DshUsageCollector(
            store: store,
            sessionsDirectory: sessionsDir,
            skipMagpieProxied: true,
            scheduler: FakeRepeatingScheduler(),
            watcher: FakeDirectoryWatcher()
        )
        filtered.start()
        filtered.waitForIdle()
        pumpUntil { filtered.scanCount == 1 }
        XCTAssertEqual(store.totalTokens(), 170, "跳过 magpie/magpie-anthropic 与命中 xsrc:resp 的记录，仅保留直连且含缓存")
        XCTAssertEqual(store.conversations(), 1)
        filtered.stop()
    }

    func test_crossSourceSkipAfterAttempt_removesSlotAndPreventsDoubleDeduction() throws {
        store.storeSeenKeys(["xsrc:resp:dup-1", "xsrc:resp:dup-2"], asOf: Date())
        let lines = [
            sessionHeaderLine(sessionID: "session-slot"),
            #"{"type":"assistant/attempt","seq":1,"time":1792205215000,"data":{"turn":1,"step":1,"message":{"id":"att-1","source":{"provider":"deepseek-account","model":"deepseek-v4.1-flash"}},"usage":{"inputTokens":100,"outputTokens":20,"cacheReadTokens":0}}}"#,
            #"{"type":"assistant/message","seq":2,"time":1792205216000,"data":{"turn":1,"step":1,"message":{"id":"msg-dup-1","source":{"provider":"deepseek-account","model":"deepseek-v4.1-flash","replayState":{"response":{"responseId":"dup-1"}}}},"usage":{"inputTokens":100,"outputTokens":20,"cacheReadTokens":0}}}"#,
            #"{"type":"assistant/message","seq":3,"time":1792205217000,"data":{"turn":1,"step":1,"message":{"id":"msg-dup-2","source":{"provider":"deepseek-account","model":"deepseek-v4.1-flash","replayState":{"response":{"responseId":"dup-2"}}}},"usage":{"inputTokens":100,"outputTokens":20,"cacheReadTokens":0}}}"#,
            #"{"type":"assistant/message","seq":4,"time":1792205218000,"data":{"turn":2,"step":1,"message":{"id":"msg-ok","source":{"provider":"deepseek-account","model":"deepseek-v4.1-flash"}},"usage":{"inputTokens":50,"outputTokens":10,"cacheReadTokens":0}}}"#,
        ]
        _ = try writeSessionLog(
            project: "proj",
            session: "session-slot",
            fileName: "session.jsonl",
            content: lines.joined(separator: "\n")
        )
        let filtered = DshUsageCollector(
            store: store,
            sessionsDirectory: sessionsDir,
            skipMagpieProxied: true,
            scheduler: FakeRepeatingScheduler(),
            watcher: FakeDirectoryWatcher()
        )
        filtered.start()
        filtered.waitForIdle()
        pumpUntil { filtered.scanCount == 1 }
        XCTAssertEqual(store.totalTokens(), 60, "att-1 扣回一次后移槽，连续跨源跳过不得再次扣减 msg-ok")
        filtered.stop()
    }

    func test_guardedSettlementReplacedOrCancelled_doesNotNegateOtherBucket() throws {
        // 预先将 resp-cancel 标为跨源已见以模拟正常场景中另一条直连桶不被负扣减。
        store.storeSeenKeys(["xsrc:resp:resp-magpie"], asOf: Date())
        let lines = [
            sessionHeaderLine(sessionID: "session-guarded"),
            // slot 1:1 先产生带 responseId 的 guarded attempt，再被同 slot 新 settlement 替换
            #"{"type":"assistant/attempt","seq":1,"time":1792205215000,"data":{"turn":1,"step":1,"message":{"id":"g-att-1","source":{"provider":"deepseek-account","model":"deepseek-v4.1-flash","replayState":{"response":{"responseId":"resp-old"}}}},"usage":{"inputTokens":300,"outputTokens":50,"cacheReadTokens":0}}}"#,
            #"{"type":"assistant/message","seq":2,"time":1792205216000,"data":{"turn":1,"step":1,"message":{"id":"g-msg-1","source":{"provider":"deepseek-account","model":"deepseek-v4.1-flash","replayState":{"response":{"responseId":"resp-new"}}}},"usage":{"inputTokens":120,"outputTokens":30,"cacheReadTokens":0}}}"#,
            // slot 2:1 先产生带 responseId 的 guarded attempt，再被跨源重复事件取消
            #"{"type":"assistant/attempt","seq":3,"time":1792205217000,"data":{"turn":2,"step":1,"message":{"id":"g-att-2","source":{"provider":"deepseek-account","model":"deepseek-v4.1-flash","replayState":{"response":{"responseId":"resp-cancel"}}}},"usage":{"inputTokens":400,"outputTokens":60,"cacheReadTokens":0}}}"#,
            #"{"type":"assistant/message","seq":4,"time":1792205218000,"data":{"turn":2,"step":1,"message":{"id":"g-msg-2","source":{"provider":"deepseek-account","model":"deepseek-v4.1-flash","replayState":{"response":{"responseId":"resp-magpie"}}}},"usage":{"inputTokens":400,"outputTokens":60,"cacheReadTokens":0}}}"#,
            // slot 3:1 普通无 responseId 的直连消息
            #"{"type":"assistant/message","seq":5,"time":1792205219000,"data":{"turn":3,"step":1,"message":{"id":"direct-3","source":{"provider":"deepseek-account","model":"deepseek-v4.1-flash"}},"usage":{"inputTokens":40,"outputTokens":10,"cacheReadTokens":0}}}"#,
        ]
        _ = try writeSessionLog(
            project: "proj",
            session: "session-guarded",
            fileName: "session.jsonl",
            content: lines.joined(separator: "\n")
        )
        let filtered = DshUsageCollector(
            store: store,
            sessionsDirectory: sessionsDir,
            skipMagpieProxied: true,
            scheduler: FakeRepeatingScheduler(),
            watcher: FakeDirectoryWatcher()
        )
        filtered.start()
        filtered.waitForIdle()
        pumpUntil { filtered.scanCount == 1 }
        XCTAssertEqual(store.totalTokens(), 150 + 50, "被替换或取消的 guarded attempt 必须直接移除而非负扣减正常桶")
        XCTAssertFalse(store.seenKeys.contains("xsrc:resp:resp-old"))
        XCTAssertFalse(store.seenKeys.contains("xsrc:resp:resp-cancel"))
        XCTAssertTrue(store.seenKeys.contains("xsrc:resp:resp-new"))
        filtered.stop()
    }

    // MARK: - 工具

    private func pumpUntil(timeout: TimeInterval = 3, _ condition: @escaping () -> Bool) {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertTrue(condition(), "pumpUntil timed out")
    }

    private func sessionURL(project: String, session: String) throws -> URL {
        let directory = sessionsDir
            .appendingPathComponent(project, isDirectory: true)
            .appendingPathComponent(session, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    @discardableResult
    private func writeSessionLog(
        project: String,
        session: String,
        fileName: String,
        content: String
    ) throws -> URL {
        let directory = try sessionURL(project: project, session: session)
        let url = directory.appendingPathComponent(fileName)
        try Data(content.utf8).write(to: url)
        return url
    }

    private func sessionHeaderLine(
        sessionID: String,
        seedLength: Int? = nil,
        isSeeded: Bool? = nil
    ) -> String {
        var fields: [String] = [
            "\"type\":\"session\"",
            "\"id\":\"\(sessionID)\"",
            "\"createdAt\":1792205211000",
            "\"cwd\":\"/tmp/proj\"",
        ]
        if let seedLength { fields.append("\"seedLength\":\(seedLength)") }
        if let isSeeded { fields.append("\"isSeeded\":\(isSeeded)") }
        return "{" + fields.joined(separator: ",") + "}"
    }

    private func userLine(turn: Int, seq: Int, time: Int) -> String {
        "{\"type\":\"user/message\",\"seq\":\(seq),\"time\":\(time),\"data\":{\"turn\":\(turn)}}"
    }

    private func assistantLine(
        id: String,
        turn: Int,
        seq: Int,
        time: Int,
        input: Int,
        output: Int,
        model: String = "deepseek-v4.1-flash"
    ) -> String {
        """
        {"type":"assistant/message","seq":\(seq),"time":\(time),"data":{"turn":\(turn),"step":1,        "message":{"id":"\(id)","source":{"provider":"deepseek-account","model":"\(model)"}},        "usage":{"inputTokens":\(input),"outputTokens":\(output),"cacheReadTokens":0}}}
        """
    }

    /// libzstd 压缩一个独立 frame（模拟 DSH 每次 flush 追加一帧）。
    private func zstdFrame(_ text: String) -> Data {
        let input = Data(text.utf8)
        let bound = ZSTD_compressBound(input.count)
        var output = [UInt8](repeating: 0, count: bound)
        let written: Int = input.withUnsafeBytes { source in
            output.withUnsafeMutableBytes { destination in
                Int(ZSTD_compress(
                    destination.baseAddress,
                    destination.count,
                    source.baseAddress,
                    source.count,
                    3
                ))
            }
        }
        guard ZSTD_isError(written) == 0, written > 0 else {
            XCTFail("zstd compress failed")
            return Data()
        }
        return Data(output[0..<written])
    }
}
