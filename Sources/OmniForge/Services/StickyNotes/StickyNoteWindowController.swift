import AppKit
import SwiftUI

/// 便签窗口的 SwiftUI 侧动作集合；由 Registry 从 Manager 绑定。
struct StickyNoteViewActions {
    let onContentChanged: (UUID, String) -> Void
    let onColorSelected: (UUID, StickyNoteColor) -> Void
    let onTogglePin: (UUID) -> Void
    let onToggleCollapse: (UUID) -> Void
    let onToggleMarkdownPreview: (UUID) -> Void
    let onSetMarkdownPreview: (UUID, Bool) -> Void
    let onToggleTaskItem: (UUID, Int) -> Void
    let onSetFontSize: (UUID, Double) -> Void
    let onSetLineHeight: (UUID, Double) -> Void
    let onComplete: (UUID) -> Void
    let onCreateNew: () -> Void
    let onSetReminder: (UUID, Date) -> Result<Void, StickyNoteReminderError>
    let onClearReminder: (UUID) -> Void

    static let noop = StickyNoteViewActions(
        onContentChanged: { _, _ in },
        onColorSelected: { _, _ in },
        onTogglePin: { _ in },
        onToggleCollapse: { _ in },
        onToggleMarkdownPreview: { _ in },
        onSetMarkdownPreview: { _, _ in },
        onToggleTaskItem: { _, _ in },
        onSetFontSize: { _, _ in },
        onSetLineHeight: { _, _ in },
        onComplete: { _ in },
        onCreateNew: {},
        onSetReminder: { _, _ in .failure(.noteNotFound) },
        onClearReminder: { _ in }
    )
}

/// 单便签窗口状态：内容视图观察它；`apply` 是外部状态流入的唯一入口。
@MainActor
final class StickyNoteViewModel: ObservableObject {
    @Published private(set) var note: StickyNote
    /// 输入后到落库同步前的「保存中…」指示。
    @Published private(set) var isSaving = false

    init(note: StickyNote) {
        self.note = note
    }

    func markSaving() {
        guard !isSaving else { return }
        isSaving = true
    }

    /// 落库防抖完成后仅复位状态栏指示，不触发外部 note 全量回写。
    func markSaved() {
        guard isSaving else { return }
        isSaving = false
    }

    /// 外部状态同步（Manager 动作 / 显式同步）。
    func apply(_ note: StickyNote) {
        self.note = note
        isSaving = false
    }

    func updateContentLocally(_ content: String) {
        note.content = content
    }
}

/// 单便签窗口控制器：KeyablePanel + NSHostingController 内容。
/// 激活策略（SPEC D9）：panel 为 nonactivating，仅点正文时 makeKey + activate（IME），
/// 工具栏按钮不抢当前应用焦点。
@MainActor
final class StickyNoteWindowController: NSObject, NSWindowDelegate {
    let noteID: UUID
    private let panel: StickyNoteKeyablePanel
    private let viewModel: StickyNoteViewModel
    private let actionsProvider: () -> StickyNoteViewActions
    private let stringsProvider: () -> Strings

    /// 窗口 frame 变化（拖动 / 缩放松手）→ Manager 持久化。
    var onFrameChanged: ((UUID, NSRect) -> Void)?
    private var dragStartOrigin: CGPoint?
    private var dragStartScreenLocation: NSPoint?
    private var resizeStartFrame: CGRect?
    private var resizeStartScreenLocation: NSPoint?
    /// 最近一次同步的折叠态；用于识别「折叠 / 展开」切换并走收缩动画。
    private var lastCollapsed = false
    /// 最近一次同步的 Markdown 预览态；用于识别「预览 → 编辑」并自动归还编辑焦点。
    private var lastMarkdownPreview = false
    /// 折叠切换动画进行中：抑制 windowDidMove / Resize 兜底回写中间态 frame。
    private var isAnimatingFrame = false
    /// 折叠切换的逐步 setFrame 定时器。
    private var frameAnimationTimer: Timer?
    /// 选中态（窗口成为 key）：未置顶便签临时抬升层级。
    /// 由窗口服务器代选的路径（调度中心 / Exposé）也会让窗口成为 key，
    /// 因此这里能接住应用内点击事件之外的「选中」时机。见 StickyNoteWindowLevelPolicy。
    private(set) var isSelectionPromoted = false
    private var diagnosticsTimer: Timer?

    private func trace(_ event: String, changesOnly: Bool = false) {
        StickyNoteDiagnostics.shared?.capture(event, noteID: noteID, panel: panel,
            pinned: viewModel.note.pinned, promoted: isSelectionPromoted, changesOnly: changesOnly)
    }

    private func startDiagnostics() {
        guard StickyNoteDiagnostics.shared != nil else { return }
        trace("window.created")
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self else { timer.invalidate(); return }
                self.trace("window.sample", changesOnly: true)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        diagnosticsTimer = timer
    }

    init(
        note: StickyNote,
        actionsProvider: @escaping () -> StickyNoteViewActions,
        stringsProvider: @escaping () -> Strings,
        appearance: AppearanceSettings? = nil
    ) {
        self.noteID = note.id
        self.actionsProvider = actionsProvider
        self.stringsProvider = stringsProvider
        let normalized = WindowFrameVisibility.normalizedFrameOnCurrentScreens(note.frame) {
            StickyNoteGeometry.defaultFrame(on: NSScreen.screens.map(\.visibleFrame))
        }
        let clamped = StickyNoteGeometry.clampedSize(normalized.size)
        let finalFrame = CGRect(origin: normalized.origin, size: clamped)
        let panel = StickyNoteKeyablePanel(contentRect: finalFrame)
        self.panel = panel
        self.viewModel = StickyNoteViewModel(note: note)
        self.lastCollapsed = note.collapsed
        self.lastMarkdownPreview = note.isMarkdownPreview
        super.init()

        // 便签窗口在外观白名单：偏好切换即时传导（贴纸配色豁免，见 SPEC）。
        appearance?.attach(panel)

        panel.delegate = self
        panel.setContentSize(finalFrame.size)
        panel.minSize = Self.minSize(collapsed: note.collapsed)
        panel.onToggleMarkdownPreviewShortcut = { [weak self] in
            guard let self, !self.viewModel.note.collapsed else { return false }
            self.actionsProvider().onToggleMarkdownPreview(self.noteID)
            return true
        }

        let view = StickyNoteContentView(
            viewModel: viewModel,
            actions: actionsProvider,
            stringsProvider: stringsProvider,
            onActivateForTyping: { [weak self] in
                self?.activateForTyping()
            },
            onActivateForPreview: { [weak self] in
                self?.activateWindowForPreview()
            },
            onToolbarDragEvent: { [weak self] event in
                self?.handleToolbarDrag(event)
            },
            onResizeEvent: { [weak self] event in
                self?.handleResize(event)
            }
        )
        let host = NSHostingController(rootView: AnyView(view))
        panel.contentViewController = host
        apply(note: note)
        startDiagnostics()
    }

    // MARK: - 状态同步

    /// 全量同步：内容 / 颜色 / 置顶层级 / frame；frame 与窗口一致时不动窗口（幂等）。
    /// 拖动 / 缩放进行中不回写 frame：此时内存坐标尚未经松手回调更新，
    /// 回写会把窗口拽回旧位置（正文防抖落库触发的同步即此场景）。
    /// 折叠态目标为折叠条（顶边对齐收缩）；折叠 / 展开切换带收缩动画。
    func apply(note: StickyNote) {
        trace("window.apply.begin")
        defer { trace("window.apply.end") }
        viewModel.apply(note)
        applyWindowLevel(pinned: note.pinned)
        let exitedPreview = lastMarkdownPreview && !note.isMarkdownPreview
        lastMarkdownPreview = note.isMarkdownPreview
        let collapsedChanged = note.collapsed != lastCollapsed
        lastCollapsed = note.collapsed

        if (note.collapsed || note.isMarkdownPreview), panel.firstResponder is NSTextView {
            panel.makeFirstResponder(nil)
        } else if exitedPreview, !note.collapsed {
            activateForTyping()
        }
        let isInteracting = dragStartOrigin != nil || resizeStartFrame != nil
        guard !isInteracting else { return }
        let target = targetFrame(for: note)
        guard Self.framesDiffer(target, panel.frame) else { return }
        panel.minSize = Self.minSize(collapsed: note.collapsed)
        if collapsedChanged {
            animateFrame(to: target)
        } else {
            panel.setFrame(target, display: true)
        }
    }

    /// 折叠 / 展开的窗口收缩动画：定时器逐步 setFrame 逼近目标。
    /// 不用 setFrame(animate:)——窗口服务器按「缩放旧位图」插值，不实时重排内容：
    /// 展开时折叠条内容会被纵向拉伸成拖影、动画结束才跳回真实布局；
    /// 逐步 setFrame 等价程序化拖拽，SwiftUI 每步实时重排，无位图拉伸。
    /// 时长与正文显隐动画（0.18s）对齐；期间 windowDidResize / Move 的
    /// 兜底回写由 isAnimatingFrame 抑制，防止中间态高度落库。
    private func animateFrame(to target: CGRect) {
        frameAnimationTimer?.invalidate()
        isAnimatingFrame = true
        let start = panel.frame
        let t0 = Date()
        let duration: TimeInterval = 0.18
        let timer = Timer(timeInterval: 1.0 / 120.0, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self else {
                    timer.invalidate()
                    return
                }
                let progress = min(Date().timeIntervalSince(t0) / duration, 1)
                let eased = Self.easeInOutQuad(progress)
                let frame = CGRect(
                    x: start.minX + (target.minX - start.minX) * eased,
                    y: start.minY + (target.minY - start.minY) * eased,
                    width: start.width + (target.width - start.width) * eased,
                    height: start.height + (target.height - start.height) * eased
                )
                self.panel.setFrame(frame, display: true)
                guard progress >= 1 else { return }
                timer.invalidate()
                self.frameAnimationTimer = nil
                self.isAnimatingFrame = false
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        frameAnimationTimer = timer
    }

    /// 二次缓动，近似 SwiftUI easeInOut 曲线。
    private static func easeInOutQuad(_ progress: Double) -> CGFloat {
        let eased = progress < 0.5 ? 2 * progress * progress : 1 - pow(-2 * progress + 2, 2) / 2
        return CGFloat(eased)
    }

    /// 目标窗口 frame：展开态 = note.frame（钳制最小尺寸）；折叠态 = 顶边对齐的折叠条。
    private func targetFrame(for note: StickyNote) -> CGRect {
        let clamped = StickyNoteGeometry.clampedSize(note.frame.size)
        let expanded = CGRect(origin: note.frame.origin, size: clamped)
        guard note.collapsed else { return expanded }
        return StickyNoteGeometry.collapsedFrame(expanded: expanded)
    }

    /// 折叠条高度低于常规最小高度，minSize 随折叠态放宽（展开时恢复）。
    private static func minSize(collapsed: Bool) -> CGSize {
        collapsed
            ? CGSize(width: StickyNoteGeometry.minimumSize.width, height: StickyNoteGeometry.collapsedHeight)
            : StickyNoteGeometry.minimumSize
    }

    /// 拖动 / 系统路径 frame 变化的回写值：折叠条换算回展开态
    /// （note.frame 恒存展开尺寸，折叠条位置只贡献 origin）。
    private func reportableFrame() -> CGRect {
        guard lastCollapsed else { return panel.frame }
        return StickyNoteGeometry.expandedFrame(
            fromCollapsed: panel.frame,
            expandedSize: viewModel.note.frame.size
        )
    }

    /// 0.5pt 容差比较，避免亚像素往返导致每次同步都 setFrame。
    private static func framesDiffer(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX - b.minX) > 0.5 || abs(a.minY - b.minY) > 0.5
            || abs(a.width - b.width) > 0.5 || abs(a.height - b.height) > 0.5
    }

    /// 显示窗口：用 orderFrontRegardless——app 未激活时（如在最大化前台 app 中
    /// 触发新建/恢复显示）也要压到前台 app 窗口之上；不激活 app、不抢焦点。
    func show() {
        trace("window.show.before")
        panel.orderFrontRegardless()
        trace("window.show.after")
    }

    func hide() {
        trace("window.hide.before")
        // 隐藏即退出选中态：窗口不可见时抬升无意义，避免下次 show 带出旧层级。
        isSelectionPromoted = false
        panel.orderOut(nil)
        trace("window.hide.after")
    }

    func bringToFront() {
        trace("window.bringToFront.before")
        panel.orderFrontRegardless()
        trace("window.bringToFront.after")
    }

    /// 仅复位状态栏保存指示，不触碰窗口层级、frame 或 Z 序。
    func markSaved() {
        viewModel.markSaved()
    }

    /// 轻量正文同步（如预览态勾选待办）：仅更新 ViewModel 与保存指示，不触碰窗口层级或 frame。
    func applyContent(_ content: String) {
        viewModel.markSaving()
        viewModel.updateContentLocally(content)
    }

    func close() {
        trace("window.close")
        diagnosticsTimer?.invalidate()
        diagnosticsTimer = nil
        frameAnimationTimer?.invalidate()
        frameAnimationTimer = nil
        isAnimatingFrame = false
        panel.delegate = nil
        panel.close()
    }

    var isVisible: Bool {
        panel.isVisible
    }

    /// 窗口服务器编号：Registry 用它判定用户点击是否落在便签内。
    var windowNumber: Int {
        panel.windowNumber
    }

    // MARK: - 激活（正文点击）

    /// 点正文 / 新建进入编辑：激活应用并聚焦文本，保证中文输入法可用。
    /// 幂等守卫：折叠态或预览态拒绝激活；应用、窗口与正文第一响应者均已就绪时直接返回，
    /// 避免编辑中点击光标/拖选文字被重复激活与异步聚焦打断。
    func activateForTyping() {
        guard !viewModel.note.collapsed, !viewModel.note.isMarkdownPreview else { return }
        trace("window.activateForTyping.before")
        if !panel.isKeyWindow {
            panel.makeKeyAndOrderFront(nil)
        }
        if !NSApp.isActive {
            NSApp.activate(ignoringOtherApps: true)
        }
        if !isTextViewFirstResponder() {
            makeTextViewFirstResponder()
        }
        trace("window.activateForTyping.after")
    }

    /// 预览态点击内容区：仅激活窗口与所属应用（不聚焦隐藏的 NSTextView），
    /// 保证随后按 ⌘E 切换或 ⌘C 复制立即可用。
    func activateWindowForPreview() {
        guard !viewModel.note.collapsed else { return }
        if !panel.isKeyWindow {
            panel.makeKeyAndOrderFront(nil)
        }
        if !NSApp.isActive {
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    private func isTextViewFirstResponder() -> Bool {
        guard let host = panel.contentViewController as? NSHostingController<AnyView>,
              let textView = Self.firstTextView(in: host.view) else {
            return false
        }
        return panel.firstResponder === textView
    }

    private func makeTextViewFirstResponder() {
        // makeKey 当拍内 firstResponder 或 SwiftUI 解隐可能尚未就绪，延后一拍设置；
        // 若期间窗口已折叠或切入预览态，则不再覆盖，消除异步聚焦竞态。
        DispatchQueue.main.async { [weak self] in
            guard let self,
                  !self.viewModel.note.collapsed,
                  !self.viewModel.note.isMarkdownPreview else { return }
            guard let host = self.panel.contentViewController as? NSHostingController<AnyView>,
                  let textView = Self.firstTextView(in: host.view) as? NSTextView else { return }
            if let scrollView = textView.enclosingScrollView, scrollView.isHidden {
                scrollView.isHidden = false
            }
            if !textView.isEditable {
                textView.isEditable = true
            }
            guard self.panel.firstResponder !== textView else { return }
            self.panel.makeFirstResponder(textView)
            self.trace("window.firstResponder.applied")
        }
    }

    private static func firstTextView(in view: NSView) -> NSView? {
        if let textView = view as? NSTextView {
            return textView
        }
        for subview in view.subviews {
            if let found = firstTextView(in: subview) {
                return found
            }
        }
        return nil
    }

    // MARK: - 拖动 / 缩放

    /// 工具栏拖动：以事件屏幕坐标增量移动窗口（对齐贴图窗口先例）。
    /// 不用 SwiftUI DragGesture——窗口一旦移动，其视图坐标系随之重映射，
    /// translation 会跳变并形成反馈抖动；AppKit 事件的屏幕坐标不受窗口移动影响。
    private func handleToolbarDrag(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown:
            dragStartOrigin = panel.frame.origin
            dragStartScreenLocation = panel.convertPoint(toScreen: event.locationInWindow)
        case .leftMouseDragged:
            guard let startOrigin = dragStartOrigin,
                  let startLocation = dragStartScreenLocation else { return }
            let current = panel.convertPoint(toScreen: event.locationInWindow)
            panel.setFrameOrigin(
                NSPoint(
                    x: startOrigin.x + (current.x - startLocation.x),
                    y: startOrigin.y + (current.y - startLocation.y)
                )
            )
        case .leftMouseUp:
            if dragStartOrigin != nil {
                dragStartOrigin = nil
                dragStartScreenLocation = nil
                onFrameChanged?(noteID, reportableFrame())
            }
        default:
            break
        }
    }

    /// 右下角缩放：锚定窗口左上角，光标位移换算尺寸（同样走事件屏幕坐标）。
    private func handleResize(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown:
            resizeStartFrame = panel.frame
            resizeStartScreenLocation = panel.convertPoint(toScreen: event.locationInWindow)
        case .leftMouseDragged:
            applyResize(from: event)
        case .leftMouseUp:
            if resizeStartFrame != nil {
                applyResize(from: event)
                resizeStartFrame = nil
                resizeStartScreenLocation = nil
                onFrameChanged?(noteID, reportableFrame())
            }
        default:
            break
        }
    }

    private func applyResize(from event: NSEvent) {
        guard let startFrame = resizeStartFrame,
              let startLocation = resizeStartScreenLocation else { return }
        let current = panel.convertPoint(toScreen: event.locationInWindow)
        // 屏幕坐标 y 向上为正：向右下拖 = dx 正、dy 负
        let delta = CGSize(
            width: current.x - startLocation.x,
            height: startLocation.y - current.y
        )
        let size = StickyNoteGeometry.clampedSize(
            CGSize(width: startFrame.width + delta.width, height: startFrame.height + delta.height)
        )
        panel.setFrame(
            CGRect(x: startFrame.minX, y: startFrame.maxY - size.height, width: size.width, height: size.height),
            display: true
        )
    }

    /// 层级统一裁决：置顶 / 选中态临时抬升 / 普通，见 StickyNoteWindowLevelPolicy。
    private func applyWindowLevel(pinned: Bool) {
        trace("window.applyLevel.before")
        defer { trace("window.applyLevel.after") }
        panel.level = StickyNoteWindowLevelPolicy.level(
            pinned: pinned,
            selectionPromoted: isSelectionPromoted
        )
        panel.collectionBehavior = StickyNoteWindowLevelPolicy.collectionBehavior(pinned: pinned)
    }

    // MARK: - 选中态层级

    /// 窗口成为 key：用户点击，或调度中心 / Exposé 等系统路径选中窗口。
    /// 未置顶便签临时抬升层级，使系统退场重排后仍保持在前面。
    func windowDidBecomeKey(_ notification: Notification) {
        trace("window.didBecomeKey.before")
        setSelectionPromoted(true)
        trace("window.didBecomeKey.after")
    }

    /// 失焦不再直接撤销抬升：调度中心 / Exposé 退场时系统会把前台还给原
    /// 应用，便签随之过渡性失焦——诊断日志（2026-11-09）实证该失焦发生在
    /// becomeKey 后约 250ms，且期间没有任何用户输入，据此降级会让便签被
    /// 原窗口重新覆盖。真正的回落由用户点击便签以外的窗口触发
    /// （Registry 的鼠标监听 → demoteSelection）。
    /// shortcut: Cmd+Tab 等无鼠标的应用切换不会触发回落，便签将保持在前，
    /// 直至用户点击任何便签以外的窗口。
    func windowDidResignKey(_ notification: Notification) {
        trace("window.didResignKey")
    }

    /// 用户点击了便签以外的窗口：撤销选中态抬升，恢复可被遮挡语义。
    func demoteSelection() {
        setSelectionPromoted(false)
    }

    func windowDidChangeOcclusionState(_ notification: Notification) {
        trace("window.occlusionChanged")
    }

    /// 选中态切换：重算层级；抬升后在新层级内前置一次。
    /// 置顶便签恒为 `.floating`，选中态变化不改变其层级，无需重复前置。
    private func setSelectionPromoted(_ promoted: Bool) {
        guard isSelectionPromoted != promoted else { return }
        isSelectionPromoted = promoted
        applyWindowLevel(pinned: viewModel.note.pinned)
        if promoted, !viewModel.note.pinned {
            panel.orderFrontRegardless()
        }
    }

    // MARK: - NSWindowDelegate

    /// 拖动 / 系统路径导致的窗口变化兜底持久化。
    /// 折叠切换动画期间与折叠态（折叠条不可缩放）不回写。
    func windowDidMove(_ notification: Notification) {
        trace("window.didMove")
        guard !isAnimatingFrame, dragStartOrigin == nil else { return }
        onFrameChanged?(noteID, reportableFrame())
    }

    func windowDidResize(_ notification: Notification) {
        trace("window.didResize")
        guard !isAnimatingFrame, resizeStartFrame == nil, !lastCollapsed else { return }
        onFrameChanged?(noteID, reportableFrame())
    }
}

/// 可成为 key 的便签面板：borderless + nonactivating（点工具栏不激活应用）+ 有阴影。
@MainActor
final class StickyNoteKeyablePanel: NSPanel {
    /// 剪贴板面板粘贴关闭瞬间拒绝承接 key window（PanelKeySuppression）：
    /// 否则系统键盘焦点滞留便签，注入的 Cmd+V 会错投进便签正文。
    override var canBecomeKey: Bool {
        !PanelKeySuppression.isActive
    }
    override var canBecomeMain: Bool { false }

    /// 窗口聚焦时拦截 ⌘E 切换 Markdown 预览/编辑模式；返回 true 表示已消费。
    var onToggleMarkdownPreviewShortcut: (() -> Bool)?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        // 仅比对四个核心修饰键，忽略 Caps Lock / Numeric Pad，避免开启大写锁定时 ⌘E 失效。
        let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
        if event.type == .keyDown,
           modifiers == .command,
           event.charactersIgnoringModifiers?.lowercased() == "e",
           onToggleMarkdownPreviewShortcut?() == true {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .resizable, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        isMovableByWindowBackground = false
        collectionBehavior = StickyNoteWindowLevelPolicy.collectionBehavior(pinned: false)
    }
}
