import XCTest
@testable import OmniForge

final class ClotheslineRevealStateMachineTests: XCTestCase {
    func testMenuBarBandUsesVisibleFrameGap() {
        // AppKit 左下原点：顶部留 30pt 给菜单栏 → visibleFrame.maxY = 970，
        // 条带高度取 frame.maxY - visibleFrame.maxY = 30。
        let screen = FakeScreen(frame: NSRect(x: 0, y: 0, width: 1000, height: 1000),
                                visibleFrame: NSRect(x: 0, y: 0, width: 1000, height: 970))
        let band = ClotheslineCoordinator.menuBarBand(of: screen)
        XCTAssertEqual(band.height, 30)
        XCTAssertEqual(band.maxY, 1000)
    }

    func testMenuBarBandFallsBackToSystemThickness() {
        // 自动隐藏菜单栏：visibleFrame 顶到屏顶 → 用系统状态栏厚度与安全区上边距的较大者。
        // 注入 top=24（模拟带刘海屏）：NSStatusBar.thickness 随系统版本在 22/24 间浮动，
        // 仅靠它断言不稳定；max 语义由注入值兜底验证。
        let screen = FakeScreen(frame: NSRect(x: 0, y: 0, width: 1000, height: 1000),
                                visibleFrame: NSRect(x: 0, y: 0, width: 1000, height: 1000),
                                safeAreaInsets: NSEdgeInsets(top: 24, left: 0, bottom: 0, right: 0))
        let band = ClotheslineCoordinator.menuBarBand(of: screen)
        XCTAssertGreaterThanOrEqual(band.height, 24)
    }

    func testHotZoneDecision() {
        let now = Date()
        // 菜单栏内停留 0.25s → 触发
        XCTAssertTrue(ClotheslineCoordinator.shouldRevealFromMenuBar(
            inMenuBar: true, suppressed: false, hotZoneSince: now.addingTimeInterval(-0.3), now: now))
        // 停留不足 → 不触发
        XCTAssertFalse(ClotheslineCoordinator.shouldRevealFromMenuBar(
            inMenuBar: true, suppressed: false, hotZoneSince: now.addingTimeInterval(-0.1), now: now))
        // 被菜单栏点击抑制 → 不触发
        XCTAssertFalse(ClotheslineCoordinator.shouldRevealFromMenuBar(
            inMenuBar: true, suppressed: true, hotZoneSince: now.addingTimeInterval(-1), now: now))
    }

    func testRetractDecision() {
        let now = Date()
        // 区内或忙碌 → 不收
        XCTAssertFalse(ClotheslineCoordinator.shouldRetract(
            inside: true, busy: true, awaySince: nil, now: now))
        XCTAssertFalse(ClotheslineCoordinator.shouldRetract(
            inside: false, busy: true, awaySince: now.addingTimeInterval(-5), now: now))
        // 区外 ≥0.5s → 收
        XCTAssertTrue(ClotheslineCoordinator.shouldRetract(
            inside: false, busy: false, awaySince: now.addingTimeInterval(-0.6), now: now))
        // 区外不足 → 不收
        XCTAssertFalse(ClotheslineCoordinator.shouldRetract(
            inside: false, busy: false, awaySince: now.addingTimeInterval(-0.2), now: now))
        XCTAssertFalse(ClotheslineCoordinator.shouldRetract(
            inside: false, busy: false, awaySince: nil, now: now))
    }

    func testMenuBarHitIncludesTopAndRightScreenEdges() {
        let screen = FakeScreen(frame: NSRect(x: 0, y: 0, width: 1440, height: 900),
                                visibleFrame: NSRect(x: 0, y: 0, width: 1440, height: 875))
        // 最顶边 1px（y == maxY）与最右上角（x == maxX, y == maxY）均应命中菜单栏与屏幕
        let topEdge = NSPoint(x: 720, y: 900)
        let topRight = NSPoint(x: 1440, y: 900)
        XCTAssertTrue(ClotheslineCoordinator.screenContaining(topEdge, in: [screen]) === screen)
        XCTAssertTrue(ClotheslineCoordinator.screenContaining(topRight, in: [screen]) === screen)
        XCTAssertTrue(ClotheslineCoordinator.isPointInMenuBar(topEdge, on: screen))
        XCTAssertTrue(ClotheslineCoordinator.isPointInMenuBar(topRight, on: screen))
        // 菜单栏下界之外不命中
        XCTAssertFalse(ClotheslineCoordinator.isPointInMenuBar(NSPoint(x: 720, y: 874), on: screen))
    }

    func testPanelFrameRespectsAutoHideMenuBar() {
        // 自动隐藏菜单栏：visibleFrame.maxY == frame.maxY，面板顶边应让出 menuBarBand 高度
        let autoHideScreen = FakeScreen(frame: NSRect(x: 0, y: 0, width: 1440, height: 900),
                                        visibleFrame: NSRect(x: 0, y: 0, width: 1440, height: 900),
                                        safeAreaInsets: NSEdgeInsets(top: 24, left: 0, bottom: 0, right: 0))
        let autoHideBand = ClotheslineCoordinator.menuBarBand(of: autoHideScreen)
        let autoHideFrame = ClotheslinePanel.panelFrame(for: autoHideScreen)
        XCTAssertEqual(autoHideFrame.maxY, autoHideBand.minY)
        XCTAssertLessThan(autoHideFrame.maxY, autoHideScreen.frame.maxY)
        XCTAssertEqual(autoHideFrame.height, ClotheslineLayout.panelHeight)

        // 普通屏：visibleFrame.maxY 已扣除菜单栏，面板顶边等于 visibleFrame.maxY
        let normalScreen = FakeScreen(frame: NSRect(x: 0, y: 0, width: 1440, height: 900),
                                      visibleFrame: NSRect(x: 40, y: 0, width: 1400, height: 875))
        let normalFrame = ClotheslinePanel.panelFrame(for: normalScreen)
        XCTAssertEqual(normalFrame.minX, 40)
        XCTAssertEqual(normalFrame.width, 1400)
        XCTAssertEqual(normalFrame.maxY, 875)
    }

    func testHotZoneDecisionForDesktopAndFullScreen() {
        let now = Date()
        // 桌面阈值 0.14s：0.10s 不触发，0.16s 触发
        XCTAssertFalse(ClotheslineCoordinator.shouldRevealFromMenuBar(
            inMenuBar: true, suppressed: false, hotZoneSince: now.addingTimeInterval(-0.10), now: now, inFullScreen: false))
        XCTAssertTrue(ClotheslineCoordinator.shouldRevealFromMenuBar(
            inMenuBar: true, suppressed: false, hotZoneSince: now.addingTimeInterval(-0.16), now: now, inFullScreen: false))
        // 全屏阈值 0.35s：0.20s 不触发，0.40s 触发
        XCTAssertFalse(ClotheslineCoordinator.shouldRevealFromMenuBar(
            inMenuBar: true, suppressed: false, hotZoneSince: now.addingTimeInterval(-0.20), now: now, inFullScreen: true))
        XCTAssertTrue(ClotheslineCoordinator.shouldRevealFromMenuBar(
            inMenuBar: true, suppressed: false, hotZoneSince: now.addingTimeInterval(-0.40), now: now, inFullScreen: true))
    }

    func testMenuBarSuppressionReleasesOnLeaveOrHorizontalMove() {
        let click = NSPoint(x: 300, y: 890)
        // 离开菜单栏立即解除抑制
        XCTAssertTrue(ClotheslineCoordinator.shouldReleaseMenuBarSuppression(
            inMenuBar: false, mouse: NSPoint(x: 300, y: 850), clickedAt: click))
        // 原地小幅抖动保持抑制
        XCTAssertFalse(ClotheslineCoordinator.shouldReleaseMenuBarSuppression(
            inMenuBar: true, mouse: NSPoint(x: 320, y: 890), clickedAt: click))
        // 横向移动超过 48pt 解除抑制
        XCTAssertTrue(ClotheslineCoordinator.shouldReleaseMenuBarSuppression(
            inMenuBar: true, mouse: NSPoint(x: 348, y: 890), clickedAt: click))
    }

    func testKeyWindowHidingSkipsOverflowPopoverAndContextMenu() {
        XCTAssertFalse(ClotheslineCoordinator.shouldHideForKeyWindow(
            className: "_NSPopoverWindow",
            isChildOfPanel: false,
            isOverflowListPresented: true,
            isContextMenuOpen: false))
        XCTAssertFalse(ClotheslineCoordinator.shouldHideForKeyWindow(
            className: "NSWindow",
            isChildOfPanel: true,
            isOverflowListPresented: false,
            isContextMenuOpen: false))
        XCTAssertFalse(ClotheslineCoordinator.shouldHideForKeyWindow(
            className: "NSWindow",
            isChildOfPanel: false,
            isOverflowListPresented: false,
            isContextMenuOpen: true))
        // 普通窗口（含控制中心、设置窗）或未打开溢出列表时的 popover 仍应收绳
        XCTAssertTrue(ClotheslineCoordinator.shouldHideForKeyWindow(
            className: "_NSPopoverWindow",
            isChildOfPanel: false,
            isOverflowListPresented: false,
            isContextMenuOpen: false))
        XCTAssertTrue(ClotheslineCoordinator.shouldHideForKeyWindow(
            className: "NSWindow",
            isChildOfPanel: false,
            isOverflowListPresented: true,
            isContextMenuOpen: false))
    }

    @MainActor
    func testCoordinatorToggleEnableRestoresTrackingAndKeepOpenResets() throws {
        let suite = "clothesline-coord-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("clothesline-coord-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let shot = dir.appendingPathComponent("shot.png")
        FileManager.default.createFile(atPath: shot.path, contents: Data([0x89, 0x50]))

        let inbox = ScreenshotInboxSettings(store: NoopScreenshotPrefsStore(), userDefaults: defaults)
        inbox.wasOffered = true
        let manager = ClotheslineManager.testable(userDefaults: defaults)
        manager.hang(shot, quietly: true)

        let coordinator = ClotheslineCoordinator(
            userDefaults: defaults,
            manager: manager,
            watcher: ScreenshotFolderWatcher(),
            inbox: inbox,
            outputConfiguration: ScreenshotOutputConfiguration(userDefaults: defaults),
            animator: NoopFlightAnimator()
        )
        coordinator.start()
        defer { coordinator.teardown() }

        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertTrue(coordinator.wanted)
        XCTAssertTrue(coordinator.isMouseTrackingForTesting)

        // 关闭总开关后：停止跟踪，且快捷键不能强行拉起
        defaults.set(false, forKey: UserDefaultsKeys.screenshotClotheslineEnabled)
        coordinator.syncWithPreferences()
        XCTAssertFalse(coordinator.wanted)
        XCTAssertFalse(coordinator.isMouseTrackingForTesting)
        coordinator.toggleReveal()
        XCTAssertFalse(coordinator.wanted)
        XCTAssertFalse(manager.revealed)

        // 重新打开总开关：已有照片时应自动恢复 wanted 与鼠标跟踪
        defaults.set(true, forKey: UserDefaultsKeys.screenshotClotheslineEnabled)
        coordinator.syncWithPreferences()
        XCTAssertTrue(coordinator.wanted)
        XCTAssertTrue(coordinator.isMouseTrackingForTesting)

        // 空绳子：toggleReveal 打开后，经 hideForControlCenter 收起也应复位 keepOpen 与 wanted
        let emptySuite = "clothesline-coord-empty-\(UUID().uuidString)"
        let emptyDefaults = try XCTUnwrap(UserDefaults(suiteName: emptySuite))
        emptyDefaults.removePersistentDomain(forName: emptySuite)
        defer { emptyDefaults.removePersistentDomain(forName: emptySuite) }
        let emptyManager = ClotheslineManager.testable(userDefaults: emptyDefaults)
        let emptyInbox = ScreenshotInboxSettings(store: NoopScreenshotPrefsStore(), userDefaults: emptyDefaults)
        emptyInbox.wasOffered = true
        let emptyCoordinator = ClotheslineCoordinator(
            userDefaults: emptyDefaults,
            manager: emptyManager,
            watcher: ScreenshotFolderWatcher(),
            inbox: emptyInbox,
            outputConfiguration: ScreenshotOutputConfiguration(userDefaults: emptyDefaults),
            animator: NoopFlightAnimator()
        )
        emptyCoordinator.start()
        defer { emptyCoordinator.teardown() }

        emptyCoordinator.toggleReveal()
        XCTAssertTrue(emptyCoordinator.keepOpen)
        XCTAssertTrue(emptyCoordinator.wanted)
        XCTAssertTrue(emptyManager.revealed)

        emptyCoordinator.hideForControlCenter()
        XCTAssertFalse(emptyManager.revealed)
        XCTAssertFalse(emptyCoordinator.keepOpen)
        XCTAssertFalse(emptyCoordinator.wanted)
    }

    @MainActor
    func testDisabledCoordinatorDoesNotReviveOnStartOrAppendAndTeardownResetsForRestart() throws {
        let suite = "clothesline-coord-disabled-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(false, forKey: UserDefaultsKeys.screenshotClotheslineEnabled)

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("clothesline-disabled-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let shot1 = dir.appendingPathComponent("shot1.png")
        let shot2 = dir.appendingPathComponent("shot2.png")
        FileManager.default.createFile(atPath: shot1.path, contents: Data([0x89, 0x50]))
        FileManager.default.createFile(atPath: shot2.path, contents: Data([0x89, 0x50]))

        let inbox = ScreenshotInboxSettings(store: NoopScreenshotPrefsStore(), userDefaults: defaults)
        inbox.wasOffered = true
        let manager = ClotheslineManager.testable(userDefaults: defaults)
        manager.hang(shot1, quietly: true)

        let coordinator = ClotheslineCoordinator(
            userDefaults: defaults,
            manager: manager,
            watcher: ScreenshotFolderWatcher(),
            inbox: inbox,
            outputConfiguration: ScreenshotOutputConfiguration(userDefaults: defaults),
            animator: NoopFlightAnimator()
        )
        coordinator.start()
        defer { coordinator.teardown() }

        // 总开关关闭时：启动及新挂照片均不得复活面板
        coordinator.hangFromPipeline(path: shot2.path, origin: nil)
        manager.hang(shot2, quietly: false)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertFalse(coordinator.wanted)
        XCTAssertFalse(manager.revealed)

        // 开启后手动展开并标记溢出弹窗，收起时应统一复位 keepOpen 与 isOverflowListPresented
        defaults.set(true, forKey: UserDefaultsKeys.screenshotClotheslineEnabled)
        coordinator.syncWithPreferences()
        coordinator.toggleReveal()
        manager.isOverflowListPresented = true
        coordinator.hideForControlCenter()
        XCTAssertFalse(coordinator.keepOpen)
        XCTAssertFalse(manager.isOverflowListPresented)

        // teardown 后可安全再次 start，状态不残留
        coordinator.teardown()
        XCTAssertFalse(coordinator.wanted)
        XCTAssertFalse(coordinator.keepOpen)
        XCTAssertFalse(coordinator.isMouseTrackingForTesting)
        coordinator.start()
        XCTAssertTrue(coordinator.wanted)
    }
}

private final class NoopScreenshotPrefsStore: ScreenshotPreferencesStore {
    func copyValue(forKey key: String, domain: String) -> Any? { nil }
    func setValue(_ value: Any?, forKey key: String, domain: String) {}
    func synchronize(domain: String) {}
}

@MainActor
private final class NoopFlightAnimator: CaptureFlightAnimating {
    func fly(image: CGImage, from: CGRect, to: CGRect, tilt: CGFloat, on screen: NSScreen,
             completion: @escaping () -> Void) { completion() }
    func fall(image: CGImage, card: CGRect, tilt: CGFloat, on screen: NSScreen) {}
}

/// 测试用 NSScreen 替身：frame/visibleFrame/safeAreaInsets 可注入（类别覆写不可行，用轻量子类）。
/// safeAreaInsets 必须一并覆写：menuBarBand 回退分支读它，而基类实现
/// 依赖底层屏幕对象，纯数据子类实例上一访问即 trap。
private final class FakeScreen: NSScreen {
    private let f: NSRect
    private let v: NSRect
    private let i: NSEdgeInsets
    init(frame: NSRect, visibleFrame: NSRect, safeAreaInsets: NSEdgeInsets = NSEdgeInsets()) {
        self.f = frame
        self.v = visibleFrame
        self.i = safeAreaInsets
        super.init()
    }
    override var frame: NSRect { f }
    override var visibleFrame: NSRect { v }
    override var safeAreaInsets: NSEdgeInsets { i }
}
