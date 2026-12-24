import AppKit
import CoreGraphics
import XCTest
@testable import OmniForge

/// 长截图引擎（机制对齐重写版）决策流测试。
/// 行为规格：docs/active/2026-09-08-长截图引擎对齐/SPEC.md。
@MainActor
final class ScrollCaptureCoreTests: XCTestCase {

    // MARK: - 会话生命周期

    func test_startSession_settlesFirstFrame_andEmitsPreview() async {
        // 每次返回同内容新实例：TIFF 字节级相等 → 首帧立即 settle。
        let capture: ScrollCapturer.RegionCapture = { _, _ in
            Self.makeSolidCGImage(width: 40, height: 40, color: .red)
        }

        let capturer = ScrollCapturer(
            captureRect: CGRect(x: 0, y: 0, width: 40, height: 40),
            scaleFactor: 1,
            capture: capture
        )
        let previewArrived = expectation(description: "preview-emitted")
        capturer.onPreviewUpdated = { _ in previewArrived.fulfill() }

        await capturer.startSession()

        XCTAssertTrue(capturer.isActive)
        XCTAssertEqual(capturer.stripCount, 1, "首帧算第一条内容")
        XCTAssertEqual(capturer.stitchedPixelSize, CGSize(width: 40, height: 40))
        await fulfillment(of: [previewArrived], timeout: 5)
        capturer.cancelSession()
    }

    func test_startSession_firstFrameFailure_deliversNil() async {
        let capture: ScrollCapturer.RegionCapture = { _, _ in nil }

        let capturer = ScrollCapturer(
            captureRect: CGRect(x: 0, y: 0, width: 40, height: 40),
            scaleFactor: 1,
            capture: capture
        )
        let done = expectation(description: "session-done")
        capturer.onSessionDone = { image in
            XCTAssertNil(image)
            done.fulfill()
        }

        await capturer.startSession()
        XCTAssertFalse(capturer.isActive)
        await fulfillment(of: [done], timeout: 5)
    }

    func test_cancelSession_neverDeliversImage() async {
        let capture: ScrollCapturer.RegionCapture = { _, _ in
            Self.makeSolidCGImage(width: 40, height: 40, color: .red)
        }
        let capturer = ScrollCapturer(
            captureRect: CGRect(x: 0, y: 0, width: 40, height: 40),
            scaleFactor: 1,
            capture: capture
        )
        capturer.onSessionDone = { _ in
            XCTFail("取消路径不得交付任何图像")
        }

        await capturer.startSession()
        capturer.cancelSession()
        XCTAssertFalse(capturer.isActive)
        // 取消后 settle 轮询立即退出，不得再拼入内容。
        await capturer.processSettledFrame()
    }

    func test_stopSession_deliversImageWithPointSize() async {
        let capture: ScrollCapturer.RegionCapture = { _, _ in
            Self.makeSolidCGImage(width: 40, height: 80, color: .red)
        }
        let capturer = ScrollCapturer(
            captureRect: CGRect(x: 0, y: 0, width: 40, height: 80),
            scaleFactor: 2,
            capture: capture
        )
        await capturer.startSession()

        var delivered: NSImage?
        let done = expectation(description: "session-done")
        capturer.onSessionDone = { image in
            delivered = image
            done.fulfill()
        }
        capturer.stopSession()
        await fulfillment(of: [done], timeout: 5)

        // 像素 40×80 ÷ backingScale 2 → point 20×40。
        XCTAssertEqual(delivered?.size.width ?? 0, 20, accuracy: 0.5)
        XCTAssertEqual(delivered?.size.height ?? 0, 40, accuracy: 0.5)
    }

    // MARK: - 位移规则（minShift 累积 + 遮缝 -1 + 负偏移丢弃）

    func test_immediateFrame_accumulatesBelowMinShift_thenMergesWithSeamBias() async {
        // 帧高 100 → minShift = 10。第一次 offset 8（不足，不拼也不更新基线），
        // 第二次 offset 50 → 拼入 safeOffset 49，总高 100 + 49 = 149。
        let offsets: [CGFloat] = [8, 50]
        let alignment = Self.makeScriptedAlignment(offsets)

        let counter = CallCounter()
        let capture: ScrollCapturer.RegionCapture = { _, _ in
            // 阶段 1-2：首帧 settle（红红）；之后立即帧给不同内容色。
            let stage = counter.next()
            if stage < 3 {
                return Self.makeSolidCGImage(width: 40, height: 100, color: .red)
            }
            return stage == 3
                ? Self.makeSolidCGImage(width: 40, height: 100, color: .blue)
                : Self.makeSolidCGImage(width: 40, height: 100, color: .green)
        }

        let capturer = ScrollCapturer(
            captureRect: CGRect(x: 0, y: 0, width: 40, height: 100),
            scaleFactor: 1,
            capture: capture,
            alignment: alignment
        )
        await capturer.startSession()
        XCTAssertEqual(capturer.stripCount, 1)

        // offset 8 < minShift 10：丢弃且基线不前移（位移累积）。
        await capturer.processImmediateFrame()
        XCTAssertEqual(capturer.stripCount, 1, "低于门槛的位移不得拼接")

        // offset 50：拼入，遮缝 1px → 新增 49 行。
        await capturer.processImmediateFrame()
        XCTAssertEqual(capturer.stripCount, 2)

        var delivered: NSImage?
        let done = expectation(description: "session-done")
        capturer.onSessionDone = { image in
            delivered = image
            done.fulfill()
        }
        capturer.stopSession()
        await fulfillment(of: [done], timeout: 5)
        XCTAssertEqual(delivered?.size.height ?? 0, 149, accuracy: 1.0, "100 + (50-1) 遮缝")
    }

    func test_negativeShift_dropsFrameWithoutTrimming() async {
        // 向上滚动：基线前移、帧丢弃，拼接结果不受影响（无回裁）。
        let alignment = Self.makeScriptedAlignment([-30])

        let counter = CallCounter()
        let capture: ScrollCapturer.RegionCapture = { _, _ in
            let stage = counter.next()
            return stage < 3
                ? Self.makeSolidCGImage(width: 40, height: 100, color: .red)
                : Self.makeSolidCGImage(width: 40, height: 100, color: .blue)
        }

        let capturer = ScrollCapturer(
            captureRect: CGRect(x: 0, y: 0, width: 40, height: 100),
            scaleFactor: 1,
            capture: capture,
            alignment: alignment
        )
        await capturer.startSession()
        await capturer.processImmediateFrame()
        XCTAssertEqual(capturer.stripCount, 1, "负偏移只丢帧，不回裁")
        XCTAssertEqual(capturer.stitchedPixelSize.height, 100)

        capturer.cancelSession()
    }

    // MARK: - settle 路径与零位移自动停止

    func test_settledFrame_autoStopsAfterConsecutiveZeroShifts() async {
        // 一次成功滚动后连续 6 次配准失败 → 自动停止并交付。
        let offsets: [CGFloat] = [60, 0, 0, 0, 0, 0, 0]
        let alignment = Self.makeScriptedAlignment(offsets)

        let counter = CallCounter()
        let capture: ScrollCapturer.RegionCapture = { _, _ in
            // 阶段 1-2：红（首帧 settle）。阶段 3-4：蓝（第一次 settled 比较的两帧）。
            // 之后全部绿（后续 settle 两帧相等）。
            let stage = counter.next()
            if stage < 3 { return Self.makeSolidCGImage(width: 40, height: 100, color: .red) }
            if stage < 5 { return Self.makeSolidCGImage(width: 40, height: 100, color: .blue) }
            return Self.makeSolidCGImage(width: 40, height: 100, color: .green)
        }

        let capturer = ScrollCapturer(
            captureRect: CGRect(x: 0, y: 0, width: 40, height: 100),
            scaleFactor: 1,
            capture: capture,
            alignment: alignment
        )
        var delivered: NSImage?
        let done = expectation(description: "auto-stop-delivers")
        capturer.onSessionDone = { image in
            delivered = image
            done.fulfill()
        }

        await capturer.startSession()
        // 第一次 settle 比较：offset 60 → 拼入。
        _ = await capturer.processSettledFrame()
        XCTAssertEqual(capturer.stripCount, 2)

        // 之后 6 次零位移 → 触底自动停止。
        for _ in 0..<6 {
            if capturer.isActive {
                _ = await capturer.processSettledFrame()
            }
        }
        XCTAssertFalse(capturer.isActive, "连续零位移达阈值后会话应自动停止")
        await fulfillment(of: [done], timeout: 5)
        // 100 + (60-1) = 159。
        XCTAssertEqual(delivered?.size.height ?? 0, 159, accuracy: 1.0)
    }

    /// 回归：首帧 settle 进行中（启动阶段）点停止，必须无图交付且会话
    /// 不得在 settle 完成后复活（曾导致停止后编辑器卡在长截图状态）。
    func test_stopSessionDuringStartup_deliversNilAndPreventsRevival() async {
        // 制造 0.4s 的首帧采集窗口，期间触发停止。
        let capture: ScrollCapturer.RegionCapture = { _, _ in
            Thread.sleep(forTimeInterval: 0.4)
            return Self.makeSolidCGImage(width: 40, height: 40, color: .red)
        }

        let capturer = ScrollCapturer(
            captureRect: CGRect(x: 0, y: 0, width: 40, height: 40),
            scaleFactor: 1,
            capture: capture
        )
        let done = expectation(description: "startup-stop-delivers")
        capturer.onSessionDone = { image in
            XCTAssertNil(image, "启动阶段停止应无图交付")
            done.fulfill()
        }

        let startTask = Task { await capturer.startSession() }
        // 等 startSession 进入启动阶段（settle 正在进行）。
        try? await Task.sleep(nanoseconds: 150_000_000)
        capturer.stopSession()

        XCTAssertFalse(capturer.isActive)
        await fulfillment(of: [done], timeout: 5)

        // settle 完成后不得复活（isCancelled 拦截）。
        await startTask.value
        XCTAssertFalse(capturer.isActive, "启动期停止后 settle 完成不得复活会话")
    }

    // MARK: - 像素缓冲所有权与行跨度（R02）

    /// 带行尾对齐填充的图（bytesPerRow > width*4）参与滚动条/头部检测不越界、不串行。
    func test_frozenDetection_survivesPaddedRows() async {
        // 两帧左区不同（滚动内容），右缘 8 列也不同（模拟滚动条动区）。
        let counter = CallCounter()
        let capture: ScrollCapturer.RegionCapture = { _, _ in
            let stage = counter.next()
            return stage < 3
                ? Self.makePaddedImage(width: 60, height: 100, leftColor: .red, scrollbarColor: .gray)
                : Self.makePaddedImage(width: 60, height: 100, leftColor: .blue, scrollbarColor: .white)
        }
        let alignment = Self.makeScriptedAlignment([60])
        let config = ScrollCapturer.SessionConfig(frozenDetectionEnabled: true)

        let capturer = ScrollCapturer(
            captureRect: CGRect(x: 0, y: 0, width: 60, height: 100),
            scaleFactor: 1,
            config: config,
            capture: capture,
            alignment: alignment
        )
        await capturer.startSession()
        await capturer.processImmediateFrame()
        // 主要验收：填充行跨度下像素访问不崩溃且拼接照常完成。
        XCTAssertEqual(capturer.stripCount, 2, "行填充图不影响拼接")
        capturer.cancelSession()
    }

    /// 非 32bpp 图像走受控 BGRA 转换路径，检测与拼接照常。
    func test_frozenDetection_convertsNon32bppImages() async {
        let counter = CallCounter()
        let capture: ScrollCapturer.RegionCapture = { _, _ in
            let stage = counter.next()
            return stage < 3
                ? Self.makeGray8Image(width: 40, height: 100, white: 0.2)
                : Self.makeGray8Image(width: 40, height: 100, white: 0.8)
        }
        let alignment = Self.makeScriptedAlignment([50])

        let capturer = ScrollCapturer(
            captureRect: CGRect(x: 0, y: 0, width: 40, height: 100),
            scaleFactor: 1,
            config: .init(frozenDetectionEnabled: true),
            capture: capture,
            alignment: alignment
        )
        await capturer.startSession()
        await capturer.processImmediateFrame()
        XCTAssertEqual(capturer.stripCount, 2, "8bpp 灰度图经转换路径仍可拼接")
        capturer.cancelSession()
    }

    // MARK: - 高度与字节预算（R09）

    /// 帧间位移跨越高度上限：最后一条只接收预算内行、到上限自动完成并交付。
    func test_merge_truncatesAtMaxScrollHeightAndAutoStops() async {
        // 首帧 100 高，maxScrollHeight=150；offset 60（safe 59）截断为 50 → 总高 150 触发自动停止。
        let counter = CallCounter()
        let capture: ScrollCapturer.RegionCapture = { _, _ in
            let stage = counter.next()
            return stage < 3
                ? Self.makeSolidCGImage(width: 40, height: 100, color: .red)
                : Self.makeSolidCGImage(width: 40, height: 100, color: .blue)
        }
        let alignment = Self.makeScriptedAlignment([60])
        let capturer = ScrollCapturer(
            captureRect: CGRect(x: 0, y: 0, width: 40, height: 100),
            scaleFactor: 1,
            config: .init(maxScrollHeight: 150),
            capture: capture,
            alignment: alignment
        )
        var delivered: NSImage?
        let done = expectation(description: "budget-auto-stop")
        capturer.onSessionDone = { image in
            delivered = image
            done.fulfill()
        }

        await capturer.startSession()
        await capturer.processImmediateFrame()

        XCTAssertFalse(capturer.isActive, "到高度上限应自动完成")
        XCTAssertEqual(capturer.stripCount, 2, "截断的一条仍计入")
        await fulfillment(of: [done], timeout: 5)
        XCTAssertEqual(delivered?.size.height ?? 0, 150, accuracy: 1.0, "100 + 截断 50 = 150")
    }

    /// 字节预算构成第二道防线：宽图的允许高度由 maxTotalBytes 决定。
    func test_merge_truncatesAtByteBudget() async {
        // 40px 宽 → bytesPerRow=160；预算 160×130 → 允许高 130。
        let counter = CallCounter()
        let capture: ScrollCapturer.RegionCapture = { _, _ in
            let stage = counter.next()
            return stage < 3
                ? Self.makeSolidCGImage(width: 40, height: 100, color: .red)
                : Self.makeSolidCGImage(width: 40, height: 100, color: .blue)
        }
        let alignment = Self.makeScriptedAlignment([60])
        let capturer = ScrollCapturer(
            captureRect: CGRect(x: 0, y: 0, width: 40, height: 100),
            scaleFactor: 1,
            config: .init(maxScrollHeight: 30_000, maxTotalBytes: 160 * 130),
            capture: capture,
            alignment: alignment
        )
        var delivered: NSImage?
        let done = expectation(description: "byte-budget-auto-stop")
        capturer.onSessionDone = { image in
            delivered = image
            done.fulfill()
        }

        await capturer.startSession()
        await capturer.processImmediateFrame()

        XCTAssertFalse(capturer.isActive, "到字节预算应自动完成")
        await fulfillment(of: [done], timeout: 5)
        XCTAssertEqual(delivered?.size.height ?? 0, 130, accuracy: 1.0, "100 + 截断 30 = 130")
    }

    /// 预算已耗尽后再有位移：不合并、不计数、不崩溃。
    func test_merge_budgetExhaustedSkipsMergeWithoutCounting() async {
        let counter = CallCounter()
        let capture: ScrollCapturer.RegionCapture = { _, _ in
            let stage = counter.next()
            return Self.makeSolidCGImage(width: 40, height: 100, color: .red)
        }
        let alignment = Self.makeScriptedAlignment([60])
        let capturer = ScrollCapturer(
            captureRect: CGRect(x: 0, y: 0, width: 40, height: 100),
            scaleFactor: 1,
            config: .init(maxScrollHeight: 100),
            capture: capture,
            alignment: alignment
        )
        await capturer.startSession()

        let merged = await capturer.processImmediateFrame()
        XCTAssertFalse(merged, "首帧已占满预算，后续位移不得再合并")
        XCTAssertEqual(capturer.stripCount, 1, "预算耗尽的合并不计数")
        XCTAssertTrue(capturer.isActive, "预算外单次合并不结束会话（未触达上限合并）")
        capturer.cancelSession()
    }

    /// 首帧本身超预算（视口高 > 上限）：裁剪到预算内仍可交付。
    func test_startSession_capsFirstFrameToBudget() async {
        let capture: ScrollCapturer.RegionCapture = { _, _ in
            Self.makeSolidCGImage(width: 40, height: 100, color: .red)
        }
        let capturer = ScrollCapturer(
            captureRect: CGRect(x: 0, y: 0, width: 40, height: 100),
            scaleFactor: 1,
            config: .init(maxScrollHeight: 60),
            capture: capture
        )
        var delivered: NSImage?
        let done = expectation(description: "first-frame-capped")
        capturer.onSessionDone = { image in
            delivered = image
            done.fulfill()
        }

        await capturer.startSession()
        XCTAssertEqual(capturer.stitchedPixelSize.height, 60, "首帧裁剪到预算内高度")
        capturer.stopSession()
        await fulfillment(of: [done], timeout: 5)
        XCTAssertEqual(delivered?.size.height ?? 0, 60, accuracy: 1.0)
    }

    /// 回归（Bug 10）：首帧超预算裁剪时须保留顶部而非底部（CGImage.cropping 为左上原点）。
    func test_startSession_capsFirstFrameToBudget_keepsTop() async throws {
        // 顶部 60px 红、底部 40px 蓝；预算 60px → 应保留顶部红色。
        let frame = Self.makeStripedCGImage(width: 40, height: 100, bands: [(0..<60, .red), (60..<100, .blue)])
        let capturer = ScrollCapturer(
            captureRect: CGRect(x: 0, y: 0, width: 40, height: 100),
            scaleFactor: 1,
            config: .init(maxScrollHeight: 60),
            capture: { _, _ in frame }
        )
        var delivered: NSImage?
        let done = expectation(description: "first-frame-keeps-top")
        capturer.onSessionDone = { image in
            delivered = image
            done.fulfill()
        }

        await capturer.startSession()
        capturer.stopSession()
        await fulfillment(of: [done], timeout: 5)

        let cg = try XCTUnwrap(delivered?.cgImagePreservingBacking())
        XCTAssertEqual(cg.height, 60)
        // 顶部与底部（第 55 行）都应是红色，若裁反了则会出现蓝色。
        Self.assertPixel(in: cg, x: 20, y: 5, matches: .red, message: "顶部应保留红区")
        Self.assertPixel(in: cg, x: 20, y: 55, matches: .red, message: "预算截断末行仍应为顶部红区而非底部蓝区")
    }

    /// 回归（Bug 3a）：无吸顶头部截断最后一帧时，既不得覆盖旧图，也不得跳过新帧前段行。
    func test_merge_truncationWithoutHeader_preservesExistingAndTakesLeadingNewRows() async throws {
        // 旧图 100px 纯红；新帧左上原点 0..<40 绿、40..<70 蓝、70..<100 黄。
        // offset=61 → requestedRows=safeOffset=60（新内容区为 40..<100）。
        // 预算 130px → newRows=30，应取紧接旧图末尾的 40..<70（蓝色），且旧图 0..<100 全红不被盖掉。
        let first = Self.makeSolidCGImage(width: 40, height: 100, color: .red)
        let second = Self.makeStripedCGImage(
            width: 40,
            height: 100,
            bands: [(0..<40, .green), (40..<70, .blue), (70..<100, .yellow)]
        )
        let counter = CallCounter()
        let capture: ScrollCapturer.RegionCapture = { _, _ in
            counter.next() < 3 ? first : second
        }
        let capturer = ScrollCapturer(
            captureRect: CGRect(x: 0, y: 0, width: 40, height: 100),
            scaleFactor: 1,
            config: .init(maxScrollHeight: 130, frozenDetectionEnabled: false),
            capture: capture,
            alignment: Self.makeScriptedAlignment([61])
        )
        var delivered: NSImage?
        let done = expectation(description: "truncate-no-header")
        capturer.onSessionDone = { image in
            delivered = image
            done.fulfill()
        }

        await capturer.startSession()
        await capturer.processImmediateFrame()
        await fulfillment(of: [done], timeout: 5)

        let cg = try XCTUnwrap(delivered?.cgImagePreservingBacking())
        XCTAssertEqual(cg.height, 130)
        Self.assertPixel(in: cg, x: 20, y: 85, matches: .red, message: "旧图尾部不得被整帧新图覆盖")
        Self.assertPixel(in: cg, x: 20, y: 115, matches: .blue, message: "截断新增区应取紧接旧图末尾的蓝区而非底端黄区")
    }

    /// 回归（Bug 3b）：有吸顶头部截断最后一帧时，须取新内容前段行（height - requestedRows）而非最底行。
    func test_merge_truncationWithHeader_takesLeadingNewRows() async throws {
        // 顶部 15px 白色吸顶头部（两帧相同 → 检出 headerHeightPx=15）。
        // 旧图 15..<100 红；新帧 15..<40 绿、40..<70 蓝、70..<100 黄。
        // offset=61 → requestedRows=60（新内容区 40..<100），预算 130 → newRows=30 → 应取 40..<70（蓝色）。
        let first = Self.makeStripedCGImage(width: 40, height: 100, bands: [(0..<15, .white), (15..<100, .red)])
        let second = Self.makeStripedCGImage(
            width: 40,
            height: 100,
            bands: [(0..<15, .white), (15..<40, .green), (40..<70, .blue), (70..<100, .yellow)]
        )
        let counter = CallCounter()
        let capture: ScrollCapturer.RegionCapture = { _, _ in
            counter.next() < 3 ? first : second
        }
        let capturer = ScrollCapturer(
            captureRect: CGRect(x: 0, y: 0, width: 40, height: 100),
            scaleFactor: 1,
            config: .init(maxScrollHeight: 130, frozenDetectionEnabled: true),
            capture: capture,
            alignment: Self.makeScriptedAlignment([61])
        )
        var delivered: NSImage?
        let done = expectation(description: "truncate-with-header")
        capturer.onSessionDone = { image in
            delivered = image
            done.fulfill()
        }

        await capturer.startSession()
        await capturer.processImmediateFrame()
        await fulfillment(of: [done], timeout: 5)

        let cg = try XCTUnwrap(delivered?.cgImagePreservingBacking())
        XCTAssertEqual(cg.height, 130)
        Self.assertPixel(in: cg, x: 20, y: 5, matches: .white, message: "吸顶头部保持不变")
        Self.assertPixel(in: cg, x: 20, y: 85, matches: .red, message: "旧图尾部保持不变")
        Self.assertPixel(in: cg, x: 20, y: 115, matches: .blue, message: "有头部截断时应取蓝区而非跳过中间取黄区")
    }

    // MARK: - 慢速滚动与补拍排队（Bug 5 / Bug 6）

    /// 回归（Bug 5）：停稳帧的 1px 微抖动不累加触底零位移计数；不足 10% 的底部尾巴仍能合入。
    func test_settledFrame_belowMinShiftDoesNotAutoStop_andMergesTail() async {
        // 帧高 100，minShift(立即)=10。首次 settle 60 合入（100+59=159）；
        // 随后连续 6 次 offset=1 不触发自动停；最后 offset=5（<10% 视口）停稳补拍合入（159+4=163）。
        let offsets: [CGFloat] = [60, 1, 1, 1, 1, 1, 1, 5]
        let alignment = Self.makeScriptedAlignment(offsets)
        let counter = CallCounter()
        let capture: ScrollCapturer.RegionCapture = { _, _ in
            let n = counter.next()
            let bucket = (n - 1) / 2
            let color: NSColor = bucket.isMultiple(of: 2) ? .red : .blue
            return Self.makeSolidCGImage(width: 40, height: 100, color: color)
        }
        let capturer = ScrollCapturer(
            captureRect: CGRect(x: 0, y: 0, width: 40, height: 100),
            scaleFactor: 1,
            capture: capture,
            alignment: alignment
        )
        await capturer.startSession()
        _ = await capturer.processSettledFrame()
        XCTAssertEqual(capturer.stripCount, 2)

        for _ in 0..<6 {
            _ = await capturer.processSettledFrame()
        }
        XCTAssertTrue(capturer.isActive, "1px 微抖动（belowMinShift）不得误触发触底自动停止")
        XCTAssertEqual(capturer.stripCount, 2)

        let mergedTail = await capturer.processSettledFrame()
        XCTAssertTrue(mergedTail, "停稳补拍应允许合入不足 10% 视口高度的尾巴")
        XCTAssertEqual(capturer.stripCount, 3)
        XCTAssertEqual(capturer.stitchedPixelSize.height, 163, "100 + (60-1) + (5-1) = 163")
        capturer.cancelSession()
    }

    /// 回归（Bug 6）：停止补拍撞上在飞立即帧时挂起，待立即帧结束后自动补跑不丢帧。
    func test_settledFrame_queuedWhileImmediateProcessing_runsAfterFinish() async {
        let gate = AsyncGate()
        let releaseAlignment = DispatchSemaphore(value: 0)
        let alignCall = CallCounter()
        let alignment: ScrollCapturer.AlignmentFinder = { _, _ in
            if alignCall.next() == 1 {
                gate.open()
                releaseAlignment.wait()
                return 40
            }
            return 30
        }
        let counter = CallCounter()
        let capture: ScrollCapturer.RegionCapture = { _, _ in
            let n = counter.next()
            let color: NSColor = n < 3 ? .red : (n == 3 ? .blue : .green)
            return Self.makeSolidCGImage(width: 40, height: 100, color: color)
        }
        let capturer = ScrollCapturer(
            captureRect: CGRect(x: 0, y: 0, width: 40, height: 100),
            scaleFactor: 1,
            capture: capture,
            alignment: alignment
        )
        let thirdStrip = expectation(description: "queued-settled-merged")
        capturer.onStripAdded = { count in
            if count == 3 { thirdStrip.fulfill() }
        }

        await capturer.startSession()
        let immediateTask = Task { await capturer.processImmediateFrame() }
        // 等待立即帧真正进入后台 alignment。
        await gate.wait()

        // 在飞期间到达的 settle 补拍应挂起返回 false，而不被丢弃。
        let ranImmediately = await capturer.processSettledFrame()
        XCTAssertFalse(ranImmediately)

        releaseAlignment.signal()
        let immediateMerged = await immediateTask.value
        XCTAssertTrue(immediateMerged)
        await fulfillment(of: [thirdStrip], timeout: 5)
        XCTAssertEqual(capturer.stripCount, 3, "挂起的 settle 补拍应在立即帧结束后自动补跑")
        XCTAssertEqual(capturer.stitchedPixelSize.height, 168, "100 + (40-1) + (30-1) = 168")
        capturer.cancelSession()
    }

    // MARK: - 固定元素检测回归（Bug 8 / Bug 11）

    /// 回归（Bug 8a）：关闭 frozenDetection 后不得执行滚动条检测或裁剪配准宽度。
    func test_rightMarginDetection_disabledWhenFrozenDetectionOff() async {
        let frame1 = Self.makeScrollbarFrame(width: 400, height: 100, bodyColor: .red, gutterColor: .black, barColor: .gray)
        let frame2 = Self.makeScrollbarFrame(width: 400, height: 100, bodyColor: .blue, gutterColor: .black, barColor: .white)
        let counter = CallCounter()
        let widthBox = SizeRecorder()
        let alignment: ScrollCapturer.AlignmentFinder = { cur, _ in
            widthBox.record(CGSize(width: cur.width, height: cur.height))
            return 40
        }
        let capturer = ScrollCapturer(
            captureRect: CGRect(x: 0, y: 0, width: 400, height: 100),
            scaleFactor: 1,
            config: .init(frozenDetectionEnabled: false),
            capture: { _, _ in counter.next() < 3 ? frame1 : frame2 },
            alignment: alignment
        )
        await capturer.startSession()
        await capturer.processImmediateFrame()
        await capturer.processImmediateFrame()
        XCTAssertEqual(widthBox.sizes.first?.width, 400, "关闭固定元素检测后应传全宽给配准")
        XCTAssertEqual(widthBox.sizes.last?.width, 400, "关闭固定元素检测后第二帧仍不得裁右缘")
        capturer.cancelSession()
    }

    /// 回归（Bug 8b）：窄选区整片滚动正文不得误判为滚动条；宽选区正常滚动条仍准确裁切。
    func test_rightMarginDetection_narrowBodyNotCropped_wideScrollbarCropped() async {
        // 窄选区 200px 宽，整帧全变色（模拟正文滚动，无静止左界）。
        let narrowCounter = CallCounter()
        let narrowSizes = SizeRecorder()
        let narrowCapturer = ScrollCapturer(
            captureRect: CGRect(x: 0, y: 0, width: 200, height: 100),
            scaleFactor: 1,
            config: .init(frozenDetectionEnabled: true),
            capture: { _, _ in
                Self.makeSolidCGImage(width: 200, height: 100, color: narrowCounter.next() < 3 ? .red : .blue)
            },
            alignment: { cur, _ in
                narrowSizes.record(CGSize(width: cur.width, height: cur.height))
                return 40
            }
        )
        await narrowCapturer.startSession()
        await narrowCapturer.processImmediateFrame()
        XCTAssertEqual(narrowSizes.sizes.first?.width, 200, "窄选区整幅正文变化不得误裁右缘")
        narrowCapturer.cancelSession()

        // 宽选区 400px 宽，右缘 10px 滚动条动区 + 6px 静止隔带 + 左侧正文动区。
        let wide1 = Self.makeScrollbarFrame(width: 400, height: 100, bodyColor: .red, gutterColor: .black, barColor: .gray)
        let wide2 = Self.makeScrollbarFrame(width: 400, height: 100, bodyColor: .blue, gutterColor: .black, barColor: .white)
        let wideCounter = CallCounter()
        let wideSizes = SizeRecorder()
        let wideCapturer = ScrollCapturer(
            captureRect: CGRect(x: 0, y: 0, width: 400, height: 100),
            scaleFactor: 1,
            config: .init(frozenDetectionEnabled: true),
            capture: { _, _ in wideCounter.next() < 3 ? wide1 : wide2 },
            alignment: { cur, _ in
                wideSizes.record(CGSize(width: cur.width, height: cur.height))
                return 40
            }
        )
        await wideCapturer.startSession()
        await wideCapturer.processImmediateFrame()
        XCTAssertEqual(wideSizes.sizes.first?.width, 386, "10px 滚动条 + 4px 余量 → 裁后 386px")
        wideCapturer.cancelSession()
    }

    /// 回归（Bug 8 附加）：首对比较帧完全静止时不得锁死滚动条检测，后续有变化仍可检出。
    func test_rightMarginDetection_doesNotLockOnStaticFirstFrame() async {
        let frame1 = Self.makeScrollbarFrame(width: 400, height: 100, bodyColor: .red, gutterColor: .black, barColor: .gray)
        let frame2 = Self.makeScrollbarFrame(width: 400, height: 100, bodyColor: .blue, gutterColor: .black, barColor: .white)
        let counter = CallCounter()
        let sizes = SizeRecorder()
        let capturer = ScrollCapturer(
            captureRect: CGRect(x: 0, y: 0, width: 400, height: 100),
            scaleFactor: 1,
            config: .init(frozenDetectionEnabled: true),
            capture: { _, _ in
                // 1-2: 首帧红；3: 静止红（无变化）；4: 滚动蓝（有滚动条变化）。
                let n = counter.next()
                return n <= 3 ? frame1 : frame2
            },
            alignment: { cur, _ in
                sizes.record(CGSize(width: cur.width, height: cur.height))
                return 40
            }
        )
        await capturer.startSession()
        await capturer.processImmediateFrame() // 静止帧，不锁死
        await capturer.processImmediateFrame() // 首次真实滚动，检出滚动条
        XCTAssertEqual(sizes.sizes.first?.width, 400)
        XCTAssertEqual(sizes.sizes.last?.width, 386, "静止帧未锁死，后续滚动应检出 14px 滚动条区域")
        capturer.cancelSession()
    }

    /// 回归（Bug 11）：两帧行跨度不同（bytesPerRow 不一致）时仍须各自按真实行跨度寻址，不串行错检头部。
    func test_frozenDetection_differentBytesPerRow_detectsHeaderAccurately() async {
        let frame1 = Self.makeStripedPaddedCGImage(
            width: 80,
            height: 100,
            bytesPerRow: 80 * 4 + 16,
            bands: [(0..<20, .white), (20..<100, .red)]
        )
        let frame2 = Self.makeStripedPaddedCGImage(
            width: 80,
            height: 100,
            bytesPerRow: 80 * 4 + 64,
            bands: [(0..<20, .white), (20..<100, .blue)]
        )
        let counter = CallCounter()
        let sizes = SizeRecorder()
        let capturer = ScrollCapturer(
            captureRect: CGRect(x: 0, y: 0, width: 80, height: 100),
            scaleFactor: 1,
            config: .init(frozenDetectionEnabled: true),
            capture: { _, _ in counter.next() < 3 ? frame1 : frame2 },
            alignment: { cur, _ in
                sizes.record(CGSize(width: cur.width, height: cur.height))
                return 40
            }
        )
        await capturer.startSession()
        await capturer.processImmediateFrame() // 触发头部检测（应检出 20px）
        await capturer.processImmediateFrame() // 配准输入应裁掉 20px 头部 → 高 80px
        XCTAssertEqual(sizes.sizes.last?.height, 80, "行跨度不同时仍应准确检出 20px 吸顶头部")
        capturer.cancelSession()
    }

    // MARK: - 窗口排除列表

    func test_scrollCaptureExclusion_includesHostOverlayWindowFirst() {
        let ids = ScrollCaptureExclusion.excludedWindowIDs(
            hostWindowNumber: 42,
            hudWindowNumber: 7,
            previewWindowNumber: 9
        )
        XCTAssertEqual(ids.first, 42, "host overlay 必须排首位：引擎按首个排除窗口之下采集")
        XCTAssertEqual(ids, [42, 7, 9])
    }

    func test_scrollCaptureExclusion_skipsNonPositiveAndDedupes() {
        let ids = ScrollCaptureExclusion.excludedWindowIDs(
            hostWindowNumber: 0,
            hudWindowNumber: 5,
            previewWindowNumber: 5
        )
        XCTAssertEqual(ids, [5])
    }

    // MARK: - HUD 视图冒烟

    func test_hudView_updatesDimensionsAndAutoScrollState() {
        let hud = ScrollCaptureHUDView(title: "长截图", stopTitle: "停止")
        hud.update(
            pixelSize: CGSize(width: 800, height: 1200),
            backingScale: 2
        )
        XCTAssertEqual(hud.frame.height, 36, accuracy: 0.5)

        hud.update(
            pixelSize: CGSize(width: 800, height: 2400),
            backingScale: 2
        )
        XCTAssertEqual(hud.frame.height, 36, accuracy: 0.5)
    }

    /// 回归：进度更新使 HUD 内容变宽后，窗口宽度必须跟随重摆，
    /// 否则最右侧的停止按钮会被窗口 bounds 裁掉（真机截断 bug）。
    func test_hudWindow_resizesWithContentAfterUpdates() throws {
        guard let screen = NSScreen.main else {
            throw XCTSkip("无屏环境无法定位 HUD 窗口")
        }

        let window = ScrollCaptureHUDWindow(
            title: "长截图",
            stopTitle: "停止",
            onStop: {}
        )
        let selection = NSRect(x: screen.visibleFrame.midX - 200, y: screen.visibleFrame.midY, width: 400, height: 300)
        window.position(relativeTo: selection, on: screen)

        // 初始：窗口宽度 == 内容宽度（标题已 sizeToFit，不再是零宽排布）。
        XCTAssertEqual(window.frame.width, window.hudView.frame.width, accuracy: 1.0)
        XCTAssertGreaterThan(window.hudView.frame.width, 100, "标题宽度应计入初始布局")

        // 首帧进度 + 更长尺寸文本。
        window.update(pixelSize: CGSize(width: 1600, height: 2400), backingScale: 2)
        window.update(pixelSize: CGSize(width: 1600, height: 9600), backingScale: 2)

        // 视图右边缘不得超出窗口（截断回归断言），窗口仍水平夹在屏内。
        XCTAssertEqual(window.frame.width, window.hudView.frame.width, accuracy: 1.0)
        XCTAssertLessThanOrEqual(window.hudView.frame.maxX, window.frame.width + 0.5)
        XCTAssertGreaterThanOrEqual(window.frame.minX, screen.visibleFrame.minX - 0.5)
        XCTAssertLessThanOrEqual(window.frame.maxX, screen.visibleFrame.maxX + 0.5)

        window.dismiss()
    }

    /// 回归（Bug 7）：选区高度占满屏幕 visibleFrame 时，HUD 垂直方向须夹回可见区内。
    func test_hudWindow_clampsVerticallyInsideVisibleFrameForTallSelection() throws {
        guard let screen = NSScreen.main else {
            throw XCTSkip("无屏环境无法定位 HUD 窗口")
        }

        let window = ScrollCaptureHUDWindow(title: "长截图", stopTitle: "停止", onStop: {})
        window.position(relativeTo: screen.visibleFrame, on: screen)

        XCTAssertGreaterThanOrEqual(window.frame.minY, screen.visibleFrame.minY - 0.5)
        XCTAssertLessThanOrEqual(window.frame.maxY, screen.visibleFrame.maxY + 0.5, "HUD 不得飞出屏幕顶部")
        window.dismiss()
    }

    /// 回归（Bug 12）：预览窗应避开 Dock/菜单栏，始终处于 visibleFrame 垂直范围内。
    func test_previewWindow_clampsInsideVisibleFrame() throws {
        guard let screen = NSScreen.main else {
            throw XCTSkip("无屏环境无法创建预览窗口")
        }
        let visible = screen.visibleFrame
        let selection = NSRect(x: visible.minX + 40, y: visible.minY - 20, width: 200, height: visible.height + 20)
        let preview = try XCTUnwrap(ScrollPreviewWindow(captureRect: selection, screen: screen))
        let tallImage = NSImage(size: NSSize(width: 200, height: 4000))
        preview.updatePreview(tallImage)

        XCTAssertGreaterThanOrEqual(preview.frame.minY, visible.minY - 0.5, "预览窗底边不得压进 Dock 区")
        XCTAssertLessThanOrEqual(preview.frame.maxY, visible.maxY + 0.5, "预览窗顶边不得超出菜单栏下方")
        preview.dismiss()
    }

    // MARK: - 编辑器状态机回归（Bug 1 / Bug 4）

    /// 回归（Bug 4）：无 preSnapshot（手快未等后台冻屏）但 captureRect 合法时仍允许长截图。
    func test_editor_scrollCaptureAllowedWithoutPreSnapshot() {
        let host = SelectionView(frame: NSRect(x: 0, y: 0, width: 200, height: 150))
        let editor = AnnotationEditorController(
            baseImage: NSImage(size: NSSize(width: 200, height: 150)),
            document: AnnotationDocument(),
            encoder: FakeImageOutputEncoder(),
            clipboardWriter: FakeClipboardImageWriter(),
            onComplete: { _ in }
        )
        editor.show(
            in: host,
            selectionRect: NSRect(x: 0, y: 0, width: 200, height: 150),
            captureRect: CGRect(x: 10, y: 20, width: 200, height: 150),
            preSnapshot: nil,
            displayID: nil
        )
        XCTAssertTrue(editor.isScrollCaptureAllowedForTesting, "无 preSnapshot 不应禁用长截图")
        editor.tearDown()
    }

    /// 回归（Bug 1a）：引擎自主停止（如触底/预算上限）时，编辑器须消费回调交付长图并退出录制态。
    func test_editor_autoStopDeliversImageAndExitsCapturing() async {
        let host = SelectionView(frame: NSRect(x: 0, y: 0, width: 40, height: 100))
        let encoder = FakeImageOutputEncoder()
        let clipboard = FakeClipboardImageWriter()
        let done = expectation(description: "editor-auto-stop-complete")
        var deliveredImage: NSImage?
        let editor = AnnotationEditorController(
            baseImage: NSImage(size: NSSize(width: 40, height: 100)),
            document: AnnotationDocument(),
            encoder: encoder,
            clipboardWriter: clipboard,
            onComplete: { image in
                deliveredImage = image
                done.fulfill()
            }
        )
        editor.show(
            in: host,
            selectionRect: NSRect(x: 0, y: 0, width: 40, height: 100),
            captureRect: CGRect(x: 0, y: 0, width: 40, height: 100),
            preSnapshot: nil,
            displayID: nil
        )

        let counter = CallCounter()
        let capturer = ScrollCapturer(
            captureRect: CGRect(x: 0, y: 0, width: 40, height: 100),
            scaleFactor: 1,
            config: .init(maxScrollHeight: 150, frozenDetectionEnabled: false),
            capture: { _, _ in
                Self.makeSolidCGImage(width: 40, height: 100, color: counter.next() < 3 ? .red : .blue)
            },
            alignment: Self.makeScriptedAlignment([60])
        )
        editor.beginScrollCaptureForTesting(capturer: capturer)

        await capturer.startSession()
        await capturer.processImmediateFrame() // 达到 maxScrollHeight 自动停止并回调 onSessionDone

        await fulfillment(of: [done], timeout: 5)
        XCTAssertFalse(editor.isScrollCapturing)
        XCTAssertFalse(editor.isScrollCaptureFinalizing)
        XCTAssertEqual(clipboard.writes.count, 1)
        XCTAssertEqual(deliveredImage?.size.height ?? 0, 150, accuracy: 1.0)
    }

    /// 回归（Bug 1b）：首帧抓取失败回调 nil 时，编辑器须退出录制态并恢复工具栏可见。
    func test_editor_firstFrameFailureRestoresToolbarAndExitsCapturing() async {
        let host = SelectionView(frame: NSRect(x: 0, y: 0, width: 40, height: 100))
        let editor = AnnotationEditorController(
            baseImage: NSImage(size: NSSize(width: 40, height: 100)),
            document: AnnotationDocument(),
            encoder: FakeImageOutputEncoder(),
            clipboardWriter: FakeClipboardImageWriter(),
            onComplete: { _ in XCTFail("首帧失败应回到编辑器而非关闭会话") }
        )
        editor.show(
            in: host,
            selectionRect: NSRect(x: 0, y: 0, width: 40, height: 100),
            captureRect: CGRect(x: 0, y: 0, width: 40, height: 100),
            preSnapshot: nil,
            displayID: nil
        )
        let capturer = ScrollCapturer(
            captureRect: CGRect(x: 0, y: 0, width: 40, height: 100),
            scaleFactor: 1,
            capture: { _, _ in nil }
        )
        editor.beginScrollCaptureForTesting(capturer: capturer)
        XCTAssertTrue(editor.isToolbarHiddenForTesting)

        await capturer.startSession() // 首帧失败 → onSessionDone(nil) 异步入主队列
        await Task.yield()
        try? await Task.sleep(nanoseconds: 50_000_000)

        XCTAssertFalse(editor.isScrollCapturing, "首帧失败后不得卡在录制态")
        XCTAssertFalse(editor.isScrollCaptureFinalizing)
        XCTAssertFalse(editor.isToolbarHiddenForTesting, "首帧失败后应恢复主工具栏可见")
        XCTAssertFalse(host.scrollCaptureActive)
        editor.tearDown()
    }

    // MARK: - Helpers

    /// 线程安全的自增计数（@Sendable 采集闭包内使用）。
    private final class CallCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0

        /// 返回自增后的调用序号（从 1 开始）。
        func next() -> Int {
            lock.lock()
            defer { lock.unlock() }
            value += 1
            return value
        }
    }

    /// 按调用序吐出脚本项目；耗尽后重复末项。
    private static func makeScriptedAlignment(_ offsets: [CGFloat]) -> ScrollCapturer.AlignmentFinder {
        let counter = CallCounter()
        return { _, _ in
            let call = counter.next() - 1
            return offsets[min(call, offsets.count - 1)]
        }
    }

    /// 纯色 CGImage（CGContext 绘制，可在任意线程调用）。
    private nonisolated static func makeSolidCGImage(width: Int, height: Int, color: NSColor) -> CGImage {
        let srgb = color.usingColorSpace(.sRGB) ?? .red
        let cgColor = CGColor(
            srgbRed: srgb.redComponent,
            green: srgb.greenComponent,
            blue: srgb.blueComponent,
            alpha: 1
        )
        let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        context.setFillColor(cgColor)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()!
    }

    /// 带行尾对齐填充的图：主区双色（左主色 + 右缘滚动条色），bytesPerRow 故意大于 width*4。
    private nonisolated static func makePaddedImage(
        width: Int,
        height: Int,
        leftColor: NSColor,
        scrollbarColor: NSColor
    ) -> CGImage {
        let bytesPerRow = width * 4 + 16 // 行尾 16 字节对齐填充
        let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        context.setFillColor(leftColor.usingColorSpace(.sRGB)!.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        // 右缘 8 列用滚动条色（两帧不同色 → 判为动区，宽度 8 合法）。
        context.setFillColor(scrollbarColor.usingColorSpace(.sRGB)!.cgColor)
        context.fill(CGRect(x: width - 8, y: 0, width: 8, height: height))
        return context.makeImage()!
    }

    /// 线程安全的一次性异步门闩（避免在 async 上下文中调用 semaphore.wait）。
    private final class AsyncGate: @unchecked Sendable {
        private let lock = NSLock()
        private var opened = false
        private var waiters: [CheckedContinuation<Void, Never>] = []

        func open() {
            let pending: [CheckedContinuation<Void, Never>]
            lock.lock()
            opened = true
            pending = waiters
            waiters.removeAll()
            lock.unlock()
            for waiter in pending {
                waiter.resume()
            }
        }

        func wait() async {
            await withCheckedContinuation { continuation in
                lock.lock()
                if opened {
                    lock.unlock()
                    continuation.resume()
                } else {
                    waiters.append(continuation)
                    lock.unlock()
                }
            }
        }
    }

    /// 线程安全的尺寸记录器（@Sendable alignment 闭包内使用）。
    private final class SizeRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var recorded: [CGSize] = []

        var sizes: [CGSize] {
            lock.lock()
            defer { lock.unlock() }
            return recorded
        }

        func record(_ size: CGSize) {
            lock.lock()
            recorded.append(size)
            lock.unlock()
        }
    }

    /// 构造水平分色条纹图（bands 使用 CGImage 左上原点 y 范围）。
    private nonisolated static func makeStripedCGImage(
        width: Int,
        height: Int,
        bands: [(Range<Int>, NSColor)]
    ) -> CGImage {
        makeStripedPaddedCGImage(width: width, height: height, bytesPerRow: 0, bands: bands)
    }

    /// 构造可指定行跨度的水平分色条纹图（bands 使用左上原点 y 范围）。
    private nonisolated static func makeStripedPaddedCGImage(
        width: Int,
        height: Int,
        bytesPerRow: Int,
        bands: [(Range<Int>, NSColor)]
    ) -> CGImage {
        let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        for (rows, color) in bands {
            let srgb = color.usingColorSpace(.sRGB) ?? .black
            context.setFillColor(CGColor(srgbRed: srgb.redComponent, green: srgb.greenComponent, blue: srgb.blueComponent, alpha: 1))
            // CGContext 原点在左下：左上原点 rows 映射到 [height - upperBound, height - lowerBound)。
            context.fill(CGRect(x: 0, y: height - rows.upperBound, width: width, height: rows.count))
        }
        return context.makeImage()!
    }

    /// 构造带右缘 10px 滚动条动区 + 6px 静止隔带 + 正文动区的帧。
    private nonisolated static func makeScrollbarFrame(
        width: Int,
        height: Int,
        bodyColor: NSColor,
        gutterColor: NSColor,
        barColor: NSColor
    ) -> CGImage {
        let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        context.setFillColor(bodyColor.usingColorSpace(.sRGB)!.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: width - 16, height: height))
        context.setFillColor(gutterColor.usingColorSpace(.sRGB)!.cgColor)
        context.fill(CGRect(x: width - 16, y: 0, width: 6, height: height))
        context.setFillColor(barColor.usingColorSpace(.sRGB)!.cgColor)
        context.fill(CGRect(x: width - 10, y: 0, width: 10, height: height))
        return context.makeImage()!
    }

    /// 断言左上原点坐标 (x, y) 像素颜色与期望 sRGB 颜色近似相等。
    private static func assertPixel(
        in image: CGImage,
        x: Int,
        y: Int,
        matches expected: NSColor,
        message: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        var pixel = [UInt8](repeating: 0, count: 4)
        let ctx = CGContext(
            data: &pixel,
            width: 1,
            height: 1,
            bitsPerComponent: 8,
            bytesPerRow: 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        // CGImage.cropping 为左上原点：直接裁出目标像素绘制到 1x1 缓冲读值。
        let cropped = image.cropping(to: CGRect(x: x, y: y, width: 1, height: 1))!
        ctx.draw(cropped, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        let srgb = expected.usingColorSpace(.sRGB)!
        XCTAssertEqual(Double(pixel[0]) / 255.0, srgb.redComponent, accuracy: 0.05, "\(message) (R)", file: file, line: line)
        XCTAssertEqual(Double(pixel[1]) / 255.0, srgb.greenComponent, accuracy: 0.05, "\(message) (G)", file: file, line: line)
        XCTAssertEqual(Double(pixel[2]) / 255.0, srgb.blueComponent, accuracy: 0.05, "\(message) (B)", file: file, line: line)
    }

    /// 8bpp 灰度图（非 32bpp，触发受控转换路径）。
    private nonisolated static func makeGray8Image(width: Int, height: Int, white: CGFloat) -> CGImage {
        let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        )!
        context.setFillColor(CGColor(gray: white, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()!
    }
}
