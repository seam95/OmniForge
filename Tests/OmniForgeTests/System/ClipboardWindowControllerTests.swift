import Carbon
import Combine
import XCTest
@testable import OmniForge

@MainActor
final class ClipboardWindowControllerTests: XCTestCase {
    func test_toggleShowsAndHidesWindow() {
        let controller = ClipboardWindowController(state: makeState())

        XCTAssertFalse(controller.isVisible)

        controller.toggleVisibility()

        XCTAssertTrue(controller.isVisible)

        controller.toggleVisibility()

        XCTAssertFalse(controller.isVisible)
    }

    func test_escapeKeyClosesWindow() {
        let state = makeState()
        let controller = ClipboardWindowController(state: state)

        controller.show()
        defer { controller.hide() }

        XCTAssertTrue(controller.isVisible)

        controller.handleEscapeKey()

        XCTAssertFalse(controller.isVisible)
    }

    func test_windowResigningKeyClosesWindow() {
        let state = makeState()
        let controller = ClipboardWindowController(state: state)

        controller.show()
        defer { controller.hide() }

        let title = state.l10n.s.clipboardTitle
        guard let window = NSApp.windows.first(where: { $0.title == title }) else {
            XCTFail("Window not found")
            return
        }

        controller.windowDidResignKey(Notification(name: NSWindow.didResignKeyNotification, object: window))

        XCTAssertFalse(controller.isVisible)
    }

    func test_windowIsBorderlessAndHidesTrafficLights() {
        let state = makeState()
        let controller = ClipboardWindowController(state: state)

        controller.show()
        defer { controller.hide() }

        let title = state.l10n.s.clipboardTitle
        guard let window = NSApp.windows.first(where: { $0.title == title }) else {
            XCTFail("Window not found")
            return
        }

        XCTAssertTrue(window.styleMask.contains(.borderless))
        // macOS 27 起系统背景拖动对无边框面板失效；拖动由 WindowDragHostingView 自实现。
        XCTAssertFalse(window.isMovableByWindowBackground)
        XCTAssertTrue(window.contentView is WindowDragHostingView)
        XCTAssertEqual(window.standardWindowButton(.closeButton), nil)
        XCTAssertEqual(window.standardWindowButton(.miniaturizeButton), nil)
        XCTAssertEqual(window.standardWindowButton(.zoomButton), nil)
    }

    func test_showKeepsLastWindowPosition() {
        let state = makeState()
        let controller = ClipboardWindowController(state: state)

        controller.show()
        defer { controller.hide() }

        let title = state.l10n.s.clipboardTitle
        guard let window = NSApp.windows.first(where: { $0.title == title }) else {
            XCTFail("Window not found")
            return
        }

        let movedOrigin = NSPoint(x: window.frame.origin.x + 80, y: window.frame.origin.y + 80)
        window.setFrameOrigin(movedOrigin)

        controller.hide()
        controller.show()

        XCTAssertEqual(window.frame.origin.x, movedOrigin.x, accuracy: 0.5)
        XCTAssertEqual(window.frame.origin.y, movedOrigin.y, accuracy: 0.5)
    }

    func test_hideReleasesContentViewControllerAndShowCreatesNewSession() {
        let clipboardStore = FakeClipboardStore(entries: [])
        let quickPhraseStore = FakeQuickPhraseStore()
        let state = makeState(
            clipboardStore: clipboardStore,
            quickPhraseStore: quickPhraseStore
        )
        var clearCount = 0
        let controller = ClipboardWindowController(
            state: state,
            clearImageCache: { clearCount += 1 }
        )
        let panel = tryUnwrapPanel(from: controller)

        XCTAssertFalse(panel.contentView is WindowDragHostingView)

        weak var initialContentView: NSView?
        autoreleasepool {
            controller.show()
            initialContentView = panel.contentView
            XCTAssertNotNil(initialContentView)
            XCTAssertTrue(initialContentView is WindowDragHostingView)
            XCTAssertTrue(hasUIState(controller))

            controller.hide()

            XCTAssertNil(panel.contentView)
            XCTAssertFalse(hasUIState(controller))
        }

        XCTAssertNil(initialContentView)
        XCTAssertEqual(clearCount, 1)
        XCTAssertEqual(clipboardStore.releaseMemoryCallCount, 1)
        XCTAssertEqual(quickPhraseStore.releaseMemoryCallCount, 1)

        controller.show()
        defer { controller.hide() }

        XCTAssertNotNil(panel.contentView)
        XCTAssertFalse(panel.contentView === initialContentView)
    }

    func test_windowIsNonActivatingPanelAndFloatsAboveStatusBar() {
        let state = makeState()
        let controller = ClipboardWindowController(state: state)

        controller.show()
        defer { controller.hide() }

        let title = state.l10n.s.clipboardTitle
        guard let window = NSApp.windows.first(where: { $0.title == title }) else {
            XCTFail("Window not found")
            return
        }

        XCTAssertTrue(window is NSPanel)
        XCTAssertTrue(window.styleMask.contains(.nonactivatingPanel))
        XCTAssertEqual(window.level, .statusBar)
        XCTAssertTrue((window as? NSPanel)?.isFloatingPanel == true)
        XCTAssertTrue(window.canBecomeKey)
        XCTAssertTrue(window.collectionBehavior.contains(.moveToActiveSpace))
        XCTAssertTrue(window.collectionBehavior.contains(.fullScreenAuxiliary))
    }

    // MARK: - 粘贴焦点恢复

    /// 判定核心：输入光标在本 app（AX 焦点=本 app 且 key window 是文本编辑）时粘贴目标即自家。
    /// 关键场景：便签是 nonactivating 面板，持光标输入时前台应用仍是别家——
    /// 此时也必须判定为「光标在便签」，否则粘贴会被错误交还给原前台应用。
    func test_holdsKeyboardFocus_trueWhenAXFocusIsSelfAndTextEditing() throws {
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 100, height: 50), styleMask: [.titled], backing: .buffered, defer: false)
        defer { panel.close() }
        let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 100, height: 50))
        panel.contentView = textView
        panel.makeFirstResponder(textView)
        let selfPID = ProcessInfo.processInfo.processIdentifier

        // AX 焦点在本 app（便签持光标）→ 判定成立（无论前台是谁）
        XCTAssertTrue(
            ClipboardWindowController.holdsKeyboardFocus(
                axFocusedPID: selfPID, keyWindow: panel, selfPID: selfPID
            )
        )
    }

    func test_holdsKeyboardFocus_falseWhenAXFocusIsOtherApp() throws {
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 100, height: 50), styleMask: [.titled], backing: .buffered, defer: false)
        defer { panel.close() }
        let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 100, height: 50))
        panel.contentView = textView
        panel.makeFirstResponder(textView)
        let selfPID = ProcessInfo.processInfo.processIdentifier

        // AX 焦点在别家 app：即使 NSApp.keyWindow 残留自家文本窗（后台 app 假阳性）也不成立
        XCTAssertFalse(
            ClipboardWindowController.holdsKeyboardFocus(
                axFocusedPID: selfPID + 1, keyWindow: panel, selfPID: selfPID
            )
        )
        // AX 读不到（无焦点/无权限）→ 不成立
        XCTAssertFalse(
            ClipboardWindowController.holdsKeyboardFocus(
                axFocusedPID: nil, keyWindow: panel, selfPID: selfPID
            )
        )
    }

    func test_holdsKeyboardFocus_falseWithoutKeyWindowOrTextResponder() {
        let selfPID = ProcessInfo.processInfo.processIdentifier

        // AX 焦点是本 app 但无 key window → 不成立
        XCTAssertFalse(
            ClipboardWindowController.holdsKeyboardFocus(
                axFocusedPID: selfPID, keyWindow: nil, selfPID: selfPID
            )
        )

        // key window 的 first responder 不是文本视图（光标不在文本输入）→ 不成立
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 100, height: 50), styleMask: [.titled], backing: .buffered, defer: false)
        defer { panel.close() }
        let button = NSButton(title: "x", target: nil, action: nil)
        panel.contentView = button
        panel.makeFirstResponder(button)
        XCTAssertFalse(
            ClipboardWindowController.holdsKeyboardFocus(
                axFocusedPID: selfPID, keyWindow: panel, selfPID: selfPID
            )
        )
    }

    func test_showRecordsFrontmostAppAsReactivationTarget() {
        let state = makeState()
        let controller = ClipboardWindowController(state: state)

        controller.show()
        defer { controller.hide() }

        // 测试进程自身不可能是前台 GUI 应用：恢复目标应与呼出时的前台应用一致，
        // 防止面板 orderOut 后焦点滞留自家其他 keyable 窗口（便签）。
        guard let frontmost = NSWorkspace.shared.frontmostApplication,
              frontmost.processIdentifier != ProcessInfo.processInfo.processIdentifier,
              frontmost.bundleIdentifier != Bundle.main.bundleIdentifier else {
            return
        }
        let reactivateTarget = mirrorValue(controller, label: "appToReactivate") as? NSRunningApplication
        let previousTarget = mirrorValue(controller, label: "previousActiveApp") as? NSRunningApplication
        XCTAssertEqual(reactivateTarget?.processIdentifier, frontmost.processIdentifier)
        XCTAssertEqual(previousTarget?.processIdentifier, frontmost.processIdentifier)
    }

    func test_dismissClearsReactivationTarget() {
        let state = makeState()
        let controller = ClipboardWindowController(state: state)

        controller.show()
        defer { controller.hide() }
        controller.hide()

        let reactivateTarget = mirrorValue(controller, label: "appToReactivate") as? NSRunningApplication
        let previousTarget = mirrorValue(controller, label: "previousActiveApp") as? NSRunningApplication
        XCTAssertNil(reactivateTarget)
        XCTAssertNil(previousTarget)
    }

    // MARK: - 粘贴成功后对历史的影响（两条入口的差异）

    /// 从历史面板粘贴：该条置顶（跳过「自己写回剪贴板」由 pasteEntry 统一承担）。
    func test_shouldPinEntryPasted_trueForHistory() {
        XCTAssertTrue(ClipboardWindowController.shouldPinEntryPasted(from: .history))
    }

    /// 快捷短语粘贴：不置顶，也不改动历史中已有的相同文本（不是从历史里选的）。
    func test_shouldPinEntryPasted_falseForQuickPhrase() {
        XCTAssertFalse(ClipboardWindowController.shouldPinEntryPasted(from: .quickPhrase))
    }

    // MARK: - 按键拦截边界（输入法组词态 / Sheet 弹窗 / 修饰键）

    func test_shouldInterceptKeyEvent_skipsWhenIMEMarkedTextOrSheetOrInactive() {
        // 正常态无修饰的回车/方向键/Esc 应拦截
        XCTAssertTrue(
            ClipboardWindowController.shouldInterceptKeyEvent(
                isPanelVisible: true,
                isPanelKeyWindow: true,
                hasAttachedSheet: false,
                firstResponderHasMarkedText: false,
                modifierFlags: [],
                keyCode: UInt16(kVK_Return)
            )
        )
        // Shift+Tab 允许切回上一个 Tab
        XCTAssertTrue(
            ClipboardWindowController.shouldInterceptKeyEvent(
                isPanelVisible: true,
                isPanelKeyWindow: true,
                hasAttachedSheet: false,
                firstResponderHasMarkedText: false,
                modifierFlags: [.shift],
                keyCode: UInt16(kVK_Tab)
            )
        )
        // 中文输入法组词态：放行回车/Esc/方向键
        for key in [kVK_Return, kVK_Escape, kVK_DownArrow, kVK_UpArrow] {
            XCTAssertFalse(
                ClipboardWindowController.shouldInterceptKeyEvent(
                    isPanelVisible: true,
                    isPanelKeyWindow: true,
                    hasAttachedSheet: false,
                    firstResponderHasMarkedText: true,
                    modifierFlags: [],
                    keyCode: UInt16(key)
                ),
                "输入法组词态不得截胡按键 keyCode=\(key)"
            )
        }
        // 有编辑弹窗 Sheet 时放行
        XCTAssertFalse(
            ClipboardWindowController.shouldInterceptKeyEvent(
                isPanelVisible: true,
                isPanelKeyWindow: true,
                hasAttachedSheet: true,
                firstResponderHasMarkedText: false,
                modifierFlags: [],
                keyCode: UInt16(kVK_Return)
            )
        )
        // 面板不是 key window 或不可见时放行
        XCTAssertFalse(
            ClipboardWindowController.shouldInterceptKeyEvent(
                isPanelVisible: true,
                isPanelKeyWindow: false,
                hasAttachedSheet: false,
                firstResponderHasMarkedText: false,
                modifierFlags: [],
                keyCode: UInt16(kVK_Return)
            )
        )
        // Shift+方向键 / Cmd+方向键 放行给文本选区与光标跳转
        XCTAssertFalse(
            ClipboardWindowController.shouldInterceptKeyEvent(
                isPanelVisible: true,
                isPanelKeyWindow: true,
                hasAttachedSheet: false,
                firstResponderHasMarkedText: false,
                modifierFlags: [.shift],
                keyCode: UInt16(kVK_DownArrow)
            )
        )
        XCTAssertFalse(
            ClipboardWindowController.shouldInterceptKeyEvent(
                isPanelVisible: true,
                isPanelKeyWindow: true,
                hasAttachedSheet: false,
                firstResponderHasMarkedText: false,
                modifierFlags: [.command],
                keyCode: UInt16(kVK_LeftArrow)
            )
        )
    }

    // MARK: - 单功能模式（仅启用剪贴板，未启用快捷短语）

    func test_showWithOnlyClipboardEnabled_installsContentViewWithoutQuickPhrases() {
        let state = makeClipboardOnlyState()
        let controller = ClipboardWindowController(state: state)
        let panel = tryUnwrapPanel(from: controller)

        controller.show()
        defer { controller.hide() }

        XCTAssertTrue(controller.isVisible)
        XCTAssertTrue(panel.contentView is WindowDragHostingView, "仅启用剪贴板时也必须正常装载内容视图，不得弹空白窗")
        XCTAssertTrue(hasUIState(controller))

        controller.handleEscapeKey()
        XCTAssertFalse(controller.isVisible, "单功能模式下 Esc 必须正常关闭面板")
    }

    // MARK: - 粘贴目标决策（自家编辑窗 / 第三方悬浮窗 / 外部常规应用）

    func test_resolvePasteTarget_coversSelfFloatingRegularAndFallbackCases() {
        let selfPID: pid_t = 100
        let frontmostPID: pid_t = 200
        let floatingPID: pid_t = 300
        let otherRegularPID: pid_t = 400
        let lastNonSelfPID: pid_t = 500

        XCTAssertEqual(
            ClipboardWindowController.resolvePasteTarget(
                selfHoldsTextFocus: true,
                axFocusedPID: selfPID,
                axFocusedAppPolicy: .accessory,
                frontmostPID: frontmostPID,
                frontmostIsSelf: false,
                lastNonSelfPID: lastNonSelfPID,
                selfPID: selfPID
            ),
            .selfTextWindow
        )
        // 第三方非激活悬浮窗（如 Spotlight/Raycast）：不拉起底层 frontmost 应用
        XCTAssertEqual(
            ClipboardWindowController.resolvePasteTarget(
                selfHoldsTextFocus: false,
                axFocusedPID: floatingPID,
                axFocusedAppPolicy: .accessory,
                frontmostPID: frontmostPID,
                frontmostIsSelf: false,
                lastNonSelfPID: lastNonSelfPID,
                selfPID: selfPID
            ),
            .externalFloatingProcess(floatingPID)
        )
        // AX 焦点在另一个常规应用：以实际持焦应用为准
        XCTAssertEqual(
            ClipboardWindowController.resolvePasteTarget(
                selfHoldsTextFocus: false,
                axFocusedPID: otherRegularPID,
                axFocusedAppPolicy: .regular,
                frontmostPID: frontmostPID,
                frontmostIsSelf: false,
                lastNonSelfPID: lastNonSelfPID,
                selfPID: selfPID
            ),
            .externalRegularApp(otherRegularPID)
        )
        // 前台是本应用且非自家文本编辑：回退 lastNonSelfPID
        XCTAssertEqual(
            ClipboardWindowController.resolvePasteTarget(
                selfHoldsTextFocus: false,
                axFocusedPID: selfPID,
                axFocusedAppPolicy: .accessory,
                frontmostPID: selfPID,
                frontmostIsSelf: true,
                lastNonSelfPID: lastNonSelfPID,
                selfPID: selfPID
            ),
            .externalRegularApp(lastNonSelfPID)
        )
        // 普通外部前台应用
        XCTAssertEqual(
            ClipboardWindowController.resolvePasteTarget(
                selfHoldsTextFocus: false,
                axFocusedPID: frontmostPID,
                axFocusedAppPolicy: .regular,
                frontmostPID: frontmostPID,
                frontmostIsSelf: false,
                lastNonSelfPID: lastNonSelfPID,
                selfPID: selfPID
            ),
            .externalRegularApp(frontmostPID)
        )
        // 无任何可用目标
        XCTAssertEqual(
            ClipboardWindowController.resolvePasteTarget(
                selfHoldsTextFocus: false,
                axFocusedPID: nil,
                axFocusedAppPolicy: nil,
                frontmostPID: selfPID,
                frontmostIsSelf: true,
                lastNonSelfPID: nil,
                selfPID: selfPID
            ),
            .none
        )
    }

    // MARK: - 焦点交还与稳定等待窗口（虚拟时钟，无睡眠）

    func test_waitForExternalFocusHandoff_respectsMinSettleInterval() {
        let base = Date(timeIntervalSinceReferenceDate: 0)
        var stepCount = 0

        let allowed = ClipboardWindowController.waitForExternalFocusHandoff(
            targetPID: 200,
            selfPID: 100,
            timeout: 0.35,
            minSettleInterval: 0.03,
            modifierWaitLimit: 0.12,
            now: { base.addingTimeInterval(Double(stepCount) * 0.01) },
            step: {
                stepCount += 1
            },
            currentAXFocusedPID: { 200 },
            hasConflictingModifiers: { false }
        )

        XCTAssertTrue(allowed)
        XCTAssertGreaterThanOrEqual(Double(stepCount) * 0.01, 0.03, "即使第 0ms AX 已指向目标，也必须等满退场稳定窗口")
        XCTAssertEqual(stepCount, 3)
    }

    func test_waitForExternalFocusHandoff_waitsForConflictingModifiersUpToLimit() {
        let base = Date(timeIntervalSince1970: 1_000)
        var elapsed: TimeInterval = 0
        let released = ClipboardWindowController.waitForExternalFocusHandoff(
            targetPID: 200,
            selfPID: 100,
            timeout: 0.35,
            minSettleInterval: 0.03,
            modifierWaitLimit: 0.12,
            now: { base.addingTimeInterval(elapsed) },
            step: { elapsed += 0.02 },
            currentAXFocusedPID: { 200 },
            hasConflictingModifiers: { elapsed < 0.08 }
        )
        XCTAssertTrue(released)
        XCTAssertEqual(elapsed, 0.08, accuracy: 0.001)

        // 若修饰键一直未松开，到达 modifierWaitLimit 后不再死等
        elapsed = 0
        let capped = ClipboardWindowController.waitForExternalFocusHandoff(
            targetPID: 200,
            selfPID: 100,
            timeout: 0.35,
            minSettleInterval: 0.03,
            modifierWaitLimit: 0.12,
            now: { base.addingTimeInterval(elapsed) },
            step: { elapsed += 0.02 },
            currentAXFocusedPID: { 200 },
            hasConflictingModifiers: { true }
        )
        XCTAssertTrue(capped)
        XCTAssertEqual(elapsed, 0.12, accuracy: 0.001)
    }

    func test_waitForExternalFocusHandoff_timeoutOutcomeDependsOnSelfPID() {
        let base = Date(timeIntervalSince1970: 1_000)
        var elapsed: TimeInterval = 0

        let stuckInSelf = ClipboardWindowController.waitForExternalFocusHandoff(
            targetPID: 200,
            selfPID: 100,
            timeout: 0.1,
            minSettleInterval: 0.03,
            modifierWaitLimit: 0.12,
            now: { base.addingTimeInterval(elapsed) },
            step: { elapsed += 0.02 },
            currentAXFocusedPID: { 100 },
            hasConflictingModifiers: { false }
        )
        XCTAssertFalse(stuckInSelf, "超时且确认焦点仍滞留本应用时必须放弃注入防错投")

        elapsed = 0
        let unreadableAX = ClipboardWindowController.waitForExternalFocusHandoff(
            targetPID: 200,
            selfPID: 100,
            timeout: 0.1,
            minSettleInterval: 0.03,
            modifierWaitLimit: 0.12,
            now: { base.addingTimeInterval(elapsed) },
            step: { elapsed += 0.02 },
            currentAXFocusedPID: { nil },
            hasConflictingModifiers: { false }
        )
        XCTAssertTrue(unreadableAX, "超时且 AX 读不到（非本应用）时放行注入")
    }

    func test_waitForSelfWindowFocusRestore_checksKeyWindowAndSettleInterval() {
        let base = Date(timeIntervalSince1970: 1_000)
        var elapsed: TimeInterval = 0

        let restored = ClipboardWindowController.waitForSelfWindowFocusRestore(
            selfPID: 100,
            timeout: 0.2,
            minSettleInterval: 0.025,
            modifierWaitLimit: 0.12,
            now: { base.addingTimeInterval(elapsed) },
            step: { elapsed += 0.01 },
            isTargetWindowKey: { true },
            currentAXFocusedPID: { 100 },
            hasConflictingModifiers: { false }
        )
        XCTAssertTrue(restored)
        XCTAssertGreaterThanOrEqual(elapsed, 0.025)

        elapsed = 0
        let notKey = ClipboardWindowController.waitForSelfWindowFocusRestore(
            selfPID: 100,
            timeout: 0.06,
            minSettleInterval: 0.025,
            modifierWaitLimit: 0.12,
            now: { base.addingTimeInterval(elapsed) },
            step: { elapsed += 0.02 },
            isTargetWindowKey: { false },
            currentAXFocusedPID: { 100 },
            hasConflictingModifiers: { false }
        )
        XCTAssertFalse(notKey, "自家原编辑窗未能恢复为 key 时不得注入 Cmd+V")
    }

    // MARK: - 回车即时默认选中与回退解析

    func test_resolvedEntryToPaste_prefersSelectedOtherwiseFirst() {
        let first = makeTextEntry()
        let second = makeTextEntry()

        XCTAssertEqual(
            ClipboardWindowController.resolvedEntryToPaste(selectedID: second.id, in: [first, second])?.id,
            second.id
        )
        XCTAssertEqual(
            ClipboardWindowController.resolvedEntryToPaste(selectedID: nil, in: [first, second])?.id,
            first.id
        )
        XCTAssertEqual(
            ClipboardWindowController.resolvedEntryToPaste(selectedID: UUID(), in: [first, second])?.id,
            first.id
        )
        XCTAssertNil(
            ClipboardWindowController.resolvedEntryToPaste(selectedID: first.id, in: [])
        )
    }

    func test_showSelectsFirstEntryImmediatelyBeforeViewAppearance() {
        let now = Date()
        let first = makeTextEntry(createdAt: now)
        let second = makeTextEntry(createdAt: now.addingTimeInterval(-60))
        let store = FakeClipboardStore(entries: [first, second])
        let controller = ClipboardWindowController(state: makeState(clipboardStore: store))

        controller.show()
        defer { controller.hide() }

        let uiState = mirrorValue(controller, label: "uiState") as? ClipboardOverlayState
        XCTAssertEqual(uiState?.selectedEntryID, first.id)
    }
}

@MainActor
private func makeTextEntry(createdAt: Date = Date()) -> ClipboardEntry {
    ClipboardEntry(
        id: UUID(),
        createdAt: createdAt,
        type: .text,
        preview: "Hello",
        sourceAppBundleID: nil,
        sourceAppName: nil,
        content: .text("Hello")
    )
}

@MainActor
private func mirrorValue(_ controller: ClipboardWindowController, label: String) -> Any? {
    Mirror(reflecting: controller).children.first(where: { $0.label == label })?.value
}

@MainActor
private func tryUnwrapPanel(from controller: ClipboardWindowController, file: StaticString = #filePath, line: UInt = #line) -> NSPanel {
    let mirror = Mirror(reflecting: controller)
    guard let panel = mirror.children.first(where: { $0.label == "panel" })?.value as? NSPanel else {
        XCTFail("Panel not found", file: file, line: line)
        return NSPanel()
    }
    return panel
}

@MainActor
private func hasUIState(_ controller: ClipboardWindowController) -> Bool {
    let mirror = Mirror(reflecting: controller)
    guard let value = mirror.children.first(where: { $0.label == "uiState" })?.value else {
        return false
    }
    return !Mirror(reflecting: value).children.isEmpty
}

@MainActor
private func makeState(
    clipboardStore: FakeClipboardStore = FakeClipboardStore(entries: []),
    quickPhraseStore: FakeQuickPhraseStore = FakeQuickPhraseStore()
) -> AppState {
    let tis = FakeTISClient(
        inputSources: [
            .init(id: "a", name: "A", isSelectable: true, isEnabled: true, icon: nil)
        ],
        currentID: "a"
    )
    let notifications = FakeNotificationCenterClient()
    let scheduler = ImmediateScheduler()
    let defaults = UserDefaults(suiteName: "ClipboardWindowControllerTests")!
    defaults.removePersistentDomain(forName: "ClipboardWindowControllerTests")
    let hotkeyManager = ClipboardHotkeyManager(userDefaults: defaults)

    return AppState(
        inputMethods: InputMethodManager(tis: tis, scheduler: scheduler, notifications: notifications),
        lockState: LockStateManager(userDefaults: defaults),
        l10n: L10n(userDefaults: defaults),
        appearance: AppearanceSettings(userDefaults: defaults),
        launchAtLogin: LaunchAtLoginManager(client: FakeLaunchAtLoginClient(), userDefaults: defaults),
        clipboardHistory: ClipboardHistoryManager(store: clipboardStore, userDefaults: defaults),
        clipboardHotkey: hotkeyManager,
        quickPhrases: QuickPhraseManager(store: quickPhraseStore),

            monitor: makeFakeMonitor(),
            monitorPreferences: MonitorPreferences(userDefaults: defaults),
        userDefaults: defaults
    )
}

@MainActor
private func makeClipboardOnlyState(
    clipboardStore: FakeClipboardStore = FakeClipboardStore(entries: [])
) -> AppState {
    let defaults = UserDefaults(suiteName: "ClipboardWindowControllerTests_onlyClipboard")!
    defaults.removePersistentDomain(forName: "ClipboardWindowControllerTests_onlyClipboard")
    return AppState(
        l10n: L10n(userDefaults: defaults),
        appearance: AppearanceSettings(userDefaults: defaults),
        launchAtLogin: LaunchAtLoginManager(client: FakeLaunchAtLoginClient(), userDefaults: defaults),
        inputMethods: nil,
        lockState: nil,
        clipboardHistory: ClipboardHistoryManager(store: clipboardStore, userDefaults: defaults),
        clipboardHotkey: ClipboardHotkeyManager(userDefaults: defaults),
        quickPhrases: nil,
        monitor: nil,
        monitorPreferences: nil,
        userDefaults: defaults
    )
}

private final class FakeClipboardStore: ClipboardStore {
    private var entries: [ClipboardEntry]
    private(set) var releaseMemoryCallCount = 0

    init(entries: [ClipboardEntry]) {
        self.entries = entries
    }

    var storageErrorMessage: String? { nil }

    func loadEntries() -> [ClipboardEntry] {
        entries
    }

    func saveEntry(_ entry: ClipboardEntry) -> Bool {
        entries.removeAll { $0.id == entry.id }
        entries.insert(entry, at: 0)
        return true
    }

    func deleteEntries(ids: Set<UUID>) {
        entries.removeAll { ids.contains($0.id) }
    }

    func loadFullContent(for entryID: UUID) -> ClipboardContent? {
        entries.first { $0.id == entryID }?.content
    }

    func releaseMemory() {
        releaseMemoryCallCount += 1
    }
}

private final class FakeQuickPhraseStore: QuickPhraseStore {
    private(set) var releaseMemoryCallCount = 0

    func loadPhrases() -> [QuickPhraseEntry] { [] }
    func savePhrase(_ phrase: QuickPhraseEntry) {}
    func deletePhrase(id: UUID) {}
    func updatePhrase(_ phrase: QuickPhraseEntry) {}
    func releaseMemory() {
        releaseMemoryCallCount += 1
    }
}

