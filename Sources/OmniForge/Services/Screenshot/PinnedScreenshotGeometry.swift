import CoreGraphics
import Foundation

/// 钉图显示几何与约束纯函数（可单测，不依赖真实窗口）。
/// 缩放改变的是显示尺寸，不修改底层像素。
enum PinnedScreenshotGeometry {
    /// 最小显示边长（点），避免缩到不可见。
    static let minDisplayEdgePoints: CGFloat = 48
    /// 最大显示边长（点），避免无界撑爆。
    static let maxDisplayEdgePoints: CGFloat = 2_400
    static let minScale: CGFloat = 0.05
    static let maxScale: CGFloat = 8
    static let defaultScale: CGFloat = 1
    /// 缩放比较容差，避免浮点尾差导致无意义的窗口重绘。
    static let scaleEpsilon: CGFloat = 1e-6
    /// 离散滚轮每格线性缩放步进（相对原始自然尺寸）。
    static let discreteScrollScaleStep: CGFloat = 0.10
    /// 连续像素输入（触控板 / Magic Mouse / 平滑滚动）每点线性缩放系数。
    /// 1 / 400 = 0.0025：滑动 400pt 线性变化 100%；配合平滑滚动默认步长 40px/格，
    /// 单格总变化恰好也是 10%。
    static let preciseScrollScalePerPoint: CGFloat = 0.0025
    static let minOpacity: CGFloat = 0.15
    static let maxOpacity: CGFloat = 1
    static let defaultOpacity: CGFloat = 1
    /// 窗口四周为外侧双层边框与柔和外阴影预留的对称透明边距（点）。
    /// 图片显示尺寸、贴图原点与缩放锚点均以图片本体矩形为准。
    static let shadowInset: CGFloat = 20

    /// 缩放锚点：滚轮缩放时固定一种可测策略。
    enum ScaleAnchor: Equatable, Sendable {
        /// 以窗口中心为锚（实现默认）。
        case windowCenter
        /// 以给定窗口局部点为锚（点坐标，相对当前 frame 左下）。
        case localPoint(CGPoint)
    }

    /// 像素尺寸 → 点尺寸（scale=1 时的自然显示尺寸）。
    static func naturalDisplaySize(
        pixelWidth: Int,
        pixelHeight: Int,
        pointPixelScale: CGFloat
    ) -> CGSize? {
        guard pixelWidth > 0, pixelHeight > 0, pointPixelScale > 0 else { return nil }
        return CGSize(
            width: CGFloat(pixelWidth) / pointPixelScale,
            height: CGFloat(pixelHeight) / pointPixelScale
        )
    }

    /// 等比缩放后的显示尺寸；无效输入返回 nil。
    static func displaySize(
        pixelWidth: Int,
        pixelHeight: Int,
        pointPixelScale: CGFloat,
        scale: CGFloat
    ) -> CGSize? {
        guard let natural = naturalDisplaySize(
            pixelWidth: pixelWidth,
            pixelHeight: pixelHeight,
            pointPixelScale: pointPixelScale
        ) else {
            return nil
        }
        let s = clampedScale(scale)
        return CGSize(width: natural.width * s, height: natural.height * s)
    }

    /// 夹取缩放比例。
    static func clampedScale(_ scale: CGFloat) -> CGFloat {
        guard scale.isFinite else { return defaultScale }
        return min(max(scale, minScale), maxScale)
    }

    /// 夹取透明度。
    static func clampedOpacity(_ opacity: CGFloat) -> CGFloat {
        guard opacity.isFinite else { return defaultOpacity }
        return min(max(opacity, minOpacity), maxOpacity)
    }

    /// 将期望尺寸夹到最小/最大边长，并保持宽高比。
    /// - Returns: 夹取后的尺寸；若宽高比无效则 nil。
    static func clampedDisplaySize(_ size: CGSize) -> CGSize? {
        guard size.width.isFinite, size.height.isFinite,
              size.width > 0, size.height > 0 else {
            return nil
        }
        let aspect = size.width / size.height
        guard aspect.isFinite, aspect > 0 else { return nil }

        var width = size.width
        var height = size.height

        // 先按最大边夹取
        let maxEdge = max(width, height)
        if maxEdge > maxDisplayEdgePoints {
            let factor = maxDisplayEdgePoints / maxEdge
            width *= factor
            height *= factor
        }

        // 再按最小边抬升
        let minEdge = min(width, height)
        if minEdge < minDisplayEdgePoints {
            let factor = minDisplayEdgePoints / minEdge
            width *= factor
            height *= factor
            // 抬升后可能超过最大边，再次压回
            let maxEdge2 = max(width, height)
            if maxEdge2 > maxDisplayEdgePoints {
                let factor2 = maxDisplayEdgePoints / maxEdge2
                width *= factor2
                height *= factor2
            }
        }

        // 数值抖动后按宽高比微调高度
        height = width / aspect
        return CGSize(width: width, height: height)
    }

    /// 将自然显示尺寸缩放到可见区内，保持宽高比。
    /// 参照 capcap `PinLauncher.fittedSize`：**只缩小不放大**（ratio ≤ 1），
    /// 永不把小图强制抬升（这是钉住时"自动放大"的根因）。
    /// - Parameters:
    ///   - naturalSize: 像素尺寸 ÷ pointPixelScale 得到的点尺寸（scale=1 自然显示尺寸）。
    ///   - visibleFrame: 目标屏可见区。
    /// - Returns: 缩放后尺寸；无效输入返回原值（与 capcap 一致，不返回 nil）。
    static func fittedSize(for naturalSize: CGSize, in visibleFrame: CGRect) -> CGSize {
        guard naturalSize.width > 0, naturalSize.height > 0 else { return naturalSize }
        let maxWidth = max(200, visibleFrame.width - 80)
        let maxHeight = max(200, visibleFrame.height - 80)
        let ratio = min(1.0, min(maxWidth / naturalSize.width, maxHeight / naturalSize.height))
        if ratio >= 1.0 { return naturalSize }
        return CGSize(width: floor(naturalSize.width * ratio), height: floor(naturalSize.height * ratio))
    }

    /// 由滚轮事件参数线性计算目标缩放比例。
    /// - 惯性阶段或零位移返回 nil（手停即停）。
    /// - 连续像素输入（触控板 / Magic Mouse / 平滑滚动合成事件）：与 `scrollingDeltaY` 线性成正比。
    /// - 离散刻度输入（普通机械滚轮）：每格固定 ±`discreteScrollScaleStep`，并在跨越 100% 时吸附。
    static func targetScaleAfterScroll(
        currentScale: CGFloat,
        scrollingDeltaY: CGFloat,
        hasPreciseScrollingDeltas: Bool,
        isMomentum: Bool
    ) -> CGFloat? {
        guard !isMomentum,
              currentScale.isFinite, currentScale > 0,
              scrollingDeltaY.isFinite, scrollingDeltaY != 0 else {
            return nil
        }

        let rawNext: CGFloat
        if hasPreciseScrollingDeltas {
            // 保留浮点精度，避免触控板慢滑或平滑滚动微帧被四舍五入吞掉。
            rawNext = currentScale + scrollingDeltaY * preciseScrollScalePerPoint
        } else {
            let direction: CGFloat = scrollingDeltaY > 0 ? 1 : -1
            let stepped = ((currentScale + direction * discreteScrollScaleStep) * 100).rounded() / 100
            // 非整 10% 比例（如超大图初始适应屏幕的 57%）跨过 100% 时精确停在原始尺寸。
            if (currentScale < defaultScale && stepped > defaultScale)
                || (currentScale > defaultScale && stepped < defaultScale) {
                rawNext = defaultScale
            } else {
                rawNext = stepped
            }
        }

        let clamped = clampedScale(rawNext)
        guard abs(clamped - currentScale) >= scaleEpsilon else { return nil }
        return clamped
    }

    /// 由触控板双指捏合增量线性计算目标缩放比例。
    static func targetScaleAfterMagnify(
        currentScale: CGFloat,
        magnification: CGFloat
    ) -> CGFloat? {
        guard currentScale.isFinite, currentScale > 0,
              magnification.isFinite, magnification != 0 else {
            return nil
        }
        let clamped = clampedScale(currentScale + magnification)
        guard abs(clamped - currentScale) >= scaleEpsilon else { return nil }
        return clamped
    }

    /// 由原始自然尺寸与目标绝对比例计算新 frame 与实际生效比例。
    /// 不以当前窗口尺寸递推，避免舍入漂移；受最小/最大边约束时返回实际生效比例，防止状态虚涨或虚降。
    static func frameForScale(
        naturalSize: CGSize,
        currentFrame: CGRect,
        targetScale: CGFloat,
        anchor: ScaleAnchor = .windowCenter
    ) -> (frame: CGRect, scale: CGFloat)? {
        guard naturalSize.width.isFinite, naturalSize.height.isFinite,
              naturalSize.width > 0, naturalSize.height > 0,
              currentFrame.width.isFinite, currentFrame.height.isFinite,
              currentFrame.width > 0, currentFrame.height > 0,
              targetScale.isFinite, targetScale > 0 else {
            return nil
        }
        let aspect = naturalSize.width / naturalSize.height
        guard aspect.isFinite, aspect > 0 else { return nil }

        let clampedTarget = clampedScale(targetScale)
        var width = naturalSize.width * clampedTarget
        var height = naturalSize.height * clampedTarget
        var wasClampedByEdge = false

        let maxEdge = max(width, height)
        if maxEdge > maxDisplayEdgePoints {
            let factor = maxDisplayEdgePoints / maxEdge
            width *= factor
            height *= factor
            wasClampedByEdge = true
        }

        // 本身小于 minDisplayEdgePoints 的极小图允许缩到自身自然尺寸，避免缩小时反向爆大。
        let effectiveMinEdge = min(minDisplayEdgePoints, min(naturalSize.width, naturalSize.height))
        let minEdge = min(width, height)
        if minEdge < effectiveMinEdge {
            let factor = effectiveMinEdge / minEdge
            width *= factor
            height *= factor
            wasClampedByEdge = true
            let maxEdge2 = max(width, height)
            if maxEdge2 > maxDisplayEdgePoints {
                let factor2 = maxDisplayEdgePoints / maxEdge2
                width *= factor2
                height *= factor2
            }
        }

        height = width / aspect
        let size = CGSize(width: width, height: height)
        let effectiveScale = wasClampedByEdge ? clampedScale(width / naturalSize.width) : clampedTarget
        let frame = anchoredFrame(size: size, currentFrame: currentFrame, anchor: anchor)
        return (frame, effectiveScale)
    }

    /// 由当前 frame 与目标缩放倍率计算新 frame（保持宽高比，锚点策略固定）。
    /// `scaleFactor` 为相对当前尺寸的乘数（如 1.1 放大 10%）。
    static func scaledFrame(
        currentFrame: CGRect,
        scaleFactor: CGFloat,
        anchor: ScaleAnchor = .windowCenter
    ) -> CGRect? {
        guard currentFrame.width > 0, currentFrame.height > 0,
              scaleFactor.isFinite, scaleFactor > 0 else {
            return nil
        }
        let proposed = CGSize(
            width: currentFrame.width * scaleFactor,
            height: currentFrame.height * scaleFactor
        )
        guard let clamped = clampedDisplaySize(proposed) else { return nil }
        return anchoredFrame(size: clamped, currentFrame: currentFrame, anchor: anchor)
    }

    private static func anchoredFrame(
        size: CGSize,
        currentFrame: CGRect,
        anchor: ScaleAnchor
    ) -> CGRect {
        let anchorPoint: CGPoint
        switch anchor {
        case .windowCenter:
            anchorPoint = CGPoint(x: currentFrame.midX, y: currentFrame.midY)
        case .localPoint(let local):
            anchorPoint = CGPoint(
                x: currentFrame.minX + local.x,
                y: currentFrame.minY + local.y
            )
        }

        let relX = (anchorPoint.x - currentFrame.minX) / currentFrame.width
        let relY = (anchorPoint.y - currentFrame.minY) / currentFrame.height
        let newOrigin = CGPoint(
            x: anchorPoint.x - size.width * relX,
            y: anchorPoint.y - size.height * relY
        )
        return CGRect(origin: newOrigin, size: size)
    }

    /// 将窗口完整放入 `visibleFrame`；优先保持 `preferredOrigin`，必要时平移。
    static func frameFittingVisibleArea(
        size: CGSize,
        preferredOrigin: CGPoint?,
        visibleFrame: CGRect
    ) -> CGRect? {
        guard let clampedSize = clampedDisplaySize(size),
              visibleFrame.width > 0, visibleFrame.height > 0 else {
            return nil
        }

        // 若可见区域比最小尺寸还小，仍返回夹取尺寸（调用方负责显示）。
        var origin = preferredOrigin ?? CGPoint(
            x: visibleFrame.midX - clampedSize.width / 2,
            y: visibleFrame.midY - clampedSize.height / 2
        )

        let maxX = visibleFrame.maxX - clampedSize.width
        let maxY = visibleFrame.maxY - clampedSize.height
        if maxX >= visibleFrame.minX {
            origin.x = min(max(origin.x, visibleFrame.minX), maxX)
        } else {
            origin.x = visibleFrame.minX
        }
        if maxY >= visibleFrame.minY {
            origin.y = min(max(origin.y, visibleFrame.minY), maxY)
        } else {
            origin.y = visibleFrame.minY
        }

        return CGRect(origin: origin, size: clampedSize)
    }

    /// 由当前显示尺寸反推相对自然尺寸的 scale。
    static func scale(
        displaySize: CGSize,
        pixelWidth: Int,
        pixelHeight: Int,
        pointPixelScale: CGFloat
    ) -> CGFloat? {
        guard let natural = naturalDisplaySize(
            pixelWidth: pixelWidth,
            pixelHeight: pixelHeight,
            pointPixelScale: pointPixelScale
        ), natural.width > 0 else {
            return nil
        }
        return clampedScale(displaySize.width / natural.width)
    }

    /// 由图片本体屏幕矩形外扩得到含透明阴影边距的窗口矩形。
    static func panelFrame(
        forImageFrame imageFrame: CGRect,
        shadowInset: CGFloat = shadowInset
    ) -> CGRect {
        let inset = max(0, shadowInset.isFinite ? shadowInset : 0)
        return imageFrame.insetBy(dx: -inset, dy: -inset)
    }

    /// 由含透明阴影边距的窗口矩形内缩还原图片本体屏幕矩形。
    static func imageFrame(
        forPanelFrame panelFrame: CGRect,
        shadowInset: CGFloat = shadowInset
    ) -> CGRect {
        let inset = max(0, shadowInset.isFinite ? shadowInset : 0)
        return panelFrame.insetBy(dx: inset, dy: inset)
    }
}
