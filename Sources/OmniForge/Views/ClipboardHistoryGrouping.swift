import Foundation

/// 剪贴板历史分组的时间段枚举
enum ClipboardSection: String, CaseIterable, Hashable {
    case today
    case yesterday
    case thisWeek
    case lastWeek
    case thisMonth
    case thisYear
    case earlier

    static let sortOrder: [ClipboardSection] = [
        .today, .yesterday, .thisWeek, .lastWeek, .thisMonth, .thisYear, .earlier
    ]

    func title(in strings: Strings) -> String {
        switch self {
        case .today: return strings.clipboardSectionToday
        case .yesterday: return strings.clipboardSectionYesterday
        case .thisWeek: return strings.clipboardSectionThisWeek
        case .lastWeek: return strings.clipboardSectionLastWeek
        case .thisMonth: return strings.clipboardSectionThisMonth
        case .thisYear: return strings.clipboardSectionThisYear
        case .earlier: return strings.clipboardSectionEarlier
        }
    }
}

struct ClipboardHistoryGroup: Identifiable {
    let section: ClipboardSection
    var entries: [ClipboardEntry]
    var id: String { section.rawValue }
}

enum ClipboardHistoryGrouper {
    static func groups(
        entries: [ClipboardEntry],
        calendar inputCalendar: Calendar = .current,
        now: Date = Date()
    ) -> [ClipboardHistoryGroup] {
        var calendar = inputCalendar
        calendar.firstWeekday = 2
        calendar.minimumDaysInFirstWeek = 4

        var buckets: [ClipboardSection: [ClipboardEntry]] = [:]
        for entry in entries {
            // 分组依据与排序一致：以最近活动时间（复制与最近使用取较晚者）为准。
            let section = section(for: entry.sortDate, calendar: calendar, now: now)
            buckets[section, default: []].append(entry)
        }

        return ClipboardSection.sortOrder.compactMap { section in
            guard let entries = buckets[section], !entries.isEmpty else { return nil }
            return ClipboardHistoryGroup(section: section, entries: entries)
        }
    }

    private static func section(
        for date: Date,
        calendar: Calendar,
        now: Date
    ) -> ClipboardSection {
        // 系统时钟回拨/NTP 校正产生的未来时间戳统一归入最顶部「今天」，与 sortDate DESC 保持一致。
        if date > now {
            return .today
        }
        if calendar.isDate(date, inSameDayAs: now) {
            return .today
        }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
           calendar.isDate(date, inSameDayAs: yesterday) {
            return .yesterday
        }
        if calendar.isDate(date, equalTo: now, toGranularity: .weekOfYear) {
            return .thisWeek
        }
        if let lastWeek = calendar.date(byAdding: .weekOfYear, value: -1, to: now),
           calendar.isDate(date, equalTo: lastWeek, toGranularity: .weekOfYear) {
            return .lastWeek
        }
        if calendar.isDate(date, equalTo: now, toGranularity: .month) {
            return .thisMonth
        }
        if calendar.isDate(date, equalTo: now, toGranularity: .year) {
            return .thisYear
        }
        // 跨年（如 1 月看去年 12 月仍在保留期内的记录）落入「更早」，不得静默丢弃。
        return .earlier
    }
}
