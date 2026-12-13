import XCTest
@testable import OmniForge

final class StickyNoteTimeTagTextTests: XCTestCase {
    private func makeCalendar(timeZoneID: String = "Asia/Shanghai") -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: timeZoneID)!
        return calendar
    }

    private func makeDate(
        year: Int,
        month: Int,
        day: Int,
        hour: Int,
        minute: Int,
        calendar: Calendar
    ) -> Date {
        let components = DateComponents(
            calendar: calendar,
            timeZone: calendar.timeZone,
            year: year,
            month: month,
            day: day,
            hour: hour,
            minute: minute
        )
        return calendar.date(from: components)!
    }

    func test_sameDay_formatsTodayWith24HourTime_zhAndEn() {
        let calendar = makeCalendar()
        let now = makeDate(year: 2026, month: 4, day: 12, hour: 16, minute: 0, calendar: calendar)
        let morning = makeDate(year: 2026, month: 4, day: 12, hour: 9, minute: 5, calendar: calendar)

        XCTAssertEqual(
            StickyNoteTimeTagText.displayString(for: morning, now: now, calendar: calendar, strings: .zhHans),
            "今天 09:05"
        )
        XCTAssertEqual(
            StickyNoteTimeTagText.displayString(for: morning, now: now, calendar: calendar, strings: .en),
            "Today 09:05"
        )
    }

    func test_yesterday_formatsYesterdayWith24HourTime_zhAndEn() {
        let calendar = makeCalendar()
        let now = makeDate(year: 2026, month: 4, day: 12, hour: 10, minute: 0, calendar: calendar)
        let yesterday = makeDate(year: 2026, month: 4, day: 11, hour: 18, minute: 20, calendar: calendar)

        XCTAssertEqual(
            StickyNoteTimeTagText.displayString(for: yesterday, now: now, calendar: calendar, strings: .zhHans),
            "昨天 18:20"
        )
        XCTAssertEqual(
            StickyNoteTimeTagText.displayString(for: yesterday, now: now, calendar: calendar, strings: .en),
            "Yesterday 18:20"
        )
    }

    func test_yesterdayAcrossYearBoundary_prefersYesterdayOverFullYear() {
        let calendar = makeCalendar()
        let now = makeDate(year: 2026, month: 1, day: 1, hour: 8, minute: 0, calendar: calendar)
        let newYearsEve = makeDate(year: 2025, month: 12, day: 31, hour: 23, minute: 50, calendar: calendar)

        XCTAssertEqual(
            StickyNoteTimeTagText.displayString(for: newYearsEve, now: now, calendar: calendar, strings: .zhHans),
            "昨天 23:50"
        )
        XCTAssertEqual(
            StickyNoteTimeTagText.displayString(for: newYearsEve, now: now, calendar: calendar, strings: .en),
            "Yesterday 23:50"
        )
    }

    func test_sameYearEarlier_formatsMonthAndDay_zhAndEn() {
        let calendar = makeCalendar()
        let now = makeDate(year: 2026, month: 4, day: 12, hour: 10, minute: 0, calendar: calendar)
        let april = makeDate(year: 2026, month: 4, day: 10, hour: 11, minute: 5, calendar: calendar)
        let january = makeDate(year: 2026, month: 1, day: 5, hour: 8, minute: 30, calendar: calendar)

        XCTAssertEqual(
            StickyNoteTimeTagText.displayString(for: april, now: now, calendar: calendar, strings: .zhHans),
            "4月10日"
        )
        XCTAssertEqual(
            StickyNoteTimeTagText.displayString(for: april, now: now, calendar: calendar, strings: .en),
            "Apr 10"
        )
        XCTAssertEqual(
            StickyNoteTimeTagText.displayString(for: january, now: now, calendar: calendar, strings: .zhHans),
            "1月5日"
        )
        XCTAssertEqual(
            StickyNoteTimeTagText.displayString(for: january, now: now, calendar: calendar, strings: .en),
            "Jan 5"
        )
    }

    func test_previousYear_formatsYearMonthDay_zhAndEn() {
        let calendar = makeCalendar()
        let now = makeDate(year: 2026, month: 4, day: 12, hour: 10, minute: 0, calendar: calendar)
        let lastYear = makeDate(year: 2025, month: 12, day: 1, hour: 21, minute: 10, calendar: calendar)

        XCTAssertEqual(
            StickyNoteTimeTagText.displayString(for: lastYear, now: now, calendar: calendar, strings: .zhHans),
            "2025/12/01"
        )
        XCTAssertEqual(
            StickyNoteTimeTagText.displayString(for: lastYear, now: now, calendar: calendar, strings: .en),
            "2025/12/01"
        )
    }

    func test_futureDate_fallsBackByCalendarGranularity() {
        let calendar = makeCalendar()
        let now = makeDate(year: 2026, month: 4, day: 12, hour: 10, minute: 0, calendar: calendar)
        let sameDayFuture = makeDate(year: 2026, month: 4, day: 12, hour: 14, minute: 0, calendar: calendar)
        let sameYearFuture = makeDate(year: 2026, month: 5, day: 3, hour: 9, minute: 0, calendar: calendar)
        let nextYearFuture = makeDate(year: 2027, month: 1, day: 2, hour: 9, minute: 0, calendar: calendar)

        XCTAssertEqual(
            StickyNoteTimeTagText.displayString(for: sameDayFuture, now: now, calendar: calendar, strings: .zhHans),
            "今天 14:00"
        )
        XCTAssertEqual(
            StickyNoteTimeTagText.displayString(for: sameYearFuture, now: now, calendar: calendar, strings: .zhHans),
            "5月3日"
        )
        XCTAssertEqual(
            StickyNoteTimeTagText.displayString(for: nextYearFuture, now: now, calendar: calendar, strings: .zhHans),
            "2027/01/02"
        )
    }

    func test_respectsInjectedCalendarTimeZone() {
        let utc = makeCalendar(timeZoneID: "UTC")
        let shanghai = makeCalendar(timeZoneID: "Asia/Shanghai")

        // UTC 2026-04-11 23:30 == Asia/Shanghai 2026-04-12 07:30
        let createdAt = makeDate(year: 2026, month: 4, day: 11, hour: 23, minute: 30, calendar: utc)
        // UTC 2026-04-12 01:00 == Asia/Shanghai 2026-04-12 09:00
        let now = makeDate(year: 2026, month: 4, day: 12, hour: 1, minute: 0, calendar: utc)

        XCTAssertEqual(
            StickyNoteTimeTagText.displayString(for: createdAt, now: now, calendar: utc, strings: .zhHans),
            "昨天 23:30"
        )
        XCTAssertEqual(
            StickyNoteTimeTagText.displayString(for: createdAt, now: now, calendar: shanghai, strings: .zhHans),
            "今天 07:30"
        )
    }

    func test_tooltipString_formatsFullTimestamp_zhAndEn() {
        let calendar = makeCalendar()
        let date = makeDate(year: 2026, month: 4, day: 12, hour: 9, minute: 5, calendar: calendar)

        XCTAssertEqual(
            StickyNoteTimeTagText.tooltipString(for: date, calendar: calendar, strings: .zhHans),
            "创建于 2026-04-12 09:05"
        )
        XCTAssertEqual(
            StickyNoteTimeTagText.tooltipString(for: date, calendar: calendar, strings: .en),
            "Created 2026-04-12 09:05"
        )
    }

    func test_shortMonthNames_containsTwelveNonEmptyEntries() {
        for strings in [Strings.zhHans, Strings.en] {
            XCTAssertEqual(strings.stickyNoteShortMonthNames.count, 12)
            XCTAssertTrue(strings.stickyNoteShortMonthNames.allSatisfy { !$0.isEmpty })
        }
    }
}
