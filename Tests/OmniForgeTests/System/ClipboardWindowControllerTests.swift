import XCTest
import Combine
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

    /// 从历史面板粘贴：既要跳过「自己写回剪贴板」带来的重复，也要把该条置顶。
    func test_historyPasteEffect_skipsSelfWriteAndMarksEntryUsed() {
        let entry = makeTextEntry()
        let effect = ClipboardWindowController.historyPasteEffect(for: .history, entry: entry)

        XCTAssertEqual(effect, .skipSelfWriteAndMarkUsed(entry.id))
    }

    /// 快捷短语粘贴：不新增历史、也不改动历史中已有的相同文本（不是从历史里选的）。
    func test_quickPhrasePasteEffect_onlySkipsSelfWrite() {
        let entry = makeTextEntry()
        let effect = ClipboardWindowController.historyPasteEffect(for: .quickPhrase, entry: entry)

        XCTAssertEqual(effect, .skipSelfWrite)
    }
}

@MainActor
private func makeTextEntry() -> ClipboardEntry {
    ClipboardEntry(
        id: UUID(),
        createdAt: Date(),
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

    func saveEntry(_ entry: ClipboardEntry) {
        entries.removeAll { $0.id == entry.id }
        entries.insert(entry, at: 0)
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

