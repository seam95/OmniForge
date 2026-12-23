import SwiftUI

/// Token 用量展示格式化 — 纯函数，无状态；数字缩写 / 相对时间 / 状态派生。
enum TokenUsageFormat {
    /// 计数缩写：850 → "850"；128_400 → "128.4k"；1_200_000 → "1.2m"。
    /// 保留 1 位小数并去掉尾随 `.0`（"1.0k" → "1k"）。
    static func tokens(_ count: Int) -> String {
        let absCount = abs(Double(count))
        let sign = count < 0 ? "-" : ""
        if absCount >= 1_000_000 {
            return sign + scaled(absCount / 1_000_000) + "m"
        }
        if absCount >= 1_000 {
            return sign + scaled(absCount / 1_000) + "k"
        }
        return "\(count)"
    }

    private static func scaled(_ value: Double) -> String {
        let rounded = (value * 10).rounded() / 10
        if rounded == rounded.rounded() {
            return String(Int(rounded))
        }
        return String(format: "%.1f", rounded)
    }

    /// 百分比整数显示（"82%"）。
    static func percent(_ value: Double) -> String {
        "\(Int(value.rounded()))%"
    }

    /// 1 位小数百分比显示（"53.7%"），供模型行占比。
    static func percentOneDecimal(_ value: Double) -> String {
        String(format: "%.1f%%", value)
    }

    /// 仪表盘口径计数缩写，1 位小数并去掉尾随 `.0`。
    /// 西文风格（缺省）：大写 K/M/B（789 → "789"；1500 → "1.5K"；2_300_000 → "2.3M"；8_800_000_000 → "8.8B"）。
    /// 中文风格：万/亿分级（万 = 1e4、亿 = 1e8；1500 → "1500"；2_300_000 → "230万"；120_000_000 → "1.2亿"）。
    /// 供汇总卡 / 趋势轴 / 模型行；默认参数保持西文口径，兼容既有调用。
    static func compactTokens(_ count: Int, style: TokenUsageNumberStyle = .western) -> String {
        let absCount = abs(Double(count))
        let sign = count < 0 ? "-" : ""
        switch style {
        case .western:
            if absCount >= 1_000_000_000 {
                return sign + compactScaled(absCount / 1_000_000_000) + "B"
            }
            if absCount >= 1_000_000 {
                return sign + compactScaled(absCount / 1_000_000) + "M"
            }
            if absCount >= 1_000 {
                return sign + compactScaled(absCount / 1_000) + "K"
            }
        case .chinese:
            if absCount >= 100_000_000 {
                return sign + compactScaled(absCount / 100_000_000) + "亿"
            }
            if absCount >= 10_000 {
                return sign + compactScaled(absCount / 10_000) + "万"
            }
        }
        return "\(count)"
    }

    private static func compactScaled(_ value: Double) -> String {
        let rounded = (value * 10).rounded() / 10
        if rounded == rounded.rounded() {
            return String(Int(rounded))
        }
        return String(format: "%.1f", rounded)
    }

    /// 相对更新时间：<1 分钟 → 刚刚；其余分钟 / 小时。
    static func relativeUpdate(_ date: Date?, now: Date = Date(), strings: Strings) -> String {
        guard let date else { return strings.tokenUpdatedJustNow }
        let minutes = max(0, Int(now.timeIntervalSince(date) / 60))
        if minutes < 1 {
            return strings.tokenUpdatedJustNow
        }
        if minutes < 60 {
            return String(format: strings.tokenUpdatedMinutesFormat, minutes)
        }
        return String(format: strings.tokenUpdatedHoursFormat, minutes / 60)
    }

    /// 人性化时长（展示层口径）：分钟/小时/天，随语言本地化（LimitPace.durationString
    /// 保持紧凑内部口径 "45m"/"3h" 供测试与内部投影）。
    static func duration(_ seconds: TimeInterval, strings: Strings) -> String {
        let s = Int(max(0, seconds))
        let days = s / 86400
        if days > 0 {
            return String(format: strings.tokenDurationDayFormat, days)
        }
        let hours = s / 3600
        if hours > 0 {
            return String(format: strings.tokenDurationHourFormat, hours)
        }
        return String(format: strings.tokenDurationMinuteFormat, s / 60)
    }

    /// 具体重置/恢复时间点（日期 + 时间），本地化到当前语言环境。
    /// 规避「约 X 后」的相对说法，直接给出可预期的目标时刻。
    private static let exactTimeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .short
        formatter.timeStyle = .short
        return formatter
    }()

    static func exactTime(_ date: Date, strings: Strings) -> String {
        exactTimeFormatter.string(from: date)
    }

    /// 按传入日历的时区格式化当天时刻（HH:mm，24 小时制），避免共享可变 DateFormatter。
    private static func formatSameDayTime(_ date: Date, calendar: Calendar) -> String {
        let components = calendar.dateComponents([.hour, .minute], from: date)
        return String(format: "%02d:%02d", components.hour ?? 0, components.minute ?? 0)
    }

    /// 按传入日历的时区格式化跨日时刻（M/d HH:mm，24 小时制）。
    private static func formatDifferentDayTime(_ date: Date, calendar: Calendar) -> String {
        let components = calendar.dateComponents([.month, .day, .hour, .minute], from: date)
        return String(
            format: "%d/%d %02d:%02d",
            components.month ?? 0,
            components.day ?? 0,
            components.hour ?? 0,
            components.minute ?? 0
        )
    }

    /// 窗口重置时间紧凑显示（用于窗口行右侧）：同天显示 "HH:mm"（如 13:42），跨天显示 "Xd"（如 6d）。
    static func windowResetTime(
        resetAt: Date?,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> String? {
        guard let resetAt, resetAt > now else { return nil }
        if calendar.isDate(resetAt, inSameDayAs: now) {
            return formatSameDayTime(resetAt, calendar: calendar)
        }
        let seconds = resetAt.timeIntervalSince(now)
        let days = max(1, Int(seconds / 86400))
        return "\(days)d"
    }

    /// 窗口重置时间三级分级显示（四段式布局右侧列）：
    /// - 剩余 > 24h → "Nd"（如 6d）
    /// - 6h ≤ 剩余 ≤ 24h → "Nh"（如 6h、12h）
    /// - < 6h → "HH:mm"（如 13:42）
    static func windowResetTimeTiered(
        resetAt: Date?,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> String? {
        guard let resetAt, resetAt > now else { return nil }
        let seconds = resetAt.timeIntervalSince(now)
        if seconds > 24 * 3600 {
            let days = max(1, Int(seconds / 86400))
            return "\(days)d"
        } else if seconds >= 6 * 3600 {
            let hours = Int(seconds / 3600)
            return "\(hours)h"
        } else {
            return formatSameDayTime(resetAt, calendar: calendar)
        }
    }

    /// 星期简称（周日前置，配合 `tokenWeekdayNames`）。
    static func weekdayName(for date: Date, strings: Strings) -> String {
        let weekday = Calendar.current.component(.weekday, from: date) // 1 = 周日
        let index = max(0, weekday - 1)
        guard index < strings.tokenWeekdayNames.count else { return "" }
        return strings.tokenWeekdayNames[index]
    }

    /// 窗口行说明文案（重置 + 步速结论）；credits 窗口固定额度口径；无 kind（附加带标签窗）仅显示重置时间。
    static func caption(
        for window: UsageWindow,
        kind: LimitWindowKind?,
        pace: LimitPace.Result,
        now: Date,
        strings: Strings
    ) -> String {
        if kind == .credits {
            return strings.tokenCreditCaption
        }
        var parts: [String] = []
        if let resetAt = window.resetAt, resetAt > now {
            parts.append(String(format: strings.tokenResetInApproxFormat, exactTime(resetAt, strings: strings)))
        }
        if pace.paceOver {
            parts.append(strings.tokenPaceOver)
        } else if let projectedEnd = pace.projectedEnd {
            parts.append(String(format: strings.tokenPaceProjectedFormat, projectedEnd))
        }
        return parts.joined(separator: " · ")
    }

    /// 错误条说明文案（卡片体为空时使用）。
    ///
    /// `provider` 仅服务于 .notRunning：点名主体。
    /// `cachedAt` = 正在展示的回退数据（last-good 或本地快照）的采集时间：所有回退类错误都会
    /// 把它写进文案（如「网络错误 · 显示为 12/5 10:19 缓存，可重试」），消解「数字还在却报错」
    /// 以及「数字是几天前的却不自知」的矛盾感；缺省时不带时间。
    static func errorCaption(
        for issue: LimitError,
        now: Date,
        strings: Strings,
        provider: TokenUsageProvider? = nil,
        cachedAt: Date? = nil
    ) -> String {
        switch issue {
        case .reauthRequired:
            return strings.tokenReauthHint
        case .rateLimited(let retryAt):
            let retryTime = max(retryAt, now)
            if let cachedAt {
                return String(
                    format: strings.tokenErrorRateLimitedCachedFormat,
                    exactTime(retryTime, strings: strings),
                    cacheStamp(cachedAt)
                )
            }
            return String(format: strings.tokenRateLimitedCaptionFormat, exactTime(retryTime, strings: strings))
        case .network:
            if let cachedAt {
                return String(format: strings.tokenErrorCachedFormat, strings.tokenErrorNetwork, cacheStamp(cachedAt))
            }
            return strings.tokenErrorNetwork + " · " + strings.tokenErrorRetryableHint
        case .decoding:
            if let cachedAt {
                return String(format: strings.tokenErrorCachedFormat, strings.tokenErrorTransient, cacheStamp(cachedAt))
            }
            return strings.tokenErrorTransient + " · " + strings.tokenErrorRetryableHint
        case .notRunning:
            guard let provider else {
                return strings.tokenErrorNotRunning + " · " + strings.tokenErrorNotRunningHint
            }
            if let cachedAt {
                return String(format: strings.tokenErrorNotRunningCachedFormat, provider.displayName, cacheStamp(cachedAt))
            }
            return String(format: strings.tokenErrorNotRunningNamedFormat, provider.displayName)
        }
    }

    /// 错误行应标注的回退数据采集时间：仅当卡片确实在展示回退窗口（stale 且有窗口）时才有值。
    /// 纯错误态没有数据可标 —— 否则会把「刚才失败的时刻」当成缓存时间写进文案。
    static func fallbackCapturedAt(for limits: ProviderUsageLimits) -> Date? {
        guard limits.stale, !limits.windows.isEmpty else { return nil }
        return limits.capturedAt
    }

    /// 回退数据的采集时间（跨天也只到分钟，如「12/5 10:19」）。
    private static func cacheStamp(_ date: Date, calendar: Calendar = .current) -> String {
        formatDifferentDayTime(date, calendar: calendar)
    }

    // MARK: - 限额行纯函数（#11 视觉口径对齐）

    /// 限额卡进度条进度（0.0...1.0）：固定按已用百分比计算（与显示模式 used/remaining 解耦，条表达消耗进度）。
    static func limitBarProgress(for window: UsageWindow) -> Double {
        MetricBar.clamp(window.usedPercent / 100)
    }

    /// 窗口行数值展示文案：所有窗口统一按设置切换已用 / 剩余百分比，与进度条同源。
    ///
    /// 历史口径曾让货币型额度窗固定显示「剩 $x.xx」，但数值列只有 34pt 固定宽
    /// （`TokenUsageLimitCardView.limitRow`，`lineLimit(1)`），「剩 $13.50」乃至
    /// 更长的多币种前缀都会被截得只剩一个「剩」字（计数型窗口更甚）。
    /// 因此 2026-11-14 起全部窗口（含货币型 credits）退回百分比口径。
    static func limitValueText(
        window: UsageWindow,
        displayMode: TokenUsageLimitsDisplay,
        strings: Strings
    ) -> String {
        let shown = displayMode == .used ? window.usedPercent : max(0, 100 - window.usedPercent)
        return percent(shown)
    }

    static func differentDayTime(_ date: Date, calendar: Calendar = .current) -> String {
        formatDifferentDayTime(date, calendar: calendar)
    }

    // MARK: - 重置权益行

    /// 单条重置权益的剩余寿命比例（0...1，1 为刚获得）；grantedAt 缺失时视为满寿命。
    static func resetLifetimeRemainingFraction(grantedAt: Date?, expiresAt: Date, now: Date) -> Double {
        guard let grantedAt else { return 1 }
        let total = expiresAt.timeIntervalSince(grantedAt)
        guard total > 0 else { return 1 }
        let remaining = expiresAt.timeIntervalSince(now)
        return min(1, max(0, remaining / total))
    }

    /// 组装重置权益行视图数据：标签「重置 N」、过期时间、悬停详情与剩余寿命比例。
    static func resetBankRowSpecs(
        resetBank: UsageResetBank,
        now: Date,
        strings: Strings,
        calendar: Calendar = .current
    ) -> [ResetBankRowSpec] {
        resetBank.credits.enumerated().map { index, credit in
            let label = String(format: strings.tokenResetBankEntryTitleFormat, index + 1)
            let expiry = differentDayTime(credit.expiresAt, calendar: calendar)
            return ResetBankRowSpec(
                label: label,
                expiryText: expiry,
                helpText: String(format: strings.tokenResetBankEntryFormat, index + 1, expiry),
                lifetimeRemaining: resetLifetimeRemainingFraction(
                    grantedAt: credit.grantedAt,
                    expiresAt: credit.expiresAt,
                    now: now
                )
            )
        }
    }

    /// 标签窗口本地化短标签（如 Cursor Auto -> 自动）。
    static func labeledWindowShortTitle(
        label: String,
        provider: TokenUsageProvider,
        strings: Strings
    ) -> String {
        label
    }

    static let limitBarNormalGreen = Color(red: 0x34 / 255.0, green: 0xC7 / 255.0, blue: 0x59 / 255.0)
    static let limitBarCriticalRed = Color(red: 0xFF / 255.0, green: 0x45 / 255.0, blue: 0x3A / 255.0)
    static let limitBarWarningOrange = Color(red: 0xFF / 255.0, green: 0x95 / 255.0, blue: 0x00 / 255.0)

    /// 限额行状态条颜色：根据剩余/已用口径自适应（剩余低于 10% 警示红 #FF453A，低于 25% 警示橙 #FF9500，正常统一绿 #34C759）。
    static func limitBarStatusColor(
        percent: Double,
        displayMode: TokenUsageLimitsDisplay,
        tint: Color? = nil
    ) -> Color {
        if displayMode == .remaining {
            if percent <= 10 {
                return limitBarCriticalRed
            }
            if percent <= 25 {
                return limitBarWarningOrange
            }
            return limitBarNormalGreen
        } else {
            if percent >= 90 {
                return limitBarCriticalRed
            }
            if percent >= 70 {
                return limitBarWarningOrange
            }
            return limitBarNormalGreen
        }
    }
}

/// 单条重置权益行的视图数据（由 TokenUsageFormat.resetBankRowSpecs 组装）。
struct ResetBankRowSpec: Equatable {
    let label: String
    let expiryText: String
    let helpText: String
    /// 剩余寿命比例（0...1，满条为刚获得）。
    let lifetimeRemaining: Double
}

/// Provider 视觉风格 — 模块色 + 状态色。
extension TokenUsageProvider {
    /// 模块强调色（卡点头部色块 / 进度条正常段）。
    var accentColor: Color {
        switch self {
        case .claude: return Color(red: 0xD9 / 255, green: 0x77 / 255, blue: 0x57 / 255)
        case .codex: return Color(red: 0x10 / 255, green: 0xA3 / 255, blue: 0x7F / 255)
        case .antigravity: return Color(red: 0x8A / 255, green: 0x5C / 255, blue: 0xF2 / 255)
        case .kimi: return Color(red: 0x5B / 255, green: 0x5B / 255, blue: 0xD6 / 255)
        case .cursor: return Theme.Stats.text3
        case .deepSeek: return DeepSeekBalanceCardView.brandColor
        // 多供应商接入（2026-08-24，SPEC §4.1 色表）。
        case .opencode: return Color(red: 0x8B / 255, green: 0x5C / 255, blue: 0xF6 / 255)
        case .codebuddy: return Color(red: 0xF9 / 255, green: 0x73 / 255, blue: 0x16 / 255)
        case .grok: return Color(red: 0x11 / 255, green: 0x18 / 255, blue: 0x27 / 255)
        case .zcode: return Color(red: 0x22 / 255, green: 0xC5 / 255, blue: 0x5E / 255)
        case .traeCN: return Color(red: 0xEF / 255, green: 0x44 / 255, blue: 0x44 / 255)
        case .qoder: return Color(red: 0xEA / 255, green: 0xB3 / 255, blue: 0x08 / 255)
        case .arkCodingPlan: return Color(red: 0x63 / 255, green: 0x66 / 255, blue: 0xF1 / 255)
        case .stepfun: return Color(red: 0x00 / 255, green: 0x57 / 255, blue: 0xFF / 255)
        case .dsh: return Color(red: 0x4D / 255, green: 0x6B / 255, blue: 0xFE / 255)
        case .workbuddy: return Color(red: 0x0E / 255, green: 0xA5 / 255, blue: 0xE9 / 255)
        case .pi: return Color(red: 0x7C / 255, green: 0x3A / 255, blue: 0xED / 255)
        case .omp: return Color(red: 0xF5 / 255, green: 0x9E / 255, blue: 0x0B / 255)
        case .copilot: return Color(red: 0x24 / 255, green: 0x29 / 255, blue: 0x2F / 255)
        case .qoderCN: return Color(red: 0xCA / 255, green: 0x8A / 255, blue: 0x04 / 255)
        case .ollamaCloud: return Color(red: 0x24 / 255, green: 0x29 / 255, blue: 0x2F / 255)
        case .magpie: return Color(red: 0x14 / 255, green: 0xB8 / 255, blue: 0xA6 / 255)
        }
    }
}

/// 窗口类型展示名。
extension LimitWindowKind {
    func title(_ strings: Strings) -> String {
        switch self {
        case .session: return strings.tokenWindowSession5h
        case .weekly: return strings.tokenWindowWeekly
        case .monthly: return strings.tokenWindowMonthly
        case .credits: return strings.tokenWindowCredits
        }
    }

    func shortTitle(for provider: TokenUsageProvider? = nil, strings: Strings) -> String {
        switch self {
        case .session: return "5h"
        case .weekly: return "7d"
        case .monthly: return "30d"
        case .credits: return strings.tokenWindowCreditsShort
        }
    }

    func shortTitle(_ strings: Strings) -> String {
        shortTitle(for: nil, strings: strings)
    }
}

/// 卡片整体状态 — 驱动 StatusTintBadge 文案与颜色。
///
/// 分工契约（SPEC 2.1）：
/// - 徽章仅依据会话窗（Session Window）派生卡片全局状态（总览），阈值（≥70 approaching / ≥90 exceeded）。
/// - 行内进度条（MetricBar）则对每一行窗口（含 weekly / monthly / labeled 窗）独立按 70/90 阈值染色提示。
enum TokenUsageCardStatus {
    case normal
    case approaching
    case exceeded
    case reauth
    case rateLimited
    case stale
    case transient

    /// 从限额快照派生状态（错误优先；stale 回退标「数据可能过期」，其次会话窗用量阈值）。
    static func derive(from limits: ProviderUsageLimits) -> TokenUsageCardStatus {
        if let issue = limits.issue {
            switch issue {
            case .reauthRequired: return .reauth
            case .rateLimited: return .rateLimited
            case .network, .decoding, .notRunning:
                // 显示 last-good 快照 + 行内错误提示 → 徽章强调数据可能过期
                return limits.stale && !limits.windows.isEmpty ? .stale : .transient
            }
        }
        guard let session = limits.windows[.session],
              limits.windows[.credits] == nil else {
            // 无会话窗（或只有额度窗）→ 无用量阈值可言
            return .normal
        }
        let percent = session.usedPercent
        // 阈值：≥70 approaching / ≥90 exceeded。
        if percent >= 90 { return .exceeded }
        if percent >= 70 { return .approaching }
        return .normal
    }

    /// 徽章文案（需注入本地化）。
    func label(_ strings: Strings) -> String {
        switch self {
        case .normal: return strings.tokenStatusNormal
        case .approaching: return strings.tokenStatusApproaching
        case .exceeded: return strings.tokenStatusExceeded
        case .reauth: return strings.tokenStatusReauth
        case .rateLimited: return strings.tokenStatusRateLimited
        case .stale: return strings.tokenStatusStale
        case .transient: return strings.tokenErrorTransient
        }
    }

    var tint: Color {
        switch self {
        case .normal: return Theme.Stats.statusNormal
        case .approaching: return Theme.Stats.ram
        case .exceeded, .reauth: return Theme.Stats.up
        case .rateLimited, .stale: return Theme.Stats.ram
        case .transient: return Theme.Stats.text3
        }
    }

    /// 警告图标（说明行前置），仅异常态显示。
    var showsWarningIcon: Bool {
        switch self {
        case .normal: return false
        case .approaching, .exceeded, .reauth, .rateLimited, .stale, .transient: return true
        }
    }
}
