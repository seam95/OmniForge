import AppKit
import XCTest
@testable import OmniForge

@MainActor
final class OnboardingWindowControllerTests: XCTestCase {
    private let suite = "OnboardingWindowControllerTests"

    override func setUp() {
        super.setUp()
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        Defaults.register(in: defaults)
    }

    override func tearDown() {
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    private func makeSubject() -> (OnboardingWindowController, OnboardingCoordinator, UserDefaults) {
        let defaults = UserDefaults(suiteName: suite)!
        let coordinator = OnboardingCoordinator(userDefaults: defaults)
        coordinator.anchoringDelayNanoseconds = 0
        coordinator.onApplyPersona = { _ in }
        let controller = OnboardingWindowController()
        let l10n = L10n(userDefaults: defaults)
        let appearance = AppearanceSettings(userDefaults: defaults)
        controller.startObserving(coordinator, l10n: l10n, appearance: appearance)
        return (controller, coordinator, defaults)
    }

    func test_userCloseRedButton_onFirstRun_callsSkipAndMarksOnboarded() {
        let (controller, coordinator, defaults) = makeSubject()
        defer { controller.closeAllWindows() }

        coordinator.showOnboarding()
        let window = controller.onboardingWindowForTesting
        XCTAssertNotNil(window)

        // 模拟用户点击标题栏红钮触发 windowWillClose
        let notification = Notification(name: NSWindow.willCloseNotification, object: window)
        controller.windowWillClose(notification)

        XCTAssertFalse(coordinator.isWindowVisible)
        XCTAssertTrue(defaults.bool(forKey: UserDefaultsKeys.hasOnboarded))
        XCTAssertNil(controller.onboardingWindowForTesting)
    }

    func test_programmaticClose_doesNotInvokeSkipTwiceOrOverwriteVersion() async {
        let (controller, coordinator, defaults) = makeSubject()
        defer { controller.closeAllWindows() }

        var anchorCount = 0
        let anchorExpectation = expectation(description: "first-run skip anchors once")
        coordinator.onCompletionAnchoring = {
            anchorCount += 1
            if anchorCount == 1 {
                anchorExpectation.fulfill()
            }
        }
        coordinator.showOnboarding()
        XCTAssertNotNil(controller.onboardingWindowForTesting)

        // 代码驱动完成/关闭，不应再触发 windowWillClose 的 skip 路径
        coordinator.skip()
        await fulfillment(of: [anchorExpectation], timeout: 1.0)
        try? await Task.sleep(nanoseconds: 30_000_000)

        XCTAssertFalse(coordinator.isWindowVisible)
        XCTAssertNil(controller.onboardingWindowForTesting)
        XCTAssertEqual(anchorCount, 1, "首次跳过定锚回调只应执行一次")
        XCTAssertTrue(defaults.bool(forKey: UserDefaultsKeys.hasOnboarded))
    }

    func test_userCloseRedButton_onRelaunch_doesNotMutatePersistence() {
        let (controller, coordinator, defaults) = makeSubject()
        defer { controller.closeAllWindows() }

        defaults.set(true, forKey: UserDefaultsKeys.hasOnboarded)
        defaults.set("1.2.3", forKey: UserDefaultsKeys.onboardingCompletedVersion)

        coordinator.relaunchOnboarding()
        let window = controller.onboardingWindowForTesting
        XCTAssertNotNil(window)
        XCTAssertTrue(coordinator.isRelaunchSession)

        controller.windowWillClose(Notification(name: NSWindow.willCloseNotification, object: window))

        XCTAssertFalse(coordinator.isWindowVisible)
        XCTAssertFalse(coordinator.isRelaunchSession)
        XCTAssertEqual(defaults.string(forKey: UserDefaultsKeys.onboardingCompletedVersion), "1.2.3")
    }

    func test_relaunchWhenAlreadyVisible_incrementsBringToFrontTokenWithoutCreatingSecondWindow() {
        let (controller, coordinator, _) = makeSubject()
        defer { controller.closeAllWindows() }

        coordinator.showOnboarding()
        let firstWindow = controller.onboardingWindowForTesting
        let initialToken = coordinator.bringToFrontToken
        XCTAssertNotNil(firstWindow)

        coordinator.relaunchOnboarding()
        XCTAssertEqual(coordinator.bringToFrontToken, initialToken + 1)
        XCTAssertTrue(controller.onboardingWindowForTesting === firstWindow)
    }
}
