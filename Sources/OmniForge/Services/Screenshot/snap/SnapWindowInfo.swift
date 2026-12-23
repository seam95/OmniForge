import CoreGraphics
import Foundation

/// Window Server 窗口快照（CG 全局坐标，列表顺序 = 前→后 z-order）。
struct SnapWindowInfo: Equatable, Sendable {
    let windowID: CGWindowID
    let ownerPID: pid_t
    let bounds: CGRect
    let layer: Int
}

/// 解析 `CGWindowListCopyWindowInfo` 条目为有序窗口列表。
enum SnapWindowListParser {
    /// 最小可见透明度阈值：低于此值视为不可见占位/隐藏窗，不参与吸附与遮挡。
    private static let minVisibleAlpha: CGFloat = 0.01

    /// - Parameters:
    ///   - entries: 前→后有序的窗口字典。
    ///   - excludingWindowIDs: 剔除的窗口 ID（本 app 的全屏截图遮罩面板及透明/穿透窗）。
    ///     不能按 PID 整进程剔除——控制中心/剪贴板/钉图等自有业务窗口
    ///     也是合法吸附目标，只有遮罩面板与不可交互穿透窗必须排除。
    /// - Returns: 有效尺寸、可见、非负层级且非 excluded 的窗口，保持原顺序。
    static func parse(
        _ entries: [[String: Any]],
        excludingWindowIDs: Set<CGWindowID>
    ) -> [SnapWindowInfo] {
        var result: [SnapWindowInfo] = []
        result.reserveCapacity(entries.count)
        for entry in entries {
            guard let windowID = windowID(from: entry),
                  !excludingWindowIDs.contains(windowID) else { continue }
            guard let pid = ownerPID(from: entry) else { continue }
            if let alpha = cgFloat(entry[kCGWindowAlpha as String]), alpha <= minVisibleAlpha {
                continue
            }
            guard let bounds = bounds(from: entry),
                  bounds.origin.x.isFinite, bounds.origin.y.isFinite,
                  bounds.width.isFinite, bounds.height.isFinite,
                  bounds.width > 0, bounds.height > 0 else { continue }
            let layer = (entry[kCGWindowLayer as String] as? Int)
                ?? (entry[kCGWindowLayer as String] as? NSNumber)?.intValue
                ?? 0
            // 负层级为桌面壁纸/桌面图标底层，不作为普通窗口候选或遮挡。
            guard layer >= 0 else { continue }
            result.append(SnapWindowInfo(
                windowID: windowID,
                ownerPID: pid,
                bounds: bounds,
                layer: layer
            ))
        }
        return result
    }

    private static func ownerPID(from entry: [String: Any]) -> pid_t? {
        if let pid = entry[kCGWindowOwnerPID as String] as? pid_t { return pid }
        if let number = entry[kCGWindowOwnerPID as String] as? NSNumber { return number.int32Value }
        return nil
    }

    private static func windowID(from entry: [String: Any]) -> CGWindowID? {
        if let id = entry[kCGWindowNumber as String] as? CGWindowID { return id }
        if let number = entry[kCGWindowNumber as String] as? NSNumber {
            return CGWindowID(number.uint32Value)
        }
        return nil
    }

    private static func bounds(from entry: [String: Any]) -> CGRect? {
        guard let dict = entry[kCGWindowBounds as String] as? [String: Any]
                ?? entry[kCGWindowBounds as String] as? [String: CGFloat]
                ?? (entry[kCGWindowBounds as String] as? NSDictionary) as? [String: Any]
        else { return nil }
        // CGRect(dictionaryRepresentation:) 需要 CFDictionary
        if let nsDict = entry[kCGWindowBounds as String] as? NSDictionary,
           let rect = CGRect(dictionaryRepresentation: nsDict as CFDictionary) {
            return rect
        }
        guard let x = cgFloat(dict["X"]),
              let y = cgFloat(dict["Y"]),
              let w = cgFloat(dict["Width"]),
              let h = cgFloat(dict["Height"]) else { return nil }
        return CGRect(x: x, y: y, width: w, height: h)
    }

    private static func cgFloat(_ value: Any?) -> CGFloat? {
        if let v = value as? CGFloat { return v }
        if let v = value as? Double { return CGFloat(v) }
        if let v = value as? NSNumber { return CGFloat(truncating: v) }
        return nil
    }
}

/// 按 z-order 解析鼠标下最前窗口与其前方遮挡窗。
/// 列表语义：调用方传入的列表已在解析时剔除遮罩面板（窗口 ID 粒度），
/// 自有进程的业务窗口保留在列表中参与命中与遮挡。
enum UnderlyingWindowResolver {
    /// 从前到后找第一个 bounds 包含点的窗口。
    static func topmost(
        at point: CGPoint,
        in windows: [SnapWindowInfo]
    ) -> SnapWindowInfo? {
        candidatesContaining(point, in: windows).first
    }

    /// 所有 bounds 包含点的窗口，前→后（用于 frontmost AX 失败时回退菜单栏等）。
    static func candidatesContaining(
        _ point: CGPoint,
        in windows: [SnapWindowInfo]
    ) -> [SnapWindowInfo] {
        windows.filter { $0.bounds.contains(point) }
    }

    /// 判断窗口是否为覆盖近整屏的 Dock 事件层（macOS 程序坞的 layer 20 全屏透明事件窗）。
    static func isFullscreenDockEventWindow(
        _ window: SnapWindowInfo,
        in screenCGRect: CGRect
    ) -> Bool {
        let dockLayer = Int(CGWindowLevelForKey(.dockWindow))
        guard window.layer == dockLayer,
              screenCGRect.width > 0, screenCGRect.height > 0 else {
            return false
        }
        return window.bounds.width >= screenCGRect.width * 0.9
            && window.bounds.height >= screenCGRect.height * 0.9
    }

    /// 返回按实际交互优先级排序的含点候选窗口：
    /// 当鼠标位于普通工作区（`visibleCGRect` 内）时，把覆满全屏的 Dock 事件层
    /// 排到普通窗口之后（仅作空桌面兜底），避免 Dock 抢在所有应用窗口前做 AX 命中；
    /// 当鼠标位于 Dock 保留边缘条带（`visibleCGRect` 外）时保持原 z-order，优先吸附 Dock 图标。
    static func prioritizedCandidates(
        at point: CGPoint,
        in windows: [SnapWindowInfo],
        screenCGRect: CGRect,
        visibleCGRect: CGRect
    ) -> [SnapWindowInfo] {
        let hits = candidatesContaining(point, in: windows)
        guard visibleCGRect.contains(point) else { return hits }
        var primary: [SnapWindowInfo] = []
        var deferredDock: [SnapWindowInfo] = []
        primary.reserveCapacity(hits.count)
        for window in hits {
            if isFullscreenDockEventWindow(window, in: screenCGRect) {
                deferredDock.append(window)
            } else {
                primary.append(window)
            }
        }
        return primary + deferredDock
    }

    /// 返回列表中位于 `target` 之前（更前层）的窗口，保持前→后顺序。
    ///
    /// 仅排除全屏 Dock 事件窗、整条菜单栏以及位于顶部菜单栏条带内的短状态项；
    /// 屏幕中部的 `.statusBar` 层业务浮窗（如剪贴板/控制中心面板）保留作为真实遮挡。
    static func occluders(
        inFrontOf target: SnapWindowInfo,
        in windows: [SnapWindowInfo],
        screenCGRect: CGRect? = nil
    ) -> [SnapWindowInfo] {
        let dockLayer = Int(CGWindowLevelForKey(.dockWindow))         // 20
        let menuBarLayer = Int(CGWindowLevelForKey(.mainMenuWindow))  // 24
        let statusItemLayer = Int(CGWindowLevelForKey(.statusWindow)) // 25
        let maxStatusItemHeight: CGFloat = 64
        let menuBars = windows.filter { $0.layer == menuBarLayer }

        var result: [SnapWindowInfo] = []
        for window in windows {
            if window.windowID == target.windowID, window.ownerPID == target.ownerPID {
                break
            }
            if window.layer == dockLayer {
                if let screenCGRect {
                    if isFullscreenDockEventWindow(window, in: screenCGRect) { continue }
                } else {
                    continue
                }
            } else if window.layer == menuBarLayer {
                continue
            } else if window.layer == statusItemLayer {
                if window.bounds.height <= maxStatusItemHeight {
                    let inMenuBarBand: Bool
                    if !menuBars.isEmpty {
                        inMenuBarBand = menuBars.contains { $0.bounds.intersects(window.bounds) }
                    } else if let screenCGRect {
                        inMenuBarBand = window.bounds.minY <= screenCGRect.minY + maxStatusItemHeight
                    } else {
                        inMenuBarBand = true
                    }
                    if inMenuBarBand { continue }
                }
            } else if window.layer > statusItemLayer {
                continue
            }
            result.append(window)
        }
        return result
    }
}

/// 多屏 hover 路由：按 AppKit 全局鼠标点选择目标屏与局部点。
struct SnapHoverScreen: Equatable {
    let id: String
    let frame: NSRect
}

enum SnapHoverRouter {
    struct Target: Equatable {
        let id: String
        let localPoint: CGPoint
        let screenFrame: NSRect
    }

    static func target(
        mouseAppKitGlobal: CGPoint,
        screens: [SnapHoverScreen]
    ) -> Target? {
        // 先走标准半开区间匹配，未命中再用闭区间兜底（避免主屏最顶行/最右列丢失 hover）。
        if let screen = screens.first(where: { $0.frame.contains(mouseAppKitGlobal) })
            ?? screens.first(where: { rectContainsPointInclusive($0.frame, mouseAppKitGlobal) }) {
            return Target(
                id: screen.id,
                localPoint: CGPoint(
                    x: mouseAppKitGlobal.x - screen.frame.minX,
                    y: mouseAppKitGlobal.y - screen.frame.minY
                ),
                screenFrame: screen.frame
            )
        }
        return nil
    }

    private static func rectContainsPointInclusive(_ rect: NSRect, _ point: CGPoint) -> Bool {
        point.x >= rect.minX && point.x <= rect.maxX
            && point.y >= rect.minY && point.y <= rect.maxY
    }
}

/// 用更前层窗口矩形裁切候选，求包含鼠标点的**最大无遮挡轴对齐可见矩形**。
///
/// 与固定水平切分不同：对每个相交遮挡同时尝试所有能将遮挡与鼠标点分离的
/// 完整半空间收缩（全宽上/下、全高左/右），并剔除被支配子矩形，从而避免
/// 远处小浮窗把大窗口横切成细长条带，或在角重叠时截断大块可见区。
enum SnapOcclusionClipper {
    /// 候选分支上限（防御极端数十个碎片遮挡重叠导致组合膨胀）。
    private static let maxCandidates = 64

    /// - Parameters:
    ///   - candidate: 候选完整 frame（CG 全局）。
    ///   - point: 鼠标点（必须落在最终可见矩形内）。
    ///   - occluders: 更前层窗口 bounds（CG 全局）。
    ///   - minSize: 裁切后任一边长低于此值则丢弃。
    /// - Returns: 含鼠标点的最大可见矩形；无法得到则 nil。
    static func clip(
        candidate: CGRect,
        containing point: CGPoint,
        occluders: [CGRect],
        minSize: CGFloat = 1
    ) -> CGRect? {
        guard candidate.contains(point) else { return nil }

        var candidates = [candidate]
        for occluder in occluders {
            if occluder.contains(point) {
                return nil
            }
            var next: [CGRect] = []
            next.reserveCapacity(candidates.count * 2)
            var changed = false
            for rect in candidates {
                let inter = rect.intersection(occluder)
                guard !inter.isNull, !inter.isEmpty else {
                    next.append(rect)
                    continue
                }
                changed = true
                // 德摩根四向完整收缩：点不在 inter 内，故至少一个方向能将 inter
                // 与 point 分离，且保留该侧的全宽或全高可见区。
                if inter.minY > point.y {
                    let top = CGRect(
                        x: rect.minX, y: rect.minY,
                        width: rect.width, height: inter.minY - rect.minY
                    )
                    if top.width >= minSize, top.height >= minSize, top.contains(point) {
                        next.append(top)
                    }
                }
                if inter.maxY <= point.y {
                    let bottom = CGRect(
                        x: rect.minX, y: inter.maxY,
                        width: rect.width, height: rect.maxY - inter.maxY
                    )
                    if bottom.width >= minSize, bottom.height >= minSize, bottom.contains(point) {
                        next.append(bottom)
                    }
                }
                if inter.minX > point.x {
                    let left = CGRect(
                        x: rect.minX, y: rect.minY,
                        width: inter.minX - rect.minX, height: rect.height
                    )
                    if left.width >= minSize, left.height >= minSize, left.contains(point) {
                        next.append(left)
                    }
                }
                if inter.maxX <= point.x {
                    let right = CGRect(
                        x: inter.maxX, y: rect.minY,
                        width: rect.maxX - inter.maxX, height: rect.height
                    )
                    if right.width >= minSize, right.height >= minSize, right.contains(point) {
                        next.append(right)
                    }
                }
            }
            if !changed { continue }
            if next.isEmpty { return nil }
            candidates = pruneDominated(next)
        }

        guard let best = candidates.max(by: { area($0) < area($1) }),
              best.width >= minSize, best.height >= minSize,
              best.contains(point) else {
            return nil
        }
        return best
    }

    /// 剔除被其它候选完全包含的劣质/重复矩形，并按面积截断防爆炸。
    private static func pruneDominated(_ rects: [CGRect]) -> [CGRect] {
        guard rects.count > 1 else { return rects }
        let sorted = rects.sorted { area($0) > area($1) }
        var kept: [CGRect] = []
        kept.reserveCapacity(min(sorted.count, maxCandidates))
        for rect in sorted {
            if kept.contains(where: { $0.contains(rect) }) {
                continue
            }
            kept.append(rect)
            if kept.count >= maxCandidates { break }
        }
        return kept
    }

    private static func area(_ rect: CGRect) -> CGFloat {
        rect.width * rect.height
    }
}
