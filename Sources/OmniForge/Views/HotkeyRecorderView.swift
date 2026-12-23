import AppKit
import Carbon
import SwiftUI
import KeyboardShortcuts

enum HotkeyRecorderPhase: Equatable {
    case idle
    case recording
}

@MainActor
final class HotkeyRecorderState: ObservableObject {
    @Published private(set) var phase: HotkeyRecorderPhase = .idle
    @Published private(set) var displayText: String

    private let apply: (KeyboardShortcuts.Shortcut?) -> Void

    init(
        initialDisplayText: String,
        apply: @escaping (KeyboardShortcuts.Shortcut?) -> Void
    ) {
        self.displayText = initialDisplayText
        self.apply = apply
    }

    func beginRecording() {
        phase = .recording
    }

    func cancel() {
        phase = .idle
    }

    func syncDisplayText(_ nextDisplayText: String) {
        guard phase == .idle else { return }
        displayText = nextDisplayText
    }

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
            return false
        }

        let modifiers = HotkeyModifiers(eventFlags: event.modifierFlags)
        guard HotkeyDefinition.isValidGlobalShortcut(keyCode: keyCode, modifiers: modifiers) else {
            return false
        }

        guard let shortcut = KeyboardShortcuts.Shortcut(event: event) else {
            return false
        }

        displayText = "\(shortcut)"
        phase = .idle
        apply(shortcut)
        return true
    }
}

/// 快捷键 recorder 的展示样式。
enum HotkeyRecorderStyle {
    /// 默认：系统 bordered 圆角按钮。
    case bordered
    /// 键帽样式：逐字符渲染 ⌘ ⇧ N 小键帽（便签管理页设计稿）。
    case keycaps
}

struct HotkeyRecorderView: View {
    let displayText: String
    let onShortcutChanged: (KeyboardShortcuts.Shortcut?) -> Void
    let style: HotkeyRecorderStyle
    @ObservedObject var l10n: L10n
    @StateObject private var state: HotkeyRecorderState
    @Environment(\.colorScheme) private var colorScheme

    init(
        displayText: String,
        onShortcutChanged: @escaping (KeyboardShortcuts.Shortcut?) -> Void,
        l10n: L10n,
        style: HotkeyRecorderStyle = .bordered
    ) {
        self.displayText = displayText
        self.onShortcutChanged = onShortcutChanged
        self.style = style
        self._l10n = ObservedObject(wrappedValue: l10n)
        self._state = StateObject(
            wrappedValue: HotkeyRecorderState(
                initialDisplayText: displayText,
                apply: onShortcutChanged
            )
        )
    }

    var body: some View {
        Group {
            if style == .keycaps {
                Button(action: toggleRecording) { keycapLabel }
                    .buttonStyle(.plain)
            } else {
                Button(action: toggleRecording) {
                    Text(buttonTitle)
                        .font(.system(size: 12, weight: .semibold, design: .rounded))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .frame(minWidth: 130)
                }
                .buttonStyle(.bordered)
            }
        }
        .accessibilityLabel(l10n.s.settingsClipboardHotkeyRecording)
        .background(
            HotkeyLocalKeyMonitor(
                isActive: state.phase == .recording,
                onKey: { event in
                    let consumed = state.consume(event)
                    if consumed {
                        // 业务方因冲突拒绝保存时外部 displayText 不会变化；
                        // 下一拍强制回对齐外部真实值，消除“按钮挂着假键位”的 Bug。
                        DispatchQueue.main.async {
                            state.syncDisplayText(displayText)
                        }
                    }
                },
                onCancel: {
                    state.cancel()
                }
            )
        )
        .onChange(of: displayText) { _, nextValue in
            state.syncDisplayText(nextValue)
        }
    }

    private var buttonTitle: String {
        state.phase == .recording ? l10n.s.settingsClipboardHotkeyRecording : state.displayText
    }

    private func toggleRecording() {
        if state.phase == .recording {
            state.cancel()
        } else {
            state.beginRecording()
        }
    }

    /// 键帽标签：录制中显示提示文案，否则逐字符渲染键帽。
    @ViewBuilder
    private var keycapLabel: some View {
        if state.phase == .recording {
            Text(l10n.s.settingsClipboardHotkeyRecording)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(Color.primary.opacity(0.06))
                )
        } else {
            HStack(spacing: 3) {
                let characters = Array(state.displayText)
                if characters.isEmpty {
                    keycap("–")
                } else {
                    ForEach(characters.indices, id: \.self) { index in
                        keycap(String(characters[index]))
                    }
                }
            }
        }
    }

    private func keycap(_ label: String) -> some View {
        Text(label)
            .font(.system(size: 11, weight: .semibold, design: .rounded))
            .foregroundStyle(.primary)
            .frame(minWidth: 20, minHeight: 20)
            .background(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(colorScheme == .dark ? Color.white.opacity(0.12) : Color.white)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.18), lineWidth: 1)
            )
    }
}

private struct HotkeyLocalKeyMonitor: NSViewRepresentable {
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
        var parent: HotkeyLocalKeyMonitor
        weak var hostView: NSView?
        private var keyMonitor: Any?
        private var clickMonitor: Any?
        private var resignObserver: NSObjectProtocol?
        private var registeredRecording = false

        init(parent: HotkeyLocalKeyMonitor) {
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
