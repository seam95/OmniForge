import Foundation

/// 便签管理页列表行的时间标签格式化器（纯函数，完全遵循传入日历时区与应用内本地化文案）。
enum StickyNoteTimeTagText {
    /// 智能分段短文案：
    /// - 同自然日：今天 HH:mm / Today HH:mm
    /// - 昨天（含跨年昨天）：昨天 HH:mm / Yesterday HH:mm
    /// - 同一年份：4月10日 / Apr 10
    /// - 跨年：2025/12/01
    static func displayString(
        for date: Date,
        now: Date = Date(),
        calendar: Calendar = .current,
        strings: Strings
    ) -> String {
        let components = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: date)
        let year = components.year ?? 0
        let month = components.month ?? 1
        let day = components.day ?? 1
        let timeText = String(format: "%02d:%02d", components.hour ?? 0, components.minute ?? 0)

        if calendar.isDate(date, inSameDayAs: now) {
            return String(format: strings.stickyNoteTimeTodayFormat, timeText)
        }

        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
           calendar.isDate(date, inSameDayAs: yesterday) {
            return String(format: strings.stickyNoteTimeYesterdayFormat, timeText)
        }

        let nowYear = calendar.component(.year, from: now)
        if year == nowYear {
            let monthIndex = month - 1
            let monthName = (monthIndex >= 0 && monthIndex < strings.stickyNoteShortMonthNames.count)
                ? strings.stickyNoteShortMonthNames[monthIndex]
                : "\(month)"
            return String(format: strings.stickyNoteTimeMonthDayFormat, monthName, day)
        }

        return String(format: strings.stickyNoteTimeYearMonthDayFormat, year, month, day)
    }

    /// 悬停完整创建时间文案（如「创建于 2026-04-12 09:05」/「Created 2026-04-12 09:05」）。
    static func tooltipString(
        for date: Date,
        calendar: Calendar = .current,
        strings: Strings
    ) -> String {
        let components = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: date)
        let formatted = String(
            format: "%04d-%02d-%02d %02d:%02d",
            components.year ?? 0,
            components.month ?? 0,
            components.day ?? 0,
            components.hour ?? 0,
            components.minute ?? 0
        )
        return String(format: strings.stickyNoteTimeCreatedTooltipFormat, formatted)
    }
}
