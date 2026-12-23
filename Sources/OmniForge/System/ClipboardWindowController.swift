import AppKit
import ApplicationServices
import Carbon
import Combine
import SwiftUI

@MainActor
final class ClipboardWindowController: NSObject, NSWindowDelegate {
    /// 粘贴入口：决定粘贴成功后是否把该条历史置顶。
    enum PasteOrigin {
        case history
        case quickPhrase
    }

    /// 从历史取的条目置顶；快捷短语不是从历史里选的，不改动历史（即使历史里有相同文本）。
    /// 跳过「本应用自己写回剪贴板」对所有入口一视同仁，由 pasteEntry 统一承担。
    nonisolated static func shouldPinEntryPasted(from origin: PasteOrigin) -> Bool {
        origin == .history
    }

    private final class KeyablePanel: NSPanel {
        override var canBecomeKey: Bool { true }
        override var canBecomeMain: Bool { false }
    }

    /// 粘贴目标决策：区分自家文本编辑窗口、第三方非激活悬浮进程与常规外部应用。
    enum PasteTargetDecision: Equatable {
        /// 光标在本应用的文本编辑窗口（如便签、翻译窗）
        case selfTextWindow
        /// 光标在第三方非激活悬浮进程（如 Spotlight / Raycast 等 `.accessory`/`.prohibited` 进程）：
        /// 不可激活底层 frontmost 应用，否则会关闭悬浮窗，仅等待系统焦点自然回归该 PID。
        case externalFloatingProcess(pid_t)
        /// 光标在外部常规应用（需要激活并等待焦点回归）
        case externalRegularApp(pid_t)
        /// 无可用目标（兜底）
        case none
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
    private weak var selfWindowToRestore: NSWindow?
    private weak var selfResponderToRestore: NSResponder?
    private var floatingFocusedPIDToRestore: pid_t?
    private var keyEventMonitor: Any?
    private var activeAppObserver: Any?
    private var lastNonSelfActiveApp: NSRunningApplication?
    private var isProgrammaticDismiss = false
    private var isPasting = false
    private var tabSelectionCancellable: AnyCancellable?
    private var isProgrammaticTabSelection = false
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
        guard !isPasting else { return }
        if panel.isVisible {
            hide()
        } else {
            show()
        }
    }

    func show() {
        guard !isPasting else { return }
        // 从 AppState 刷新可选 Manager（安装/卸载后可能变化）
        clipboardHistory = appState.clipboardHistory
        quickPhrases = appState.quickPhrases
        guard clipboardHistory != nil || quickPhrases != nil else { return }

        let desiredTabs = currentAvailableTabs()
        // releaseViewSession 可能把 panel 压成 1×1；show 前/后都恢复记忆 frame 并校正屏外位置。
        ensureValidVisibleFrame()
        if panel.isVisible {
            if tabState?.availableTabs != desiredTabs {
                installView()
                ensureValidVisibleFrame()
                selectDefaultTabAndResetSession()
            } else {
                requestSearchFocus()
            }
            panel.orderFrontRegardless()
            panel.makeKey()
            return
        }
        // 记录粘贴目标：须早于 makeKey（面板持焦后焦点信号已被污染），
        // 且仅在首次呼出时记录（面板已可见的分支不覆盖已有会话状态）。
        rememberPreviousApp()
        installViewIfNeeded()
        // 重新挂 content 后 AppKit 可能再次改写 frame，装载后再校正一次。
        ensureValidVisibleFrame()
        selectDefaultTabAndResetSession()
        updatePasteTargetName()
        requestSearchFocus()
        startKeyMonitor()
        panel.makeKeyAndOrderFront(nil)
        panel.orderFrontRegardless()
        ensureValidVisibleFrame()
        // 注意：不要在此处 NSApp.activate —— 面板为 nonactivating，原应用保持前台与键盘焦点，
        // 粘贴时注入 Cmd+V 才能直接命中原输入框（对齐 Maccy 策略）。
    }

    private func currentAvailableTabs() -> [TabPanel] {
        var tabs: [TabPanel] = []
        if clipboardHistory != nil { tabs.append(.clipboard) }
        if quickPhrases != nil { tabs.append(.quickPhrase) }
        return tabs
    }

    private func selectDefaultTabAndResetSession() {
        guard let tabState else { return }
        isProgrammaticTabSelection = true
        tabState.selectedTab = tabState.availableTabs.contains(.clipboard)
            ? .clipboard
            : (tabState.availableTabs.first ?? .clipboard)
        isProgrammaticTabSelection = false
        resetCurrentTabState()
        selectInitialEntryForCurrentTab()
    }

    private func handleTabDidChange() {
        guard tabState != nil else { return }
        resetCurrentTabState()
        selectInitialEntryForCurrentTab()
        requestSearchFocus()
    }

    private func selectInitialEntryForCurrentTab() {
        guard let tabState else { return }
        switch tabState.selectedTab {
        case .clipboard:
            guard let uiState, let clipboardHistory else { return }
            let entries = filteredClipboardEntries(uiState: uiState, history: clipboardHistory)
            uiState.updateSelectionIfNeeded(in: entries)
        case .quickPhrase:
            guard let quickPhraseState, let quickPhrases else { return }
            let phrases = quickPhrases.filtered(
                searchText: quickPhraseState.searchText,
                group: quickPhraseState.selectedGroup
            )
            quickPhraseState.selectedPhraseID = phrases.first?.id
        }
    }

    private func resetCurrentTabState() {
        guard let tabState else { return }
        switch tabState.selectedTab {
        case .clipboard:
            uiState?.resetForNewSession()
        case .quickPhrase:
            quickPhraseState?.resetForNewSession()
        }
    }

    private func requestSearchFocus() {
        guard let tabState else { return }
        switch tabState.selectedTab {
        case .clipboard:
            uiState?.requestSearchFocus()
        case .quickPhrase:
            quickPhraseState?.requestSearchFocus()
        }
    }

    private func updatePasteTargetName() {
        let appName = pasteTargetDisplayName()
        uiState?.pasteTargetAppName = appName
        quickPhraseState?.updatePasteTargetName(appName)
    }

    /// 「将粘贴到 XXX」显示名与实际注入目标保持一致：
    /// 依据呼出面板时已经快照记录的目标返回，避免面板持焦后二次探测造成偏差。
    private func pasteTargetDisplayName() -> String? {
        if selfWindowToRestore != nil {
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
        guard let tabState else { return }

        switch tabState.selectedTab {
        case .clipboard:
            if let uiState, !uiState.searchText.isEmpty {
                uiState.searchText = ""
                uiState.requestSearchFocus()
                return
            }
        case .quickPhrase:
            if let quickPhraseState, !quickPhraseState.searchText.isEmpty {
                quickPhraseState.searchText = ""
                quickPhraseState.requestSearchFocus()
                return
            }
        }

        hide()
    }

    private func installView() {
        var availableTabs: [TabPanel] = []
        let clipboardView: ClipboardHistoryView?
        if let clipboardHistory {
            let state = ClipboardOverlayState()
            self.uiState = state
            availableTabs.append(.clipboard)
            clipboardView = ClipboardHistoryView(
                history: clipboardHistory,
                l10n: l10n,
                uiState: state,
                onRequestClose: { [weak self] in
                    self?.hide()
                },
                onPasteEntry: { [weak self] entry in
                    self?.pasteEntry(entry, origin: .history)
                }
            )
        } else {
            self.uiState = nil
            clipboardView = nil
        }

        let tabState = TabPanelState(availableTabs: availableTabs + (quickPhrases != nil ? [.quickPhrase] : []))
        guard !tabState.availableTabs.isEmpty, clipboardHistory != nil || quickPhrases != nil else { return }

        let quickPhraseView: QuickPhraseView?
        if let quickPhrases {
            let state = QuickPhraseOverlayState()
            self.quickPhraseState = state
            quickPhraseView = QuickPhraseView(
                manager: quickPhrases,
                uiState: state,
                tabState: tabState,
                l10n: l10n,
                onRequestClose: { [weak self] in
                    self?.hide()
                },
                onPasteEntry: { [weak self] entry in
                    self?.pasteEntry(entry, origin: .quickPhrase)
                }
            )
        } else {
            self.quickPhraseState = nil
            quickPhraseView = nil
        }

        self.tabState = tabState
        tabSelectionCancellable = tabState.$selectedTab
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self, !self.isProgrammaticTabSelection else { return }
                self.handleTabDidChange()
            }

        // 直接挂 contentView（不经 NSHostingController）：拖动由 WindowDragHostingView 承担。
        panel.contentView = WindowDragHostingView(
            rootView: AnyView(TabPanelView(
                tabState: tabState,
                clipboardView: clipboardView,
                quickPhraseView: quickPhraseView
            ))
        )
    }

    private func installViewIfNeeded() {
        // 不能以 contentView 判空：NSWindow 自带默认空白 content view（非 nil），
        // 而 releaseViewSession 会显式置 nil；会话安装状态以 tabState 为准。
        guard tabState == nil else { return }
        installView()
    }

    /// 粘贴目标纯决策核心（可单测）。
    nonisolated static func resolvePasteTarget(
        selfHoldsTextFocus: Bool,
        axFocusedPID: pid_t?,
        axFocusedAppPolicy: NSApplication.ActivationPolicy?,
        frontmostPID: pid_t?,
        frontmostIsSelf: Bool,
        lastNonSelfPID: pid_t?,
        selfPID: pid_t
    ) -> PasteTargetDecision {
        if selfHoldsTextFocus {
            return .selfTextWindow
        }
        if let axPID = axFocusedPID, axPID != selfPID {
            if frontmostPID == nil || axPID != frontmostPID {
                if axFocusedAppPolicy == nil || axFocusedAppPolicy != .regular {
                    return .externalFloatingProcess(axPID)
                }
                if axFocusedAppPolicy == .regular {
                    return .externalRegularApp(axPID)
                }
            }
        }
        if frontmostIsSelf {
            if let lastNonSelfPID {
                return .externalRegularApp(lastNonSelfPID)
            }
            return .none
        }
        if let frontmostPID {
            return .externalRegularApp(frontmostPID)
        }
        return .none
    }

    /// 记录呼出面板前的应用，仅用于「将粘贴到 XXX」的名称展示；
    /// 同时决定粘贴后是否要把系统焦点交还原应用 / 自家编辑窗 / 第三方悬浮窗。
    private func rememberPreviousApp() {
        let axPID = Self.axFocusedPID()
        let frontmost = NSWorkspace.shared.frontmostApplication
        let selfPID = ProcessInfo.processInfo.processIdentifier
        let activeSelfKeyWindow = (NSApp.keyWindow !== panel) ? NSApp.keyWindow : nil
        let selfTextFocus = Self.holdsKeyboardFocus(
            axFocusedPID: axPID,
            keyWindow: activeSelfKeyWindow,
            selfPID: selfPID
        )
        let liveLastExternalApp = lastNonSelfActiveApp.flatMap { $0.isTerminated ? nil : $0 }
        let axApp = axPID.flatMap { NSRunningApplication(processIdentifier: $0) }
        let decision = Self.resolvePasteTarget(
            selfHoldsTextFocus: selfTextFocus,
            axFocusedPID: axPID,
            axFocusedAppPolicy: axApp?.activationPolicy,
            frontmostPID: frontmost?.processIdentifier,
            frontmostIsSelf: isSelfApp(frontmost),
            lastNonSelfPID: liveLastExternalApp?.processIdentifier,
            selfPID: selfPID
        )

        switch decision {
        case .selfTextWindow:
            // 输入光标在本 app 的文本输入（便签/翻译编辑中）：记住目标窗口与控件以便关闭面板后精确恢复。
            selfWindowToRestore = activeSelfKeyWindow
            selfResponderToRestore = activeSelfKeyWindow?.firstResponder
            floatingFocusedPIDToRestore = nil
            previousActiveApp = liveLastExternalApp
            appToReactivate = nil
        case .externalFloatingProcess(let pid):
            floatingFocusedPIDToRestore = pid
            selfWindowToRestore = nil
            selfResponderToRestore = nil
            previousActiveApp = axApp ?? frontmost
            appToReactivate = nil
        case .externalRegularApp(let pid):
            let resolvedApp: NSRunningApplication?
            if frontmost?.processIdentifier == pid {
                resolvedApp = frontmost
            } else if axApp?.processIdentifier == pid {
                resolvedApp = axApp
            } else if liveLastExternalApp?.processIdentifier == pid {
                resolvedApp = liveLastExternalApp
            } else {
                resolvedApp = NSRunningApplication(processIdentifier: pid)
            }
            selfWindowToRestore = nil
            selfResponderToRestore = nil
            floatingFocusedPIDToRestore = nil
            previousActiveApp = resolvedApp
            appToReactivate = resolvedApp
        case .none:
            selfWindowToRestore = nil
            selfResponderToRestore = nil
            floatingFocusedPIDToRestore = nil
            previousActiveApp = nil
            appToReactivate = nil
        }
    }

    /// 判断输入光标是否落在本应用文本输入上的纯函数核心（可单测）。
    /// 不能只看前台应用：便签是 nonactivating 面板，可持光标输入而前台仍是别家 app；
    /// 也不能只看 NSApp.keyWindow：后台 app 的 keyWindow 可能残留旧值（假阳性）。
    /// 双保险：AX 焦点应用是本 app 且 key window 的 first responder 是文本视图。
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
        selfWindowToRestore = nil
        selfResponderToRestore = nil
        floatingFocusedPIDToRestore = nil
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
        tabSelectionCancellable = nil
        uiState = nil
        quickPhraseState = nil
        tabState = nil
    }

    private func startActiveAppObserver() {
        guard activeAppObserver == nil else { return }
        if let current = NSWorkspace.shared.frontmostApplication, !isSelfApp(current) {
            self.lastNonSelfActiveApp = current
        }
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
        if app.processIdentifier == ProcessInfo.processInfo.processIdentifier {
            return true
        }
        if let selfBundleID = Bundle.main.bundleIdentifier, app.bundleIdentifier == selfBundleID {
            return true
        }
        return false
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

    /// 面板本地按键监听器是否应接管本次按键事件（纯函数，便于单测）。
    /// 以下场景一律放行给系统/输入法/弹窗自行处理：
    /// - 面板不可见、非 key window、或正在展示子弹窗（如快捷短语编辑器 Sheet）；
    /// - 第一响应者处于输入法组词态（`hasMarkedText()` 为 true），避免拼音按回车/Esc/方向键被误截胡；
    /// - 携带 Command/Control/Option 修饰键，或除 Shift+Tab 外的 Shift 组合键（保护文本选区快捷键）。
    nonisolated static func shouldInterceptKeyEvent(
        isPanelVisible: Bool,
        isPanelKeyWindow: Bool,
        hasAttachedSheet: Bool,
        firstResponderHasMarkedText: Bool,
        modifierFlags: NSEvent.ModifierFlags,
        keyCode: UInt16
    ) -> Bool {
        guard isPanelVisible, isPanelKeyWindow, !hasAttachedSheet, !firstResponderHasMarkedText else {
            return false
        }
        let blockingModifiers: NSEvent.ModifierFlags = [.command, .control, .option]
        guard modifierFlags.intersection(blockingModifiers).isEmpty else {
            return false
        }
        if keyCode != UInt16(kVK_Tab), modifierFlags.contains(.shift) {
            return false
        }
        return true
    }

    private func startKeyMonitor() {
        guard keyEventMonitor == nil else { return }
        keyEventMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            guard let tabState = self.tabState else { return event }

            let hasMarkedText = (self.panel.firstResponder as? NSTextInputClient)?.hasMarkedText() ?? false
            guard Self.shouldInterceptKeyEvent(
                isPanelVisible: self.panel.isVisible,
                isPanelKeyWindow: self.panel.isKeyWindow,
                hasAttachedSheet: self.panel.attachedSheet != nil,
                firstResponderHasMarkedText: hasMarkedText,
                modifierFlags: event.modifierFlags,
                keyCode: event.keyCode
            ) else {
                return event
            }

            // Tab 切换（仅多 Tab 可用时切换；统一由 tabState.$selectedTab 触发重置/选中首条/聚焦）
            if event.keyCode == UInt16(kVK_Tab) {
                guard tabState.availableTabs.count > 1 else { return nil }
                if event.modifierFlags.contains(.shift) {
                    tabState.selectPreviousTab()
                } else {
                    tabState.selectNextTab()
                }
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
        let entries = filteredClipboardEntries(uiState: uiState, history: clipboardHistory)
        uiState.moveSelection(in: entries, direction: direction)
    }

    private func filteredClipboardEntries(
        uiState: ClipboardOverlayState,
        history: ClipboardHistoryManager
    ) -> [ClipboardEntry] {
        let matchingIDs = history.matchingEntryIDs(for: uiState.searchText)
        return uiState.filteredEntries(from: history.entries, matchingIDs: matchingIDs)
    }

    /// 等待外部应用（常规应用或第三方悬浮进程）稳定承接键盘焦点后再允许注入 Cmd+V。
    /// - `minSettleInterval`：强制最小退场稳定窗口，避免 0ms 同步发射导致 `orderOut` 未 flush 或目标应用吞键；
    /// - `modifierWaitLimit`：若呼出快捷键的物理修饰键（Shift/Option/Control）尚未松开，最多等待至该上限。
    nonisolated static func waitForExternalFocusHandoff(
        targetPID: pid_t,
        selfPID: pid_t,
        timeout: TimeInterval = 0.35,
        minSettleInterval: TimeInterval = 0.03,
        modifierWaitLimit: TimeInterval = 0.12,
        now: () -> Date = Date.init,
        step: () -> Void = {
            let started = ProcessInfo.processInfo.systemUptime
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.002))
            if ProcessInfo.processInfo.systemUptime - started < 0.001 {
                Thread.sleep(forTimeInterval: 0.001)
            }
        },
        currentAXFocusedPID: () -> pid_t? = { ClipboardWindowController.axFocusedPID() },
        hasConflictingModifiers: () -> Bool = { ClipboardWindowController.hasConflictingPhysicalModifiers() }
    ) -> Bool {
        let start = now()
        while true {
            let elapsed = now().timeIntervalSince(start)
            if elapsed >= timeout {
                break
            }
            let currentPID = currentAXFocusedPID()
            let settled = elapsed >= minSettleInterval
            let modifiersReady = !hasConflictingModifiers() || elapsed >= modifierWaitLimit
            if settled && modifiersReady && currentPID == targetPID {
                return true
            }
            step()
        }
        return currentAXFocusedPID() != selfPID
    }

    /// 等待自家原编辑窗口（便签/翻译窗）重新成为 key window 并完成退场稳定后再注入 Cmd+V。
    nonisolated static func waitForSelfWindowFocusRestore(
        selfPID: pid_t,
        timeout: TimeInterval = 0.2,
        minSettleInterval: TimeInterval = 0.025,
        modifierWaitLimit: TimeInterval = 0.12,
        now: () -> Date = Date.init,
        step: () -> Void = {
            let started = ProcessInfo.processInfo.systemUptime
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.002))
            if ProcessInfo.processInfo.systemUptime - started < 0.001 {
                Thread.sleep(forTimeInterval: 0.001)
            }
        },
        isTargetWindowKey: () -> Bool,
        currentAXFocusedPID: () -> pid_t? = { ClipboardWindowController.axFocusedPID() },
        hasConflictingModifiers: () -> Bool = { ClipboardWindowController.hasConflictingPhysicalModifiers() }
    ) -> Bool {
        let start = now()
        while true {
            let elapsed = now().timeIntervalSince(start)
            if elapsed >= timeout {
                break
            }
            let settled = elapsed >= minSettleInterval
            let modifiersReady = !hasConflictingModifiers() || elapsed >= modifierWaitLimit
            let axPID = currentAXFocusedPID()
            if settled && modifiersReady && isTargetWindowKey() && (axPID == nil || axPID == selfPID) {
                return true
            }
            step()
        }
        return isTargetWindowKey()
    }

    nonisolated private static func hasConflictingPhysicalModifiers() -> Bool {
        let flags = CGEventSource.flagsState(.hidSystemState)
        let conflicting: CGEventFlags = [.maskShift, .maskAlternate, .maskControl]
        return !flags.intersection(conflicting).isEmpty
    }

    /// 构造粘贴后的焦点交还动作：必须在 close（dismiss 会清空状态）之前捕获目标。
    ///
    /// 面板 orderOut 后 AppKit 会在本 app 内解析新 key window（便签/翻译窗/设置窗承接），
    /// 系统焦点滞留自家窗口会让注入的 Cmd+V 错投或被跳过。确认焦点归还且过完稳定窗口后，
    /// 在**同一调用栈**内立即注入（隔一个 runloop 事件焦点可能回弹）。
    private func makePasteReactivate() -> (() -> Bool)? {
        if let app = appToReactivate {
            return {
                if #available(macOS 14.0, *), NSApp.isActive {
                    NSApp.yieldActivation(to: app)
                }
                _ = app.activate(options: [.activateIgnoringOtherApps])
                return Self.waitForExternalFocusHandoff(
                    targetPID: app.processIdentifier,
                    selfPID: ProcessInfo.processInfo.processIdentifier
                )
            }
        }
        if let floatingPID = floatingFocusedPIDToRestore {
            return {
                Self.waitForExternalFocusHandoff(
                    targetPID: floatingPID,
                    selfPID: ProcessInfo.processInfo.processIdentifier
                )
            }
        }
        if let targetWindow = selfWindowToRestore {
            weak var weakWindow = targetWindow
            weak var weakResponder = selfResponderToRestore
            return {
                guard let targetWindow = weakWindow, targetWindow.isVisible else { return false }
                targetWindow.makeKeyAndOrderFront(nil)
                if let targetResponder = weakResponder,
                   targetWindow.firstResponder !== targetResponder,
                   targetResponder.acceptsFirstResponder {
                    targetWindow.makeFirstResponder(targetResponder)
                }
                return Self.waitForSelfWindowFocusRestore(
                    selfPID: ProcessInfo.processInfo.processIdentifier,
                    isTargetWindowKey: { targetWindow.isVisible && targetWindow.isKeyWindow }
                )
            }
        }
        let selfPID = ProcessInfo.processInfo.processIdentifier
        return {
            // 无明确外部目标时（如冷启动尚未切走），仍须等待退场稳定并确认焦点不在本应用，
            // 严禁 0ms 无条件盲发 Cmd+V。
            let start = ProcessInfo.processInfo.systemUptime
            while ProcessInfo.processInfo.systemUptime - start < 0.03 {
                RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.002))
                Thread.sleep(forTimeInterval: 0.001)
            }
            if Self.hasConflictingPhysicalModifiers() {
                while Self.hasConflictingPhysicalModifiers()
                    && ProcessInfo.processInfo.systemUptime - start < 0.12 {
                    RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.002))
                    Thread.sleep(forTimeInterval: 0.001)
                }
            }
            guard let axPID = Self.axFocusedPID() else { return false }
            return axPID != selfPID
        }
    }

    /// AX 系统键盘焦点所在应用的 pid；读不到（无权限/无焦点）返回 nil。
    nonisolated private static func axFocusedPID() -> pid_t? {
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

    /// 统一粘贴链路（回车 / 双击 / 右键共用）：blob 补全 + 写剪贴板 + 关面板 + 焦点交还 + 注入 Cmd+V。
    /// 写入成功后按入口处置历史：本应用自己写回的变化不入库，从历史取的条目置顶。
    private func pasteEntry(_ entry: ClipboardEntry, origin: PasteOrigin) {
        guard !isPasting else { return }
        isPasting = true
        var suppressionStarted = false
        defer {
            if suppressionStarted {
                PanelKeySuppression.end()
            }
            isPasting = false
        }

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

        let shouldSuppressSelfWindows = (selfWindowToRestore == nil)
        let reactivate = makePasteReactivate()
        // 暂停 → 写入 → 恢复必须包住写入本身：粘贴链路内部会先关面板，
        // 关面板可能跑 runloop 让在途采集回流，写完之后再暂停就来不及了。
        // 仅在写入成功、即将 orderOut 且需要交还外部焦点时开启抑制，结束后立即 end()。
        var written = false
        let write = {
            written = self.pasteService.paste(
                entry: entryToPaste,
                close: { [weak self] in
                    if shouldSuppressSelfWindows {
                        PanelKeySuppression.begin()
                        suppressionStarted = true
                    }
                    self?.hide()
                },
                reactivate: reactivate
            )
        }
        if let clipboardHistory {
            clipboardHistory.performSelfInitiatedPasteboardWrite(write)
        } else {
            write()
        }
        // 未写入（内容未加载）时剪贴板没变化，无需处置历史。
        guard written else { return }

        if Self.shouldPinEntryPasted(from: origin) {
            clipboardHistory?.markEntryUsed(entry.id)
        }
    }

    /// 回车粘贴时的目标条目解析：优先匹配当前选中项；选中尚未同步或不在过滤列表中时回退首条。
    nonisolated static func resolvedEntryToPaste(
        selectedID: UUID?,
        in entries: [ClipboardEntry]
    ) -> ClipboardEntry? {
        if let selectedID, let matched = entries.first(where: { $0.id == selectedID }) {
            return matched
        }
        return entries.first
    }

    /// 快捷短语回车粘贴时的目标条目解析：优先匹配当前选中项；否则回退首条。
    nonisolated static func resolvedPhraseToPaste(
        selectedID: UUID?,
        in phrases: [QuickPhraseEntry]
    ) -> QuickPhraseEntry? {
        if let selectedID, let matched = phrases.first(where: { $0.id == selectedID }) {
            return matched
        }
        return phrases.first
    }

    private func pasteSelectedClipboardEntry() {
        guard let uiState, let clipboardHistory else { return }
        let entries = filteredClipboardEntries(uiState: uiState, history: clipboardHistory)
        guard let entry = Self.resolvedEntryToPaste(selectedID: uiState.selectedEntryID, in: entries) else {
            return
        }
        uiState.selectedEntryID = entry.id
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
        guard let quickPhrases else { return }
        let phrases = quickPhrases.filtered(searchText: quickPhraseState.searchText, group: quickPhraseState.selectedGroup)
        guard let phrase = Self.resolvedPhraseToPaste(selectedID: quickPhraseState.selectedPhraseID, in: phrases) else {
            return
        }
        quickPhraseState.selectedPhraseID = phrase.id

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
