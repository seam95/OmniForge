import AppKit
import XCTest
@testable import OmniForge

/// 剪贴板面板关闭瞬间的窗口持焦抑制：掐灭便签承接 key window 导致的焦点滞留。
@MainActor
final class PanelKeySuppressionTests: XCTestCase {
    override func tearDown() {
        PanelKeySuppression.end()
    }

    func test_beginActivatesSuppression() {
        XCTAssertFalse(PanelKeySuppression.isActive)

        PanelKeySuppression.begin()

        XCTAssertTrue(PanelKeySuppression.isActive)
    }

    func test_endDeactivatesSuppressionImmediately() {
        PanelKeySuppression.begin()
        PanelKeySuppression.end()

        XCTAssertFalse(PanelKeySuppression.isActive)
    }

    func test_suppressionExpiresAfterInterval() {
        // 零间隔：begin 后立即到期（自愈语义的时钟边界）
        PanelKeySuppression.begin(interval: 0)

        // Date 精度下 0 间隔必然已过期（>= 截止时刻）
        RunLoop.main.run(until: Date())
        XCTAssertFalse(PanelKeySuppression.isActive)
    }

    func test_stickyPanelRefusesKeyWhileSuppressed() {
        let panel = StickyNoteKeyablePanel(
            contentRect: NSRect(x: 0, y: 0, width: 120, height: 90)
        )
        defer { panel.close() }

        XCTAssertTrue(panel.canBecomeKey)

        PanelKeySuppression.begin()
        XCTAssertFalse(panel.canBecomeKey, "抑制期间便签不得承接 key window（否则粘贴错投便签）")

        PanelKeySuppression.end()
        XCTAssertTrue(panel.canBecomeKey, "抑制结束后便签必须恢复可聚焦（正常输入依赖）")
    }

    func test_suppressibleKeyWindowRefusesKeyWhileSuppressed() {
        let window = SuppressibleKeyWindow(
            contentRect: NSRect(x: 0, y: 0, width: 200, height: 120),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }

        XCTAssertTrue(window.canBecomeKey)

        PanelKeySuppression.begin()
        XCTAssertFalse(window.canBecomeKey, "抑制期间设置/引导等普通窗口不得承接 key window")

        PanelKeySuppression.end()
        XCTAssertTrue(window.canBecomeKey)
    }

    func test_controlCenterPanelRefusesKeyWhileSuppressed() {
        let panel = ControlCenterPanelWindow(
            contentRect: NSRect(x: 0, y: 0, width: 200, height: 120)
        )
        defer { panel.close() }

        XCTAssertTrue(panel.canBecomeKey)

        PanelKeySuppression.begin()
        XCTAssertFalse(panel.canBecomeKey, "抑制期间控制中心面板不得承接 key window")

        PanelKeySuppression.end()
        XCTAssertTrue(panel.canBecomeKey)
    }

    func test_translationPanelRefusesKeyWhileSuppressed() {
        let suite = "PanelKeySuppressionTests.translation.\(UUID().uuidString)"
        let defaults = makeTranslationTestDefaults(suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        let preferences = TranslationPreferences(userDefaults: defaults)
        let manager = makeTranslationTestManager(
            preferences: preferences,
            store: InMemoryTranslationHistoryStore(),
            engine: StubTranslationEngine()
        )
        let controller = TranslationWindowController(
            manager: manager,
            preferences: preferences,
            stringsProvider: { .en }
        )
        manager.windowPresenter = controller
        controller.show(focusInput: false)
        defer { controller.hide() }

        let controllerMirror = Mirror(reflecting: controller)
        let storedPanel = controllerMirror.children.first(where: { $0.label == "panel" })?.value
        let panel = storedPanel.flatMap { Mirror(reflecting: $0).children.first?.value as? NSPanel }
        XCTAssertNotNil(panel)
        XCTAssertTrue(panel?.canBecomeKey == true)

        PanelKeySuppression.begin()
        XCTAssertFalse(panel?.canBecomeKey == true, "抑制期间翻译浮窗不得承接 key window")

        PanelKeySuppression.end()
        XCTAssertTrue(panel?.canBecomeKey == true)
    }
}
