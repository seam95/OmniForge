import Combine
import Foundation
import KeyboardShortcuts

/// 快捷键录制协调器：录制期间暂停全应用全局热键（KeyboardShortcuts 与 Carbon），
/// 避免录制到已有快捷键时反而把对应功能唤起；使用引用计数保证嵌套/并发安全。
@MainActor
final class HotkeyRecordingCoordinator: ObservableObject {
    static let shared = HotkeyRecordingCoordinator()

    @Published private(set) var isRecording = false
    private var activeCount = 0
    private let setKeyboardShortcutsEnabled: (Bool) -> Void

    init(
        setKeyboardShortcutsEnabled: @escaping (Bool) -> Void = { KeyboardShortcuts.isEnabled = $0 }
    ) {
        self.setKeyboardShortcutsEnabled = setKeyboardShortcutsEnabled
    }

    func beginRecording() {
        activeCount += 1
        if activeCount == 1 {
            isRecording = true
            setKeyboardShortcutsEnabled(false)
        }
    }

    func endRecording() {
        guard activeCount > 0 else { return }
        activeCount -= 1
        if activeCount == 0 {
            isRecording = false
            setKeyboardShortcutsEnabled(true)
        }
    }
}
