import AppKit
import CoreGraphics
import ScreenCaptureKit

/// SCWindow 的最小抽象(供纯函数解耦,SCWindow 通过下方空 extension 满足此协议)。
protocol SCWindowLike {
    var frame: CGRect { get }
    var windowID: CGWindowID { get }
    var windowLayer: Int { get }
}

extension SCWindowLike {
    var windowLayer: Int { 0 }
}

/// SCWindow 原生即具备 frame/windowID/windowLayer,空 extension 即可满足协议(Swift 不自动推导)。
extension SCWindow: SCWindowLike {}

/// 在 SCWindow 列表中取最顶层命中并计算前方遮挡。
/// SCShareableContent.windows 按 z-order 从前到后返回,数组首位即最顶层。
enum SCWindowPicker {
    private static let dockLayer = Int(CGWindowLevelForKey(.dockWindow))

    /// 判断窗口是否为覆盖近整屏的 Dock 事件层（降级整窗吸附时绝不能选中它或用它裁空后窗）。
    static func isFullscreenDockEventWindow<W: SCWindowLike>(
        _ window: W,
        in screenCGRect: CGRect
    ) -> Bool {
        guard window.windowLayer == dockLayer,
              screenCGRect.width > 0, screenCGRect.height > 0 else {
            return false
        }
        return window.frame.width >= screenCGRect.width * 0.9
            && window.frame.height >= screenCGRect.height * 0.9
    }

    /// - Parameters:
    ///   - point: CG 全局坐标点。
    ///   - windows: 按 z-order 从前到后排列的窗口。
    ///   - screenCGRect: 当前屏 CG 全局 frame（提供时跳过全屏 Dock 事件窗）。
    /// - Returns: 第一个 frame 包含该点的有效窗口(即顶层命中);无则 nil。
    static func topmostWindow<W: SCWindowLike>(
        containing point: CGPoint,
        in windows: [W],
        screenCGRect: CGRect? = nil
    ) -> W? {
        for window in windows where window.frame.contains(point) {
            if let screenCGRect, isFullscreenDockEventWindow(window, in: screenCGRect) {
                continue
            }
            return window  // 第一个命中的有效窗即顶层
        }
        return nil
    }

    /// 返回列表中位于 `hit` 之前的真实业务窗口遮挡（跳过系统 UI 层 layer ≥ dock）。
    static func occluderBounds<W: SCWindowLike>(
        inFrontOf hit: W,
        in windows: [W]
    ) -> [CGRect] {
        var frontBounds: [CGRect] = []
        for window in windows {
            if window.windowID == hit.windowID { break }
            if window.windowLayer >= dockLayer { continue }
            frontBounds.append(window.frame)
        }
        return frontBounds
    }
}

/// SCShareableContent.windows 整窗吸附 provider(AX 未授权时的降级实现)。
/// 命中最前窗后，用更前层真实业务窗口裁切可见矩形（与 AX 路径语义一致）。
final class SCWindowSnapProvider: WindowSnapProvider {
    private let windowListProvider: () async -> [SCWindow]
    private let excludedWindowIDs: Set<CGWindowID>
    private let minSnapSize: CGFloat

    /// - Parameters:
    ///   - windowListProvider: 自定义窗口列表来源(测试注入);
    ///     默认读 `SCShareableContent.current.windows`。
    ///   - excludedWindowIDs: 排除的窗口 ID（遮罩与本 app 穿透窗）。
    ///   - minSnapSize: 裁切后最小边长。
    init(
        windowListProvider: (() async -> [SCWindow])? = nil,
        excludedWindowIDs: Set<CGWindowID> = [],
        minSnapSize: CGFloat = 20
    ) {
        self.windowListProvider = windowListProvider ?? SCWindowSnapProvider.defaultWindows
        self.excludedWindowIDs = excludedWindowIDs
        self.minSnapSize = minSnapSize
    }

    func candidate(
        at point: NSPoint,
        in viewBounds: NSRect,
        screenFrame: NSRect,
        visibleFrame: NSRect,
        primaryDisplayHeight: CGFloat
    ) async -> SnapCandidate? {
        _ = visibleFrame  // 整窗吸附不依赖边缘几何；由外层装饰器处理。
        let cgPoint = SnapCoordinate.cgPoint(
            viewPoint: point,
            screenFrame: screenFrame,
            primaryDisplayHeight: primaryDisplayHeight
        )
        let screenCGRect = DisplayCoordinate.appKitGlobalRectToCGGlobal(
            screenFrame,
            primaryDisplayHeight: primaryDisplayHeight
        )
        let windows = await windowListProvider().filter {
            $0.isOnScreen
                && $0.owningApplication != nil
                && !excludedWindowIDs.contains($0.windowID)
                && SCWindowSnapEligibility.isEligible(windowLayer: $0.windowLayer)
        }
        guard let hit = SCWindowPicker.topmostWindow(
            containing: cgPoint,
            in: windows,
            screenCGRect: screenCGRect
        ) else {
            return nil
        }

        let frontBounds = SCWindowPicker.occluderBounds(inFrontOf: hit, in: windows)

        guard let visibleCG = SnapOcclusionClipper.clip(
            candidate: hit.frame,
            containing: cgPoint,
            occluders: frontBounds,
            minSize: minSnapSize
        ) else { return nil }

        let viewRect = SnapCoordinate.viewRect(
            cgRect: visibleCG,
            screenFrame: screenFrame,
            primaryDisplayHeight: primaryDisplayHeight
        )
        let clippedViewRect = viewRect.intersection(viewBounds)
        guard !clippedViewRect.isNull,
              clippedViewRect.width >= minSnapSize,
              clippedViewRect.height >= minSnapSize,
              clippedViewRect.contains(point) else {
            return nil
        }
        return SnapCandidate(rect: clippedViewRect, windowID: hit.windowID)
    }

    private static func defaultWindows() async -> [SCWindow] {
        (try? await SCShareableContent.current.windows) ?? []
    }
}
