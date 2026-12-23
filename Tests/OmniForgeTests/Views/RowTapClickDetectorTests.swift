import XCTest
@testable import OmniForge

final class RowTapClickDetectorTests: XCTestCase {
    func test_singleTapSelects() {
        var detector = RowTapClickDetector()
        let id = UUID()

        let action = detector.registerTap(entryID: id, clickCount: 1, timestamp: 1.0, doubleClickInterval: 0.35)
        XCTAssertEqual(action, .select)
    }

    func test_secondTapWithinDoubleClickIntervalPastes() {
        var detector = RowTapClickDetector()
        let id = UUID()

        XCTAssertEqual(
            detector.registerTap(entryID: id, clickCount: 1, timestamp: 1.0, doubleClickInterval: 0.35),
            .select
        )
        XCTAssertEqual(
            detector.registerTap(entryID: id, clickCount: 1, timestamp: 1.2, doubleClickInterval: 0.35),
            .paste
        )
    }

    func test_systemDoubleClickCountPastesDirectly() {
        var detector = RowTapClickDetector()
        let id = UUID()

        XCTAssertEqual(
            detector.registerTap(entryID: id, clickCount: 2, timestamp: 1.0, doubleClickInterval: 0.35),
            .paste
        )
    }

    func test_tripleClickAndTrailingClickAfterPasteAreIgnored() {
        var detector = RowTapClickDetector()
        let id = UUID()

        XCTAssertEqual(
            detector.registerTap(entryID: id, clickCount: 2, timestamp: 1.0, doubleClickInterval: 0.35),
            .paste
        )
        XCTAssertEqual(
            detector.registerTap(entryID: id, clickCount: 3, timestamp: 1.15, doubleClickInterval: 0.35),
            .ignore
        )
        // 刚粘贴后同一双击区间内若再次收到 clickCount > 1 的尾音也忽略
        XCTAssertEqual(
            detector.registerTap(entryID: id, clickCount: 2, timestamp: 1.2, doubleClickInterval: 0.35),
            .ignore
        )
    }

    func test_rapidTapAcrossDifferentRowsSelectsInsteadOfPasting() {
        var detector = RowTapClickDetector()
        let first = UUID()
        let second = UUID()

        XCTAssertEqual(
            detector.registerTap(entryID: first, clickCount: 1, timestamp: 1.0, doubleClickInterval: 0.35),
            .select
        )
        XCTAssertEqual(
            detector.registerTap(entryID: second, clickCount: 1, timestamp: 1.1, doubleClickInterval: 0.35),
            .select
        )
    }

    func test_slowSecondTapOnSameRowSelectsInsteadOfPasting() {
        var detector = RowTapClickDetector()
        let id = UUID()

        XCTAssertEqual(
            detector.registerTap(entryID: id, clickCount: 1, timestamp: 1.0, doubleClickInterval: 0.35),
            .select
        )
        XCTAssertEqual(
            detector.registerTap(entryID: id, clickCount: 1, timestamp: 1.6, doubleClickInterval: 0.35),
            .select
        )
    }
}
