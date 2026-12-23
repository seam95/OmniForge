import Carbon
import XCTest
@testable import OmniForge

final class ClipboardHotkeyManagerTests: XCTestCase {
    func test_defaultHotkeyIsCommandShiftV() {
        let defaults = UserDefaults(suiteName: "ClipboardHotkeyManagerTests_default")!
        defaults.removePersistentDomain(forName: "ClipboardHotkeyManagerTests_default")

        let manager = ClipboardHotkeyManager(userDefaults: defaults)

        XCTAssertEqual(manager.hotkey, .defaultClipboard)
    }

    func test_persistsHotkeyToUserDefaults() {
        let defaults = UserDefaults(suiteName: "ClipboardHotkeyManagerTests_persist")!
        defaults.removePersistentDomain(forName: "ClipboardHotkeyManagerTests_persist")

        let manager = ClipboardHotkeyManager(userDefaults: defaults)
        manager.hotkey = HotkeyDefinition(keyCode: Int(kVK_ANSI_C), modifiers: [.command])

        let reloaded = ClipboardHotkeyManager(userDefaults: defaults)
        XCTAssertEqual(reloaded.hotkey, HotkeyDefinition(keyCode: Int(kVK_ANSI_C), modifiers: [.command]))
    }

    func test_initDoesNotListenAndStopListeningDisablesWithoutLosingPersistence() {
        let suite = "ClipboardHotkeyManagerTests_lifecycle"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)

        let manager = ClipboardHotkeyManager(userDefaults: defaults)
        XCTAssertFalse(manager.isClipboardListening)

        manager.hotkey = HotkeyDefinition(keyCode: Int(kVK_ANSI_B), modifiers: [.command, .shift])
        manager.startListening {}
        XCTAssertTrue(manager.isClipboardListening)

        manager.stopListening()
        XCTAssertFalse(manager.isClipboardListening)
        XCTAssertEqual(
            manager.hotkey,
            HotkeyDefinition(keyCode: Int(kVK_ANSI_B), modifiers: [.command, .shift]),
            "停止监听应释放全局热键但保留持久化配置"
        )

        manager.resumeListening()
        XCTAssertTrue(manager.isClipboardListening)
    }

    func test_startListeningWithShouldRegisterFalse_doesNotRegisterGlobalHotkey() {
        let suite = "ClipboardHotkeyManagerTests_shouldRegisterFalse"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)

        let manager = ClipboardHotkeyManager(userDefaults: defaults)
        manager.startListening(shouldRegister: false) {}
        XCTAssertFalse(manager.isClipboardListening, "停用状态下接线不得重新注册全局热键")

        manager.resumeListening()
        XCTAssertTrue(manager.isClipboardListening)
    }
}
