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

    func test_systemDoubleClickCountPastesAfterFirstSelectOnSameRow() {
        var detector = RowTapClickDetector()
        let id = UUID()

        // 未先选中该行时即使系统报 clickCount=2 也只选中不误粘贴
        XCTAssertEqual(
            detector.registerTap(entryID: UUID(), clickCount: 2, timestamp: 0.5, doubleClickInterval: 0.35),
            .select
        )
        XCTAssertEqual(
            detector.registerTap(entryID: id, clickCount: 1, timestamp: 1.0, doubleClickInterval: 0.35),
            .select
        )
        XCTAssertEqual(
            detector.registerTap(entryID: id, clickCount: 2, timestamp: 1.15, doubleClickInterval: 0.35),
            .paste
        )
    }

    func test_tripleClickAndTrailingClickAfterPasteAreIgnored() {
        var detector = RowTapClickDetector()
        let id = UUID()

        XCTAssertEqual(
            detector.registerTap(entryID: id, clickCount: 1, timestamp: 0.9, doubleClickInterval: 0.35),
            .select
        )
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

    func test_doubleClickCountOnDifferentRow_selectsInsteadOfPasting() {
        var detector = RowTapClickDetector()
        let first = UUID()
        let second = UUID()

        XCTAssertEqual(
            detector.registerTap(entryID: first, clickCount: 1, timestamp: 1.0, doubleClickInterval: 0.35),
            .select
        )
        XCTAssertEqual(
            detector.registerTap(entryID: second, clickCount: 2, timestamp: 1.1, doubleClickInterval: 0.35),
            .select,
            "跨行带系统 clickCount=2 不得误触发粘贴"
        )
    }

    func test_safeClickCount_handlesNonMouseAndRightOrControlEventsWithoutCrashing() throws {
        let keyEvent = try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [],
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                characters: "a",
                charactersIgnoringModifiers: "a",
                isARepeat: false,
                keyCode: 0
            )
        )
        XCTAssertEqual(RowTapClickDetector.safeClickCount(from: keyEvent), 1)
        XCTAssertEqual(RowTapClickDetector.safeClickCount(from: nil), 1)

        let rightClick = try XCTUnwrap(
            NSEvent.mouseEvent(
                with: .rightMouseDown,
                location: .zero,
                modifierFlags: [],
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                eventNumber: 0,
                clickCount: 1,
                pressure: 1
            )
        )
        XCTAssertNil(RowTapClickDetector.safeClickCount(from: rightClick))

        let controlClick = try XCTUnwrap(
            NSEvent.mouseEvent(
                with: .leftMouseDown,
                location: .zero,
                modifierFlags: [.control],
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                eventNumber: 0,
                clickCount: 1,
                pressure: 1
            )
        )
        XCTAssertNil(RowTapClickDetector.safeClickCount(from: controlClick))
    }
}
