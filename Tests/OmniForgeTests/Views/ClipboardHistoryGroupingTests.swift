import XCTest
@testable import OmniForge

final class ClipboardHistoryGroupingTests: XCTestCase {
    func test_groupsEntriesInOneExclusiveTimeSection() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        let now = try XCTUnwrap(
            calendar.date(from: DateComponents(year: 2026, month: 7, day: 15, hour: 12))
        )
        let dates = [
            DateComponents(year: 2026, month: 7, day: 15, hour: 10),
            DateComponents(year: 2026, month: 7, day: 14, hour: 10),
            DateComponents(year: 2026, month: 7, day: 13, hour: 10),
            DateComponents(year: 2026, month: 7, day: 8, hour: 10),
            DateComponents(year: 2026, month: 7, day: 1, hour: 10),
            DateComponents(year: 2026, month: 1, day: 15, hour: 10)
        ]
        let entries = try dates.enumerated().map { index, components in
            ClipboardEntry(
                id: UUID(),
                createdAt: try XCTUnwrap(calendar.date(from: components)),
                type: .text,
                preview: "\(index)",
                sourceAppBundleID: nil,
                sourceAppName: nil,
                content: .text("\(index)")
            )
        }

        let groups = ClipboardHistoryGrouper.groups(
            entries: entries,
            calendar: calendar,
            now: now
        )
        let groupedIDs = groups.flatMap(\.entries).map(\.id)

        XCTAssertEqual(groupedIDs, entries.map(\.id))
        XCTAssertEqual(Set(groupedIDs).count, entries.count)
        XCTAssertEqual(
            groups.map(\.section.rawValue),
            [
                "today",
                "yesterday",
                "thisWeek",
                "lastWeek",
                "thisMonth",
                "thisYear"
            ]
        )
    }

    /// 分组依据是最近活动时间：上周复制、今天用过的条目落在「今天」，而不是留在「上周」。
    func test_groupsByRecentActivity_usedEntryLandsInToday() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        let now = try XCTUnwrap(
            calendar.date(from: DateComponents(year: 2026, month: 7, day: 15, hour: 12))
        )
        let lastWeek = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 7, day: 6, hour: 10)))
        let yesterday = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 7, day: 14, hour: 10)))
        let today = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 7, day: 15, hour: 9)))
        let usedJustNow = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 7, day: 15, hour: 11)))

        func makeEntry(_ preview: String, copiedAt: Date, lastUsedAt: Date? = nil) -> ClipboardEntry {
            ClipboardEntry(
                id: UUID(),
                createdAt: copiedAt,
                type: .text,
                preview: preview,
                sourceAppBundleID: nil,
                sourceAppName: nil,
                content: .text(preview),
                lastUsedAt: lastUsedAt
            )
        }

        // 传入顺序即列表顺序（已按最近活动时间排好）。
        let usedLastWeek = makeEntry("上周复制今天用过", copiedAt: lastWeek, lastUsedAt: usedJustNow)
        let copiedToday = makeEntry("今天复制", copiedAt: today)
        let copiedYesterday = makeEntry("昨天复制", copiedAt: yesterday)
        let untouchedLastWeek = makeEntry("上周复制未用过", copiedAt: lastWeek)

        let groups = ClipboardHistoryGrouper.groups(
            entries: [usedLastWeek, copiedToday, copiedYesterday, untouchedLastWeek],
            calendar: calendar,
            now: now
        )

        XCTAssertEqual(groups.map(\.section), [.today, .yesterday, .lastWeek])
        XCTAssertEqual(
            groups.first?.entries.map(\.preview), ["上周复制今天用过", "今天复制"],
            "用过的条目排到「今天」分组第一位"
        )
    }

    /// 跨年回归：1 月份查看去年 12 月仍在 30 天保留期内的记录，必须归入「更早」而不得丢弃。
    func test_groupsCrossYearEntriesIntoEarlierWithoutDropping() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        let now = try XCTUnwrap(
            calendar.date(from: DateComponents(year: 2027, month: 1, day: 20, hour: 12))
        )
        let janEntry = ClipboardEntry(
            id: UUID(),
            createdAt: try XCTUnwrap(calendar.date(from: DateComponents(year: 2027, month: 1, day: 20, hour: 10))),
            type: .text,
            preview: "今年1月记录",
            sourceAppBundleID: nil,
            sourceAppName: nil,
            content: .text("今年1月记录")
        )
        let decEntry = ClipboardEntry(
            id: UUID(),
            createdAt: try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: 28, hour: 10))),
            type: .text,
            preview: "去年12月记录",
            sourceAppBundleID: nil,
            sourceAppName: nil,
            content: .text("去年12月记录")
        )

        let groups = ClipboardHistoryGrouper.groups(
            entries: [janEntry, decEntry],
            calendar: calendar,
            now: now
        )

        XCTAssertEqual(groups.map(\.section), [.today, .earlier])
        XCTAssertEqual(groups.flatMap(\.entries).map(\.id), [janEntry.id, decEntry.id], "跨年条目不得被静默丢弃")
    }

    func test_futureTimestamp_isGroupedIntoToday() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        let now = try XCTUnwrap(
            calendar.date(from: DateComponents(year: 2026, month: 12, day: 31, hour: 23))
        )
        let future = try XCTUnwrap(
            calendar.date(from: DateComponents(year: 2027, month: 1, day: 10, hour: 9))
        )
        let entry = ClipboardEntry(
            id: UUID(),
            createdAt: future,
            type: .text,
            preview: "未来时间条目",
            sourceAppBundleID: nil,
            sourceAppName: nil,
            content: .text("未来时间条目")
        )
        let groups = ClipboardHistoryGrouper.groups(entries: [entry], calendar: calendar, now: now)
        XCTAssertEqual(groups.map(\.section), [.today])
    }
}
