import OmniForge
@testable import OmniForge
import XCTest

final class AXSnapAncestorTests: XCTestCase {
    /// AXUIElement 在测试中无法构造有意义的实例,改用 String 作为元素 token。
    /// smallestSnapAncestor 不关心元素类型,只通过注入的 reader 读属性。

    func test_达标元素直接返回() {
        // 链: leaf(frame 50x40,达标)
        let chain: [String: StubNode] = [
            "leaf": StubNode(frame: CGRect(x: 0, y: 0, width: 50, height: 40), role: "AXButton", parent: nil)
        ]
        let result = AXSnapAncestor.smallestSnapAncestor(
            of: "leaf",
            minSize: 20,
            frameReader: { chain[$0]?.frame },
            roleReader: { chain[$0]?.role },
            parentReader: { chain[$0]?.parent }
        )
        XCTAssertEqual(result?.rect.width, 50)
        XCTAssertEqual(result?.rect.height, 40)
        XCTAssertEqual(result?.isWindowFallback, false)
    }

    func test_叶子过小向上回溯到达标祖先() {
        // 链: small(10x8) → big(200x100)
        let chain: [String: StubNode] = [
            "small": StubNode(frame: CGRect(x: 0, y: 0, width: 10, height: 8), role: "AXButton", parent: "big"),
            "big": StubNode(frame: CGRect(x: 0, y: 0, width: 200, height: 100), role: "AXGroup", parent: nil)
        ]
        let result = AXSnapAncestor.smallestSnapAncestor(
            of: "small",
            minSize: 20,
            frameReader: { chain[$0]?.frame },
            roleReader: { chain[$0]?.role },
            parentReader: { chain[$0]?.parent }
        )
        XCTAssertEqual(result?.rect.width, 200)
        XCTAssertEqual(result?.isWindowFallback, false)
    }

    func test_全链不达标回退到窗口根() {
        // 链: tiny(5x5) → win(300x200, role=AXWindow) → nil
        let chain: [String: StubNode] = [
            "tiny": StubNode(frame: CGRect(x: 0, y: 0, width: 5, height: 5), role: "AXImage", parent: "win"),
            "win": StubNode(frame: CGRect(x: 0, y: 0, width: 300, height: 200), role: "AXWindow", parent: nil)
        ]
        let result = AXSnapAncestor.smallestSnapAncestor(
            of: "tiny",
            minSize: 20,
            frameReader: { chain[$0]?.frame },
            roleReader: { chain[$0]?.role },
            parentReader: { chain[$0]?.parent }
        )
        XCTAssertEqual(result?.rect.width, 300)
        XCTAssertEqual(result?.isWindowFallback, true)
    }

    func test_窗口根也不达标返回nil() {
        // 链: tiny(5x5) → win(8x8, role=AXWindow) → nil
        let chain: [String: StubNode] = [
            "tiny": StubNode(frame: CGRect(x: 0, y: 0, width: 5, height: 5), role: "AXImage", parent: "win"),
            "win": StubNode(frame: CGRect(x: 0, y: 0, width: 8, height: 8), role: "AXWindow", parent: nil)
        ]
        let result = AXSnapAncestor.smallestSnapAncestor(
            of: "tiny",
            minSize: 20,
            frameReader: { chain[$0]?.frame },
            roleReader: { chain[$0]?.role },
            parentReader: { chain[$0]?.parent }
        )
        XCTAssertNil(result)
    }

    func test_无窗口根的全链不达标返回nil() {
        // 链: tiny(5x5) → big(8x8, 非窗口) → nil
        let chain: [String: StubNode] = [
            "tiny": StubNode(frame: CGRect(x: 0, y: 0, width: 5, height: 5), role: "AXImage", parent: "big"),
            "big": StubNode(frame: CGRect(x: 0, y: 0, width: 8, height: 8), role: "AXGroup", parent: nil)
        ]
        let result = AXSnapAncestor.smallestSnapAncestor(
            of: "tiny",
            minSize: 20,
            frameReader: { chain[$0]?.frame },
            roleReader: { chain[$0]?.role },
            parentReader: { chain[$0]?.parent }
        )
        XCTAssertNil(result)
    }

    func test_深度上限防止循环() {
        // 构造一个循环链 a → b → a,确保不无限递归
        let chain: [String: StubNode] = [
            "a": StubNode(frame: nil, role: "AXGroup", parent: "b"),
            "b": StubNode(frame: nil, role: "AXGroup", parent: "a")
        ]
        let result = AXSnapAncestor.smallestSnapAncestor(
            of: "a",
            minSize: 20,
            frameReader: { chain[$0]?.frame },
            roleReader: { chain[$0]?.role },
            parentReader: { chain[$0]?.parent }
        )
        XCTAssertNil(result)  // 无 frame,无窗口根 → nil
    }

    func test_跳过不含鼠标点的偏移节点继续向上找有效祖先() {
        // 叶子上报偏移 frame（不含点 120,120），父按钮包含点 → 应跳过偏移叶子命中父按钮
        let chain: [String: StubNode] = [
            "offsetLeaf": StubNode(frame: CGRect(x: 500, y: 500, width: 80, height: 30), role: "AXGroup", parent: "btn"),
            "btn": StubNode(frame: CGRect(x: 100, y: 100, width: 100, height: 40), role: "AXButton", parent: "win"),
            "win": StubNode(frame: CGRect(x: 0, y: 0, width: 800, height: 600), role: "AXWindow", parent: nil)
        ]
        let result = AXSnapAncestor.smallestSnapAncestor(
            of: "offsetLeaf",
            minSize: 20,
            containing: CGPoint(x: 120, y: 120),
            frameReader: { chain[$0]?.frame },
            roleReader: { chain[$0]?.role },
            parentReader: { chain[$0]?.parent }
        )
        XCTAssertEqual(result?.rect, CGRect(x: 100, y: 100, width: 100, height: 40))
        XCTAssertEqual(result?.isWindowFallback, false)
    }

    func test_按钮内达标文字自动提升为完整按钮() {
        let chain: [String: StubNode] = [
            "label": StubNode(frame: CGRect(x: 110, y: 108, width: 60, height: 22), role: "AXStaticText", parent: "btn"),
            "btn": StubNode(frame: CGRect(x: 100, y: 100, width: 100, height: 38), role: "AXButton", parent: "win"),
            "win": StubNode(frame: CGRect(x: 0, y: 0, width: 800, height: 600), role: "AXWindow", parent: nil)
        ]
        let result = AXSnapAncestor.smallestSnapAncestor(
            of: "label",
            minSize: 20,
            containing: CGPoint(x: 130, y: 118),
            frameReader: { chain[$0]?.frame },
            roleReader: { chain[$0]?.role },
            parentReader: { chain[$0]?.parent }
        )
        XCTAssertEqual(result?.rect, CGRect(x: 100, y: 100, width: 100, height: 38))
    }

    func test_正文段落文字不误提升到普通容器Group() {
        let chain: [String: StubNode] = [
            "paragraph": StubNode(frame: CGRect(x: 100, y: 200, width: 400, height: 60), role: "AXStaticText", parent: "article"),
            "article": StubNode(frame: CGRect(x: 50, y: 100, width: 700, height: 500), role: "AXGroup", parent: "win"),
            "win": StubNode(frame: CGRect(x: 0, y: 0, width: 800, height: 600), role: "AXWindow", parent: nil)
        ]
        let result = AXSnapAncestor.smallestSnapAncestor(
            of: "paragraph",
            minSize: 20,
            containing: CGPoint(x: 200, y: 220),
            frameReader: { chain[$0]?.frame },
            roleReader: { chain[$0]?.role },
            parentReader: { chain[$0]?.parent }
        )
        XCTAssertEqual(result?.rect, CGRect(x: 100, y: 200, width: 400, height: 60))
    }

    func test_跳过纯布局噪声与未知角色() {
        let chain: [String: StubNode] = [
            "noise": StubNode(frame: CGRect(x: 100, y: 100, width: 200, height: 100), role: "AXLayoutArea", parent: "unknown"),
            "unknown": StubNode(frame: CGRect(x: 100, y: 100, width: 200, height: 100), role: "AXUnknown", parent: "card"),
            "card": StubNode(frame: CGRect(x: 90, y: 90, width: 220, height: 120), role: "AXGroup", parent: "win"),
            "win": StubNode(frame: CGRect(x: 0, y: 0, width: 800, height: 600), role: "AXWindow", parent: nil)
        ]
        let result = AXSnapAncestor.smallestSnapAncestor(
            of: "noise",
            minSize: 20,
            containing: CGPoint(x: 150, y: 150),
            frameReader: { chain[$0]?.frame },
            roleReader: { chain[$0]?.role },
            parentReader: { chain[$0]?.parent }
        )
        XCTAssertEqual(result?.rect, CGRect(x: 90, y: 90, width: 220, height: 120))
    }

    func test_超出滚动区与窗口的逻辑内容尺寸被裁切到可见视口() {
        // 长列表内容逻辑高度 3000 且顶边滚出到 y=-800，但 AXScrollArea 仅可见 y=120..520
        let chain: [String: StubNode] = [
            "longContent": StubNode(frame: CGRect(x: 80, y: -800, width: 600, height: 3000), role: "AXGroup", parent: "scroll"),
            "scroll": StubNode(frame: CGRect(x: 100, y: 120, width: 500, height: 400), role: "AXScrollArea", parent: "win"),
            "win": StubNode(frame: CGRect(x: 0, y: 50, width: 800, height: 600), role: "AXWindow", parent: nil)
        ]
        let result = AXSnapAncestor.smallestSnapAncestor(
            of: "longContent",
            minSize: 20,
            containing: CGPoint(x: 200, y: 300),
            frameReader: { chain[$0]?.frame },
            roleReader: { chain[$0]?.role },
            parentReader: { chain[$0]?.parent }
        )
        XCTAssertEqual(result?.rect, CGRect(x: 100, y: 120, width: 500, height: 400))
    }

    func test_超过20层的深层Web树可回溯到窗口根() {
        var chain: [String: StubNode] = [:]
        // 构造 30 层小节点链 → win
        for i in 0..<30 {
            let parent = (i == 29) ? "win" : "n\(i + 1)"
            chain["n\(i)"] = StubNode(
                frame: CGRect(x: 100, y: 100, width: 10, height: 10),
                role: "AXGroup",
                parent: parent
            )
        }
        chain["win"] = StubNode(frame: CGRect(x: 0, y: 0, width: 800, height: 600), role: "AXWindow", parent: nil)

        let result = AXSnapAncestor.smallestSnapAncestor(
            of: "n0",
            minSize: 20,
            containing: CGPoint(x: 105, y: 105),
            frameReader: { chain[$0]?.frame },
            roleReader: { chain[$0]?.role },
            parentReader: { chain[$0]?.parent }
        )
        XCTAssertEqual(result?.rect, CGRect(x: 0, y: 0, width: 800, height: 600))
        XCTAssertEqual(result?.isWindowFallback, true)
    }

    func test_AXPopover子元素按浮层裁切且不被外层AXWindow截断() {
        // popover 超出宿主 AXWindow 边界，子内容应只裁切到 AXPopover 自身
        let chain: [String: StubNode] = [
            "item": StubNode(frame: CGRect(x: 750, y: 120, width: 200, height: 100), role: "AXGroup", parent: "popover"),
            "popover": StubNode(frame: CGRect(x: 760, y: 100, width: 180, height: 160), role: "AXPopover", parent: "win"),
            "win": StubNode(frame: CGRect(x: 100, y: 100, width: 700, height: 500), role: "AXWindow", parent: nil)
        ]
        let result = AXSnapAncestor.smallestSnapAncestor(
            of: "item",
            minSize: 20,
            containing: CGPoint(x: 850, y: 150),
            frameReader: { chain[$0]?.frame },
            roleReader: { chain[$0]?.role },
            parentReader: { chain[$0]?.parent }
        )
        XCTAssertEqual(result?.rect, CGRect(x: 760, y: 120, width: 180, height: 100))
        XCTAssertEqual(result?.isWindowFallback, false)
    }

    func test_isCancelled为true时立即返回nil() {
        let chain: [String: StubNode] = [
            "leaf": StubNode(frame: CGRect(x: 0, y: 0, width: 100, height: 60), role: "AXButton", parent: nil)
        ]
        let result = AXSnapAncestor.smallestSnapAncestor(
            of: "leaf",
            minSize: 20,
            isCancelled: { true },
            frameReader: { chain[$0]?.frame },
            roleReader: { chain[$0]?.role },
            parentReader: { chain[$0]?.parent }
        )
        XCTAssertNil(result)
    }

    private struct StubNode {
        let frame: CGRect?
        let role: String?
        let parent: String?
    }
}
