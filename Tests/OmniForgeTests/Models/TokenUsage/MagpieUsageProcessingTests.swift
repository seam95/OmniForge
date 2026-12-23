import XCTest
@testable import OmniForge

final class MagpieUsageProcessingTests: XCTestCase {
    func test_tokenUsage_includesCacheAndSplitsReasoning() {
        let record = MagpieUsageRecord(
            inTokens: 548,
            outTokens: 973,
            cacheRead: 233_472,
            cacheWrite: 128,
            reasoning: 829
        )
        let usage = MagpieUsageProcessing.tokenUsage(from: record)
        XCTAssertEqual(
            usage,
            TokenUsage(
                inputTokens: 548,
                cachedInputTokens: 233_472,
                cacheCreationInputTokens: 128,
                outputTokens: 144,
                reasoningOutputTokens: 829,
                totalTokens: 548 + 233_472 + 128 + 144 + 829
            )
        )
    }

    func test_tokenUsage_filtersZeroProbeRecords() {
        let record = MagpieUsageRecord(inTokens: 0, outTokens: 0, cacheRead: 0, cacheWrite: 0, reasoning: 0)
        XCTAssertNil(MagpieUsageProcessing.tokenUsage(from: record))
    }

    func test_attributedProvider_followsOption1A() {
        XCTAssertEqual(MagpieUsageProcessing.attributedProvider(forAgent: "pialo"), .pi)
        XCTAssertEqual(MagpieUsageProcessing.attributedProvider(forAgent: "pi"), .pi)
        XCTAssertEqual(MagpieUsageProcessing.attributedProvider(forAgent: "opencode"), .opencode)
        XCTAssertEqual(MagpieUsageProcessing.attributedProvider(forAgent: "claude-desktop"), .claude)
        XCTAssertEqual(MagpieUsageProcessing.attributedProvider(forAgent: "claude"), .claude)
        XCTAssertEqual(MagpieUsageProcessing.attributedProvider(forAgent: "zcode"), .zcode)
        XCTAssertEqual(MagpieUsageProcessing.attributedProvider(forAgent: "dsh"), .dsh)
        XCTAssertEqual(MagpieUsageProcessing.attributedProvider(forAgent: "dsh-test"), .dsh)
        XCTAssertEqual(MagpieUsageProcessing.attributedProvider(forAgent: "codex"), .codex)
        XCTAssertEqual(MagpieUsageProcessing.attributedProvider(forAgent: "qoder"), .qoder)
        XCTAssertEqual(MagpieUsageProcessing.attributedProvider(forAgent: "qoder-cn"), .qoderCN)
        XCTAssertEqual(MagpieUsageProcessing.attributedProvider(forAgent: "trestle"), .magpie)
        XCTAssertEqual(MagpieUsageProcessing.attributedProvider(forAgent: "magpie"), .magpie)
        XCTAssertEqual(MagpieUsageProcessing.attributedProvider(forAgent: "node"), .magpie)
        XCTAssertEqual(MagpieUsageProcessing.attributedProvider(forAgent: nil), .magpie)
    }

    func test_modelName_prefersServedOverModelAndReq() {
        XCTAssertEqual(
            MagpieUsageProcessing.modelName(from: MagpieUsageRecord(req: "group/ds", served: "deepseek-v4.1-flash", model: "fallback")),
            "deepseek-v4.1-flash"
        )
        XCTAssertEqual(
            MagpieUsageProcessing.modelName(from: MagpieUsageRecord(req: "group/ds", model: "fallback")),
            "fallback"
        )
        XCTAssertEqual(
            MagpieUsageProcessing.modelName(from: MagpieUsageRecord(req: "group/ds")),
            "group/ds"
        )
        XCTAssertEqual(MagpieUsageProcessing.modelName(from: MagpieUsageRecord()), "unknown")
    }

    func test_bucketStart_parsesMicrosecondsAndTimezone() {
        let bucket = MagpieUsageProcessing.bucketStart(from: "2026-12-23T14:43:44.611422+08:00")
        XCTAssertNotNil(bucket)
        // 2026-12-23T14:43:44+08:00 = 2026-12-23T06:43:44Z → 06:30:00Z
        let expected = ISO8601DateFormatter().date(from: "2026-12-23T06:30:00Z")
        XCTAssertEqual(bucket, expected)
    }

    func test_crossSourceKeys_codexAddsSessionKey() {
        let record = MagpieUsageRecord(
            responseId: "resp_1",
            session: "s1",
            nativeSession: "ns1"
        )
        XCTAssertEqual(
            MagpieUsageProcessing.crossSourceKeys(from: record, attributedProvider: .codex),
            ["xsrc:resp:resp_1", "xsrc:codex-session:ns1"]
        )
        XCTAssertEqual(
            MagpieUsageProcessing.crossSourceKeys(from: record, attributedProvider: .claude),
            ["xsrc:resp:resp_1"]
        )
    }
}
