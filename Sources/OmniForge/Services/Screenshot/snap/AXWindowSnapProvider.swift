import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

/// 单次 AX 命中结果（已由 `AXSnapAncestor` 归一化，供测试注入解耦）。
struct AXSnapHitResult: Equatable, Sendable {
    let rect: CGRect
    let windowID: CGWindowID?
}

/// AX 命中元素的窗口吸附 provider（主实现，需辅助功能权限）。
///
/// 流程（全部在专用后台串行队列执行，不阻塞主线程）：
/// 1. Window Server 有序可见窗口（已过滤透明/负层级/遮罩与穿透窗）
/// 2. 菜单栏/状态项直选（仅限菜单栏条带内）
/// 3. 按交互优先级排序含点窗口（工作区内全屏 Dock 事件窗延后兜底，不抢普通窗口）
/// 4. 自有业务窗口直接整窗吸附；第三方窗口做 AX 命中并核对所属 windowID，
///    裁切到滚动区与窗口 bounds 内；实体窗口 AX 失败时优雅降级整窗而非穿透后窗
/// 5. 用前方真实遮挡求最大含点可见矩形，再裁齐到当前屏 viewBounds
final class AXWindowSnapProvider: WindowSnapProvider, @unchecked Sendable {
    typealias AXHitTester = @Sendable (pid_t, CGPoint) -> AXSnapHitResult?

    /// 专用后台串行队列：同步 CGWindowList 与跨进程 AX IPC 绝不阻塞主线程，
    /// 且串行化避免快速移动鼠标时并发堆积打爆目标应用 AX 服务。
    private static let workQueue = DispatchQueue(
        label: "com.omniforge.screenshot.ax-snap",
        qos: .userInteractive
    )

    private static let dockLayer = Int(CGWindowLevelForKey(.dockWindow))

    private let minSnapSize: CGFloat
    private let windowListProvider: @Sendable () -> [SnapWindowInfo]
    private let customAXHitTester: AXHitTester?

    /// - Parameters:
    ///   - minSnapSize: 候选元素最小边长阈值，默认 20pt。
    ///   - excludedWindowIDs: 排除的窗口 ID（遮罩面板及本 app 穿透/不可见窗）。
    ///     排除粒度必须是窗口 ID 而非整进程，否则自有可见业务窗口
    ///     （控制中心/剪贴板/钉图/便签等）无法被吸附。
    ///   - windowListProvider: 自定义窗口列表（测试注入）；默认读 CGWindowList。
    ///   - axHitTester: 自定义 AX 命中实现（测试注入）；默认走系统 AX API。
    init(
        minSnapSize: CGFloat = 20,
        excludedWindowIDs: Set<CGWindowID> = [],
        windowListProvider: (@Sendable () -> [SnapWindowInfo])? = nil,
        axHitTester: AXHitTester? = nil
    ) {
        self.minSnapSize = minSnapSize
        let excludedIDs = excludedWindowIDs
        self.windowListProvider = windowListProvider ?? {
            AXWindowSnapProvider.defaultWindows(excludingWindowIDs: excludedIDs)
        }
        self.customAXHitTester = axHitTester
    }

    func candidate(
        at point: NSPoint,
        in viewBounds: NSRect,
        screenFrame: NSRect,
        visibleFrame: NSRect,
        primaryDisplayHeight: CGFloat
    ) async -> SnapCandidate? {
        let cancelFlag = CancelFlag()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                Self.workQueue.async { [weak self] in
                    guard let self, !cancelFlag.isCancelled else {
                        continuation.resume(returning: nil)
                        return
                    }
                    let result = self.computeCandidate(
                        at: point,
                        in: viewBounds,
                        screenFrame: screenFrame,
                        visibleFrame: visibleFrame,
                        primaryDisplayHeight: primaryDisplayHeight,
                        isCancelled: { cancelFlag.isCancelled }
                    )
                    continuation.resume(returning: result)
                }
            }
        } onCancel: {
            cancelFlag.cancel()
        }
    }

    // MARK: - 后台同步计算

    private func computeCandidate(
        at point: NSPoint,
        in viewBounds: NSRect,
        screenFrame: NSRect,
        visibleFrame: NSRect,
        primaryDisplayHeight: CGFloat,
        isCancelled: () -> Bool
    ) -> SnapCandidate? {
        guard !isCancelled() else { return nil }

        let cgPoint = SnapCoordinate.cgPoint(
            viewPoint: point,
            screenFrame: screenFrame,
            primaryDisplayHeight: primaryDisplayHeight
        )
        let screenCGRect = DisplayCoordinate.appKitGlobalRectToCGGlobal(
            screenFrame,
            primaryDisplayHeight: primaryDisplayHeight
        )
        let visibleCGRect = DisplayCoordinate.appKitGlobalRectToCGGlobal(
            visibleFrame,
            primaryDisplayHeight: primaryDisplayHeight
        )
        let selfPID = ProcessInfo.processInfo.processIdentifier
        let windows = windowListProvider()
        guard !isCancelled() else { return nil }

        // 系统 UI 窗口（菜单栏/状态项）直选：仅限真实菜单栏条带内，
        // 避免误吞屏幕中部的 statusBar 层业务浮窗。
        if let systemPick = SystemWindowSnapPicker.pick(
            at: cgPoint,
            in: windows,
            screenCGRect: screenCGRect
        ) {
            let viewRect = SnapCoordinate.viewRect(
                cgRect: systemPick.bounds,
                screenFrame: screenFrame,
                primaryDisplayHeight: primaryDisplayHeight
            )
            let clippedViewRect = viewRect.intersection(viewBounds)
            if !clippedViewRect.isNull,
               clippedViewRect.width > 0,
               clippedViewRect.height > 0,
               Self.rectContainsPointInclusive(clippedViewRect, point) {
                return SnapCandidate(rect: clippedViewRect, windowID: systemPick.windowID)
            }
        }

        let orderedHits = UnderlyingWindowResolver.prioritizedCandidates(
            at: cgPoint,
            in: windows,
            screenCGRect: screenCGRect,
            visibleCGRect: visibleCGRect
        )

        // 同一轮内按 PID 缓存 AX hit 结果，既避免重复跨进程 IPC，
        // 又允许同 PID 多层窗口按各自 windowID 与 z-order 准确归属。
        var hitCache: [pid_t: AXSnapHitResult?] = [:]
        // 记录已被判定穿透放行的高层辅助浮窗，避免后续计算下层主窗遮挡时被自己放行的浮窗裁空成黑洞。
        var bypassedWindowIDs = Set<CGWindowID>()

        for top in orderedHits {
            guard !isCancelled() else { return nil }

            let candidateBounds: CGRect
            let windowID: CGWindowID

            if top.ownerPID == selfPID {
                // 自有业务窗口跳过 AX 自查，整窗直选。
                candidateBounds = top.bounds
                windowID = top.windowID
            } else {
                let hitResult: AXSnapHitResult?
                if let cached = hitCache[top.ownerPID] {
                    hitResult = cached
                } else {
                    let fetched = if let customAXHitTester {
                        customAXHitTester(top.ownerPID, cgPoint)
                    } else {
                        Self.defaultAXHitTest(
                            pid: top.ownerPID,
                            cgPoint: cgPoint,
                            minSnapSize: minSnapSize,
                            isCancelled: isCancelled
                        )
                    }
                    hitCache[top.ownerPID] = fetched
                    hitResult = fetched
                }

                if let hit = hitResult {
                    if let hitWindowID = hit.windowID, hitWindowID != top.windowID {
                        // 应用级 AX 命中了同进程的另一个窗口：
                        // 若 top 是同进程的高层辅助小浮窗（如悬浮标签 layer > 0），放行给下层主窗；
                        // 若 top 本身是标准实体窗口（layer == 0），绝不穿透，安全降级为 top 整窗。
                        if top.layer > 0 {
                            bypassedWindowIDs.insert(top.windowID)
                            continue
                        }
                        candidateBounds = top.bounds
                        windowID = top.windowID
                    } else {
                        // 将元素框严格约束到所属窗口 bounds 内，消除溢出窗口的逻辑尺寸。
                        let bounded = hit.rect.intersection(top.bounds)
                        if !bounded.isNull,
                           bounded.contains(cgPoint),
                           bounded.width >= minSnapSize,
                           bounded.height >= minSnapSize {
                            candidateBounds = bounded
                            windowID = hit.windowID ?? top.windowID
                        } else if top.layer < Self.dockLayer {
                            candidateBounds = top.bounds
                            windowID = top.windowID
                        } else {
                            continue
                        }
                    }
                } else {
                    // 目标进程不支持 AX / 超时 / 回溯无有效元素：
                    // 普通应用窗口与可见浮窗（layer < dock）降级为整窗吸附，不穿透到后窗；
                    // Dock 全屏事件层或系统高层事件窗不整窗兜底，继续下一候选。
                    guard top.layer < Self.dockLayer else { continue }
                    candidateBounds = top.bounds
                    windowID = top.windowID
                }
            }

            let frontBounds = UnderlyingWindowResolver.occluders(
                inFrontOf: top,
                in: windows,
                screenCGRect: screenCGRect
            )
            .filter { !bypassedWindowIDs.contains($0.windowID) }
            .map(\.bounds)

            guard let visibleCG = SnapOcclusionClipper.clip(
                candidate: candidateBounds,
                containing: cgPoint,
                occluders: frontBounds,
                minSize: minSnapSize
            ) else { continue }

            let viewRect = SnapCoordinate.viewRect(
                cgRect: visibleCG,
                screenFrame: screenFrame,
                primaryDisplayHeight: primaryDisplayHeight
            )
            // 裁齐到当前屏幕视图边界，保证高亮框与最终确认选区一致且不画到屏外。
            let clippedViewRect = viewRect.intersection(viewBounds)
            guard !clippedViewRect.isNull,
                  clippedViewRect.width >= minSnapSize,
                  clippedViewRect.height >= minSnapSize,
                  Self.rectContainsPointInclusive(clippedViewRect, point) else {
                continue
            }
            return SnapCandidate(rect: clippedViewRect, windowID: windowID)
        }
        return nil
    }

    private static func rectContainsPointInclusive(_ rect: CGRect, _ point: CGPoint) -> Bool {
        point.x >= rect.minX && point.x <= rect.maxX
            && point.y >= rect.minY && point.y <= rect.maxY
    }

    // MARK: - AX hit-test

    private static func defaultAXHitTest(
        pid: pid_t,
        cgPoint: CGPoint,
        minSnapSize: CGFloat,
        isCancelled: () -> Bool
    ) -> AXSnapHitResult? {
        guard !isCancelled() else { return nil }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.2)
        var element: AXUIElement?
        guard AXUIElementCopyElementAtPosition(
            app, Float(cgPoint.x), Float(cgPoint.y), &element
        ) == .success, let element else {
            return nil
        }
        AXUIElementSetMessagingTimeout(element, 0.2)
        guard !isCancelled() else { return nil }
        guard let result = AXSnapAncestor.smallestSnapAncestor(
            of: element,
            minSize: minSnapSize,
            containing: cgPoint,
            isCancelled: isCancelled,
            frameReader: { node in
                AXUIElementSetMessagingTimeout(node, 0.2)
                return AXFrameReader.frame(node)
            },
            roleReader: { node in
                AXUIElementSetMessagingTimeout(node, 0.2)
                return AXFrameReader.role(node)
            },
            parentReader: { node in
                AXUIElementSetMessagingTimeout(node, 0.2)
                let parent = AXFrameReader.parent(node)
                if let parent { AXUIElementSetMessagingTimeout(parent, 0.2) }
                return parent
            }
        ) else {
            return nil
        }
        let windowID = AXWindowResolver.windowID(for: element)
        return AXSnapHitResult(rect: result.rect, windowID: windowID)
    }

    // MARK: - 窗口列表

    private static func defaultWindows(excludingWindowIDs: Set<CGWindowID>) -> [SnapWindowInfo] {
        guard let list = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else {
            return []
        }
        return SnapWindowListParser.parse(list, excludingWindowIDs: excludingWindowIDs)
    }
}

/// 线程安全的一次性取消标记，供 `withTaskCancellationHandler` 透传到后台串行队列。
private final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }
}
