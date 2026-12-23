import CoreGraphics

/// 系统 UI 窗口（菜单栏 / 状态项）直选纯函数。
///
/// 这些窗口的 owner 是系统进程（菜单栏=WindowServer、状态项=各 app），
/// AX hit-test 永久失败（`-25204`/`-25211`）。但它们的 CGWindowList bounds 本身
/// 就是合法的吸附候选，无需 AX。
///
/// Dock（layer 20）不在本选择器范围——Dock 窗口的 bounds 是整个屏幕，
/// 直接用作候选会误伤，其吸附由 AX/SC 路径另行处理。
enum SystemWindowSnapPicker {
    /// 菜单栏 layer（`CGWindowLevelForKey(.mainMenuWindow)` = 24）。
    private static let menuBarLayer = Int(CGWindowLevelForKey(.mainMenuWindow))
    /// 状态项 layer（`CGWindowLevelForKey(.statusWindow)` = 25）。
    private static let statusItemLayer = Int(CGWindowLevelForKey(.statusWindow))
    /// 菜单栏状态项最大高度（兼容普通屏 24pt 与刘海屏 ~38-44pt，过滤非菜单栏的大尺寸 statusBar 浮窗）。
    private static let maxStatusItemHeight: CGFloat = 64

    /// 从窗口列表里挑出含点的系统 UI 窗口（菜单栏 / 状态项）。
    ///
    /// - 优先 layer 25（状态项）中**面积最小**的含点窗口：鼠标在状态项图标上时
    ///   细化到单个图标，而非整条菜单栏。仅接受符合菜单栏尺寸且贴合菜单栏条带
    ///   （存在菜单栏窗时必须与其相交）的窗口，避免误吞屏幕中部的 `.statusBar` 级
    ///   业务浮窗（如剪贴板面板、输入法候选框、庆祝动画层）。
    /// - 无状态项命中时，用 layer 24（整条菜单栏）。
    /// - layer 20（Dock）不在范围。
    /// - Parameters:
    ///   - cgPoint: CG 全局坐标点（左上原点）。
    ///   - windows: 已排除遮罩面板与穿透窗（窗口 ID 粒度）的窗口列表；
    ///     含本 app 的状态项窗口，悬停自家图标会细化到图标本身。
    /// - Returns: 命中的系统窗口；无则 nil（交回 AX/元素级路径）。
    static func pick(
        at cgPoint: CGPoint,
        in windows: [SnapWindowInfo],
        screenCGRect: CGRect? = nil
    ) -> SnapWindowInfo? {
        let menuBars = windows.filter { $0.layer == menuBarLayer }

        // 状态项优先：取面积最小的合法菜单栏状态项（细化到单图标）。
        let statusItems = windows.filter { window in
            guard window.layer == statusItemLayer,
                  window.bounds.contains(cgPoint),
                  window.bounds.height <= maxStatusItemHeight else {
                return false
            }
            // 列表中存在菜单栏时，要求状态项与某条菜单栏相交，过滤屏幕中部的 statusBar 浮条；
            // 自动隐藏菜单栏（menuBars 为空）且提供 screenCGRect 时，要求位于屏顶菜单栏条带内。
            if !menuBars.isEmpty {
                return menuBars.contains { $0.bounds.intersects(window.bounds) }
            }
            if let screenCGRect {
                return window.bounds.minY <= screenCGRect.minY + maxStatusItemHeight
            }
            return true
        }
        if let smallest = statusItems.min(by: { area($0) < area($1) }) {
            return smallest
        }

        // 整条菜单栏兜底。
        if let menuBar = menuBars.first(where: { $0.bounds.contains(cgPoint) }) {
            return menuBar
        }
        return nil
    }

    private static func area(_ window: SnapWindowInfo) -> CGFloat {
        window.bounds.width * window.bounds.height
    }
}
