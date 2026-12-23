import AppKit
import XCTest
@testable import OmniForge

final class WindowDragHostingViewTests: XCTestCase {
    func test_dragThreshold_ignoresSubThresholdJitter() {
        let start = NSPoint(x: 100, y: 100)

        // 触摸板单击常见 3-5pt 抖动不应触发拖动
        XCTAssertFalse(
            WindowDragHostingView.dragExceedsThreshold(from: start, to: NSPoint(x: 103, y: 104))
        )
        // 阈值边界内侧（7pt 水平位移）
        XCTAssertFalse(
            WindowDragHostingView.dragExceedsThreshold(from: start, to: NSPoint(x: 107, y: 100))
        )
    }

    func test_dragThreshold_acceptsThresholdAndBeyond() {
        let start = NSPoint(x: 100, y: 100)

        // 恰好 8pt（含边界）
        XCTAssertTrue(
            WindowDragHostingView.dragExceedsThreshold(from: start, to: NSPoint(x: 108, y: 100))
        )
        // 对角线合成位移越阈
        XCTAssertTrue(
            WindowDragHostingView.dragExceedsThreshold(from: start, to: NSPoint(x: 106, y: 106))
        )
        // 反方向同样按距离判定
        XCTAssertTrue(
            WindowDragHostingView.dragExceedsThreshold(from: start, to: NSPoint(x: 91, y: 100))
        )
    }

    @MainActor
    func test_shouldArmDrag_blocksDoubleClickScrollViewAndNonMovableControls() {
        let hostingView = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))

        // 命中 hostingView 本体：单击允许起拖，双击绝不起拖
        XCTAssertTrue(
            WindowDragHostingView.shouldArmDrag(hitView: hostingView, hostingView: hostingView, clickCount: 1)
        )
        XCTAssertFalse(
            WindowDragHostingView.shouldArmDrag(hitView: hostingView, hostingView: hostingView, clickCount: 2)
        )

        // 命中 NSScrollView 内部的 NSClipView 或子视图（如历史列表行）：单击也不允许拖窗
        let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 200, height: 200))
        let rowContent = NSView(frame: NSRect(x: 0, y: 0, width: 200, height: 40))
        scrollView.documentView = rowContent
        hostingView.addSubview(scrollView)

        XCTAssertFalse(
            WindowDragHostingView.shouldArmDrag(hitView: scrollView.contentView, hostingView: hostingView, clickCount: 1)
        )
        XCTAssertFalse(
            WindowDragHostingView.shouldArmDrag(hitView: rowContent, hostingView: hostingView, clickCount: 1)
        )

        // 命中声明不可拖动的原生控件（如搜索框 NSTextField）：不起拖
        let textField = NSTextField(frame: NSRect(x: 10, y: 240, width: 180, height: 24))
        hostingView.addSubview(textField)
        XCTAssertFalse(
            WindowDragHostingView.shouldArmDrag(hitView: textField, hostingView: hostingView, clickCount: 1)
        )
    }
}
