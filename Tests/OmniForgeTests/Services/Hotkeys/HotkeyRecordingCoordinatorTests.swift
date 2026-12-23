import XCTest
@testable import OmniForge

@MainActor
final class HotkeyRecordingCoordinatorTests: XCTestCase {
    func test_nestedBeginAndEndTracksRecordingCountAndTogglesGlobalShortcuts() {
        var states: [Bool] = []
        let coordinator = HotkeyRecordingCoordinator { enabled in
            states.append(enabled)
        }

        XCTAssertFalse(coordinator.isRecording)

        coordinator.beginRecording()
        XCTAssertTrue(coordinator.isRecording)
        XCTAssertEqual(states, [false])

        coordinator.beginRecording()
        XCTAssertTrue(coordinator.isRecording)
        XCTAssertEqual(states, [false], "嵌套进入录制不应重复切换全局开关")

        coordinator.endRecording()
        XCTAssertTrue(coordinator.isRecording)
        XCTAssertEqual(states, [false])

        coordinator.endRecording()
        XCTAssertFalse(coordinator.isRecording)
        XCTAssertEqual(states, [false, true])

        // 多余的 endRecording 不应导致负计数或再次回调
        coordinator.endRecording()
        XCTAssertFalse(coordinator.isRecording)
        XCTAssertEqual(states, [false, true])
    }
}
