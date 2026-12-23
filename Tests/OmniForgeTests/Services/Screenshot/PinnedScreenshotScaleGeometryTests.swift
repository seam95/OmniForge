import AppKit
import CoreGraphics
import XCTest
@testable import OmniForge

final class PinnedScreenshotScaleGeometryTests: XCTestCase {
    func test_displaySize_preservesAspectRatio() {
        let size = PinnedScreenshotGeometry.displaySize(
            pixelWidth: 200,
            pixelHeight: 100,
            pointPixelScale: 2,
            scale: 1.5
        )
        XCTAssertNotNil(size)
        // natural 100×50 points * 1.5
        XCTAssertEqual(size!.width, 150, accuracy: 0.001)
        XCTAssertEqual(size!.height, 75, accuracy: 0.001)
        XCTAssertEqual(size!.width / size!.height, 2, accuracy: 0.001)
    }

    func test_clampedDisplaySize_enforcesMinMaxEdges() {
        let tiny = PinnedScreenshotGeometry.clampedDisplaySize(CGSize(width: 10, height: 5))
        XCTAssertNotNil(tiny)
        XCTAssertGreaterThanOrEqual(min(tiny!.width, tiny!.height), PinnedScreenshotGeometry.minDisplayEdgePoints - 0.01)
        XCTAssertEqual(tiny!.width / tiny!.height, 2, accuracy: 0.01)

        let huge = PinnedScreenshotGeometry.clampedDisplaySize(CGSize(width: 10_000, height: 5_000))
        XCTAssertNotNil(huge)
        XCTAssertLessThanOrEqual(max(huge!.width, huge!.height), PinnedScreenshotGeometry.maxDisplayEdgePoints + 0.01)
        XCTAssertEqual(huge!.width / huge!.height, 2, accuracy: 0.01)
    }

    func test_invalidInputs_returnNil() {
        XCTAssertNil(PinnedScreenshotGeometry.naturalDisplaySize(pixelWidth: 0, pixelHeight: 10, pointPixelScale: 2))
        XCTAssertNil(PinnedScreenshotGeometry.naturalDisplaySize(pixelWidth: 10, pixelHeight: 10, pointPixelScale: 0))
        XCTAssertNil(PinnedScreenshotGeometry.clampedDisplaySize(CGSize(width: -1, height: 10)))
        XCTAssertNil(PinnedScreenshotGeometry.clampedDisplaySize(.zero))
    }

    func test_scaledFrame_windowCenter_keepsCenter() {
        let frame = CGRect(x: 100, y: 200, width: 200, height: 100)
        let scaled = PinnedScreenshotGeometry.scaledFrame(
            currentFrame: frame,
            scaleFactor: 2,
            anchor: .windowCenter
        )
        XCTAssertNotNil(scaled)
        XCTAssertEqual(scaled!.midX, frame.midX, accuracy: 0.01)
        XCTAssertEqual(scaled!.midY, frame.midY, accuracy: 0.01)
        XCTAssertEqual(scaled!.width / scaled!.height, 2, accuracy: 0.01)
    }

    func test_clampedScale_bounds() {
        XCTAssertEqual(PinnedScreenshotGeometry.clampedScale(0.001), PinnedScreenshotGeometry.minScale)
        XCTAssertEqual(PinnedScreenshotGeometry.clampedScale(100), PinnedScreenshotGeometry.maxScale)
        XCTAssertEqual(PinnedScreenshotGeometry.clampedScale(.nan), PinnedScreenshotGeometry.defaultScale)
    }

    func test_frameFittingVisibleArea_staysInside() {
        let visible = CGRect(x: 0, y: 0, width: 800, height: 600)
        let frame = PinnedScreenshotGeometry.frameFittingVisibleArea(
            size: CGSize(width: 200, height: 100),
            preferredOrigin: CGPoint(x: 900, y: 700),
            visibleFrame: visible
        )
        XCTAssertNotNil(frame)
        XCTAssertTrue(visible.contains(frame!))
    }

    // MARK: - fittedSize（参照 capcap PinLauncher.fittedSize：只缩小不放大）

    func test_fittedSize_smallImageNotUpscaled() {
        // 小图：绝不被放大（钉住"自动放大"的回归）
        let visible = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let small = PinnedScreenshotGeometry.fittedSize(for: CGSize(width: 50, height: 30), in: visible)
        XCTAssertEqual(small.width, 50, accuracy: 0.001)
        XCTAssertEqual(small.height, 30, accuracy: 0.001)
    }

    func test_fittedSize_largeImageShrunkToScreenKeepingAspect() {
        // 大图超出可见区：按宽高比缩小到屏内
        let visible = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let fitted = PinnedScreenshotGeometry.fittedSize(for: CGSize(width: 2880, height: 1800), in: visible)
        // maxW = 1440-80=1360, maxH=900-80=820；ratio=min(1, 1360/2880, 820/1800)=820/1800
        let expectedRatio = min(1.0, min(1360.0 / 2880.0, 820.0 / 1800.0))
        XCTAssertEqual(fitted.width, floor(2880 * expectedRatio), accuracy: 0.001)
        XCTAssertEqual(fitted.height, floor(1800 * expectedRatio), accuracy: 0.001)
        XCTAssertEqual(fitted.width / fitted.height, 2880.0 / 1800.0, accuracy: 0.01)
    }

    func test_fittedSize_exactlyFittingReturnedUnchanged() {
        // 刚好等于可见边界的图：原样返回（ratio==1）
        let visible = CGRect(x: 0, y: 0, width: 1080, height: 800)
        let edge = PinnedScreenshotGeometry.fittedSize(for: CGSize(width: 1000, height: 720), in: visible)
        XCTAssertEqual(edge.width, 1000, accuracy: 0.001)
        XCTAssertEqual(edge.height, 720, accuracy: 0.001)
    }

    func test_fittedSize_invalidInputReturnsOriginal() {
        let visible = CGRect(x: 0, y: 0, width: 1440, height: 900)
        XCTAssertEqual(PinnedScreenshotGeometry.fittedSize(for: .zero, in: visible), .zero)
        let neg = PinnedScreenshotGeometry.fittedSize(for: CGSize(width: -10, height: 10), in: visible)
        XCTAssertEqual(neg.width, -10)
        XCTAssertEqual(neg.height, 10)
    }

    // MARK: - 线性滚轮与捏合缩放

    func test_targetScaleAfterScroll_ignoresMomentumAndZeroDelta() {
        XCTAssertNil(
            PinnedScreenshotGeometry.targetScaleAfterScroll(
                currentScale: 1.0,
                scrollingDeltaY: 12,
                hasPreciseScrollingDeltas: true,
                isMomentum: true
            )
        )
        XCTAssertNil(
            PinnedScreenshotGeometry.targetScaleAfterScroll(
                currentScale: 1.0,
                scrollingDeltaY: 0,
                hasPreciseScrollingDeltas: true,
                isMomentum: false
            )
        )
        XCTAssertNil(
            PinnedScreenshotGeometry.targetScaleAfterScroll(
                currentScale: 1.0,
                scrollingDeltaY: 0,
                hasPreciseScrollingDeltas: false,
                isMomentum: false
            )
        )
    }

    func test_targetScaleAfterScroll_preciseSmoothScrollFramesSumLinearly() {
        // 模拟 SmoothScrollService 默认步长 40px 拆成 16 帧连续像素事件（总和 40pt）
        let frames: [CGFloat] = [7, 6, 5, 4, 3, 3, 2, 2, 2, 1, 1, 1, 1, 1, 1, 0]
        XCTAssertEqual(frames.reduce(0, +), 40, accuracy: 0.0001)

        var scale: CGFloat = 1.0
        for dy in frames {
            if let next = PinnedScreenshotGeometry.targetScaleAfterScroll(
                currentScale: scale,
                scrollingDeltaY: dy,
                hasPreciseScrollingDeltas: true,
                isMomentum: false
            ) {
                scale = next
            }
        }
        // 线性映射：40pt * 0.0025 = +0.10，而非指数连乘 1.08^15 ≈ 3.17
        XCTAssertEqual(scale, 1.10, accuracy: 0.0001)
    }

    func test_targetScaleAfterScroll_preciseReverseIsSymmetric() {
        var scale: CGFloat = 1.0
        for _ in 0..<25 {
            scale = PinnedScreenshotGeometry.targetScaleAfterScroll(
                currentScale: scale,
                scrollingDeltaY: 6,
                hasPreciseScrollingDeltas: true,
                isMomentum: false
            )!
        }
        XCTAssertEqual(scale, 1.375, accuracy: 0.0001)

        for _ in 0..<25 {
            scale = PinnedScreenshotGeometry.targetScaleAfterScroll(
                currentScale: scale,
                scrollingDeltaY: -6,
                hasPreciseScrollingDeltas: true,
                isMomentum: false
            )!
        }
        XCTAssertEqual(scale, 1.0, accuracy: 0.0001)
    }

    func test_targetScaleAfterScroll_discreteWheelUsesFixedLinearStep() {
        var scale: CGFloat = 1.0
        // 即使系统把单格 scrollingDeltaY 放大到 30，仍只步进固定 ±10%
        scale = PinnedScreenshotGeometry.targetScaleAfterScroll(
            currentScale: scale,
            scrollingDeltaY: 30,
            hasPreciseScrollingDeltas: false,
            isMomentum: false
        )!
        XCTAssertEqual(scale, 1.10, accuracy: 0.0001)

        scale = PinnedScreenshotGeometry.targetScaleAfterScroll(
            currentScale: scale,
            scrollingDeltaY: 10,
            hasPreciseScrollingDeltas: false,
            isMomentum: false
        )!
        scale = PinnedScreenshotGeometry.targetScaleAfterScroll(
            currentScale: scale,
            scrollingDeltaY: 10,
            hasPreciseScrollingDeltas: false,
            isMomentum: false
        )!
        XCTAssertEqual(scale, 1.30, accuracy: 0.0001)

        for _ in 0..<3 {
            scale = PinnedScreenshotGeometry.targetScaleAfterScroll(
                currentScale: scale,
                scrollingDeltaY: -10,
                hasPreciseScrollingDeltas: false,
                isMomentum: false
            )!
        }
        XCTAssertEqual(scale, 1.0, accuracy: 0.0001)
    }

    func test_targetScaleAfterScroll_discreteWheelSnapsToActualSizeWhenCrossing() {
        let up = PinnedScreenshotGeometry.targetScaleAfterScroll(
            currentScale: 0.97,
            scrollingDeltaY: 10,
            hasPreciseScrollingDeltas: false,
            isMomentum: false
        )
        XCTAssertEqual(up!, 1.0, accuracy: 0.0001)

        let down = PinnedScreenshotGeometry.targetScaleAfterScroll(
            currentScale: 1.04,
            scrollingDeltaY: -10,
            hasPreciseScrollingDeltas: false,
            isMomentum: false
        )
        XCTAssertEqual(down!, 1.0, accuracy: 0.0001)
    }

    func test_targetScaleAfterScroll_clampsBoundsAndNoOpsAtEdge() {
        XCTAssertNil(
            PinnedScreenshotGeometry.targetScaleAfterScroll(
                currentScale: PinnedScreenshotGeometry.maxScale,
                scrollingDeltaY: 10,
                hasPreciseScrollingDeltas: false,
                isMomentum: false
            )
        )
        XCTAssertNil(
            PinnedScreenshotGeometry.targetScaleAfterScroll(
                currentScale: PinnedScreenshotGeometry.minScale,
                scrollingDeltaY: -10,
                hasPreciseScrollingDeltas: true,
                isMomentum: false
            )
        )
    }

    func test_targetScaleAfterMagnify_linearDeltaAndBounds() {
        let up = PinnedScreenshotGeometry.targetScaleAfterMagnify(currentScale: 1.0, magnification: 0.25)
        XCTAssertEqual(up!, 1.25, accuracy: 0.0001)

        let down = PinnedScreenshotGeometry.targetScaleAfterMagnify(currentScale: 1.25, magnification: -0.25)
        XCTAssertEqual(down!, 1.0, accuracy: 0.0001)

        XCTAssertNil(PinnedScreenshotGeometry.targetScaleAfterMagnify(currentScale: 1.0, magnification: 0))
        XCTAssertNil(
            PinnedScreenshotGeometry.targetScaleAfterMagnify(
                currentScale: PinnedScreenshotGeometry.maxScale,
                magnification: 0.5
            )
        )
    }

    // MARK: - frameForScale（基于原始自然尺寸，零漂移且同步边长约束）

    func test_frameForScale_usesNaturalSizeAndAvoidsDrift() {
        let natural = CGSize(width: 200, height: 100)
        var frame = CGRect(x: 100, y: 100, width: 200, height: 100)
        let center = CGPoint(x: frame.midX, y: frame.midY)

        for target in [1.3, 1.7, 0.6, 2.2, 1.0] as [CGFloat] {
            // 模拟窗口像素取整引入的尺寸误差（保持中心点不变，只改变宽高）
            frame.size.width += 0.4
            frame.origin.x -= 0.2
            let result = PinnedScreenshotGeometry.frameForScale(
                naturalSize: natural,
                currentFrame: frame,
                targetScale: target,
                anchor: .windowCenter
            )
            XCTAssertNotNil(result)
            frame = result!.frame
            XCTAssertEqual(result!.scale, target, accuracy: 0.0001)
            XCTAssertEqual(frame.width, natural.width * target, accuracy: 0.001)
            XCTAssertEqual(frame.height, natural.height * target, accuracy: 0.001)
            XCTAssertEqual(frame.midX, center.x, accuracy: 0.01)
            XCTAssertEqual(frame.midY, center.y, accuracy: 0.01)
        }
    }

    func test_frameForScale_tinyImageDoesNotJumpUpWhenZooming() {
        let natural = CGSize(width: 20, height: 10)
        let current = CGRect(x: 100, y: 100, width: 20, height: 10)

        let shrunk = PinnedScreenshotGeometry.frameForScale(
            naturalSize: natural,
            currentFrame: current,
            targetScale: 0.8
        )
        XCTAssertNotNil(shrunk)
        XCTAssertEqual(shrunk!.frame.width, 20, accuracy: 0.001)
        XCTAssertEqual(shrunk!.frame.height, 10, accuracy: 0.001)
        XCTAssertEqual(shrunk!.scale, 1.0, accuracy: 0.0001)

        let enlarged = PinnedScreenshotGeometry.frameForScale(
            naturalSize: natural,
            currentFrame: current,
            targetScale: 1.2
        )
        XCTAssertNotNil(enlarged)
        XCTAssertEqual(enlarged!.frame.width, 24, accuracy: 0.001)
        XCTAssertEqual(enlarged!.frame.height, 12, accuracy: 0.001)
        XCTAssertEqual(enlarged!.scale, 1.2, accuracy: 0.0001)
    }

    func test_frameForScale_largeImageReturnsEffectiveScaleWithoutDeadZone() {
        let natural = CGSize(width: 1200, height: 800)
        let current = CGRect(x: 0, y: 0, width: 1200, height: 800)
        let result = PinnedScreenshotGeometry.frameForScale(
            naturalSize: natural,
            currentFrame: current,
            targetScale: 3.0
        )
        XCTAssertNotNil(result)
        XCTAssertEqual(result!.frame.width, PinnedScreenshotGeometry.maxDisplayEdgePoints, accuracy: 0.01)
        XCTAssertEqual(result!.frame.height, 1600, accuracy: 0.01)
        XCTAssertEqual(result!.scale, 2.0, accuracy: 0.0001)
    }

    // MARK: - 控制器集成回归

    @MainActor
    func test_controller_applyScale_resetScale_andIndicator() throws {
        let controller = try makeController(pixelWidth: 400, pixelHeight: 200, pointPixelScale: 2)
        defer { controller.close() }
        try controller.present(preferredScreenFrame: CGRect(x: 0, y: 0, width: 1440, height: 900))

        XCTAssertEqual(controller.handle.scale, 1.0, accuracy: 0.0001)
        XCTAssertNil(controller.scaleIndicatorTextForTesting)

        let initialMenu = try XCTUnwrap(controller.buildContextMenuForTesting())
        let initialActual = try XCTUnwrap(initialMenu.items.first { $0.title == Strings.en.screenshotPinMenuActualSize })
        XCTAssertFalse(initialActual.isEnabled)

        XCTAssertTrue(controller.applyScale(to: 1.5))
        XCTAssertEqual(controller.handle.scale, 1.5, accuracy: 0.0001)
        XCTAssertEqual(controller.scaleIndicatorTextForTesting, "150%")
        XCTAssertEqual(controller.panelHasShadowForTesting, false)
        XCTAssertEqual(controller.imageFrameForTesting!.width, 300, accuracy: 0.5)
        XCTAssertEqual(controller.imageFrameForTesting!.height, 150, accuracy: 0.5)
        XCTAssertEqual(
            controller.panelFrameForTesting!.width,
            300 + PinnedScreenshotGeometry.shadowInset * 2,
            accuracy: 0.5
        )
        XCTAssertEqual(
            controller.panelFrameForTesting!.height,
            150 + PinnedScreenshotGeometry.shadowInset * 2,
            accuracy: 0.5
        )

        let zoomedMenu = try XCTUnwrap(controller.buildContextMenuForTesting())
        let zoomedActual = try XCTUnwrap(zoomedMenu.items.first { $0.title == Strings.en.screenshotPinMenuActualSize })
        XCTAssertTrue(zoomedActual.isEnabled)

        XCTAssertTrue(controller.resetScale())
        XCTAssertEqual(controller.handle.scale, 1.0, accuracy: 0.0001)
        XCTAssertEqual(controller.scaleIndicatorTextForTesting, "100%")
        XCTAssertEqual(controller.imageFrameForTesting!.width, 200, accuracy: 0.5)
        XCTAssertEqual(
            controller.panelFrameForTesting!.width,
            200 + PinnedScreenshotGeometry.shadowInset * 2,
            accuracy: 0.5
        )
    }

    @MainActor
    func test_controller_largeImageStopsAtMaxEdgeWithoutScaleOvershoot() throws {
        let controller = try makeController(pixelWidth: 2400, pixelHeight: 1600, pointPixelScale: 2)
        defer { controller.close() }
        try controller.present(preferredScreenFrame: CGRect(x: 0, y: 0, width: 1440, height: 900))

        XCTAssertTrue(controller.applyScale(to: 3.0))
        XCTAssertEqual(controller.handle.scale, 2.0, accuracy: 0.001)
        XCTAssertEqual(controller.imageFrameForTesting!.width, PinnedScreenshotGeometry.maxDisplayEdgePoints, accuracy: 1.0)
        XCTAssertEqual(
            controller.panelFrameForTesting!.width,
            PinnedScreenshotGeometry.maxDisplayEdgePoints + PinnedScreenshotGeometry.shadowInset * 2,
            accuracy: 1.0
        )

        // 已触达最大边长后继续放大应 no-op，不让 scale 虚涨
        XCTAssertFalse(controller.applyScale(to: 4.0))
        XCTAssertEqual(controller.handle.scale, 2.0, accuracy: 0.001)
    }

    func test_shadowInsetFrameConversion_isSymmetricAndReversible() {
        let imageFrame = CGRect(x: 120, y: 240, width: 320, height: 180)
        let panelFrame = PinnedScreenshotGeometry.panelFrame(forImageFrame: imageFrame)
        let inset = PinnedScreenshotGeometry.shadowInset

        XCTAssertEqual(panelFrame.minX, imageFrame.minX - inset, accuracy: 0.001)
        XCTAssertEqual(panelFrame.minY, imageFrame.minY - inset, accuracy: 0.001)
        XCTAssertEqual(panelFrame.width, imageFrame.width + inset * 2, accuracy: 0.001)
        XCTAssertEqual(panelFrame.height, imageFrame.height + inset * 2, accuracy: 0.001)
        XCTAssertEqual(panelFrame.midX, imageFrame.midX, accuracy: 0.001)
        XCTAssertEqual(panelFrame.midY, imageFrame.midY, accuracy: 0.001)
        XCTAssertEqual(PinnedScreenshotGeometry.imageFrame(forPanelFrame: panelFrame), imageFrame)
    }

    @MainActor
    func test_controller_preferredOriginAlignsImageFrame_andOpacityDoesNotDimContentView() throws {
        let controller = try makeController(pixelWidth: 200, pixelHeight: 120, pointPixelScale: 2)
        defer { controller.close() }
        let visible = NSScreen.main?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        let targetOrigin = NSPoint(x: visible.minX + 120, y: visible.minY + 140)

        try controller.present(preferredScreenFrame: visible, preferredOrigin: targetOrigin)
        XCTAssertEqual(controller.imageFrameForTesting!.origin.x, targetOrigin.x, accuracy: 0.5)
        XCTAssertEqual(controller.imageFrameForTesting!.origin.y, targetOrigin.y, accuracy: 0.5)
        XCTAssertEqual(
            controller.panelFrameForTesting!.origin.x,
            targetOrigin.x - PinnedScreenshotGeometry.shadowInset,
            accuracy: 0.5
        )
        XCTAssertEqual(
            controller.panelFrameForTesting!.origin.y,
            targetOrigin.y - PinnedScreenshotGeometry.shadowInset,
            accuracy: 0.5
        )

        controller.setOpacity(0.25)
        XCTAssertEqual(controller.contentAlphaForTesting!, 1.0, accuracy: 0.001)
        XCTAssertEqual(controller.imageOpacityForTesting!, 0.25, accuracy: 0.001)
    }

    @MainActor
    func test_controller_lockedRejectsScaleAndDisablesActualSizeMenuItem() throws {
        let controller = try makeController(pixelWidth: 400, pixelHeight: 200, pointPixelScale: 2)
        defer { controller.close() }
        try controller.present(preferredScreenFrame: CGRect(x: 0, y: 0, width: 1440, height: 900))
        XCTAssertTrue(controller.applyScale(to: 1.5))

        controller.setLocked(true)
        XCTAssertFalse(controller.applyScale(to: 2.0))
        XCTAssertFalse(controller.resetScale())
        XCTAssertEqual(controller.handle.scale, 1.5, accuracy: 0.0001)

        let menu = try XCTUnwrap(controller.buildContextMenuForTesting())
        let actualItem = try XCTUnwrap(menu.items.first { $0.title == Strings.en.screenshotPinMenuActualSize })
        XCTAssertFalse(actualItem.isEnabled)
    }

    @MainActor
    private func makeController(
        pixelWidth: Int,
        pixelHeight: Int,
        pointPixelScale: CGFloat
    ) throws -> PinnedScreenshotWindowController {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: pixelWidth,
            height: pixelHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ), let image = ctx.makeImage() else {
            struct ImageError: Error {}
            throw ImageError()
        }
        return PinnedScreenshotWindowController(
            id: UUID(),
            image: image,
            pointPixelScale: pointPixelScale,
            baseResult: nil,
            pipeline: ScreenshotResultPipeline(),
            onClose: { _ in }
        )
    }
}
