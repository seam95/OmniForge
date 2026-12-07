import XCTest
@testable import OmniForge

/// TokenUsageCardStatus 派生 — stale / 429 冷却 / reauth 的徽章区分。
final class TokenUsageCardStatusTests: XCTestCase {
    private func snapshot(
        issue: LimitError? = nil,
        stale: Bool = false,
        windows: [LimitWindowKind: UsageWindow] = [:]
    ) -> ProviderUsageLimits {
        ProviderUsageLimits(
            provider: .claude,
            configured: true,
            subscriptionStatus: .active,
            planLabel: nil,
            windows: windows,
            confidence: .official,
            capturedAt: Date(),
            stale: stale,
            issue: issue
        )
    }

    private func sessionWindow(percent: Double = 50) -> [LimitWindowKind: UsageWindow] {
        [.session: UsageWindow(
            usedPercent: percent,
            resetAt: Date().addingTimeInterval(3600),
            limit: nil,
            used: nil,
            remaining: nil,
            unit: nil,
            windowSeconds: 18000
        )]
    }

    func test_derive_thresholdBoundariesUseInclusiveComparison() {
        // 与 MetricBar（>= warning/critical）和告警（>= 90）口径一致：恰好 90/70 即升级。
        XCTAssertEqual(
            TokenUsageCardStatus.derive(from: snapshot(windows: sessionWindow(percent: 90))),
            .exceeded
        )
        XCTAssertEqual(
            TokenUsageCardStatus.derive(from: snapshot(windows: sessionWindow(percent: 89.9))),
            .approaching
        )
        XCTAssertEqual(
            TokenUsageCardStatus.derive(from: snapshot(windows: sessionWindow(percent: 70))),
            .approaching
        )
        XCTAssertEqual(
            TokenUsageCardStatus.derive(from: snapshot(windows: sessionWindow(percent: 69.9))),
            .normal
        )
    }

    func test_derive_staleLastGoodWithNetworkIssue_isStale() {
        let status = TokenUsageCardStatus.derive(from: snapshot(
            issue: .network("offline"),
            stale: true,
            windows: sessionWindow()
        ))
        XCTAssertEqual(status, .stale, "显示 last-good 快照 + 网络错误 → 标数据可能过期")
    }

    func test_derive_networkErrorWithoutLastGood_isTransient() {
        let status = TokenUsageCardStatus.derive(from: snapshot(issue: .network("offline"), stale: true))
        XCTAssertEqual(status, .transient)
    }

    func test_derive_rateLimited_isRateLimitedEvenWhenStale() {
        let status = TokenUsageCardStatus.derive(from: snapshot(
            issue: .rateLimited(retryAt: Date().addingTimeInterval(300)),
            stale: true,
            windows: sessionWindow()
        ))
        XCTAssertEqual(status, .rateLimited, "冷却倒计时优先于 stale 徽章")
    }

    func test_derive_reauth_isReauth() {
        let status = TokenUsageCardStatus.derive(from: snapshot(
            issue: .reauthRequired,
            stale: true,
            windows: sessionWindow()
        ))
        XCTAssertEqual(status, .reauth)
    }

    func test_derive_notRunningWithStaleLastGood_isStale() {
        let status = TokenUsageCardStatus.derive(from: snapshot(
            issue: .notRunning,
            stale: true,
            windows: sessionWindow()
        ))
        XCTAssertEqual(status, .stale, "显示 last-good 快照 + 未运行 → 标数据可能过期")
    }

    func test_derive_notRunningWithoutLastGood_isTransient() {
        let status = TokenUsageCardStatus.derive(from: snapshot(issue: .notRunning, stale: true))
        XCTAssertEqual(status, .transient)
    }

    func test_errorCaption_notRunning_usesDedicatedCopy() {
        let caption = TokenUsageFormat.errorCaption(for: .notRunning, now: Date(), strings: Strings.zhHans)
        XCTAssertEqual(caption, "应用未运行 · 启动应用后自动恢复", "无 provider 上下文时回退通用文案")
    }

    func test_errorCaption_notRunningWithProvider_namesProvider() {
        let caption = TokenUsageFormat.errorCaption(
            for: .notRunning,
            now: Date(),
            strings: Strings.zhHans,
            provider: .antigravity
        )
        XCTAssertEqual(caption, "Antigravity 未运行 · 启动后自动更新")
    }

    func test_errorCaption_notRunningWithCachedAt_includesCacheTimestamp() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let cachedAt = calendar.date(from: DateComponents(year: 2026, month: 8, day: 27, hour: 9, minute: 20))!
        let caption = TokenUsageFormat.errorCaption(
            for: .notRunning,
            now: Date(),
            strings: Strings.zhHans,
            provider: .antigravity,
            cachedAt: cachedAt
        )
        let formatter = DateFormatter()
        formatter.dateFormat = "M/d HH:mm"
        let stamp = formatter.string(from: cachedAt)
        XCTAssertEqual(caption, "Antigravity 未运行 · 显示为 \(stamp) 缓存，启动后自动更新")
    }

    func test_errorCaption_notRunningEnglish_namesProvider() {
        let caption = TokenUsageFormat.errorCaption(
            for: .notRunning,
            now: Date(),
            strings: Strings.en,
            provider: .antigravity
        )
        XCTAssertEqual(caption, "Antigravity not running · relaunch to refresh")
    }

    // MARK: - 回退旧缓存时标明数据时间（网络 / 解码 / 限频）

    private var cachedAt20261205: Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        return calendar.date(from: DateComponents(year: 2026, month: 12, day: 5, hour: 10, minute: 19))!
    }

    private var cacheStamp: String {
        let formatter = DateFormatter()
        formatter.dateFormat = "M/d HH:mm"
        return formatter.string(from: cachedAt20261205)
    }

    func test_errorCaption_networkWithCachedAt_includesCacheTimestamp() {
        let caption = TokenUsageFormat.errorCaption(
            for: .network("The request timed out."),
            now: Date(),
            strings: Strings.zhHans,
            provider: .codex,
            cachedAt: cachedAt20261205
        )
        XCTAssertEqual(caption, "网络错误 · 显示为 \(cacheStamp) 缓存，可重试", "错误详情字符串不进入文案")
    }

    func test_errorCaption_decodingWithCachedAt_includesCacheTimestamp() {
        let caption = TokenUsageFormat.errorCaption(
            for: .decoding("bad payload"),
            now: Date(),
            strings: Strings.zhHans,
            cachedAt: cachedAt20261205
        )
        XCTAssertEqual(caption, "暂时无法获取 · 显示为 \(cacheStamp) 缓存，可重试")
    }

    func test_errorCaption_rateLimitedWithCachedAt_appendsCacheTimestamp() {
        let now = Date()
        let retryAt = now.addingTimeInterval(5 * 60)
        let caption = TokenUsageFormat.errorCaption(
            for: .rateLimited(retryAt: retryAt),
            now: now,
            strings: Strings.zhHans,
            cachedAt: cachedAt20261205
        )
        let retryTime = TokenUsageFormat.exactTime(max(retryAt, now), strings: Strings.zhHans)
        XCTAssertEqual(caption, "请求过于频繁，\(retryTime) 前可重试 · 显示为 \(cacheStamp) 缓存")
    }

    func test_errorCaption_withoutCachedAt_keepsExistingCopy() {
        XCTAssertEqual(
            TokenUsageFormat.errorCaption(for: .network("x"), now: Date(), strings: Strings.zhHans, cachedAt: nil),
            "网络错误 · 可重试",
            "纯错误态（无回退数据）文案不变"
        )
        XCTAssertEqual(
            TokenUsageFormat.errorCaption(for: .decoding("x"), now: Date(), strings: Strings.zhHans, cachedAt: nil),
            "暂时无法获取 · 可重试"
        )
    }

    func test_errorCaption_withCachedAt_english() {
        let now = Date()
        XCTAssertEqual(
            TokenUsageFormat.errorCaption(
                for: .network("The request timed out."),
                now: now,
                strings: Strings.en,
                cachedAt: cachedAt20261205
            ),
            "Network error · showing cache from \(cacheStamp), retry available"
        )
        let retryAt = now.addingTimeInterval(5 * 60)
        let retryTime = TokenUsageFormat.exactTime(max(retryAt, now), strings: Strings.en)
        XCTAssertEqual(
            TokenUsageFormat.errorCaption(
                for: .rateLimited(retryAt: retryAt),
                now: now,
                strings: Strings.en,
                cachedAt: cachedAt20261205
            ),
            "Rate limited, retry before \(retryTime) · showing cache from \(cacheStamp)"
        )
    }

    func test_fallbackCapturedAt_onlyWhenStaleWindowsAreShown() {
        let capturedAt = Date(timeIntervalSince1970: 1_792_000_000)
        var limits = ProviderUsageLimits(
            provider: .codex,
            configured: true,
            subscriptionStatus: .active,
            planLabel: nil,
            windows: sessionWindow(),
            confidence: .official,
            capturedAt: capturedAt,
            stale: true,
            issue: .network("timed out")
        )
        XCTAssertEqual(TokenUsageFormat.fallbackCapturedAt(for: limits), capturedAt, "展示回退窗口 → 标注采集时间")

        limits.stale = false
        XCTAssertNil(TokenUsageFormat.fallbackCapturedAt(for: limits), "新鲜数据不是回退，不标")

        limits.stale = true
        limits.windows = [:]
        XCTAssertNil(TokenUsageFormat.fallbackCapturedAt(for: limits), "纯错误态没有数据可标：不得把失败时刻当成缓存时间")
    }
}
