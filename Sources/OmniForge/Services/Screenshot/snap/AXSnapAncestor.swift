import CoreGraphics

/// 向上回溯结果。
struct AncestorSnapResult: Equatable {
    let rect: CGRect
    /// 是否为窗口根兜底(供调试/日志区分)。
    let isWindowFallback: Bool
}

/// AX 元素向上回溯纯函数：
/// 1. 从命中元素沿 parent 链找第一个合法（有限坐标、包含鼠标点、非纯噪声角色、边长达标）的元素；
/// 2. 命中文字/图标等展示叶子节点时，检查近邻父控件（1~3 层）若为紧凑交互控件（如按钮、标签页、菜单项）则提升；
/// 3. 继续沿 parent 链向上直到 AXWindow，将候选矩形裁切到祖先滚动视口（AXScrollArea/AXWebArea）与窗口根内，
///    避免长页面/滚动区逻辑尺寸溢出可见区域；
/// 4. 若整条链无达标元素或裁切后过小，回退到窗口根（role == AXWindow）。
enum AXSnapAncestor {
    /// 不可作为独立吸附目标的非内容/纯布局噪声角色。
    private static let ignoredRoles: Set<String> = [
        "AXApplication",
        "AXUnknown",
        "AXLayoutArea",
        "AXLayoutItem",
        "AXGrowArea",
        "AXSplitter",
    ]

    /// 展示叶子角色：位于紧凑交互控件内部时应提升到外层完整控件。
    private static let promotableLeafRoles: Set<String> = [
        "AXStaticText",
        "AXImage",
        "AXHeading",
    ]

    /// 紧凑交互控件角色（不含大范围表格行/单元格，避免误吞表格中的独立文本或图片）。
    private static let interactiveControlRoles: Set<String> = [
        "AXButton",
        "AXPopUpButton",
        "AXMenuButton",
        "AXCheckBox",
        "AXRadioButton",
        "AXMenuItem",
        "AXTab",
        "AXLink",
        "AXTextField",
        "AXComboBox",
        "AXDisclosureTriangle",
        "AXSlider",
        "AXSegmentedControl",
        "AXMenuBarItem",
        "AXDockItem",
    ]

    /// 视口裁剪容器角色：子元素逻辑 frame 超出其边界时应裁齐到可见视口。
    private static let clippingContainerRoles: Set<String> = [
        "AXScrollArea",
        "AXWebArea",
        "AXWindow",
        "AXPopover",
        "AXSheet",
    ]

    /// 独立浮层容器边界：向上裁切到自身后立即停止，不被外层宿主 AXWindow 截断。
    private static let boundaryContainerRoles: Set<String> = [
        "AXWindow",
        "AXPopover",
        "AXSheet",
    ]

    /// 向上回溯深度上限（覆盖浏览器/Electron 深层 DOM 树，同时防异常循环）。
    private static let maxDepth = 50
    /// 叶子节点向上查找紧凑交互父控件的最大层数。
    private static let maxPromotionHops = 3

    /// - Parameters:
    ///   - element: 起始元素。
    ///   - minSize: 最小边长阈值(pt)。
    ///   - point: 鼠标点（CG 全局坐标）；非 nil 时要求候选与裁剪结果均包含该点，
    ///     跳过上报坐标偏移/离屏的异常节点。
    ///   - frameReader: 读元素 frame。
    ///   - roleReader: 读元素 role。
    ///   - parentReader: 读元素 parent。
    /// - Returns: 达标 frame 或窗口根兜底;均无则 nil。
    static func smallestSnapAncestor<Element>(
        of element: Element,
        minSize: CGFloat,
        containing point: CGPoint? = nil,
        isCancelled: () -> Bool = { false },
        frameReader: (Element) -> CGRect?,
        roleReader: (Element) -> String?,
        parentReader: (Element) -> Element?
    ) -> AncestorSnapResult? {
        var current: Element? = element
        var windowRootFrame: CGRect?
        var chosenRect: CGRect?
        var chosenIsPromotableLeaf = false
        var stepsSinceChosen = 0

        for _ in 0..<maxDepth {
            if isCancelled() { return nil }
            guard let node = current else { break }
            let role = roleReader(node)

            // 已经到达应用根，继续上溯无意义。
            if role == "AXApplication" { break }

            if var selected = chosenRect {
                stepsSinceChosen += 1

                // 展示叶子（文字/图标）向上检查近邻紧凑交互父控件，提升为完整按钮/菜单项等。
                if chosenIsPromotableLeaf,
                   stepsSinceChosen <= maxPromotionHops,
                   let role, interactiveControlRoles.contains(role),
                   let frame = frameReader(node),
                   isValidFrame(frame, containing: point),
                   frame.width >= minSize, frame.height >= minSize {
                    selected = frame
                    chosenRect = frame
                    chosenIsPromotableLeaf = false
                }

                // 沿祖先视口容器（滚动区/网页区/浮层/窗口）裁切逻辑溢出的候选框。
                if let role, clippingContainerRoles.contains(role) {
                    if let containerFrame = frameReader(node),
                       isValidFrame(containerFrame, containing: point) {
                        if boundaryContainerRoles.contains(role), windowRootFrame == nil {
                            windowRootFrame = containerFrame
                        }
                        let clipped = selected.intersection(containerFrame)
                        if !clipped.isNull, !clipped.isEmpty,
                           point.map({ clipped.contains($0) }) ?? true {
                            chosenRect = clipped
                        }
                    }
                    if boundaryContainerRoles.contains(role) { break }
                }
            } else {
                // 窗口根或独立浮层（AXPopover/AXSheet）作为兜底，并在此终止上溯。
                if let role, boundaryContainerRoles.contains(role) {
                    if let frame = frameReader(node), isValidFrame(frame, containing: point) {
                        windowRootFrame = frame
                    }
                    break
                }

                // 跳过纯噪声/非视觉角色。
                if let role, ignoredRoles.contains(role) {
                    current = parentReader(node)
                    continue
                }

                if let frame = frameReader(node),
                   isValidFrame(frame, containing: point),
                   frame.width >= minSize, frame.height >= minSize {
                    chosenRect = frame
                    chosenIsPromotableLeaf = role.map { promotableLeafRoles.contains($0) } ?? false
                    stepsSinceChosen = 0
                }
            }

            current = parentReader(node)
        }

        if let rect = chosenRect,
           rect.width >= minSize, rect.height >= minSize,
           point.map({ rect.contains($0) }) ?? true {
            return AncestorSnapResult(rect: rect, isWindowFallback: false)
        }

        // 兜底：窗口根 frame 也达标才用。
        if let root = windowRootFrame,
           root.width >= minSize, root.height >= minSize,
           point.map({ root.contains($0) }) ?? true {
            return AncestorSnapResult(rect: root, isWindowFallback: true)
        }
        return nil
    }

    private static func isValidFrame(_ rect: CGRect, containing point: CGPoint?) -> Bool {
        guard rect.origin.x.isFinite, rect.origin.y.isFinite,
              rect.width.isFinite, rect.height.isFinite,
              rect.width > 0, rect.height > 0 else {
            return false
        }
        if let point {
            return rect.contains(point)
        }
        return true
    }
}
