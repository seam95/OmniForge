import XCTest
@testable import OmniForge

@MainActor
final class SettingsWindowManagerTests: XCTestCase {

    override func tearDown() async throws {
        FeatureRuntime.shared.resetForTesting()
        Permissions.shared.resetForTesting()
        try await super.tearDown()
    }

    func test_showSettings_createsWindow() {
        let root = AppCompositionRoot.compose()
        let manager = SettingsWindowManager(appState: root.appState)

        XCTAssertNil(manager.window)
        manager.showSettings()
        XCTAssertNotNil(manager.window)
        XCTAssertTrue(manager.window?.isVisible ?? false)
    }

    func test_showSettings_reusesExistingWindow() {
        let root = AppCompositionRoot.compose()
        let manager = SettingsWindowManager(appState: root.appState)

        manager.showSettings()
        let firstWindow = manager.window
        manager.showSettings()
        XCTAssertEqual(manager.window, firstWindow)
    }

    func test_closeSettings_closesAndReleasesReference() {
        let root = AppCompositionRoot.compose()
        let manager = SettingsWindowManager(appState: root.appState)

        manager.showSettings()
        manager.closeSettings()
        XCTAssertNil(manager.window)
    }

    func test_showSettings_windowHasCorrectStyleMask() {
        let root = AppCompositionRoot.compose()
        let manager = SettingsWindowManager(appState: root.appState)

        manager.showSettings()
        let styleMask = manager.window?.styleMask
        XCTAssertTrue(styleMask?.contains(.titled) ?? false)
        XCTAssertTrue(styleMask?.contains(.closable) ?? false)
        XCTAssertTrue(styleMask?.contains(.miniaturizable) ?? false)
    }

    func test_resolvedInitialFrame_acceptsOnScreenFrameAndRejectsTooSmallOrOffscreen() {
        let screen = NSRect(x: 0, y: 0, width: 1440, height: 900)
        let valid = NSRect(x: 200, y: 120, width: 900, height: 640)
        XCTAssertEqual(
            SettingsWindowManager.resolvedInitialFrame(
                savedFrameString: NSStringFromRect(valid),
                visibleScreenFrames: [screen]
            ),
            valid
        )

        let tooSmall = NSRect(x: 200, y: 120, width: 400, height: 300)
        XCTAssertNil(
            SettingsWindowManager.resolvedInitialFrame(
                savedFrameString: NSStringFromRect(tooSmall),
                visibleScreenFrames: [screen]
            )
        )

        let offscreen = NSRect(x: 3000, y: 3000, width: 900, height: 640)
        XCTAssertNil(
            SettingsWindowManager.resolvedInitialFrame(
                savedFrameString: NSStringFromRect(offscreen),
                visibleScreenFrames: [screen]
            )
        )
    }

    func test_closeSettings_persistsFrameAndReopenRestoresIt() {
        let suite = "SettingsWindowManagerTests.frame.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let root = AppCompositionRoot.compose()
        let manager = SettingsWindowManager(appState: root.appState, userDefaults: defaults)
        manager.showSettings()
        let targetFrame = NSRect(x: 120, y: 120, width: 900, height: 620)
        manager.window?.setFrame(targetFrame, display: false)
        manager.closeSettings()

        let saved = defaults.string(forKey: UserDefaultsKeys.settingsWindowFrame)
        XCTAssertNotNil(saved)

        let reopened = SettingsWindowManager(appState: root.appState, userDefaults: defaults)
        reopened.showSettings()
        defer { reopened.closeSettings() }
        XCTAssertEqual(reopened.window?.frame.width ?? 0, targetFrame.width, accuracy: 2)
        XCTAssertEqual(reopened.window?.frame.height ?? 0, targetFrame.height, accuracy: 2)
    }

    func test_resolvedInitialFrame_rejectsTitleBarOffTopOfScreen() {
        let screen = NSRect(x: 0, y: 0, width: 1440, height: 900)
        let titleOffTop = NSRect(x: 200, y: 360, width: 900, height: 640) // maxY = 1000 > 900
        XCTAssertNil(
            SettingsWindowManager.resolvedInitialFrame(
                savedFrameString: NSStringFromRect(titleOffTop),
                visibleScreenFrames: [screen]
            )
        )
    }

    @MainActor
    private func makeAppState() -> AppState {
        AppCompositionRoot.compose().appState
    }
}
