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

    /// 返回所有包含指定点的有效窗口（跳过全屏 Dock 事件窗），保持前→后 z-order。
    static func candidatesContaining<W: SCWindowLike>(
        _ point: CGPoint,
        in windows: [W],
        screenCGRect: CGRect? = nil
    ) -> [W] {
        windows.filter { window in
            guard window.frame.contains(point) else { return false }
            if let screenCGRect, isFullscreenDockEventWindow(window, in: screenCGRect) {
                return false
            }
            return true
        }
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
        candidatesContaining(point, in: windows, screenCGRect: screenCGRect).first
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
    /// 最小边长放宽规则：菜单栏与状态项图标允许窄于普通窗口 minSnapSize（如 16×22 状态栏图标）。
    static func effectiveMinSize(forWindowLayer layer: Int, defaultMinSize: CGFloat) -> CGFloat {
        let menuBarLayer = Int(CGWindowLevelForKey(.mainMenuWindow))
        let statusItemLayer = Int(CGWindowLevelForKey(.statusWindow))
        return (layer == menuBarLayer || layer == statusItemLayer) ? 1 : defaultMinSize
    }
}

/// SCShareableContent.windows 整窗吸附 provider(AX 未授权时的降级实现)。
/// 命中最前窗后，用更前层真实业务窗口裁切可见矩形（与 AX 路径语义一致）。
final class SCWindowSnapProvider: WindowSnapProvider {
    private static let cacheTTL: TimeInterval = 0.5
    private let cacheLock = NSLock()
    private var cachedWindows: (timestamp: TimeInterval, windows: [SCWindow])?
    private let usesDefaultWindowList: Bool

    private let windowListProvider: () async -> [SCWindow]
    private let excludedWindowIDs: Set<CGWindowID>
    private let minSnapSize: CGFloat

    /// - Parameters:
    ///   - windowListProvider: 自定义窗口列表来源(测试注入);
    ///     默认读 `SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true).windows`（带 0.5s TTL 缓存）。
    ///   - excludedWindowIDs: 排除的窗口 ID（遮罩与本 app 穿透窗）。
    ///   - minSnapSize: 裁切后最小边长。
    init(
        windowListProvider: (() async -> [SCWindow])? = nil,
        excludedWindowIDs: Set<CGWindowID> = [],
        minSnapSize: CGFloat = 20
    ) {
        self.usesDefaultWindowList = (windowListProvider == nil)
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
        guard !Task.isCancelled else { return nil }
        let cgPoint = SnapCoordinate.cgPoint(
            viewPoint: point,
            screenFrame: screenFrame,
            primaryDisplayHeight: primaryDisplayHeight
        )
        let screenCGRect = DisplayCoordinate.appKitGlobalRectToCGGlobal(
            screenFrame,
            primaryDisplayHeight: primaryDisplayHeight
        )
        let rawWindows = await loadWindows()
        guard !Task.isCancelled else { return nil }
        let windows = rawWindows.filter {
            $0.isOnScreen
                && $0.owningApplication != nil
                && !excludedWindowIDs.contains($0.windowID)
                && SCWindowSnapEligibility.isEligible(windowLayer: $0.windowLayer)
        }
        let hits = SCWindowPicker.candidatesContaining(
            cgPoint,
            in: windows,
            screenCGRect: screenCGRect
        )
        for hit in hits {
            guard !Task.isCancelled else { return nil }
            let threshold = SCWindowPicker.effectiveMinSize(
                forWindowLayer: hit.windowLayer,
                defaultMinSize: minSnapSize
            )
            let frontBounds = SCWindowPicker.occluderBounds(inFrontOf: hit, in: windows)
            guard let visibleCG = SnapOcclusionClipper.clip(
                candidate: hit.frame,
                containing: cgPoint,
                occluders: frontBounds,
                minSize: threshold
            ) else { continue }

            let viewRect = SnapCoordinate.viewRect(
                cgRect: visibleCG,
                screenFrame: screenFrame,
                primaryDisplayHeight: primaryDisplayHeight
            )
            let clippedViewRect = viewRect.intersection(viewBounds)
            guard !clippedViewRect.isNull,
                  clippedViewRect.width >= threshold,
                  clippedViewRect.height >= threshold,
                  Self.rectContainsPointInclusive(clippedViewRect, point) else {
                continue
            }
            return SnapCandidate(rect: clippedViewRect, windowID: hit.windowID)
        }
        return nil
    }

    private func loadWindows() async -> [SCWindow] {
        guard usesDefaultWindowList else {
            return await windowListProvider()
        }
        let now = ProcessInfo.processInfo.systemUptime
        cacheLock.lock()
        if let cached = cachedWindows, now - cached.timestamp >= 0, now - cached.timestamp < Self.cacheTTL {
            let list = cached.windows
            cacheLock.unlock()
            return list
        }
        cacheLock.unlock()

        let fetched = await windowListProvider()
        cacheLock.lock()
        cachedWindows = (ProcessInfo.processInfo.systemUptime, fetched)
        cacheLock.unlock()
        return fetched
    }

    private static func rectContainsPointInclusive(_ rect: CGRect, _ point: CGPoint) -> Bool {
        point.x >= rect.minX && point.x <= rect.maxX
            && point.y >= rect.minY && point.y <= rect.maxY
    }

    private static func defaultWindows() async -> [SCWindow] {
        (try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true).windows) ?? []
    }
}
