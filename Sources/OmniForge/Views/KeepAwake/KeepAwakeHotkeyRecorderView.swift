import AppKit
import Carbon
import SwiftUI

// MARK: - 可测状态机（不注册全局热键、不触碰 KeyboardShortcuts）

enum KeepAwakeHotkeyRecorderPhase: Equatable {
    case idle
    case recording
}

/// 本地按键录制状态；只编辑 HotkeyDefinition，不创建全局注册。
@MainActor
final class KeepAwakeHotkeyRecorderState: ObservableObject {
    @Published private(set) var phase: KeepAwakeHotkeyRecorderPhase = .idle
    @Published private(set) var hotkey: HotkeyDefinition

    private let apply: (HotkeyDefinition) -> Void

    init(initial: HotkeyDefinition, apply: @escaping (HotkeyDefinition) -> Void) {
        self.hotkey = initial
        self.apply = apply
    }

    func beginRecording() {
        phase = .recording
    }

    func cancel() {
        phase = .idle
    }

    /// 清除录制态；不调用 apply（由 View/设置层清空配置）。
    func clear() {
        phase = .idle
    }

    /// 处理本地 keyDown。返回 true 表示已消费并结束录制。
    @discardableResult
    func consume(_ event: NSEvent) -> Bool {
        guard phase == .recording else { return false }

        let keyCode = Int(event.keyCode)
        if keyCode == Int(kVK_Escape) {
            phase = .idle
            return true
        }

        let modifierCodes: Set<Int> = [
            Int(kVK_Command), Int(kVK_RightCommand),
            Int(kVK_Shift), Int(kVK_RightShift),
            Int(kVK_Option), Int(kVK_RightOption),
            Int(kVK_Control), Int(kVK_RightControl),
            Int(kVK_Function),
        ]
        if modifierCodes.contains(keyCode) {
            // modifier-only：保持 recording，不完成
            return false
        }

        let modifiers = HotkeyModifiers(eventFlags: event.modifierFlags)
        guard HotkeyDefinition.isValidGlobalShortcut(keyCode: keyCode, modifiers: modifiers) else {
            return false
        }

        let definition = HotkeyDefinition(
            keyCode: keyCode,
            modifiers: modifiers
        )
        hotkey = definition
        phase = .idle
        apply(definition)
        return true
    }
}

// MARK: - SwiftUI 薄封装

struct KeepAwakeHotkeyRecorderView: View {
    @ObservedObject var state: KeepAwakeHotkeyRecorderState
    let strings: Strings

    var body: some View {
        HStack(spacing: 8) {
            Text(displayText)
                .font(.system(size: 12, weight: .semibold, design: .rounded))
                .foregroundStyle(.secondary)
                .lineLimit(1)

            Button(phase == .recording ? strings.keepAwakeCancelRecording : strings.keepAwakeRecord) {
                if phase == .recording {
                    state.cancel()
                } else {
                    state.beginRecording()
                }
            }
            .buttonStyle(.bordered)
        }
        .background(KeepAwakeLocalKeyMonitor(isActive: phase == .recording, onKey: { event in
            _ = state.consume(event)
        }, onCancel: {
            state.cancel()
        }))
    }

    private var phase: KeepAwakeHotkeyRecorderPhase { state.phase }

    private var displayText: String {
        phase == .recording ? "…" : state.hotkey.displayString
    }
}

/// 仅在录制时安装本地 keyDown monitor 并暂停全局热键；不注册全局热键。
private struct KeepAwakeLocalKeyMonitor: NSViewRepresentable {
    let isActive: Bool
    let onKey: (NSEvent) -> Void
    let onCancel: () -> Void

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        context.coordinator.parent = self
        context.coordinator.hostView = view
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.parent = self
        context.coordinator.hostView = nsView
        context.coordinator.setActive(isActive)
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    @MainActor
    final class Coordinator {
        var parent: KeepAwakeLocalKeyMonitor
        weak var hostView: NSView?
        private var keyMonitor: Any?
        private var clickMonitor: Any?
        private var resignObserver: NSObjectProtocol?
        private var registeredRecording = false

        init(parent: KeepAwakeLocalKeyMonitor) {
            self.parent = parent
        }

        deinit {
            if let keyMonitor {
                NSEvent.removeMonitor(keyMonitor)
            }
            if let clickMonitor {
                NSEvent.removeMonitor(clickMonitor)
            }
            if let resignObserver {
                NotificationCenter.default.removeObserver(resignObserver)
            }
            if registeredRecording {
                Task { @MainActor in
                    HotkeyRecordingCoordinator.shared.endRecording()
                }
            }
        }

        func setActive(_ active: Bool) {
            if active {
                if !registeredRecording {
                    registeredRecording = true
                    HotkeyRecordingCoordinator.shared.beginRecording()
                }
                if keyMonitor == nil {
                    keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                        self?.parent.onKey(event)
                        return nil
                    }
                }
                if clickMonitor == nil {
                    clickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
                        guard let self else { return event }
                        if let view = self.hostView,
                           let window = view.window,
                           event.window === window {
                            let point = view.convert(event.locationInWindow, from: nil)
                            if view.bounds.contains(point) {
                                return event
                            }
                        }
                        self.parent.onCancel()
                        return event
                    }
                }
                if resignObserver == nil {
                    resignObserver = NotificationCenter.default.addObserver(
                        forName: NSWindow.didResignKeyNotification,
                        object: hostView?.window,
                        queue: .main
                    ) { [weak self] _ in
                        Task { @MainActor [weak self] in
                            self?.parent.onCancel()
                        }
                    }
                }
            } else {
                if let keyMonitor {
                    NSEvent.removeMonitor(keyMonitor)
                    self.keyMonitor = nil
                }
                if let clickMonitor {
                    NSEvent.removeMonitor(clickMonitor)
                    self.clickMonitor = nil
                }
                if let resignObserver {
                    NotificationCenter.default.removeObserver(resignObserver)
                    self.resignObserver = nil
                }
                if registeredRecording {
                    registeredRecording = false
                    HotkeyRecordingCoordinator.shared.endRecording()
                }
            }
        }
    }
}
