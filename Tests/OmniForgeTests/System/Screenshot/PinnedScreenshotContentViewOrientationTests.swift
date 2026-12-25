import AppKit
import CoreGraphics
import XCTest
@testable import OmniForge

/// 钉图显示方向回归：禁止对正确 CGImage 再做 Y 翻转。
@MainActor
final class PinnedScreenshotContentViewOrientationTests: XCTestCase {
    func test_draw_preservesTopRedBottomBlueOrientation() throws {
        let source = try makeTopRedBottomBlueImage(width: 16, height: 16)
        let view = PinnedScreenshotContentView(frame: NSRect(x: 0, y: 0, width: 32, height: 32))
        view.image = source

        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
            return XCTFail("bitmapImageRepForCachingDisplay failed")
        }
        view.cacheDisplay(in: view.bounds, to: rep)

        // NSBitmapImageRep：(0,0) 在左上。按位图高度比例采样（避开 1pt 边框），
        // 无论 1x（CI 虚拟屏）还是 2x Retina 都能稳定命中上半/下半色带。
        let topY = Int(rep.pixelsHigh) / 4
        let bottomY = Int(rep.pixelsHigh) * 3 / 4
        let midX = Int(rep.pixelsWide) / 2

        let top = sample(rep, x: midX, y: topY)
        let bottom = sample(rep, x: midX, y: bottomY)

        // 缩放/插值会混入邻行；断言主通道明显占优即可。
        XCTAssertGreaterThan(top.r, top.b + 80, "顶边应偏红，got \(top)")
        XCTAssertGreaterThan(bottom.b, bottom.r + 80, "底边应偏蓝，got \(bottom)")
    }

    func test_drawWithShadowInset_rendersShadowAndContrastBorderWithoutDimmingInsideTransparentImage() throws {
        let inset = PinnedScreenshotGeometry.shadowInset
        let imageSize: CGFloat = 80
        let total = imageSize + inset * 2
        let whiteImage = try makeSolidImage(width: 80, height: 80, r: 255, g: 255, b: 255, a: 255)

        // 默认不透明时：图底外侧存在明显柔和外阴影，且透明外缘无裁切硬边。
        let opaqueView = PinnedScreenshotContentView(frame: NSRect(x: 0, y: 0, width: total, height: total))
        opaqueView.image = whiteImage
        opaqueView.shadowInset = inset
        opaqueView.imageOpacity = 1.0
        let opaqueRep = try render(opaqueView)
        let opaqueScale = CGFloat(opaqueRep.pixelsWide) / total
        let oPx: (CGFloat) -> Int = { self.pixelIndex($0, scale: opaqueScale, limit: opaqueRep.pixelsWide) }
        let bottomShadow = sample(opaqueRep, x: oPx(total / 2), y: oPx(imageSize + inset + 6))
        XCTAssertGreaterThan(bottomShadow.a, 20, "默认不透明时图底外侧应有清晰柔和外阴影，got \(bottomShadow)")
        XCTAssertLessThan(bottomShadow.r, 40, "外阴影应为暗色，got \(bottomShadow)")
        let outerEdge = sample(opaqueRep, x: oPx(2), y: oPx(2))
        XCTAssertLessThan(outerEdge.a, 5, "透明边距外缘应无明显裁切残留，got \(outerEdge)")

        // 低透明度时：图片内部不透出阴影底色块，双层边框仍保持高对比。
        let view = PinnedScreenshotContentView(frame: NSRect(x: 0, y: 0, width: total, height: total))
        view.image = whiteImage
        view.shadowInset = inset
        view.imageOpacity = 0.25

        let rep = try render(view)
        let scale = CGFloat(rep.pixelsWide) / total
        let toPx: (CGFloat) -> Int = { self.pixelIndex($0, scale: scale, limit: rep.pixelsWide) }

        // getPixel 返回 premultiplied RGBA，校验内部为纯白且保持 ~25% 透明。
        let center = sample(rep, x: toPx(total / 2), y: toPx(total / 2))
        XCTAssertGreaterThan(center.a, 45, "半透明图片内部应保留可见透明度，got \(center)")
        XCTAssertLessThan(center.a, 90, "半透明图片内部不应被阴影底色垫实，got \(center)")
        XCTAssertGreaterThan(unpremultipliedChannel(center.r, alpha: center.a), 230, "纯白半透明图片内部应保持亮白而非灰黑，got \(center)")

        // 双层外框：紧贴左边缘外侧 0.5pt 偏亮，外层 1.5pt 偏暗。
        let midY = toPx(total / 2)
        let innerBorder = sample(rep, x: toPx(inset - 0.5), y: midY)
        let outerBorder = sample(rep, x: toPx(inset - 1.5), y: midY)
        XCTAssertGreaterThan(innerBorder.a, 150, "低透明度时内层白框仍需保持清晰，got \(innerBorder)")
        XCTAssertGreaterThan(unpremultipliedChannel(innerBorder.r, alpha: innerBorder.a), 210, "内层描边应偏亮，got \(innerBorder)")
        XCTAssertGreaterThan(outerBorder.a, 40, "低透明度时外层暗框仍需可见，got \(outerBorder)")
        XCTAssertLessThan(unpremultipliedChannel(outerBorder.r, alpha: outerBorder.a), 120, "外层描边应偏暗，got \(outerBorder)")
    }

    func test_drawWithShadowInset_distinguishesSelectedLockedAndClickThroughStates() throws {
        let inset = PinnedScreenshotGeometry.shadowInset
        let imageSize: CGFloat = 80
        let total = imageSize + inset * 2
        let source = try makeTopRedBottomBlueImage(width: 80, height: 80)

        func makeView(selected: Bool = false, locked: Bool = false, clickThrough: Bool = false) -> PinnedScreenshotContentView {
            let v = PinnedScreenshotContentView(frame: NSRect(x: 0, y: 0, width: total, height: total))
            v.image = source
            v.shadowInset = inset
            v.isSelected = selected
            v.isLocked = locked
            v.isClickThrough = clickThrough
            return v
        }

        let defaultRep = try render(makeView())
        let selectedRep = try render(makeView(selected: true))
        let lockedRep = try render(makeView(locked: true))
        let throughRep = try render(makeView(clickThrough: true))
        let scale = CGFloat(defaultRep.pixelsWide) / total
        let toPx: (CGFloat) -> Int = { self.pixelIndex($0, scale: scale, limit: defaultRep.pixelsWide) }
        let borderX = toPx(inset - 2.0)

        // 沿左边外框多点采样，校验虚线状态存在明显亮暗/透明间隙。
        let ySamples = stride(from: inset + 6, through: inset + imageSize - 6, by: 2).map(toPx)
        let defaultPx = ySamples.map { sample(defaultRep, x: borderX, y: $0) }
        let selectedPx = ySamples.map { sample(selectedRep, x: borderX, y: $0) }
        let lockedPx = ySamples.map { sample(lockedRep, x: borderX, y: $0) }
        let throughPx = ySamples.map { sample(throughRep, x: borderX, y: $0) }

        XCTAssertNotEqual(defaultPx.first?.a, selectedPx.first?.a, "选中态与默认态外框应不同")
        let lockedMid = sample(lockedRep, x: borderX, y: toPx(total / 2))
        XCTAssertGreaterThan(lockedMid.r, lockedMid.b + 80, "锁定态边框应偏橙，got \(lockedMid)")
        let selectedMid = sample(selectedRep, x: borderX, y: toPx(total / 2))
        XCTAssertGreaterThan(selectedMid.a, 180, "选中态外框应高不透明强调色，got \(selectedMid)")
        XCTAssertGreaterThan(max(selectedMid.b, selectedMid.r), 80, "选中态外框应呈现强调色，got \(selectedMid)")

        // 穿透态虚线：沿边应同时存在高 alpha 线段与低 alpha 缺口。
        let highCount = throughPx.filter { $0.a > 120 }.count
        let lowCount = throughPx.filter { $0.a < 70 }.count
        XCTAssertGreaterThan(highCount, 3, "穿透态虚线应包含可见线段")
        XCTAssertGreaterThan(lowCount, 3, "穿透态虚线应包含明显缺口")

        // 图片本体上下方向依然正确。
        let topInside = sample(defaultRep, x: toPx(total / 2), y: toPx(inset + imageSize / 4))
        let bottomInside = sample(defaultRep, x: toPx(total / 2), y: toPx(inset + imageSize * 3 / 4))
        XCTAssertGreaterThan(topInside.r, topInside.b + 100)
        XCTAssertGreaterThan(bottomInside.b, bottomInside.r + 100)
    }

    func test_hitTest_ignoresPureShadowMargin_andAcceptsImageAndBorder() {
        let inset = PinnedScreenshotGeometry.shadowInset
        let view = PinnedScreenshotContentView(frame: NSRect(x: 0, y: 0, width: 120, height: 120))
        view.shadowInset = inset

        XCTAssertNil(view.hitTest(NSPoint(x: 4, y: 4)), "纯透明阴影角不应拦截点击")
        XCTAssertNil(view.hitTest(NSPoint(x: 60, y: 10)), "阴影外缘不应拦截点击")
        XCTAssertNotNil(view.hitTest(NSPoint(x: 60, y: 60)), "图片中心应命中")
        XCTAssertNotNil(view.hitTest(NSPoint(x: inset - 2, y: 60)), "紧贴外框处应命中")
    }

    func test_drawWithShadowInset_at1xBackingScale_samplesContrastBordersAccurately() throws {
        let inset = PinnedScreenshotGeometry.shadowInset
        let imageSize: CGFloat = 80
        let total = imageSize + inset * 2
        let whiteImage = try makeSolidImage(width: 80, height: 80, r: 255, g: 255, b: 255, a: 255)

        let view = PinnedScreenshotContentView(frame: NSRect(x: 0, y: 0, width: total, height: total))
        view.image = whiteImage
        view.shadowInset = inset
        view.imageOpacity = 0.25

        let rep = try render(view, backingScale: 1)
        let scale = CGFloat(rep.pixelsWide) / total
        XCTAssertEqual(scale, 1, accuracy: 0.001, "应以 1x 离屏像素尺度渲染")
        let toPx: (CGFloat) -> Int = { self.pixelIndex($0, scale: scale, limit: rep.pixelsWide) }

        let center = sample(rep, x: toPx(total / 2), y: toPx(total / 2))
        XCTAssertGreaterThan(center.a, 45, "半透明图片内部应保留可见透明度，got \(center)")
        XCTAssertLessThan(center.a, 90, "半透明图片内部不应被阴影底色垫实，got \(center)")
        XCTAssertGreaterThan(unpremultipliedChannel(center.r, alpha: center.a), 230, "纯白半透明图片内部应保持亮白而非灰黑，got \(center)")

        let midY = toPx(total / 2)
        let innerBorder = sample(rep, x: toPx(inset - 0.5), y: midY)
        let outerBorder = sample(rep, x: toPx(inset - 1.5), y: midY)
        XCTAssertGreaterThan(innerBorder.a, 150, "1x 下内层白框仍需保持清晰，got \(innerBorder)")
        XCTAssertGreaterThan(unpremultipliedChannel(innerBorder.r, alpha: innerBorder.a), 210, "1x 下内层描边应偏亮，got \(innerBorder)")
        XCTAssertGreaterThan(outerBorder.a, 40, "1x 下外层暗框仍需可见，got \(outerBorder)")
        XCTAssertLessThan(unpremultipliedChannel(outerBorder.r, alpha: outerBorder.a), 120, "1x 下外层描边应偏暗，got \(outerBorder)")
    }

    // MARK: - Helpers

    private func render(_ view: NSView) throws -> NSBitmapImageRep {
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
            struct RenderError: Error {}
            throw RenderError()
        }
        view.cacheDisplay(in: view.bounds, to: rep)
        return rep
    }

    private func render(_ view: NSView, backingScale: CGFloat) throws -> NSBitmapImageRep {
        let pixelsWide = max(1, Int((view.bounds.width * backingScale).rounded()))
        let pixelsHigh = max(1, Int((view.bounds.height * backingScale).rounded()))
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: pixelsWide,
            pixelsHigh: pixelsHigh,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else {
            struct RenderError: Error {}
            throw RenderError()
        }
        rep.size = view.bounds.size
        view.cacheDisplay(in: view.bounds, to: rep)
        return rep
    }

    private func pixelIndex(_ point: CGFloat, scale: CGFloat, limit: Int) -> Int {
        min(max(0, Int(floor(point * scale))), limit - 1)
    }

    private func makeSolidImage(
        width: Int,
        height: Int,
        r: UInt8,
        g: UInt8,
        b: UInt8,
        a: UInt8
    ) throws -> CGImage {
        let bytesPerRow = width * 4
        var data = [UInt8](repeating: 0, count: bytesPerRow * height)
        for i in stride(from: 0, to: data.count, by: 4) {
            data[i] = r; data[i + 1] = g; data[i + 2] = b; data[i + 3] = a
        }
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: &data,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ), let image = ctx.makeImage() else {
            struct E: Error {}
            throw E()
        }
        return image
    }

    private func unpremultipliedChannel(_ value: Int, alpha: Int) -> Int {
        guard alpha > 0 else { return 0 }
        return min(255, (value * 255) / alpha)
    }

    private func sample(_ rep: NSBitmapImageRep, x: Int, y: Int) -> (r: Int, g: Int, b: Int, a: Int) {
        var pixel = [Int](repeating: 0, count: 4)
        rep.getPixel(&pixel, atX: x, y: y)
        return (pixel[0], pixel[1], pixel[2], pixel[3])
    }

    /// 直接写 bitmap：上半红、下半蓝（y = 0 在顶边），避免单行在 1x 缩放下被边框覆盖。
    private func makeTopRedBottomBlueImage(width: Int, height: Int) throws -> CGImage {
        let bytesPerRow = width * 4
        var data = [UInt8](repeating: 0, count: bytesPerRow * height)
        for y in 0..<height {
            for x in 0..<width {
                let i = y * bytesPerRow + x * 4
                if y < height / 2 {
                    data[i] = 255; data[i + 1] = 0; data[i + 2] = 0; data[i + 3] = 255
                } else {
                    data[i] = 0; data[i + 1] = 0; data[i + 2] = 255; data[i + 3] = 255
                }
            }
        }
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: &data,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ), let image = ctx.makeImage() else {
            struct E: Error {}
            throw E()
        }
        return image
    }
}
