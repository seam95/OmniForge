import Foundation
import libzstd
import XCTest
@testable import OmniForge

/// Codex 用量采集器：rollout JSONL 回填/增量/截断重读去重、cached 减法、model 归桶、首尾通知。
final class CodexUsageCollectorTests: XCTestCase {
    private var codexHome: URL!
    private var sessionsDir: URL!
    private var archivedDir: URL!
    private var store: FakeUsageStore!
    private var watcher: FakeDirectoryWatcher!
    private var scheduler: FakeRepeatingScheduler!
    private var collector: CodexUsageCollector!
    private var backfillStates: [Bool] = []
    private var usageChanges = 0

    override func setUpWithError() throws {
        codexHome = FileManager.default.temporaryDirectory
            .appendingPathComponent("CodexUsageCollectorTests_\(UUID().uuidString)", isDirectory: true)
        sessionsDir = codexHome.appendingPathComponent("sessions", isDirectory: true)
        archivedDir = codexHome.appendingPathComponent("archived_sessions", isDirectory: true)
        try FileManager.default.createDirectory(at: sessionsDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: archivedDir, withIntermediateDirectories: true)
        store = FakeUsageStore()
        watcher = FakeDirectoryWatcher()
        scheduler = FakeRepeatingScheduler()
        collector = CodexUsageCollector(
            store: store,
            sessionsDirectory: sessionsDir,
            archivedDirectory: archivedDir,
            scheduler: scheduler,
            watcher: watcher
        )
        backfillStates = []
        usageChanges = 0
        collector.onBackfillStateChange = { [weak self] value in
            self?.backfillStates.append(value)
        }
        collector.onUsageDidChange = { [weak self] _ in
            self?.usageChanges += 1
        }
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: codexHome)
    }

    // MARK: - 工具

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

    private func appendText(_ contents: String, to url: URL) throws {
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(Data(contents.utf8))
        try handle.close()
    }

    private func writeRollout(
        _ base: URL,
        name: String = "rollout-2026-08-22-11111111-2222-3333-4444-555555555555.jsonl",
        contents: String
    ) throws -> URL {
        let url = base.appendingPathComponent(name)
        try Data(contents.utf8).write(to: url)
        return url
    }

    private func readLines(_ lines: [String]) -> String {
        lines.joined(separator: "\n") + "\n"
    }

    private func sessionMetaLine(
        id: String = "11111111-2222-3333-4444-555555555555",
        provider: String = "openai"
    ) -> String {
        """
        {"type":"session_meta","timestamp":"2026-08-22T01:30:00Z","payload":{"id":"\(id)","cwd":"/work","cli_version":"1.0","model_provider":"\(provider)"}}
        """
    }

    private func turnContextLine(model: String) -> String {
        """
        {"type":"turn_context","timestamp":"2026-08-22T01:31:00Z","payload":{"cwd":"/work","model":"\(model)"}}
        """
    }

    private func tokenCountLine(
        last: [String: Int]?,
        total: [String: Int],
        timestamp: String = "2026-08-22T01:50:04Z",
        rateLimits: [String: Any]? = nil
    ) -> String {
        let info: [String: Any] = (last.map { ["last_token_usage": $0] } ?? [:])
            .merging(["total_token_usage": total]) { _, new in new }
        var payload: [String: Any] = [
            "type": "token_count",
            "info": info,
        ]
        if let rateLimits {
            payload["rate_limits"] = rateLimits
        }
        let json = try! JSONSerialization.data(withJSONObject: [
            "type": "event_msg",
            "timestamp": timestamp,
            "payload": payload as [String: Any],
        ])
        return String(decoding: json, as: UTF8.self)
    }

    /// token_count 事件携带的服务端限额快照（官方 CLI 随响应写入会话日志）。
    /// 重置时间默认取未来一小时：回退侧会丢弃已过重置时间的窗口。
    private func rateLimits(
        usedPercent: Double,
        resetsAt: Double = Date().addingTimeInterval(3600).timeIntervalSince1970
    ) -> [String: Any] {
        [
            "plan_type": "plus",
            "primary": ["used_percent": usedPercent, "window_minutes": 300, "resets_at": resetsAt],
        ]
    }

    private func usageDict(input: Int = 0, cached: Int = 0, creation: Int? = nil, output: Int = 0, total: Int) -> [String: Int] {
        var dict: [String: Int] = [
            "input_tokens": input, "cached_input_tokens": cached,
            "output_tokens": output, "total_tokens": total,
        ]
        if let creation { dict["cache_creation_input_tokens"] = creation }
        return dict
    }

    // MARK: - 限额快照（token_count 事件的 rate_limits；主动请求失败时的本地兜底）

    func test_scan_submitsNewestRateLimitSnapshotOncePerCycle() throws {
        var submitted: [ProviderUsageLimits] = []
        collector.rateLimitSink = { submitted.append($0) }
        // 文件按路径排序扫描：最新快照在先扫描的文件里，后扫描的是更旧的快照。
        try writeRollout(sessionsDir, name: "rollout-2026-08-22-aaaaaaaa-2222-3333-4444-555555555555.jsonl", contents: readLines([
            tokenCountLine(last: usageDict(input: 10, total: 10), total: usageDict(input: 10, total: 10), timestamp: "2026-08-22T02:30:00Z", rateLimits: rateLimits(usedPercent: 70)),
        ]))
        try writeRollout(sessionsDir, name: "rollout-2026-08-22-bbbbbbbb-2222-3333-4444-555555555555.jsonl", contents: readLines([
            tokenCountLine(last: usageDict(input: 10, total: 10), total: usageDict(input: 10, total: 10), timestamp: "2026-08-22T01:50:04Z", rateLimits: rateLimits(usedPercent: 10)),
            tokenCountLine(last: usageDict(input: 10, total: 10), total: usageDict(input: 20, total: 20), timestamp: "2026-08-22T02:10:00Z", rateLimits: rateLimits(usedPercent: 40)),
        ]))
        collector.start()
        collector.waitForIdle()
        pumpUntil { self.collector.scanCount == 1 && self.usageChanges == 1 }

        XCTAssertEqual(submitted.count, 1, "每轮扫描只提交一次")
        XCTAssertEqual(submitted.first?.provider, .codex)
        XCTAssertEqual(submitted.first?.windows[.session]?.usedPercent, 70, "取采集时间最新的快照，与扫描顺序无关")
        XCTAssertEqual(submitted.first?.capturedAt, ISO8601DateFormatter().date(from: "2026-08-22T02:30:00Z"))
        XCTAssertEqual(submitted.first?.planLabel, "Plus")
    }

    func test_incrementalScan_submitsSnapshotFromNewBytesOnly() throws {
        var submitted: [ProviderUsageLimits] = []
        collector.rateLimitSink = { submitted.append($0) }
        let file = try writeRollout(sessionsDir, contents: readLines([
            tokenCountLine(last: usageDict(input: 10, total: 10), total: usageDict(input: 10, total: 10), timestamp: "2026-08-22T01:50:04Z", rateLimits: rateLimits(usedPercent: 10)),
        ]))
        collector.start()
        collector.waitForIdle()
        pumpUntil { self.collector.scanCount == 1 }
        XCTAssertEqual(submitted.map { $0.windows[.session]?.usedPercent }, [10])

        try appendText(readLines([
            tokenCountLine(last: usageDict(input: 5, total: 5), total: usageDict(input: 15, total: 15), timestamp: "2026-08-22T01:56:00Z", rateLimits: rateLimits(usedPercent: 25)),
        ]), to: file)
        watcher.simulateChange()
        collector.waitForIdle()
        pumpUntil { self.collector.scanCount == 2 }

        XCTAssertEqual(submitted.map { $0.windows[.session]?.usedPercent }, [10, 25], "增量扫描只提交新增字节里的快照")
    }

    func test_scan_withoutRateLimitsOrWithoutSink_isNoOp() throws {
        collector.rateLimitSink = nil
        try writeRollout(sessionsDir, contents: readLines([
            tokenCountLine(last: usageDict(input: 10, total: 10), total: usageDict(input: 10, total: 10)),
        ]))
        collector.start()
        collector.waitForIdle()
        pumpUntil { self.collector.scanCount == 1 }
        XCTAssertEqual(store.totalTokens(), 10, "未设置出口时用量统计照常")

        var submitted: [ProviderUsageLimits] = []
        collector.rateLimitSink = { submitted.append($0) }
        watcher.simulateChange()
        collector.waitForIdle()
        pumpUntil { self.collector.scanCount == 2 }
        XCTAssertTrue(submitted.isEmpty, "会话里没有快照 → 不提交")
    }

    func test_scan_extractsSnapshotFromTokenCountEventWithoutInfo() throws {
        // 官方事件类型里 info 是可选项（TokenCountEvent.info: Option）：被限流等场景可能只带限额、不带用量。
        var submitted: [ProviderUsageLimits] = []
        collector.rateLimitSink = { submitted.append($0) }
        let resetsAt = Int(Date().addingTimeInterval(3600).timeIntervalSince1970)
        try writeRollout(sessionsDir, contents: readLines([
            "{\"type\":\"event_msg\",\"timestamp\":\"2026-08-22T01:50:04Z\",\"payload\":{\"type\":\"token_count\",\"info\":null,"
                + "\"rate_limits\":{\"plan_type\":\"plus\",\"primary\":{\"used_percent\":91,\"window_minutes\":300,\"resets_at\":\(resetsAt)}}}}",
        ]))
        collector.start()
        collector.waitForIdle()
        pumpUntil { self.collector.scanCount == 1 }

        XCTAssertEqual(submitted.count, 1, "无用量信息的事件也要提交限额快照")
        XCTAssertEqual(submitted.first?.windows[.session]?.usedPercent, 91)
        XCTAssertEqual(store.totalTokens(), 0, "没有用量信息时不产生计数")
    }

    func test_scan_malformedRateLimits_stillCountsTokenUsage() throws {
        // 限额字段结构异常时只丢弃快照，同一行的用量必须照常入桶（用量页签不能因此偏少）。
        collector.rateLimitSink = { _ in }
        try writeRollout(sessionsDir, contents: readLines([
            "{\"type\":\"event_msg\",\"timestamp\":\"2026-08-22T01:50:04Z\",\"payload\":{\"type\":\"token_count\","
                + "\"info\":{\"last_token_usage\":{\"input_tokens\":10,\"total_tokens\":10},\"total_token_usage\":{\"input_tokens\":10,\"total_tokens\":10}},"
                + "\"rate_limits\":{\"primary\":{\"used_percent\":\"62.0\"}}}}",
        ]))
        collector.start()
        collector.waitForIdle()
        pumpUntil { self.collector.scanCount == 1 }

        XCTAssertEqual(store.totalTokens(), 10, "限额字段变样不影响用量统计")
    }

    // MARK: - 端到端：采集器提交的快照经真实限额缓存，成为主动请求失败时的回退

    func test_submittedSnapshot_servesAsFallbackWhenLimitsFetchFails() throws {
        let limitsRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("CodexUsageCollectorLimitsCache_\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: limitsRoot) }
        let cache = TokenUsageLimitsCache(applicationSupportRoot: limitsRoot)
        let codexCollector = CodexUsageCollector(
            store: store,
            sessionsDirectory: sessionsDir,
            archivedDirectory: archivedDir,
            scheduler: scheduler,
            watcher: watcher
        )
        // 与 FeatureFactory 相同的接线。
        codexCollector.rateLimitSink = { [cache] in cache.storeLocalSnapshot($0) }
        try writeRollout(sessionsDir, contents: readLines([
            tokenCountLine(
                last: usageDict(input: 10, total: 10),
                total: usageDict(input: 10, total: 10),
                timestamp: "2026-08-22T01:50:04Z",
                rateLimits: rateLimits(usedPercent: 33)
            ),
        ]))
        codexCollector.start()
        codexCollector.waitForIdle()
        pumpUntil { codexCollector.scanCount == 1 }

        // 主动请求失败（如 chatgpt.com 不可达）→ 回退应拿到会话里的快照，而不是纯错误态。
        let failing = StubLimitsFetcher(provider: .codex, results: [.failure(LimitError.network("timed out"))])
        let fetcher = LimitsCachingFetcher(inner: failing, cache: cache)
        let fetched = expectation(description: "fetch")
        Task {
            let result = try? await fetcher.fetchLimits(force: true)
            XCTAssertEqual(result?.windows[.session]?.usedPercent, 33, "回退使用会话日志里的服务端快照")
            XCTAssertEqual(result?.issue, .network("timed out"), "错误行保留")
            XCTAssertEqual(result?.stale, true)
            fetched.fulfill()
        }
        wait(for: [fetched], timeout: 2)
    }

    // MARK: - 回填

    func test_start_backfillsAndBucketsByModel() throws {
        let file = try writeRollout(sessionsDir, contents: readLines([
            sessionMetaLine(),
            turnContextLine(model: "gpt-5-codex"),
            tokenCountLine(last: usageDict(input: 30, cached: 5, output: 5, total: 40), total: usageDict(input: 30, cached: 5, output: 5, total: 40)),
            tokenCountLine(last: usageDict(input: 20, output: 2, total: 22), total: usageDict(input: 50, cached: 5, output: 7, total: 62), timestamp: "2026-08-22T01:55:00Z"),
        ]))
        collector.start()
        XCTAssertEqual(collector.scanCount, 0, "start 立即返回，回填后台执行")
        collector.waitForIdle()
        pumpUntil { self.collector.scanCount == 1 && self.backfillStates.count == 2 }

        XCTAssertEqual(backfillStates, [true, false], "首次扫描经历回填中 → 完成")
        XCTAssertEqual(usageChanges, 1)
        XCTAssertEqual(store.totalTokens(), 57, "两条 last 事件（25+5+5=35 与 22）含缓存合计 57")
        let bucket = store.bucketsByKey.first { $0.value.key.model == "gpt-5-codex" }?.value
        XCTAssertEqual(bucket?.usage.inputTokens, 25 + 20, "i1 = max(0, 30-5) = 25；i2 = 20")
        XCTAssertEqual(bucket?.usage.cachedInputTokens, 5)
        XCTAssertEqual(bucket?.usage.totalTokens, 57)

        let stored = store.cursors[file.standardizedFileURL.path]
        XCTAssertNotNil(stored)
        XCTAssertEqual(stored?.offset, UInt64(readLines([
            sessionMetaLine(),
            turnContextLine(model: "gpt-5-codex"),
            tokenCountLine(last: usageDict(input: 30, cached: 5, output: 5, total: 40), total: usageDict(input: 30, cached: 5, output: 5, total: 40)),
            tokenCountLine(last: usageDict(input: 20, output: 2, total: 22), total: usageDict(input: 50, cached: 5, output: 7, total: 62), timestamp: "2026-08-22T01:55:00Z"),
        ]).utf8.count), "游标停在文件末尾（只读新增）")
        XCTAssertEqual(store.seenKeys.count, 3, "两条 token_count 事件 + 1 个会话 marker")
        XCTAssertEqual(watcher.watchedURL, sessionsDir)
        XCTAssertTrue(watcher.isWatching)
        XCTAssertEqual(scheduler.lastInterval, CodexUsageCollector.defaultScanInterval, "5 分钟兜底")
    }

    func test_backfill_streamStartWithoutLastCountsCumulativeTotal() throws {
        // 整读起点无 last 的事件：累计值即首次增量（参考 consumeUsageDelta 兜底）。
        try writeRollout(sessionsDir, contents: readLines([
            sessionMetaLine(),
            tokenCountLine(last: nil, total: usageDict(input: 60, cached: 10, output: 5, total: 75)),
        ]))
        collector.start()
        collector.waitForIdle()
        pumpUntil { self.collector.scanCount == 1 }
        XCTAssertEqual(store.totalTokens(), 65, "cached 减法后正交含缓存：input 50 + cached 10 + output 5 = 65")
    }

    // MARK: - 增量 / 去重 / 截断

    func test_rescan_readsOnlyNewBytes() throws {
        let contents1 = readLines([
            sessionMetaLine(),
            turnContextLine(model: "gpt-5-codex"),
            tokenCountLine(last: usageDict(input: 100, total: 100), total: usageDict(input: 100, total: 100)),
        ])
        let file = try writeRollout(sessionsDir, contents: contents1)
        collector.start()
        collector.waitForIdle()
        pumpUntil { self.collector.scanCount == 1 }
        XCTAssertEqual(store.totalTokens(), 100)

        try appendText(readLines([
            tokenCountLine(last: usageDict(input: 40, total: 40), total: usageDict(input: 140, total: 140), timestamp: "2026-08-22T01:56:00Z"),
        ]), to: file)
        watcher.simulateChange()
        collector.waitForIdle()
        pumpUntil { self.collector.scanCount == 2 }

        XCTAssertEqual(store.totalTokens(), 140, "增量只读新增尾部")
        XCTAssertEqual(store.cursors[file.standardizedFileURL.path]?.offset,
                       UInt64(contents1.utf8.count + readLines([
                           tokenCountLine(last: usageDict(input: 40, total: 40), total: usageDict(input: 140, total: 140), timestamp: "2026-08-22T01:56:00Z"),
                       ]).utf8.count))
    }

    func test_missingCursor_rescansFromZeroWithoutDoubleCount() throws {
        try writeRollout(sessionsDir, contents: readLines([
            sessionMetaLine(),
            tokenCountLine(last: usageDict(input: 100, total: 100), total: usageDict(input: 100, total: 100)),
            tokenCountLine(last: usageDict(input: 40, total: 40), total: usageDict(input: 140, total: 140), timestamp: "2026-08-22T01:56:00Z"),
        ]))
        collector.start()
        collector.waitForIdle()
        pumpUntil { self.collector.scanCount == 1 }
        XCTAssertEqual(store.totalTokens(), 140)

        store.cursors.removeAll()
        watcher.simulateChange()
        collector.waitForIdle()
        pumpUntil { self.collector.scanCount == 2 }
        XCTAssertEqual(store.totalTokens(), 140, "游标丢失重读被已见 key 去重")
    }

    func test_truncatedFile_resetsOffsetAndDeduplicates() throws {
        let contents = readLines([
            sessionMetaLine(),
            tokenCountLine(last: usageDict(input: 500, total: 500), total: usageDict(input: 500, total: 500)),
        ])
        let file = try writeRollout(sessionsDir, contents: contents)
        collector.start()
        collector.waitForIdle()
        pumpUntil { self.collector.scanCount == 1 }
        XCTAssertEqual(store.totalTokens(), 500)

        // 截断重写（内容更短且换代）：offset > size → 归零重读；去重 key 防重复计费。
        try Data("x".utf8).write(to: file)
        watcher.simulateChange()
        collector.waitForIdle()
        pumpUntil { self.collector.scanCount == 2 }
        XCTAssertEqual(store.totalTokens(), 500, "截断重读不重复计费")
        XCTAssertEqual(store.cursors[file.standardizedFileURL.path]?.offset, 0, "残行无完整行 → 游标回到 0（未消费字节）")
    }

    func test_cachedSubtraction_preventsDoubleCount() throws {
        let gpt = try writeRollout(sessionsDir, name: "rollout-2026-08-22-22222222-2222-3333-4444-555555555555.jsonl", contents: readLines([
            sessionMetaLine(id: "22222222-2222-3333-4444-555555555555"),
            turnContextLine(model: "gpt-5.2-codex"),
            tokenCountLine(last: usageDict(input: 100, cached: 80, output: 10, total: 110), total: usageDict(input: 100, cached: 80, output: 10, total: 110)),
        ]))
        collector.start()
        collector.waitForIdle()
        pumpUntil { self.collector.scanCount == 1 }
        let bucket = try XCTUnwrap(store.bucketsByKey.first { $0.value.key.model == "gpt-5.2-codex" }?.value)
        XCTAssertEqual(bucket.usage.inputTokens, 20, "input = max(0, 100-80)")
        XCTAssertEqual(bucket.usage.cachedInputTokens, 80)
        XCTAssertEqual(bucket.usage.totalTokens, 110, "20 + 80 + 0 + 10，含缓存总量不重复计入")
        XCTAssertEqual(store.totalTokens(), 110)
        XCTAssertEqual(store.seenKeys.count, 2, "1 条事件 + 1 个会话 marker")
        XCTAssertNotNil(store.cursors[gpt.standardizedFileURL.path])
    }

    func test_incrementalTailWithoutLast_isSkipped() throws {
        try writeRollout(sessionsDir, contents: readLines([
            sessionMetaLine(),
            tokenCountLine(last: usageDict(input: 100, total: 100), total: usageDict(input: 100, total: 100)),
        ]))
        collector.start()
        collector.waitForIdle()
        pumpUntil { self.collector.scanCount == 1 }
        XCTAssertEqual(store.totalTokens(), 100)

        // 增量尾部出现「无 last」事件：无法确定差值 → 保守跳过，绝不把累计值当增量。
        let tail = tokenCountLine(last: nil, total: usageDict(input: 130, total: 130), timestamp: "2026-08-22T01:57:00Z")
        try appendText(readLines([tail]), to: sessionsDir.appendingPathComponent("rollout-2026-08-22-11111111-2222-3333-4444-555555555555.jsonl"))
        watcher.simulateChange()
        collector.waitForIdle()
        pumpUntil { self.collector.scanCount == 2 }
        XCTAssertEqual(store.totalTokens(), 100, "无 last 且无本文件上一轮累计 → 跳过")
    }

    // MARK: - 文件枚举与跨备份去重

    func test_archivedDuplicate_countedOnce() throws {
        let contents = readLines([
            sessionMetaLine(),
            tokenCountLine(last: usageDict(input: 200, total: 200), total: usageDict(input: 200, total: 200)),
        ])
        try writeRollout(sessionsDir, contents: contents)
        try writeRollout(archivedDir, contents: contents)
        collector.start()
        collector.waitForIdle()
        pumpUntil { self.collector.scanCount == 1 }
        XCTAssertEqual(store.totalTokens(), 200, "session 与 archived 同流事件只计一次（跨文件去重）")
        XCTAssertEqual(store.seenKeys.count, 2, "1 条事件 + 1 个会话 marker")
    }

    func test_scan_ignoresNonRolloutJsonl_andBadLines() throws {
        // 无关 jsonl（如 conversations.jsonl / notes.jsonl）不在采集范围；坏行跳过。
        let noise = sessionsDir.appendingPathComponent("conversations.jsonl")
        try Data(readLines([
            sessionMetaLine(),
            tokenCountLine(last: usageDict(input: 999, total: 999), total: usageDict(input: 999, total: 999)),
        ]).utf8).write(to: noise)
        let rollout = try writeRollout(sessionsDir, contents: readLines([
            sessionMetaLine(),
            "{broken json\n",
            tokenCountLine(last: usageDict(input: 12, total: 12), total: usageDict(input: 12, total: 12)),
        ]))
        collector.start()
        collector.waitForIdle()
        pumpUntil { self.collector.scanCount == 1 }
        XCTAssertEqual(store.totalTokens(), 12, "非 rollout 文件不解析；坏行跳过")
        XCTAssertNil(store.cursors[noise.standardizedFileURL.path], "无关文件无游标")
        XCTAssertNotNil(store.cursors[rollout.standardizedFileURL.path])
    }

    func test_modelFallsBackToSessionMetaProvider() throws {
        // 无 turn_context 时按 session_meta.model_provider 归桶（参考 parseCodexRolloutFile）。
        try writeRollout(sessionsDir, contents: readLines([
            sessionMetaLine(provider: "openai"),
            tokenCountLine(last: usageDict(input: 30, total: 30), total: usageDict(input: 30, total: 30)),
        ]))
        collector.start()
        collector.waitForIdle()
        pumpUntil { self.collector.scanCount == 1 }
        let bucket = store.bucketsByKey.first { $0.value.key.provider == .codex }?.value
        XCTAssertEqual(bucket?.key.model, "openai")
        XCTAssertEqual(bucket?.usage.totalTokens, 30)
    }

    func test_incrementalScan_preservesModelAcrossScans() throws {
        // turn_context / session_meta 在文件头部：增量扫描只读游标之后的新行
        // （token_count 不带模型名），模型状态必须经游标跨扫描恢复，否则新增
        // 增量整段落入 unknown 桶。
        let contents1 = readLines([
            sessionMetaLine(),
            turnContextLine(model: "gpt-5-codex"),
            tokenCountLine(last: usageDict(input: 100, total: 100), total: usageDict(input: 100, total: 100)),
        ])
        let file = try writeRollout(sessionsDir, contents: contents1)
        collector.start()
        collector.waitForIdle()
        pumpUntil { self.collector.scanCount == 1 }
        XCTAssertEqual(store.cursors[file.standardizedFileURL.path]?.model, "gpt-5-codex", "扫描结束把 currentModel 持久化进游标")

        // 追加的新增段只有 token_count（无 turn_context / session_meta）。
        try appendText(readLines([
            tokenCountLine(last: usageDict(input: 40, total: 40), total: usageDict(input: 140, total: 140), timestamp: "2026-08-22T01:56:00Z"),
        ]), to: file)
        watcher.simulateChange()
        collector.waitForIdle()
        pumpUntil { self.collector.scanCount == 2 }

        let models = Set(store.bucketsByKey.filter { $0.key.provider == .codex }.map(\.key.model))
        XCTAssertEqual(models, ["gpt-5-codex"], "增量段沿用游标恢复的模型，不产生 unknown 桶")
        XCTAssertEqual(store.totalTokens(), 140)
        XCTAssertEqual(store.cursors[file.standardizedFileURL.path]?.model, "gpt-5-codex")
    }

    func test_incrementalScan_preservesFallbackProviderModel() throws {
        // 无 turn_context 的会话以 session_meta.model_provider 兜底：该终态同样
        // 经游标恢复，增量段不回退 unknown。
        let contents1 = readLines([
            sessionMetaLine(provider: "openai"),
            tokenCountLine(last: usageDict(input: 50, total: 50), total: usageDict(input: 50, total: 50)),
        ])
        let file = try writeRollout(sessionsDir, contents: contents1)
        collector.start()
        collector.waitForIdle()
        pumpUntil { self.collector.scanCount == 1 }
        XCTAssertEqual(store.cursors[file.standardizedFileURL.path]?.model, "openai")

        try appendText(readLines([
            tokenCountLine(last: usageDict(input: 20, total: 20), total: usageDict(input: 70, total: 70), timestamp: "2026-08-22T01:56:00Z"),
        ]), to: file)
        watcher.simulateChange()
        collector.waitForIdle()
        pumpUntil { self.collector.scanCount == 2 }

        let models = Set(store.bucketsByKey.filter { $0.key.provider == .codex }.map(\.key.model))
        XCTAssertEqual(models, ["openai"], "兜底 provider 终态跨扫描保持")
        XCTAssertEqual(store.totalTokens(), 70)
    }

    func test_start_inUnitTestProcess_doesNotScanRealUserDirectory() throws {
        // 生产接线（FeatureRuntime bootstrap / AppState）会以默认目录构造并启动采集器；
        // 测试进程不得扫描用户正在写入的 ~/.codex（与真实应用争用 GRDB → 游标写入
        // 失败回调、反复全量重扫）。注入目录的测试不受此限制。
        let realCollector = CodexUsageCollector(store: store)
        realCollector.start()
        realCollector.waitForIdle()
        XCTAssertEqual(realCollector.scanCount, 0, "测试进程下默认目录采集器不启动扫描")
        XCTAssertNil(store.cursors.first, "不写入任何游标")
        realCollector.stop()
    }

    func test_zstRollout_isDecodedAndSkippedByFileSignature() throws {
        let sessionID = "33333333-2222-3333-4444-555555555555"
        let text = readLines([
            sessionMetaLine(id: sessionID),
            turnContextLine(model: "gpt-5.2-codex"),
            tokenCountLine(
                last: usageDict(input: 100, cached: 80, output: 10, total: 110),
                total: usageDict(input: 100, cached: 80, output: 10, total: 110)
            ),
        ])
        let zstURL = archivedDir.appendingPathComponent("rollout-2026-08-22-\(sessionID).jsonl.zst")
        try zstdCompress(text).write(to: zstURL)

        collector.start()
        collector.waitForIdle()
        pumpUntil { self.collector.scanCount == 1 }

        XCTAssertEqual(store.totalTokens(), 110, "zst 归档正确解压并按含缓存总量入桶")
        XCTAssertEqual(store.totalConversations(), 1)
        XCTAssertNotNil(store.loadFileSignatures(provider: .codex)[zstURL.standardizedFileURL.path])

        // 清空 seenKeys 后重扫：若未走指纹短路会再次计入导致翻倍。
        store.seenKeys.removeAll()
        watcher.simulateChange()
        collector.waitForIdle()
        pumpUntil { self.collector.scanCount == 2 }
        XCTAssertEqual(store.totalTokens(), 110, "未变更的 zst 命中指纹短路，不重复解压入桶")
    }

    func test_skipMagpieProxied_skipsTokenButKeepsRateLimitSnapshot() throws {
        let sessionID = "44444444-2222-3333-4444-555555555555"
        store.seenKeys.insert("xsrc:codex-session:\(sessionID)")
        try writeRollout(
            sessionsDir,
            name: "rollout-2026-08-22-\(sessionID).jsonl",
            contents: readLines([
                sessionMetaLine(id: sessionID, provider: "openai"),
                turnContextLine(model: "gpt-5-codex"),
                tokenCountLine(
                    last: usageDict(input: 100, cached: 50, output: 20, total: 120),
                    total: usageDict(input: 100, cached: 50, output: 20, total: 120),
                    rateLimits: rateLimits(usedPercent: 55)
                ),
            ])
        )
        var submitted: [ProviderUsageLimits] = []
        let filtered = CodexUsageCollector(
            store: store,
            sessionsDirectory: sessionsDir,
            archivedDirectory: archivedDir,
            skipMagpieProxied: true,
            scheduler: FakeRepeatingScheduler(),
            watcher: FakeDirectoryWatcher()
        )
        filtered.rateLimitSink = { submitted.append($0) }
        filtered.start()
        filtered.waitForIdle()
        pumpUntil { filtered.scanCount == 1 }

        XCTAssertEqual(store.totalTokens(), 0, "命中 xsrc:codex-session 时跳过 token 入桶")
        XCTAssertEqual(submitted.first?.windows[.session]?.usedPercent, 55, "限额快照仍保留")
        filtered.stop()
    }

    func test_incrementalScan_preservesMagpieUpstreamProvider() throws {
        let sessionID = "55555555-2222-3333-4444-555555555555"
        let contents1 = readLines([
            sessionMetaLine(id: sessionID, provider: "magpie-codex"),
            turnContextLine(model: "gpt-5-codex"),
            tokenCountLine(
                last: usageDict(input: 100, output: 10, total: 110),
                total: usageDict(input: 100, output: 10, total: 110)
            ),
        ])
        let file = try writeRollout(
            sessionsDir,
            name: "rollout-2026-08-22-\(sessionID).jsonl",
            contents: contents1
        )
        let filtered = CodexUsageCollector(
            store: store,
            sessionsDirectory: sessionsDir,
            archivedDirectory: archivedDir,
            skipMagpieProxied: true,
            scheduler: FakeRepeatingScheduler(),
            watcher: FakeDirectoryWatcher()
        )
        let watcher2 = FakeDirectoryWatcher()
        filtered.stop()
        let filteredWithWatcher = CodexUsageCollector(
            store: store,
            sessionsDirectory: sessionsDir,
            archivedDirectory: archivedDir,
            skipMagpieProxied: true,
            scheduler: FakeRepeatingScheduler(),
            watcher: watcher2
        )
        filteredWithWatcher.start()
        filteredWithWatcher.waitForIdle()
        pumpUntil { filteredWithWatcher.scanCount == 1 }
        XCTAssertEqual(store.totalTokens(), 0)
        XCTAssertEqual(store.cursors[file.standardizedFileURL.path]?.upstreamProvider, "magpie-codex")

        try appendText(readLines([
            tokenCountLine(
                last: usageDict(input: 40, output: 5, total: 45),
                total: usageDict(input: 140, output: 15, total: 155),
                timestamp: "2026-08-22T01:56:00Z"
            ),
        ]), to: file)
        watcher2.simulateChange()
        filteredWithWatcher.waitForIdle()
        pumpUntil { filteredWithWatcher.scanCount == 2 }
        XCTAssertEqual(store.totalTokens(), 0, "增量续读必须保留 magpie-codex 上游 provider 并继续跳过")
        filteredWithWatcher.stop()
    }

    func test_truncatedRewriteToDirectSession_clearsOldMagpieUpstreamProvider() throws {
        let sessionID = "66666666-2222-3333-4444-555555555555"
        let padding = String(repeating: " ", count: 200)
        let contents1 = readLines([
            sessionMetaLine(id: sessionID, provider: "magpie-codex") + padding,
            turnContextLine(model: "gpt-5-codex"),
            tokenCountLine(
                last: usageDict(input: 100, output: 10, total: 110),
                total: usageDict(input: 100, output: 10, total: 110)
            ),
        ])
        let watcher2 = FakeDirectoryWatcher()
        let filtered = CodexUsageCollector(
            store: store,
            sessionsDirectory: sessionsDir,
            archivedDirectory: archivedDir,
            skipMagpieProxied: true,
            scheduler: FakeRepeatingScheduler(),
            watcher: watcher2
        )
        let file = try writeRollout(
            sessionsDir,
            name: "rollout-2026-08-22-\(sessionID).jsonl",
            contents: contents1
        )
        filtered.start()
        filtered.waitForIdle()
        pumpUntil { filtered.scanCount == 1 }
        XCTAssertEqual(store.totalTokens(), 0)
        XCTAssertEqual(store.cursors[file.standardizedFileURL.path]?.upstreamProvider, "magpie-codex")

        // 同路径截断重写为更短的直连会话（无 session_meta），不得残留旧 magpie-codex。
        let contents2 = readLines([
            turnContextLine(model: "gpt-5-codex"),
            tokenCountLine(
                last: usageDict(input: 30, output: 5, total: 35),
                total: usageDict(input: 30, output: 5, total: 35),
                timestamp: "2026-08-22T01:58:00Z"
            ),
        ])
        XCTAssertLessThan(contents2.utf8.count, contents1.utf8.count)
        try Data(contents2.utf8).write(to: file)
        watcher2.simulateChange()
        filtered.waitForIdle()
        pumpUntil { filtered.scanCount == 2 }
        XCTAssertEqual(store.totalTokens(), 35, "截断重读必须清空旧 upstreamProvider，直连记录正常入账")
        XCTAssertNil(store.cursors[file.standardizedFileURL.path]?.upstreamProvider)
        filtered.stop()
    }

    func test_zstRollout_toleratesInvalidUTF8AndRecordsSignatureForEmptyArchive() throws {
        let sessionID = "77777777-2222-3333-4444-555555555555"
        let validLine = readLines([
            sessionMetaLine(id: sessionID),
            turnContextLine(model: "gpt-5.2-codex"),
            tokenCountLine(
                last: usageDict(input: 60, output: 10, total: 70),
                total: usageDict(input: 60, output: 10, total: 70)
            ),
        ])
        var rawBytes = Data([0xFF, 0xFE, UInt8(ascii: "\n")])
        rawBytes.append(Data(validLine.utf8))
        let zstURL = archivedDir.appendingPathComponent("rollout-2026-08-22-\(sessionID).jsonl.zst")
        try zstdCompress(rawBytes).write(to: zstURL)

        let emptyZstURL = archivedDir.appendingPathComponent("rollout-2026-08-22-empty.jsonl.zst")
        try zstdCompress(Data()).write(to: emptyZstURL)

        collector.start()
        collector.waitForIdle()
        pumpUntil { self.collector.scanCount == 1 }

        XCTAssertEqual(store.totalTokens(), 70, "含非法 UTF-8 字节的 zst 归档仍可容错解码有效行")
        XCTAssertNotNil(store.loadFileSignatures(provider: .codex)[emptyZstURL.standardizedFileURL.path], "合法空 zst 应记录指纹避免重复解压")
    }

    private func zstdCompress(_ text: String) -> Data {
        zstdCompress(Data(text.utf8))
    }

    private func zstdCompress(_ input: Data) -> Data {
        let bound = ZSTD_compressBound(input.count)
        var output = [UInt8](repeating: 0, count: bound)
        let written: Int = input.withUnsafeBytes { source in
            output.withUnsafeMutableBytes { destination in
                Int(ZSTD_compress(destination.baseAddress, destination.count, source.baseAddress, source.count, 3))
            }
        }
        guard ZSTD_isError(written) == 0, written > 0 else {
            XCTFail("zstd compress failed")
            return Data()
        }
        return Data(output[0..<written])
    }

    // MARK: - 生命周期

    func test_stop_stopsWatcherAndTimer() throws {
        collector.start()
        collector.waitForIdle()
        collector.stop()
        XCTAssertFalse(watcher.isWatching)
        XCTAssertNil(watcher.watchedURL)
        XCTAssertEqual(scheduler.activeScheduleCount, 0, "定时器被取消")
    }
}
