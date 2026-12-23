import CoreGraphics
import XCTest
@testable import OmniForge

/// SystemWindowSnapPicker 纯函数测试。
///
/// layer 常量：dock=20、mainMenu=24、status=25（CGWindowLevelForKey）。
final class SystemWindowSnapPickerTests: XCTestCase {
    private let menuBarLayer = Int(CGWindowLevelForKey(.mainMenuWindow))      // 24
    private let statusLayer = Int(CGWindowLevelForKey(.statusWindow))         // 25
    private let dockLayer = Int(CGWindowLevelForKey(.dockWindow))             // 20

    private func window(id: CGWindowID, pid: pid_t, layer: Int, _ rect: CGRect) -> SnapWindowInfo {
        SnapWindowInfo(windowID: id, ownerPID: pid, bounds: rect, layer: layer)
    }

    /// 鼠标在状态项图标 bounds 内 → 返回该状态项窗口。
    func test_状态项命中返回该状态项() {
        let menuBar = window(id: 1, pid: 168, layer: menuBarLayer, CGRect(x: 0, y: 0, width: 1440, height: 24))
        let statusItem = window(id: 2, pid: 500, layer: statusLayer, CGRect(x: 900, y: 0, width: 38, height: 24))
        let pt = CGPoint(x: 910, y: 12)  // 在状态项内
        let pick = SystemWindowSnapPicker.pick(at: pt, in: [menuBar, statusItem])
        XCTAssertEqual(pick?.windowID, 2)
    }

    /// 鼠标在菜单栏非图标区 → 返回整条菜单栏。
    func test_菜单栏非图标区返回整条菜单栏() {
        let menuBar = window(id: 1, pid: 168, layer: menuBarLayer, CGRect(x: 0, y: 0, width: 1440, height: 24))
        let statusItem = window(id: 2, pid: 500, layer: statusLayer, CGRect(x: 900, y: 0, width: 38, height: 24))
        let pt = CGPoint(x: 200, y: 12)  // 菜单栏内但不在状态项上
        let pick = SystemWindowSnapPicker.pick(at: pt, in: [menuBar, statusItem])
        XCTAssertEqual(pick?.windowID, 1)
        XCTAssertEqual(pick?.bounds.width, 1440)
    }

    /// 多个状态项含同一点 → 返回面积最小者（细化）。
    func test_多个状态项含点返回面积最小者() {
        let big = window(id: 10, pid: 500, layer: statusLayer, CGRect(x: 800, y: 0, width: 200, height: 24))
        let small = window(id: 11, pid: 501, layer: statusLayer, CGRect(x: 850, y: 0, width: 38, height: 24))
        let pt = CGPoint(x: 860, y: 12)  // 两者都含
        let pick = SystemWindowSnapPicker.pick(at: pt, in: [big, small])
        XCTAssertEqual(pick?.windowID, 11)  // 面积最小
    }

    /// 鼠标在屏中央（无系统窗口含点）→ nil。
    func test_屏中央返回nil() {
        let menuBar = window(id: 1, pid: 168, layer: menuBarLayer, CGRect(x: 0, y: 0, width: 1440, height: 24))
        let pt = CGPoint(x: 720, y: 450)
        XCTAssertNil(SystemWindowSnapPicker.pick(at: pt, in: [menuBar]))
    }

    /// layer 20（Dock）含点 → 不被本选择器选中（返回 nil，交回 AX 路径）。
    func test_Dock窗口不被选中() {
        let dock = window(id: 5, pid: 448, layer: dockLayer, CGRect(x: 0, y: 0, width: 1440, height: 900))
        let pt = CGPoint(x: 40, y: 450)  // 左侧 Dock 区
        XCTAssertNil(SystemWindowSnapPicker.pick(at: pt, in: [dock]))
    }

    /// 菜单栏和状态项都含点时，状态项优先（即使菜单栏在前）。
    func test_状态项优先于菜单栏() {
        let menuBar = window(id: 1, pid: 168, layer: menuBarLayer, CGRect(x: 0, y: 0, width: 1440, height: 24))
        let statusItem = window(id: 2, pid: 500, layer: statusLayer, CGRect(x: 900, y: 0, width: 38, height: 24))
        let pt = CGPoint(x: 919, y: 12)
        // 两者都含点 → 状态项优先
        let pick = SystemWindowSnapPicker.pick(at: pt, in: [menuBar, statusItem])
        XCTAssertEqual(pick?.windowID, 2)
    }

    /// 屏幕中部的 statusBar 层业务浮窗（如剪贴板面板 720x460）不是菜单栏状态项，不得误吞。
    func test_非菜单栏大浮窗不被状态项选择器误吞() {
        let menuBar = window(id: 1, pid: 168, layer: menuBarLayer, CGRect(x: 0, y: 0, width: 1440, height: 24))
        let clipboardPanel = window(id: 20, pid: 600, layer: statusLayer, CGRect(x: 300, y: 200, width: 720, height: 460))
        let pt = CGPoint(x: 500, y: 400)
        XCTAssertNil(SystemWindowSnapPicker.pick(at: pt, in: [menuBar, clipboardPanel]))
    }

    /// 屏幕中部的 statusBar 层细长提示条（如输入法候选框，不在菜单栏内）也不得误吞。
    func test_不在菜单栏内的细长状态层浮条不被误吞() {
        let menuBar = window(id: 1, pid: 168, layer: menuBarLayer, CGRect(x: 0, y: 0, width: 1440, height: 24))
        let imeBar = window(id: 21, pid: 601, layer: statusLayer, CGRect(x: 400, y: 400, width: 220, height: 30))
        let pt = CGPoint(x: 450, y: 415)
        XCTAssertNil(SystemWindowSnapPicker.pick(at: pt, in: [menuBar, imeBar]))
    }

    /// 自动隐藏菜单栏（无 mainMenu 窗口）时，屏幕中部的 statusBar 薄浮条也不得误吞。
    func test_自动隐藏菜单栏时不误吞屏幕中部statusBar薄浮条() {
        let screenCG = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let floatingBar = window(id: 30, pid: 602, layer: statusLayer, CGRect(x: 400, y: 400, width: 220, height: 30))
        let topStatusItem = window(id: 31, pid: 603, layer: statusLayer, CGRect(x: 900, y: 0, width: 32, height: 24))

        XCTAssertNil(SystemWindowSnapPicker.pick(at: CGPoint(x: 450, y: 415), in: [floatingBar], screenCGRect: screenCG))
        XCTAssertEqual(SystemWindowSnapPicker.pick(at: CGPoint(x: 910, y: 12), in: [topStatusItem], screenCGRect: screenCG)?.windowID, 31)
    }
}
