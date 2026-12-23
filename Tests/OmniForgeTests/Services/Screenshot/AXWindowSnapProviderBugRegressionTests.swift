import AppKit
import CoreGraphics
import Foundation
import XCTest
@testable import OmniForge

/// AXWindowSnapProvider 与遮罩穿透窗排除的综合 Bug 回归测试。
final class AXWindowSnapProviderBugRegressionTests: XCTestCase {
    private let screen = NSRect(x: 0, y: 0, width: 1440, height: 900)
    /// 扣除顶部 24pt 菜单栏与底部 70pt Dock 后的工作区（AppKit 坐标）。
    private let visible = NSRect(x: 0, y: 70, width: 1440, height: 806)
    private let dockLayer = Int(CGWindowLevelForKey(.dockWindow))

    /// 工作区内全屏 Dock 事件窗（layer 20）排在普通窗口前时，
    /// 应优先查询普通窗口，不得让 Dock 抢答或截胡。
    func test_工作区内全屏Dock事件窗不抢普通应用窗口() async {
        let dock = SnapWindowInfo(
            windowID: 15, ownerPID: 428,
            bounds: CGRect(x: 0, y: 0, width: 1440, height: 900),
            layer: dockLayer
        )
        let appWin = SnapWindowInfo(
            windowID: 100, ownerPID: 1000,
            bounds: CGRect(x: 100, y: 100, width: 800, height: 600),
            layer: 0
        )
        let queriedPIDs = LockedArray<pid_t>()
        let provider = AXWindowSnapProvider(
            windowListProvider: { [dock, appWin] },
            axHitTester: { pid, _ in
                queriedPIDs.append(pid)
                if pid == 428 {
                    // 若错误地先问了 Dock，它可能返回全屏容器截胡
                    return AXSnapHitResult(rect: CGRect(x: 0, y: 0, width: 1440, height: 900), windowID: 15)
                }
                if pid == 1000 {
                    return AXSnapHitResult(rect: CGRect(x: 200, y: 200, width: 120, height: 40), windowID: 100)
                }
                return nil
            }
        )

        // CG (250, 220) ↔ 视图 (250, 680)，位于工作区 visible 内
        let result = await provider.candidate(
            at: NSPoint(x: 250, y: 680),
            in: screen,
            screenFrame: screen,
            visibleFrame: visible,
            primaryDisplayHeight: 900
        )

        XCTAssertEqual(result?.windowID, 100)
        // CG (200, 200, 120, 40) → 视图 (200, 660, 120, 40)
        XCTAssertEqual(result?.rect, NSRect(x: 200, y: 660, width: 120, height: 40))
        // 命中普通窗即止，压根不应向 Dock 发 IPC
        XCTAssertEqual(queriedPIDs.snapshot(), [1000])
    }

    /// 鼠标移入 Dock 保留区（visibleFrame 外）时，仍应优先命中 Dock 图标。
    func test_Dock保留区内仍优先命中Dock图标() async {
        let dock = SnapWindowInfo(
            windowID: 15, ownerPID: 428,
            bounds: CGRect(x: 0, y: 0, width: 1440, height: 900),
            layer: dockLayer
        )
        let appWin = SnapWindowInfo(
            windowID: 100, ownerPID: 1000,
            bounds: CGRect(x: 0, y: 24, width: 1440, height: 876),
            layer: 0
        )
        let provider = AXWindowSnapProvider(
            windowListProvider: { [dock, appWin] },
            axHitTester: { pid, _ in
                if pid == 428 {
                    return AXSnapHitResult(rect: CGRect(x: 500, y: 840, width: 52, height: 52), windowID: 15)
                }
                return AXSnapHitResult(rect: CGRect(x: 0, y: 24, width: 1440, height: 876), windowID: 100)
            }
        )

        // CG (520, 860) ↔ 视图 (520, 40)，落在底部 Dock 70pt 保留区内
        let result = await provider.candidate(
            at: NSPoint(x: 520, y: 40),
            in: screen,
            screenFrame: screen,
            visibleFrame: visible,
            primaryDisplayHeight: 900
        )

        XCTAssertEqual(result?.windowID, 15)
        XCTAssertEqual(result?.rect, NSRect(x: 500, y: 8, width: 52, height: 52))
    }

    /// 同进程高 layer 悬浮小窗（如 layer 103）压在主窗上方，若 AX 实际命中下方主窗，
    /// 应放行给主窗按主窗遮挡与边界处理，不得因按 PID 去重跳过主窗。
    func test_同PID高层小浮窗与主窗重叠时不因PID去重丢弃主窗() async {
        let tooltip = SnapWindowInfo(
            windowID: 32773, ownerPID: 41214,
            bounds: CGRect(x: 895, y: 434, width: 90, height: 19),
            layer: 103
        )
        let mainWin = SnapWindowInfo(
            windowID: 32643, ownerPID: 41214,
            bounds: CGRect(x: 0, y: 25, width: 1440, height: 805),
            layer: 0
        )
        let callCount = LockedCounter()
        let provider = AXWindowSnapProvider(
            windowListProvider: { [tooltip, mainWin] },
            axHitTester: { _, _ in
                callCount.increment()
                // AX 返回主窗内的控件（windowID = 32643）
                return AXSnapHitResult(rect: CGRect(x: 850, y: 400, width: 200, height: 80), windowID: 32643)
            }
        )

        // CG (920, 440) ↔ 视图 (920, 460)，同时落在 tooltip 与 mainWin 内
        let result = await provider.candidate(
            at: NSPoint(x: 920, y: 460),
            in: screen,
            screenFrame: screen,
            visibleFrame: visible,
            primaryDisplayHeight: 900
        )

        XCTAssertEqual(result?.windowID, 32643)
        XCTAssertEqual(result?.rect, NSRect(x: 850, y: 420, width: 200, height: 80))
        // 同 PID 在单轮查询中只发 1 次 AX IPC（缓存复用）
        XCTAssertEqual(callCount.value, 1)
    }

    /// AX 元素逻辑尺寸超出所属窗口与屏幕时，结果必须裁齐到窗口与屏幕可见交集内。
    func test_AX元素超出所属窗口与屏幕时裁切到可见交集() async {
        let appWin = SnapWindowInfo(
            windowID: 200, ownerPID: 2000,
            bounds: CGRect(x: 1000, y: 100, width: 600, height: 500),  // 右侧伸出 1440 屏外
            layer: 0
        )
        let provider = AXWindowSnapProvider(
            windowListProvider: { [appWin] },
            axHitTester: { _, _ in
                // 元素向上向下均溢出窗口
                AXSnapHitResult(rect: CGRect(x: 1100, y: -300, width: 700, height: 1500), windowID: 200)
            }
        )

        // CG (1200, 300) ↔ 视图 (1200, 600)
        let result = await provider.candidate(
            at: NSPoint(x: 1200, y: 600),
            in: screen,
            screenFrame: screen,
            visibleFrame: visible,
            primaryDisplayHeight: 900
        )

        // 先与 appWin(1000..1600, 100..600) 求交得 (1100, 100, 500, 500)，
        // 再与屏幕(0..1440, 0..900) 求交得 CG (1100, 100, 340, 500) → 视图 (1100, 300, 340, 500)
        XCTAssertEqual(result?.rect, NSRect(x: 1100, y: 300, width: 340, height: 500))
        XCTAssertEqual(result?.windowID, 200)
    }

    /// 前台普通窗口不支持 AX 时，应降级吸附该前台窗口整窗，绝不穿透到背后的下层窗口。
    func test_前台普通窗AX失败时整窗降级不穿透后窗() async {
        let frontWin = SnapWindowInfo(
            windowID: 10, ownerPID: 1001,
            bounds: CGRect(x: 200, y: 200, width: 400, height: 300),
            layer: 0
        )
        let backWin = SnapWindowInfo(
            windowID: 20, ownerPID: 1002,
            bounds: CGRect(x: 0, y: 0, width: 1000, height: 800),
            layer: 0
        )
        let provider = AXWindowSnapProvider(
            windowListProvider: { [frontWin, backWin] },
            axHitTester: { pid, _ in
                if pid == 1001 { return nil }  // 前台窗不支持 AX
                return AXSnapHitResult(rect: CGRect(x: 250, y: 250, width: 100, height: 50), windowID: 20)
            }
        )

        // CG (300, 300) ↔ 视图 (300, 600)
        let result = await provider.candidate(
            at: NSPoint(x: 300, y: 600),
            in: screen,
            screenFrame: screen,
            visibleFrame: visible,
            primaryDisplayHeight: 900
        )

        XCTAssertEqual(result?.windowID, 10)
        // CG (200, 200, 400, 300) → 视图 (200, 400, 400, 300)
        XCTAssertEqual(result?.rect, NSRect(x: 200, y: 400, width: 400, height: 300))
    }

    /// AX 查询必须在后台线程执行，不能阻塞主线程。
    @MainActor
    func test_AX查询在后台线程执行不阻塞主线程() async {
        let appWin = SnapWindowInfo(
            windowID: 300, ownerPID: 3000,
            bounds: CGRect(x: 100, y: 100, width: 400, height: 300),
            layer: 0
        )
        let ranOnMain = LockedBool()
        let provider = AXWindowSnapProvider(
            windowListProvider: { [appWin] },
            axHitTester: { _, _ in
                ranOnMain.set(Thread.isMainThread)
                return AXSnapHitResult(rect: CGRect(x: 120, y: 120, width: 100, height: 40), windowID: 300)
            }
        )

        let result = await provider.candidate(
            at: NSPoint(x: 150, y: 760),
            in: screen,
            screenFrame: screen,
            visibleFrame: visible,
            primaryDisplayHeight: 900
        )
        XCTAssertNotNil(result)
        XCTAssertFalse(ranOnMain.value)
    }

    /// 本进程排除集收口：遮罩、晾衣绳面板、穿透窗、透明/不可见窗必须排除，
    /// 可见且非穿透的自有业务窗口保留。
    @MainActor
    func test_nonSnappableWindowIDs排除穿透透明与晾衣绳面板保留可见业务窗() {
        let overlay = StubWindow(windowNumber: 101, visible: true, alpha: 1.0, clickThrough: false)
        let clothesline = ClotheslinePanel(content: NSView(frame: .zero))
        // 用可注入编号的子类验证穿透、隐藏、透明与正常可见窗判定
        let clickThrough = StubWindow(windowNumber: 102, visible: true, alpha: 1.0, clickThrough: true)
        let hidden = StubWindow(windowNumber: 103, visible: false, alpha: 1.0, clickThrough: false)
        let transparent = StubWindow(windowNumber: 104, visible: true, alpha: 0.0, clickThrough: false)
        let normalVisible = StubWindow(windowNumber: 105, visible: true, alpha: 1.0, clickThrough: false)

        let excluded = CaptureOverlayController.nonSnappableWindowIDs(
            overlayPanels: [overlay],
            appWindows: [clothesline, clickThrough, hidden, transparent, normalVisible]
        )

        XCTAssertTrue(excluded.contains(101))
        XCTAssertTrue(excluded.contains(102))
        XCTAssertTrue(excluded.contains(103))
        XCTAssertTrue(excluded.contains(104))
        XCTAssertFalse(excluded.contains(105))
        if clothesline.windowNumber > 0 {
            XCTAssertTrue(excluded.contains(CGWindowID(clothesline.windowNumber)))
        }
    }

    /// layer > 0 的浮窗被判定穿透放行后，不得在下层主窗计算遮挡时把主窗裁成黑洞。
    func test_放行的同PID高层浮窗不再作为下层主窗遮挡() async {
        let overlay = SnapWindowInfo(
            windowID: 500, ownerPID: 4200,
            bounds: CGRect(x: 300, y: 300, width: 200, height: 120),
            layer: 3
        )
        let mainWin = SnapWindowInfo(
            windowID: 501, ownerPID: 4200,
            bounds: CGRect(x: 100, y: 100, width: 800, height: 600),
            layer: 0
        )
        let provider = AXWindowSnapProvider(
            windowListProvider: { [overlay, mainWin] },
            axHitTester: { _, _ in
                AXSnapHitResult(rect: CGRect(x: 200, y: 200, width: 400, height: 300), windowID: 501)
            }
        )

        // CG (350, 350) ↔ 视图 (350, 550)，同时落在 layer=3 浮窗与 mainWin 内
        let result = await provider.candidate(
            at: NSPoint(x: 350, y: 550),
            in: screen,
            screenFrame: screen,
            visibleFrame: visible,
            primaryDisplayHeight: 900
        )
        XCTAssertEqual(result?.windowID, 501)
        XCTAssertEqual(result?.rect, NSRect(x: 200, y: 400, width: 400, height: 300))
    }

    /// 视图顶边闭区间（point.y == viewBounds.maxY）应正常命中菜单栏候选，不成为死线。
    func test_屏幕顶边闭区间可正常命中菜单栏候选() async {
        let menuBar = SnapWindowInfo(
            windowID: 1, ownerPID: 168,
            bounds: CGRect(x: 0, y: 0, width: 1440, height: 24),
            layer: Int(CGWindowLevelForKey(.mainMenuWindow))
        )
        let provider = AXWindowSnapProvider(
            windowListProvider: { [menuBar] },
            axHitTester: { _, _ in nil }
        )

        // CG (200, 0) ↔ 视图 (200, 900) == screen.maxY
        let result = await provider.candidate(
            at: NSPoint(x: 200, y: 900),
            in: screen,
            screenFrame: screen,
            visibleFrame: visible,
            primaryDisplayHeight: 900
        )
        XCTAssertEqual(result?.windowID, 1)
    }

    /// 屏幕中部的 statusBar 级业务浮窗仍应作为真实遮挡，不被菜单栏排除规则吞掉。
    func test_屏幕中部statusBar业务浮窗仍作为真实遮挡() {
        let menuBar = SnapWindowInfo(
            windowID: 1, ownerPID: 168,
            bounds: CGRect(x: 0, y: 0, width: 1440, height: 24),
            layer: Int(CGWindowLevelForKey(.mainMenuWindow))
        )
        let midFloating = SnapWindowInfo(
            windowID: 99, ownerPID: 999,
            bounds: CGRect(x: 400, y: 300, width: 500, height: 350),
            layer: Int(CGWindowLevelForKey(.statusWindow))
        )
        let backApp = SnapWindowInfo(
            windowID: 100, ownerPID: 1000,
            bounds: CGRect(x: 0, y: 24, width: 1440, height: 876),
            layer: 0
        )
        let occluders = UnderlyingWindowResolver.occluders(
            inFrontOf: backApp,
            in: [menuBar, midFloating, backApp],
            screenCGRect: CGRect(x: 0, y: 0, width: 1440, height: 900)
        )
        XCTAssertEqual(occluders.map(\.windowID), [99])
    }
}

private final class StubWindow: NSWindow {
    private let stubNumber: Int
    private let stubVisible: Bool

    init(windowNumber: Int, visible: Bool, alpha: CGFloat, clickThrough: Bool) {
        self.stubNumber = windowNumber
        self.stubVisible = visible
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 200, height: 200),
            styleMask: [.borderless],
            backing: .buffered,
            defer: true
        )
        self.alphaValue = alpha
        self.ignoresMouseEvents = clickThrough
    }

    override var windowNumber: Int { stubNumber }
    override var isVisible: Bool { stubVisible }
}

private final class LockedArray<Element>: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [Element] = []

    func append(_ item: Element) {
        lock.lock()
        items.append(item)
        lock.unlock()
    }

    func snapshot() -> [Element] {
        lock.lock()
        defer { lock.unlock() }
        return items
    }
}

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func increment() {
        lock.lock()
        count += 1
        lock.unlock()
    }

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }
}

private final class LockedBool: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false

    func set(_ value: Bool) {
        lock.lock()
        flag = value
        lock.unlock()
    }

    var value: Bool {
        lock.lock()
        defer { lock.unlock() }
        return flag
    }
}
