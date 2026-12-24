import AppKit
import Foundation

/// 便签窗口呈现生产实现：按便签 id 持有窗口控制器（字典强引用，对齐贴图 Registry）。
@MainActor
final class StickyNoteWindowRegistry: StickyNoteWindowPresenting {
    /// Manager 在 Factory 装配完成后回填；weak 避免循环持有。
    weak var manager: StickyNoteManager?
    /// 外观偏好注入（组合根接线）；nil=未接线，窗口跟随系统。
    weak var appearance: AppearanceSettings?

    private let stringsProvider: () -> Strings
    private var controllers: [UUID: StickyNoteWindowController] = [:]
    /// 用户点击监听（global 覆盖其他应用，local 覆盖本应用其他窗口）。
    private var mouseMonitors: [Any] = []

    init(stringsProvider: @escaping () -> Strings) {
        self.stringsProvider = stringsProvider
        StickyNoteDiagnostics.shared?.record("registry.created")
        installMouseMonitor()
    }

    deinit {
        for monitor in mouseMonitors {
            NSEvent.removeMonitor(monitor)
        }
    }

    /// 安装点击监听：选中态抬升的回落触发器。系统退场的过渡性失焦不可靠
    /// （见 Controller.windowDidResignKey 注释），用户点击便签以外的窗口
    /// 才是「想操作别的窗口」的确切信号。
    private func installMouseMonitor() {
        let global = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
            MainActor.assumeIsolated {
                self?.handleUserMouseDown(windowNumber: event.windowNumber)
            }
        }
        let local = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
            MainActor.assumeIsolated {
                self?.handleUserMouseDown(windowNumber: event.windowNumber)
            }
            return event
        }
        mouseMonitors = [global, local].compactMap { $0 }
    }

    /// 用户 mouseDown：被点击的不是某便签时，撤销全部便签的选中抬升；
    /// 点击的是便签（切换选中另一张）时只降其余便签，被点击的保持。
    func handleUserMouseDown(windowNumber: Int) {
        for controller in controllers.values where controller.windowNumber != windowNumber {
            controller.demoteSelection()
        }
    }

    func show(note: StickyNote) {
        let controller = controller(for: note)
        controller.apply(note: note)
        controller.show()
    }

    /// 新建路径：显示并聚焦正文，新建后可直接输入（激活应用保证 IME 可用）。
    /// 仅新建走此路径；启动恢复等普通 show 不聚焦，避免批量抢焦点。
    func showAndFocus(note: StickyNote) {
        let controller = controller(for: note)
        controller.apply(note: note)
        controller.show()
        controller.activateForTyping()
    }

    func hide(id: UUID) {
        controllers[id]?.hide()
    }

    func dismiss(id: UUID) {
        guard let controller = controllers.removeValue(forKey: id) else { return }
        controller.close()
    }

    func hideAll() {
        for controller in controllers.values {
            controller.hide()
        }
    }

    func dismissAll() {
        let all = controllers
        controllers.removeAll()
        for controller in all.values {
            controller.close()
        }
    }

    func bringToFront(id: UUID) {
        controllers[id]?.bringToFront()
    }

    func markSaved(id: UUID) {
        controllers[id]?.markSaved()
    }

    func applyContent(id: UUID, content: String) {
        controllers[id]?.applyContent(content)
    }

    /// 窗口侧动作集合：从 Manager 绑定；Manager 未就绪时安全降级为 no-op。
    private func makeActions() -> StickyNoteViewActions {
        guard let manager else { return .noop }
        return StickyNoteViewActions(
            onContentChanged: { id, content in
                manager.updateContent(id: id, content: content)
            },
            onColorSelected: { id, color in
                manager.setColor(id: id, color: color)
            },
            onTogglePin: { id in
                manager.togglePin(id: id)
            },
            onToggleCollapse: { id in
                manager.toggleCollapse(id: id)
            },
            onToggleMarkdownPreview: { id in
                manager.toggleMarkdownPreview(id: id)
            },
            onSetMarkdownPreview: { id, enabled in
                manager.setMarkdownPreview(id: id, enabled: enabled)
            },
            onToggleTaskItem: { id, lineIndex in
                manager.toggleTaskItem(id: id, lineIndex: lineIndex)
            },
            onSetFontSize: { id, fontSize in
                manager.setFontSize(id: id, fontSize: fontSize)
            },
            onSetLineHeight: { id, lineHeight in
                manager.setLineHeight(id: id, lineHeight: lineHeight)
            },
            onComplete: { id in
                manager.complete(id: id)
            },
            onCreateNew: {
                manager.create()
            },
            onSetReminder: { id, date in
                manager.setReminder(id: id, date: date)
            },
            onClearReminder: { id in
                manager.clearReminder(id: id)
            }
        )
    }

    private func controller(for note: StickyNote) -> StickyNoteWindowController {
        if let existing = controllers[note.id] {
            return existing
        }
        let actionsProvider = { [weak self] in
            self?.makeActions() ?? .noop
        }
        let controller = StickyNoteWindowController(
            note: note,
            actionsProvider: actionsProvider,
            stringsProvider: stringsProvider,
            appearance: appearance
        )
        controller.onFrameChanged = { [weak self] id, frame in
            self?.manager?.updateFrame(id: id, frame: frame)
        }
        controllers[note.id] = controller
        return controller
    }
}
