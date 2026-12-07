import AppKit
import ApplicationServices
import Carbon
import SwiftUI

@MainActor
final class ClipboardWindowController: NSObject, NSWindowDelegate {
    /// 粘贴入口：决定粘贴成功后对历史的影响。
    enum PasteOrigin {
        case history
        case quickPhrase
    }

    /// 粘贴成功后对历史要做的事。
    enum HistoryPasteEffect: Equatable {
        /// 只跳过「自己写回剪贴板」带来的重复。
        case skipSelfWrite
        /// 跳过重复，并把该条历史置顶。
        case skipSelfWriteAndMarkUsed(UUID)
    }

    /// 从历史面板粘贴过的条目置顶；快捷短语不是从历史里选的，只跳过重复，不动历史。
    nonisolated static func historyPasteEffect(for origin: PasteOrigin, entry: ClipboardEntry) -> HistoryPasteEffect {
        switch origin {
        case .history:
            return .skipSelfWriteAndMarkUsed(entry.id)
        case .quickPhrase:
            return .skipSelfWrite
        }
    }

    private final class KeyablePanel: NSPanel {
        override var canBecomeKey: Bool { true }
        override var canBecomeMain: Bool { false }
    }

    private let panel: NSPanel
    private var uiState: ClipboardOverlayState?
    private var quickPhraseState: QuickPhraseOverlayState?
    private var tabState: TabPanelState?
    private var previousActiveApp: NSRunningApplication?
    /// 粘贴后需要显式恢复焦点的原前台应用：仅当呼出前面板不是自家 app 时才非空。
    /// nonactivating 面板持焦期间本 app 抢占系统键盘焦点，orderOut 后焦点可能
    /// 滞留自家其他 keyable 窗口（便签）而不回落，需在注入 Cmd+V 前交还原应用。
    private var appToReactivate: NSRunningApplication?
    private var keyEventMonitor: Any?
    private var activeAppObserver: Any?
    private var lastNonSelfActiveApp: NSRunningApplication?
    private var isProgrammaticDismiss = false
    /// content 释放后 AppKit 可能把 panel 压成 1×1；用内存记忆最后一次有效 frame。
    private var rememberedFrame: NSRect?

    private let minimumWindowSize = NSSize(width: 400, height: 300)
    private let defaultWindowSize = NSSize(width: 720, height: 460)

    // 强持有 AppState：manager 可为 nil（未安装），但 state 生命周期由组合根保证
    private let appState: AppState
    private var clipboardHistory: ClipboardHistoryManager?
    private var quickPhrases: QuickPhraseManager?
    private let l10n: L10n
    private let pasteService = ClipboardPasteService()
    private let clearImageCache: () -> Void

    deinit {
        if let keyEventMonitor {
            NSEvent.removeMonitor(keyEventMonitor)
        }
        if let activeAppObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(activeAppObserver)
        }
    }

    convenience init(state: AppState) {
        self.init(
            state: state,
            clearImageCache: { ClipboardImageCache.shared.clearAll() }
        )
    }

    init(state: AppState, clearImageCache: @escaping () -> Void) {
        let panel = KeyablePanel(
            contentRect: NSRect(x: 0, y: 0, width: 720, height: 460),
            styleMask: [.borderless, .resizable, .utilityWindow, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        self.panel = panel
        self.appState = state
        self.clipboardHistory = state.clipboardHistory
        self.quickPhrases = state.quickPhrases
        self.l10n = state.l10n
        self.clearImageCache = clearImageCache
        super.init()

        panel.title = state.l10n.s.clipboardTitle
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.styleMask.insert(.fullSizeContentView)
        panel.isReleasedWhenClosed = false
        panel.isFloatingPanel = true
        panel.becomesKeyOnlyIfNeeded = false
        panel.level = .statusBar
        // macOS 27 起无边框面板的系统背景拖动失效（属性链正常但不再发起拖动会话）；
        // 拖动改由 WindowDragHostingView 自实现（阈值门控 + performDrag），全系统版本行为一致。
        panel.isMovableByWindowBackground = false
        panel.hasShadow = true
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        panel.minSize = minimumWindowSize
        panel.delegate = self
        // 剪贴板面板在外观白名单：偏好切换即时传导。
        state.appearance.attach(panel)

        restoreWindowFrame()

        startActiveAppObserver()
    }

    var isVisible: Bool {
        panel.isVisible
    }

    func toggleVisibility() {
        if panel.isVisible {
            hide()
        } else {
            show()
        }
    }

    func show() {
        // 从 AppState 刷新可选 Manager（安装/卸载后可能变化）
        clipboardHistory = appState.clipboardHistory
        quickPhrases = appState.quickPhrases
        guard clipboardHistory != nil || quickPhrases != nil else { return }

        // releaseViewSession 可能把 panel 压成 1×1；show 前/后都恢复记忆 frame 并校正屏外位置。
        ensureValidVisibleFrame()
        if panel.isVisible {
            panel.orderFrontRegardless()
            panel.makeKey()
            requestSearchFocus()
            return
        }
        // 记录粘贴目标：须早于 makeKey（面板持焦后焦点信号已被污染），
        // 且仅在首次呼出时记录（面板已可见的分支不覆盖已有会话状态）。
        rememberPreviousApp()
        installViewIfNeeded()
        // 重新挂 content 后 AppKit 可能再次改写 frame，装载后再校正一次。
        ensureValidVisibleFrame()
        guard let tabState else { return }
        tabState.selectedTab = .clipboard
        resetCurrentTabState()
        updatePasteTargetName()
        requestSearchFocus()
        startKeyMonitor()
        panel.makeKeyAndOrderFront(nil)
        panel.orderFrontRegardless()
        ensureValidVisibleFrame()
        // 注意：不要在此处 NSApp.activate —— 面板为 nonactivating，原应用保持前台与键盘焦点，
        // 粘贴时注入 Cmd+V 才能直接命中原输入框（对齐 Maccy 策略）。
    }

    private func resetCurrentTabState() {
        guard let tabState, let uiState, let quickPhraseState else { return }
        switch tabState.selectedTab {
        case .clipboard:
            uiState.resetForNewSession()
        case .quickPhrase:
            quickPhraseState.resetForNewSession()
        }
    }

    private func requestSearchFocus() {
        guard let tabState, let uiState, let quickPhraseState else { return }
        switch tabState.selectedTab {
        case .clipboard:
            uiState.requestSearchFocus()
        case .quickPhrase:
            quickPhraseState.requestSearchFocus()
        }
    }

    private func updatePasteTargetName() {
        guard let uiState, let quickPhraseState else { return }
        let appName = pasteTargetDisplayName()
        uiState.pasteTargetAppName = appName
        quickPhraseState.updatePasteTargetName(appName)
    }

    /// 「将粘贴到 XXX」显示名与实际注入目标保持一致：
    /// 输入光标在本 app 文本输入（便签）时目标是本 app，否则是原前台应用。
    private func pasteTargetDisplayName() -> String? {
        if selfHoldsKeyboardFocus() {
            return NSRunningApplication.current.localizedName
        }
        return previousActiveApp?.localizedName ?? NSWorkspace.shared.frontmostApplication?.localizedName
    }

    func hide() {
        dismiss()
    }

    func windowWillClose(_ notification: Notification) {
        saveWindowFrame()
        dismiss()
    }

    func windowDidResize(_ notification: Notification) {
        saveWindowFrame()
    }

    func windowDidMove(_ notification: Notification) {
        saveWindowFrame()
    }

    func windowDidResignKey(_ notification: Notification) {
        guard panel.isVisible else { return }
        guard !isProgrammaticDismiss else { return }
        // 有 sheet（如快捷短语编辑器）显示时，不关闭面板
        if panel.attachedSheet != nil { return }
        // 点击窗外失焦即关闭；原应用从未被夺走焦点，无需任何恢复动作。
        dismiss()
    }

    func handleEscapeKey() {
        guard panel.isVisible else { return }
        guard let tabState, let uiState, let quickPhraseState else { return }

        let hasSearchText: Bool
        switch tabState.selectedTab {
        case .clipboard:
            hasSearchText = !uiState.searchText.isEmpty
            if hasSearchText {
                uiState.searchText = ""
                uiState.requestSearchFocus()
                return
            }
        case .quickPhrase:
            hasSearchText = !quickPhraseState.searchText.isEmpty
            if hasSearchText {
                quickPhraseState.searchText = ""
                quickPhraseState.requestSearchFocus()
                return
            }
        }

        hide()
    }

    private func installView() {
        guard let clipboardHistory, let quickPhrases else { return }

        let uiState = ClipboardOverlayState()
        let quickPhraseState = QuickPhraseOverlayState()
        let tabState = TabPanelState()
        self.uiState = uiState
        self.quickPhraseState = quickPhraseState
        self.tabState = tabState

        // 直接挂 contentView（不经 NSHostingController）：拖动由 WindowDragHostingView 承担。
        panel.contentView = WindowDragHostingView(
            rootView: AnyView(TabPanelView(
                tabState: tabState,
                clipboardView: ClipboardHistoryView(
                    history: clipboardHistory,
                    l10n: l10n,
                    uiState: uiState,
                    onRequestClose: { [weak self] in
                        self?.hide()
                    },
                    onPasteEntry: { [weak self] entry in
                        self?.pasteEntry(entry, origin: .history)
                    }
                ),
                quickPhraseView: QuickPhraseView(
                    manager: quickPhrases,
                    uiState: quickPhraseState,
                    tabState: tabState,
                    l10n: l10n,
                    onRequestClose: { [weak self] in
                        self?.hide()
                    },
                    onPasteEntry: { [weak self] entry in
                        self?.pasteEntry(entry, origin: .quickPhrase)
                    }
                )
            ))
        )
    }

    private func installViewIfNeeded() {
        // 不能以 contentView 判空：NSWindow 自带默认空白 content view（非 nil），
        // 而 releaseViewSession 会显式置 nil；会话安装状态以 tabState 为准。
        guard tabState == nil else { return }
        installView()
    }

    /// 记录呼出面板前的应用，仅用于「将粘贴到 XXX」的名称展示；
    /// 同时决定粘贴后是否要把系统焦点交还原应用。
    private func rememberPreviousApp() {
        let frontmost = NSWorkspace.shared.frontmostApplication
        if selfHoldsKeyboardFocus() {
            // 输入光标在本 app 的文本输入（便签编辑中）：粘贴目标即该输入，无需交还焦点。
            previousActiveApp = lastNonSelfActiveApp
            appToReactivate = nil
        } else if isSelfApp(frontmost) {
            previousActiveApp = lastNonSelfActiveApp
            appToReactivate = lastNonSelfActiveApp
        } else {
            previousActiveApp = frontmost
            appToReactivate = frontmost
        }
    }

    /// 系统键盘焦点是否落在本 app 的文本输入上（输入光标真实所在）。
    /// 不能只看前台应用：便签是 nonactivating 面板，可持光标输入而前台仍是别家 app；
    /// 也不能只看 NSApp.keyWindow：后台 app 的 keyWindow 可能残留旧值（假阳性）。
    /// 双保险：AX 焦点应用是本 app 且 key window 的 first responder 是文本视图。
    private func selfHoldsKeyboardFocus() -> Bool {
        Self.holdsKeyboardFocus(
            axFocusedPID: Self.axFocusedPID(),
            keyWindow: NSApp.keyWindow,
            selfPID: ProcessInfo.processInfo.processIdentifier
        )
    }

    /// `selfHoldsKeyboardFocus` 的纯函数核心（可单测）。
    static func holdsKeyboardFocus(axFocusedPID: pid_t?, keyWindow: NSWindow?, selfPID: pid_t) -> Bool {
        guard axFocusedPID == selfPID else { return false }
        guard let keyWindow else { return false }
        return keyWindow.firstResponder is NSTextView
    }

    private func dismiss() {
        guard panel.isVisible else { return }

        saveWindowFrame()
        isProgrammaticDismiss = true
        stopKeyMonitor()
        panel.makeFirstResponder(nil)
        panel.contentView?.discardCursorRects()
        releaseViewSession()
        panel.orderOut(nil)
        NSCursor.arrow.set()

        previousActiveApp = nil
        appToReactivate = nil
        isProgrammaticDismiss = false
    }

    private func releaseViewSession() {
        clearImageCache()
        clipboardHistory?.releaseMemory()
        quickPhrases?.releaseMemory()
        if let hostingView = panel.contentView as? NSHostingView<AnyView> {
            hostingView.rootView = AnyView(EmptyView())
        }
        panel.contentView = nil
        uiState = nil
        quickPhraseState = nil
        tabState = nil
    }

    private func startActiveAppObserver() {
        guard activeAppObserver == nil else { return }
        activeAppObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let self else { return }
            guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            guard !self.isSelfApp(app) else { return }
            self.lastNonSelfActiveApp = app
        }
    }

    private func isSelfApp(_ app: NSRunningApplication?) -> Bool {
        guard let app else { return false }
        guard let selfBundleID = Bundle.main.bundleIdentifier else { return false }
        return app.bundleIdentifier == selfBundleID
    }

    private func saveWindowFrame() {
        let frame = panel.frame
        guard isValidWindowSize(frame.size) else { return }
        rememberFrame(frame)
        persistFrame(frame)
    }

    private func restoreWindowFrame() {
        let candidate = loadPersistedFrame() ?? centeredFrame(size: defaultWindowSize)
        applyNormalizedFrame(candidate, persistIfChanged: true)
    }

    /// show 前校正：尺寸被压扁时回退到记忆/持久化 frame；位置半悬屏外时夹回可见区，完全屏外时居中。
    private func ensureValidVisibleFrame() {
        let candidate: NSRect
        if isValidWindowSize(panel.frame.size) {
            candidate = panel.frame
        } else if let rememberedFrame, isValidWindowSize(rememberedFrame.size) {
            candidate = rememberedFrame
        } else if let persisted = loadPersistedFrame() {
            candidate = persisted
        } else {
            candidate = centeredFrame(size: defaultWindowSize)
        }
        applyNormalizedFrame(candidate, persistIfChanged: true)
    }

    private func applyNormalizedFrame(_ candidate: NSRect, persistIfChanged: Bool) {
        let size = NSSize(
            width: max(candidate.width, minimumWindowSize.width),
            height: max(candidate.height, minimumWindowSize.height)
        )
        let sized = NSRect(origin: candidate.origin, size: size)
        // 夹回口径：部分悬出屏幕（系统升级/屏幕重排后的存量位置）时拉回可见区，
        // 完全不相交才居中；不能用「≥50×50 即放行」，否则半悬位置会被原样保留。
        let normalized = WindowFrameVisibility.clampedFrameOnCurrentScreens(sized) {
            self.centeredFrame(size: size)
        }
        // 始终写入：content 重建后 origin 可能相同但 size 已被压扁。
        panel.setFrame(normalized, display: panel.isVisible)
        rememberFrame(normalized)
        if persistIfChanged {
            persistFrame(normalized)
        }
    }

    private func rememberFrame(_ frame: NSRect) {
        guard isValidWindowSize(frame.size) else { return }
        rememberedFrame = frame
    }

    private func persistFrame(_ frame: NSRect) {
        guard isValidWindowSize(frame.size) else { return }
        let frameDict: [String: CGFloat] = [
            "x": frame.origin.x,
            "y": frame.origin.y,
            "width": frame.size.width,
            "height": frame.size.height
        ]
        UserDefaults.standard.set(frameDict, forKey: UserDefaultsKeys.clipboardWindowFrame)
    }

    private func loadPersistedFrame() -> NSRect? {
        guard let frameDict = UserDefaults.standard.object(forKey: UserDefaultsKeys.clipboardWindowFrame) as? [String: CGFloat],
              let x = frameDict["x"],
              let y = frameDict["y"],
              let width = frameDict["width"],
              let height = frameDict["height"] else {
            return nil
        }
        return NSRect(
            x: x,
            y: y,
            width: max(width, minimumWindowSize.width),
            height: max(height, minimumWindowSize.height)
        )
    }

    private func isValidWindowSize(_ size: NSSize) -> Bool {
        size.width >= minimumWindowSize.width && size.height >= minimumWindowSize.height
    }

    /// 不依赖 `NSWindow.center()`：无 content 时它可能把尺寸压成 1×1。
    private func centeredFrame(size: NSSize) -> NSRect {
        let visible = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        return NSRect(
            x: visible.midX - size.width / 2,
            y: visible.midY - size.height / 2,
            width: size.width,
            height: size.height
        )
    }

    private func startKeyMonitor() {
        guard keyEventMonitor == nil else { return }
        keyEventMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            guard let tabState = self.tabState else { return event }

            // Tab 切换
            if event.keyCode == UInt16(kVK_Tab) {
                if event.modifierFlags.contains(.shift) {
                    tabState.selectPreviousTab()
                } else {
                    tabState.selectNextTab()
                }
                self.resetCurrentTabState()
                self.requestSearchFocus()
                return nil
            }

            // Escape 键
            if event.keyCode == UInt16(kVK_Escape) {
                self.handleEscapeKey()
                return nil
            }

            // 剪贴板面板：上/下导航 + 回车粘贴（与双击共用 paste 路径，不放在 SwiftUI View 的 @State monitor 里）
            if tabState.selectedTab == .clipboard {
                if event.keyCode == UInt16(kVK_DownArrow) {
                    self.navigateClipboard(direction: 1)
                    return nil
                }
                if event.keyCode == UInt16(kVK_UpArrow) {
                    self.navigateClipboard(direction: -1)
                    return nil
                }
                if event.keyCode == UInt16(kVK_Return) || event.keyCode == UInt16(kVK_ANSI_KeypadEnter) {
                    self.pasteSelectedClipboardEntry()
                    return nil
                }
            }

            // 快捷短语面板：上/下导航 + 左/右切换分组 + 回车粘贴
            if tabState.selectedTab == .quickPhrase {
                if event.keyCode == UInt16(kVK_DownArrow) {
                    self.navigateQuickPhrase(down: true)
                    return nil
                }
                if event.keyCode == UInt16(kVK_UpArrow) {
                    self.navigateQuickPhrase(down: false)
                    return nil
                }
                if event.keyCode == UInt16(kVK_LeftArrow) {
                    self.navigateQuickPhraseGroup(forward: false)
                    return nil
                }
                if event.keyCode == UInt16(kVK_RightArrow) {
                    self.navigateQuickPhraseGroup(forward: true)
                    return nil
                }
                if event.keyCode == UInt16(kVK_Return) || event.keyCode == UInt16(kVK_ANSI_KeypadEnter) {
                    self.pasteSelectedQuickPhrase()
                    return nil
                }
            }

            return event
        }
    }

    private func navigateClipboard(direction: Int) {
        guard let uiState, let clipboardHistory else { return }
        let entries = uiState.filteredEntries(from: clipboardHistory.entries)
        uiState.moveSelection(in: entries, direction: direction)
    }

    /// 构造粘贴后的焦点交还动作：必须在 close（dismiss 会清空状态）之前捕获目标。
    ///
    /// 面板 orderOut 后 AppKit 会在本 app 内解析新 key window（便签承接），
    /// 系统焦点滞留便签会让注入的 Cmd+V 错投。做法：activate 原应用 + 轮询
    /// AX 系统焦点直至确认落在目标应用，返回 true 并在**同一调用栈**内注入
    /// （隔一个 runloop 事件焦点可能回弹）。超时后若焦点可确认仍在本 app
    /// 则返回 false 跳过注入（剪贴板已写入，可手动粘贴），其余情况放行注入。
    private func makePasteReactivate() -> (() -> Bool)? {
        guard let app = appToReactivate else { return nil }
        return {
            app.activate(options: [])
            let deadline = Date().addingTimeInterval(0.3)
            let myPID = ProcessInfo.processInfo.processIdentifier
            while Date() < deadline {
                if Self.axFocusedPID() == app.processIdentifier { return true }
                RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.002))
            }
            return Self.axFocusedPID() != myPID
        }
    }

    /// AX 系统键盘焦点所在应用的 pid；读不到（无权限/无焦点）返回 nil。
    private static func axFocusedPID() -> pid_t? {
        let systemWide = AXUIElementCreateSystemWide()
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(systemWide, kAXFocusedApplicationAttribute as CFString, &ref) == .success,
              let app = ref else {
            return nil
        }
        var pid: pid_t = 0
        AXUIElementGetPid(app as! AXUIElement, &pid)
        return pid
    }

    /// 统一粘贴链路（回车 / 双击共用）：blob 补全 + 写剪贴板 + 关面板 + 焦点交还 + 注入 Cmd+V。
    /// 统一粘贴链路（回车 / 双击 / 右键共用）：blob 补全 + 写剪贴板 + 关面板 + 焦点交还 + 注入 Cmd+V。
    /// 写入成功后按入口处置历史：本应用自己写回的变化不入库，从历史取的条目置顶。
    private func pasteEntry(_ entry: ClipboardEntry, origin: PasteOrigin) {
        var entryToPaste = entry
        // blob 类型可能未加载完整内容，先补全再写入
        switch entryToPaste.content {
        case .text(nil), .image(nil), .rtf(nil), .unknown(nil):
            if let fullContent = clipboardHistory?.fullContent(for: entryToPaste.id) {
                entryToPaste = entryToPaste.withContent(fullContent)
            }
        default:
            break
        }

        let reactivate = makePasteReactivate()
        // 需要交还焦点时，同步抑制便签承接 key window（掐灭 orderOut 后的焦点回弹），
        // 抑制自愈（0.5s），无焦点交还的路径（光标在自家便签）不抑制。
        if reactivate != nil {
            PanelKeySuppression.begin()
        }
        let written = pasteService.paste(
            entry: entryToPaste,
            close: { [weak self] in self?.hide() },
            reactivate: reactivate
        )
        // 未写入（内容未加载）时剪贴板没变化，无需处置历史。
        guard written else { return }

        switch Self.historyPasteEffect(for: origin, entry: entry) {
        case .skipSelfWrite:
            clipboardHistory?.skipCurrentPasteboardChange()
        case .skipSelfWriteAndMarkUsed(let entryID):
            clipboardHistory?.skipCurrentPasteboardChange()
            clipboardHistory?.markEntryUsed(entryID)
        }
    }

    private func pasteSelectedClipboardEntry() {
        guard let uiState, let clipboardHistory else { return }
        let entries = uiState.filteredEntries(from: clipboardHistory.entries)
        guard let selectedID = uiState.selectedEntryID,
              let entry = entries.first(where: { $0.id == selectedID }) else {
            return
        }
        pasteEntry(entry, origin: .history)
    }

    private func stopKeyMonitor() {
        if let keyEventMonitor {
            NSEvent.removeMonitor(keyEventMonitor)
        }
        keyEventMonitor = nil
    }

    private func navigateQuickPhrase(down: Bool) {
        guard let quickPhraseState else { return }
        guard let quickPhrases else { return }
        let phrases = quickPhrases.filtered(searchText: quickPhraseState.searchText, group: quickPhraseState.selectedGroup)
        guard !phrases.isEmpty else { return }

        if let selectedID = quickPhraseState.selectedPhraseID,
           let currentIndex = phrases.firstIndex(where: { $0.id == selectedID }) {
            if down && currentIndex < phrases.count - 1 {
                quickPhraseState.selectedPhraseID = phrases[currentIndex + 1].id
            } else if !down && currentIndex > 0 {
                quickPhraseState.selectedPhraseID = phrases[currentIndex - 1].id
            }
        } else {
            quickPhraseState.selectedPhraseID = (down ? phrases.first : phrases.last)?.id
        }
    }

    private func navigateQuickPhraseGroup(forward: Bool) {
        guard let quickPhraseState else { return }
        guard let quickPhrases else { return }
        let groups: [String?] = [nil] + quickPhrases.allGroups()
        let currentIndex = groups.firstIndex(where: { $0 == quickPhraseState.selectedGroup }) ?? 0
        if forward && currentIndex < groups.count - 1 {
            quickPhraseState.selectedGroup = groups[currentIndex + 1]
        } else if !forward && currentIndex > 0 {
            quickPhraseState.selectedGroup = groups[currentIndex - 1]
        }
    }

    private func pasteSelectedQuickPhrase() {
        guard let quickPhraseState else { return }
        guard let selectedID = quickPhraseState.selectedPhraseID else { return }
        guard let quickPhrases else { return }
        let phrases = quickPhrases.filtered(searchText: quickPhraseState.searchText, group: quickPhraseState.selectedGroup)
        guard let phrase = phrases.first(where: { $0.id == selectedID }) else { return }

        let entry = ClipboardEntry(
            id: UUID(),
            createdAt: Date(),
            type: .text,
            preview: String(phrase.content.prefix(80)),
            sourceAppBundleID: nil,
            sourceAppName: nil,
            content: .text(phrase.content),
            thumbnailData: nil,
            blobSize: nil,
            imageWidth: nil,
            imageHeight: nil,
            contentHash: nil
        )
        pasteEntry(entry, origin: .quickPhrase)
    }
}
