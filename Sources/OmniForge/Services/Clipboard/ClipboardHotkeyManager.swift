import AppKit
import Carbon
import Combine
import Foundation
import KeyboardShortcuts

extension KeyboardShortcuts.Name {
    static let clipboardHistoryHotkey = Self(
        "clipboardHistoryHotkey",
        default: HotkeyDefinition.defaultClipboard.keyboardShortcut
    )
    static let shelfHotkey = Self(
        "shelfHotkey",
        default: HotkeyDefinition.defaultShelf.keyboardShortcut
    )
}

final class ClipboardHotkeyManager: ObservableObject {
    private let userDefaults: UserDefaults
    private var clipboardHandler: (() -> Void)?
    private(set) var isClipboardListening = false
    private var hasRegisteredClipboardOnKeyUpHandler = false

    @Published var hotkey: HotkeyDefinition {
        didSet {
            guard hotkey != oldValue else { return }
            persistHotkey()
        }
    }

    init(userDefaults: UserDefaults = .standard) {
        self.userDefaults = userDefaults
        self.hotkey = ClipboardHotkeyManager.loadHotkey(from: userDefaults)
    }

    deinit {
        stopListening()
    }

    func startListening(shouldRegister: Bool = true, handler: @escaping () -> Void) {
        self.clipboardHandler = handler
        if shouldRegister {
            resumeListening()
        } else {
            stopListening()
        }
    }

    /// 恢复监听并向系统注册全局热键（需此前已通过 `startListening(handler:)` 接线）。
    func resumeListening() {
        guard clipboardHandler != nil else { return }
        isClipboardListening = true
        applyClipboardHotkeyToKeyboardShortcuts()
        guard !hasRegisteredClipboardOnKeyUpHandler else { return }

        KeyboardShortcuts.onKeyUp(for: .clipboardHistoryHotkey) { [weak self] in
            guard let self, self.isClipboardListening else { return }
            self.clipboardHandler?()
        }
        hasRegisteredClipboardOnKeyUpHandler = true
    }

    /// 停用监听并彻底注销系统全局热键（保留 `clipboardHandler` 以便重新启用）。
    func stopListening() {
        isClipboardListening = false
        KeyboardShortcuts.setShortcut(nil, for: .clipboardHistoryHotkey)
    }

    /// 彻底销毁回调引用并注销系统热键。
    func teardown() {
        clipboardHandler = nil
        stopListening()
    }

    func handleRecorderChange(_ shortcut: KeyboardShortcuts.Shortcut?) {
        guard let definition = HotkeyDefinition(shortcut: shortcut) else {
            if isClipboardListening {
                applyClipboardHotkeyToKeyboardShortcuts()
            }
            return
        }
        hotkey = definition
    }

    private func persistHotkey() {
        userDefaults.set(hotkey.keyCode, forKey: UserDefaultsKeys.clipboardHotkeyKeyCode)
        userDefaults.set(hotkey.modifiers.rawValue, forKey: UserDefaultsKeys.clipboardHotkeyModifiers)
        if isClipboardListening {
            applyClipboardHotkeyToKeyboardShortcuts()
        }
    }

    private func applyClipboardHotkeyToKeyboardShortcuts() {
        KeyboardShortcuts.setShortcut(
            hotkey.keyboardShortcut,
            for: .clipboardHistoryHotkey
        )
    }

    private static func loadHotkey(from userDefaults: UserDefaults) -> HotkeyDefinition {
        guard userDefaults.object(forKey: UserDefaultsKeys.clipboardHotkeyKeyCode) != nil,
              userDefaults.object(forKey: UserDefaultsKeys.clipboardHotkeyModifiers) != nil else {
            return .defaultClipboard
        }

        let keyCode = userDefaults.integer(forKey: UserDefaultsKeys.clipboardHotkeyKeyCode)
        let modifiersRaw = userDefaults.integer(forKey: UserDefaultsKeys.clipboardHotkeyModifiers)
        return HotkeyDefinition(keyCode: keyCode, modifiers: HotkeyModifiers(rawValue: modifiersRaw))
    }

}
