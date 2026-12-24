import AppKit
import CoreGraphics
import Foundation
import os.log
import Vision

/// 长截图采集与拼接引擎。
///
/// 行为规格见 docs/active/2026-09-08-长截图引擎对齐/SPEC.md，要点：
/// - 按需单帧采集：每帧都是合成器输出的完整快照，无流管理、无陈旧帧。
/// - TIFF 字节级 settle：连续两帧完全相等才认定内容停止渲染，零容忍。
/// - 手动模式事件驱动双速率：滚动中 0.15s 节流立即抓帧（不等 settle），
///   滚动停止后 0.25s 补拍一张全 settle 帧。
/// - 整帧 Vision 平移配准；配准前裁掉吸顶头部与滚动条。
/// - 1px 遮缝（新帧多覆盖一行）+ 立即增量合并（不保留帧序列）。
@MainActor
final class ScrollCapturer {
    private static let logger = Logger(subsystem: "com.omniforge.app", category: "ScrollCapturer")

    // MARK: - 回调（主线程触发）

    /// 每合入一条新内容后回调（首帧也算一条），参数为当前条数。
    var onStripAdded: ((Int) -> Void)?
    /// 会话结束交付拼接结果；取消路径不触发。nil 表示会话无产出。
    var onSessionDone: ((NSImage?) -> Void)?
    /// 拼接图更新（含首帧），主线程回调。
    var onPreviewUpdated: ((NSImage) -> Void)?

    // MARK: - 采集与配准注入（测试钩子）

    /// 同步按需采集：返回 `rect`（全局 CG 坐标）区域的合成器快照。
    typealias RegionCapture = @Sendable (_ rect: CGRect, _ excludingWindowIDs: [CGWindowID]) -> CGImage?
    /// 整帧平移配准：返回 current 相对 previous 的垂直位移（ty）。
    typealias AlignmentFinder = @Sendable (_ current: CGImage, _ previous: CGImage) -> CGFloat?

    // MARK: - 会话配置

    struct SessionConfig: Sendable {
        /// 拼接图高度上限（px），达到即自动停止。
        var maxScrollHeight = 30_000
        /// 拼接画布总字节预算（BGRA）：高度上限之外的第二道防线，
        /// 防止超宽选区（如 4K/5K 全屏宽）把单画布推到 GiB 级。
        var maxTotalBytes = 512 * 1024 * 1024
        /// 吸顶头部/滚动条检测开关。
        var frozenDetectionEnabled = true

        static let standard = SessionConfig()
    }

    // MARK: - 公开状态

    private(set) var stripCount = 0
    private(set) var stitchedPixelSize: CGSize = .zero
    private(set) var isActive = false
    private var isCancelled = false
    /// startSession 首帧 settle 进行中（此阶段 isActive 尚未置位）。
    private var isSessionStarting = false

    /// 拼接结果当前总高（pt），HUD 进度用。
    var estimatedTotalHeightPoints: CGFloat {
        guard let mergedImage else { return 0 }
        return CGFloat(mergedImage.height) / backingScale
    }

    // MARK: - 私有状态

    private let captureRect: CGRect
    private let backingScale: CGFloat
    private let excludedWindowIDs: [CGWindowID]
    private let config: SessionConfig
    private let capture: RegionCapture
    private let findAlignment: AlignmentFinder
    private let diagnosticID: String

    /// 重计算（TIFF 生成 / Vision / 合并 / 像素检测）串行队列。
    private nonisolated let computeQueue = DispatchQueue(
        label: "com.omniforge.scroll-capture",
        qos: .userInitiated
    )

    // 帧状态
    private var shotA: CGImage?
    private var mergedImage: CGImage?

    // 固定元素检测
    private var headerHeightPx = 0
    private var headerDetectionDone = false
    private var rightMarginPx = 0
    private var rightMarginDetected = false

    // 自动停止计数
    private var consecutiveZeroShifts = 0
    private var hasScrolledOnce = false
    private let maxZeroShiftsBeforeStop = 6

    // 手动滚动监听与节流
    private var scrollMonitorGlobal: Any?
    private var scrollMonitorLocal: Any?
    private let manualCaptureInterval: TimeInterval = 0.15
    private var lastCaptureTime: TimeInterval = 0
    private var settlementTimer: Timer?
    private let settlementInterval: TimeInterval = 0.25

    /// 单帧在飞互斥：立即抓帧与 settle 补拍不并发；
    /// 补拍撞上在飞帧时挂起标志，待当前帧收尾后立即补跑。
    private var isProcessingFrame = false
    private var pendingSettledCapture = false

    /// 单帧处理结果：区分“不足门槛保留基线”与“零位移/失败”。
    private enum FrameProcessResult {
        case merged
        case belowMinShift
        case noMovementOrFailed
    }

    /// 滚动条检测结果：区分“无变化/不可判定”与“已确认无滚动条”。
    private enum RightMarginDetectionResult: Sendable {
        case undetermined
        case detected(Int)
        case none
    }

    // MARK: - Init

    init(
        captureRect: CGRect,
        scaleFactor: CGFloat,
        excludingWindowIDs: [CGWindowID] = [],
        config: SessionConfig = .standard,
        capture: RegionCapture? = nil,
        alignment: AlignmentFinder? = nil,
        diagnosticID: String? = nil
    ) {
        self.captureRect = captureRect
        self.backingScale = max(1, scaleFactor)
        self.excludedWindowIDs = excludingWindowIDs
        self.config = config
        self.diagnosticID = diagnosticID ?? String(UUID().uuidString.prefix(8))
        self.capture = capture ?? Self.defaultCapture
        self.findAlignment = alignment ?? Self.findAlignmentViaVision
    }

    /// 按需单帧采集：取排除列表首个窗口之下的合成器快照。
    /// 传入 rect 为全局 CG 坐标（顶左原点），与 CGWindowList 系 API 一致。
    private static let defaultCapture: RegionCapture = { rect, excludingWindowIDs in
        let listOption: CGWindowListOption = [.optionOnScreenBelowWindow]
        let windowID = excludingWindowIDs.first ?? kCGNullWindowID
        return CGWindowListCreateImage(rect, listOption, windowID, [.boundsIgnoreFraming])
    }

    /// 整帧 Vision 平移配准，返回 ty（正=底部露出新内容）。
    private static let findAlignmentViaVision: AlignmentFinder = { current, previous in
        let request = VNTranslationalImageRegistrationRequest(targetedCGImage: previous)
        let handler = VNImageRequestHandler(cgImage: current, options: [:])
        do {
            try handler.perform([request])
        } catch {
            return nil
        }
        guard let observation = request.results?.first as? VNImageTranslationAlignmentObservation else {
            return nil
        }
        return observation.alignmentTransform.ty
    }

    // MARK: - 会话生命周期

    func startSession() async {
        guard !isActive, !isCancelled, !isSessionStarting else { return }
        isSessionStarting = true
        defer { isSessionStarting = false }

        // 首帧 settle（冷启动容忍多轮重试）。
        guard let firstFrame = await captureSettledFrame() else {
            guard !isCancelled else { return }
            log("session-start-first-frame-failed")
            onSessionDone?(nil)
            return
        }
        guard !isCancelled else { return }

        isActive = true
        shotA = nil
        mergedImage = frameCappedToBudget(firstFrame)
        headerHeightPx = 0
        headerDetectionDone = false
        rightMarginPx = 0
        rightMarginDetected = false
        consecutiveZeroShifts = 0
        hasScrolledOnce = false
        stripCount = 1
        if let merged = mergedImage {
            stitchedPixelSize = CGSize(width: merged.width, height: merged.height)
        } else {
            stitchedPixelSize = .zero
        }

        log(
            "session-start",
            metadata: [
                "pixelSize": "\(firstFrame.width)x\(firstFrame.height)",
            ]
        )
        emitPreview()
        onStripAdded?(stripCount)

        startManualScrollMonitors()
    }

    /// 停止会话并交付拼接结果。首帧 settle 进行中（启动阶段）同样有效：
    /// 无图交付 nil，并置取消标志防止启动完成后会话复活。
    func stopSession() {
        guard isActive || isSessionStarting else { return }
        isCancelled = true
        isActive = false
        teardownDrivers()

        let finalImage = deliverableImage()
        log(
            "session-stop",
            metadata: [
                "strips": stripCount,
                "pixelSize": "\(Int(stitchedPixelSize.width))x\(Int(stitchedPixelSize.height))",
                "hasImage": finalImage != nil,
            ]
        )
        onSessionDone?(finalImage)
    }

    /// 取消会话：拆掉一切驱动，不交付任何图像。首帧 settle 进行中同样有效。
    func cancelSession() {
        isCancelled = true
        isActive = false
        teardownDrivers()
        log("session-cancel")
    }

    private func teardownDrivers() {
        settlementTimer?.invalidate()
        settlementTimer = nil
        pendingSettledCapture = false
        stopManualScrollMonitors()
    }

    /// 交付包装：像素尺寸换算 point 尺寸。
    private func deliverableImage() -> NSImage? {
        guard let mergedImage else { return nil }
        let ptSize = NSSize(
            width: CGFloat(mergedImage.width) / backingScale,
            height: CGFloat(mergedImage.height) / backingScale
        )
        return NSImage(cgImage: mergedImage, size: ptSize)
    }

    // MARK: - 手动滚动（事件驱动双速率）

    private func startManualScrollMonitors() {
        scrollMonitorGlobal = NSEvent.addGlobalMonitorForEvents(matching: .scrollWheel) {
            [weak self] _ in
            Task { @MainActor [weak self] in
                self?.onManualScrollEvent()
            }
        }
        scrollMonitorLocal = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) {
            [weak self] event in
            Task { @MainActor [weak self] in
                self?.onManualScrollEvent()
            }
            return event
        }
    }

    private func stopManualScrollMonitors() {
        if let scrollMonitorGlobal {
            NSEvent.removeMonitor(scrollMonitorGlobal)
            self.scrollMonitorGlobal = nil
        }
        if let scrollMonitorLocal {
            NSEvent.removeMonitor(scrollMonitorLocal)
            self.scrollMonitorLocal = nil
        }
        settlementTimer?.invalidate()
        settlementTimer = nil
    }

    /// 滚动事件到达：立即路径节流抓帧 + 重置 settlement 补拍定时器。
    private func onManualScrollEvent() {
        guard isActive else { return }

        // 滚动停止后补一张全 settle 帧（每次事件重置倒计时）。
        settlementTimer?.invalidate()
        settlementTimer = Timer.scheduledTimer(withTimeInterval: settlementInterval, repeats: false) {
            [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.processSettledFrame()
            }
        }

        // 滚动进行中：固定节流立即抓帧，不等待 settle——小选区下一次手势
        // 就可能滚过整个视口，等稳定会丢内容。
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastCaptureTime >= manualCaptureInterval else { return }
        lastCaptureTime = now
        Task { @MainActor [weak self] in
            await self?.processImmediateFrame()
        }
    }

    /// 当前比较基线：上一帧，或（会话首比较）拼接图顶部同高裁切。
    private func baselineFrame(matchingHeight height: Int) -> CGImage? {
        if let shotA { return shotA }
        guard let merged = mergedImage else { return nil }
        return merged.cropping(
            to: CGRect(x: 0, y: 0, width: merged.width, height: min(height, merged.height))
        )
    }

    /// 手动滚动中的立即抓帧：拿来当前画面直接尝试拼接（测试驱动点）。
    @discardableResult
    func processImmediateFrame() async -> Bool {
        guard isActive, !isProcessingFrame else { return false }
        isProcessingFrame = true
        defer { finishFrameProcessing() }

        guard let currentFrame = captureFrame() else { return false }
        guard let previousFrame = baselineFrame(matchingHeight: currentFrame.height) else {
            shotA = currentFrame
            return false
        }
        return await processFrame(current: currentFrame, previous: previousFrame, settled: false) == .merged
    }

    /// 停止后的全 settle 补拍；维护零位移自动停止计数（测试驱动点）。
    @discardableResult
    func processSettledFrame() async -> Bool {
        guard isActive else { return false }
        guard !isProcessingFrame else {
            // 不静默丢弃停止补拍：等当前在飞帧结束后补跑，保住末尾惯性滑行内容。
            pendingSettledCapture = true
            return false
        }
        isProcessingFrame = true
        defer { finishFrameProcessing() }

        guard let currentFrame = await captureSettledFrame() else { return false }
        guard isActive, !isCancelled else { return false }
        guard let previousFrame = baselineFrame(matchingHeight: currentFrame.height) else {
            shotA = currentFrame
            return false
        }
        let result = await processFrame(current: currentFrame, previous: previousFrame, settled: true)
        guard isActive, !isCancelled else { return result == .merged }

        // 零位移自动停止判定：仅真正零位移/配准或合并失败才累加；
        // 正向微位移（belowMinShift）保留基线等待累积，不误判为触底。
        if result == .noMovementOrFailed {
            consecutiveZeroShifts += 1
            if hasScrolledOnce, consecutiveZeroShifts >= maxZeroShiftsBeforeStop {
                log("auto-stop-zero-shifts", metadata: ["count": consecutiveZeroShifts])
                stopSession()
            }
        }
        return result == .merged
    }

    /// 释放单帧互斥锁，并在有挂起补拍时立刻调度下一轮 settle 捕获。
    private func finishFrameProcessing() {
        isProcessingFrame = false
        guard pendingSettledCapture, isActive, !isCancelled else {
            pendingSettledCapture = false
            return
        }
        pendingSettledCapture = false
        Task { @MainActor [weak self] in
            await self?.processSettledFrame()
        }
    }

    // MARK: - 采集与 settle

    private func captureFrame() -> CGImage? {
        capture(captureRect, excludedWindowIDs)
    }

    /// 轮询抓帧直到连续两帧 TIFF 表示字节级完全相等（内容真正停止渲染），
    /// 或重试耗尽返回最后一帧。重试 30 次，10ms 起 ×1.5 退避至 80ms。
    private func captureSettledFrame() async -> CGImage? {
        var previousTIFF: Data?
        var previousFrame: CGImage?
        var waitNs: UInt64 = 10_000_000

        for _ in 0..<30 {
            guard !isCancelled, isSessionStarting || isActive else { return nil }

            guard let frame = captureFrame() else {
                try? await Task.sleep(nanoseconds: 30_000_000)
                continue
            }

            let tiff = await computeOnQueue {
                NSBitmapImageRep(cgImage: frame).tiffRepresentation
            }
            guard let currentTIFF = tiff else {
                try? await Task.sleep(nanoseconds: waitNs)
                waitNs = min(waitNs * 3 / 2, 80_000_000)
                continue
            }

            if let previousTIFF, currentTIFF == previousTIFF {
                return frame
            }

            previousTIFF = currentTIFF
            previousFrame = frame
            try? await Task.sleep(nanoseconds: waitNs)
            waitNs = min(waitNs * 3 / 2, 80_000_000)
        }

        return previousFrame
    }

    // MARK: - 帧处理核心

    /// 单帧比较与合入。返回细分处理结果以区分“微位移待累积”与“零位移/失败”。
    private func processFrame(current: CGImage, previous: CGImage, settled: Bool) async -> FrameProcessResult {
        if config.frozenDetectionEnabled, !rightMarginDetected {
            await detectRightMargin(current: current, previous: previous)
            guard isActive, !isCancelled else { return .noMovementOrFailed }
        }

        guard let shift = await visionShift(current: current, previous: previous) else {
            guard isActive, !isCancelled else { return .noMovementOrFailed }
            // 配准失败：基线前移，丢弃该帧。
            shotA = current
            return .noMovementOrFailed
        }
        guard isActive, !isCancelled else { return .noMovementOrFailed }

        let offsetPx = Int(round(shift))
        guard offsetPx > 0 else {
            // 向上滚/无位移：基线前移、丢弃（不支持回裁）。
            shotA = current
            return .noMovementOrFailed
        }

        // 最小位移门槛：
        // - 立即抓帧（滚动中）：不足帧高 10% 不拼也不更新基线，让位移累积到下一帧。
        // - settle 补拍（停稳静止）：允许 ≥2px 合入，保留慢速单格滚动和底部不足 10% 的尾巴；
        //   仅 1px 抖动视作未达门槛，不误计零位移。
        let minShift = settled ? 2 : (current.height / 10)
        if offsetPx < minShift {
            return .belowMinShift
        }

        consecutiveZeroShifts = 0
        hasScrolledOnce = true

        if config.frozenDetectionEnabled, !headerDetectionDone {
            await detectHeader(current: current, previous: previous, shiftPx: offsetPx)
            guard isActive, !isCancelled else { return .noMovementOrFailed }
        }

        // 1px 遮缝：新条多覆盖一行，遮住接缝处的亚像素渲染差。
        let safeOffset = max(1, offsetPx - 1)
        let mergedOK = await mergeNewContent(currentFrame: current, offsetPx: safeOffset)
        guard isActive, !isCancelled else { return .noMovementOrFailed }
        guard mergedOK else {
            // 合并失败（画布分配失败/预算耗尽）：保留最近有效结果，不计数。
            shotA = current
            return .noMovementOrFailed
        }

        shotA = current
        stripCount += 1
        log(
            "frame-merged",
            metadata: [
                "offsetPx": offsetPx,
                "safeOffset": safeOffset,
                "settled": settled,
                "strips": stripCount,
            ]
        )
        emitPreview()
        onStripAdded?(stripCount)
        // 预算用尽：自动完成并交付当前有效结果（明确原因，区别于触底停止）。
        if let merged = mergedImage,
           merged.height >= allowedStitchHeight(width: merged.width) {
            log(
                "auto-stop-height-budget",
                metadata: [
                    "pixelSize": "\(merged.width)x\(merged.height)",
                    "maxScrollHeight": config.maxScrollHeight,
                    "maxTotalBytes": config.maxTotalBytes,
                ]
            )
            stopSession()
        }
        return .merged
    }

    /// 整帧 Vision 平移配准；配准前裁掉吸顶头部与滚动条（快照检测状态
    /// 后在队列上执行裁剪与配准）。
    private func visionShift(current: CGImage, previous: CGImage) async -> CGFloat? {
        let maxCropY = current.height / 5
        let cropY = headerDetectionDone ? min(headerHeightPx, maxCropY) : 0
        let cropW = current.width - rightMarginPx
        let cropH = current.height - cropY
        let shouldCrop = cropY > 0 || rightMarginPx > 0
        let alignment = findAlignment

        return await computeOnQueue { () -> CGFloat? in
            guard !shouldCrop else {
                guard cropH > 20, cropW > 20 else { return nil }
                let cropRect = CGRect(x: 0, y: cropY, width: cropW, height: cropH)
                guard let croppedCurrent = current.cropping(to: cropRect),
                      let croppedPrevious = previous.cropping(to: cropRect)
                else { return nil }
                return alignment(croppedCurrent, croppedPrevious)
            }
            return alignment(current, previous)
        }
    }

    // MARK: - 固定元素检测

    /// 滚动条检测（一次性，须在画面发生明显变化后锁定）：右缘向左逐列 SAD，
    /// 列均值差 >8 记为动区；仅在扫描上限前碰到静止左界且宽度 3...40px 才合法
    /// （防止窄选区把整片滚动正文误判为滚动条），生效宽度 = 检出宽 + 4px 余量。
    private func detectRightMargin(current: CGImage, previous: CGImage) async {
        let result = await detectRightMarginValue(current: current, previous: previous)
        guard isActive, !isCancelled else { return }
        switch result {
        case .undetermined:
            // 画面尚无变化或缓冲不可用：不锁死，留待后续有效帧再测。
            return
        case .none:
            rightMarginDetected = true
            rightMarginPx = 0
            log("scrollbar-detection", metadata: ["committedWidth": 0])
        case let .detected(width):
            rightMarginDetected = true
            rightMarginPx = width
            log("scrollbar-detection", metadata: ["committedWidth": width])
        }
    }

    private nonisolated func detectRightMarginValue(
        current: CGImage,
        previous: CGImage
    ) async -> RightMarginDetectionResult {
        await computeOnQueue {
            guard current.width == previous.width,
                  current.height == previous.height,
                  let curBuffer = Self.pixelBuffer(of: current),
                  let prevBuffer = Self.pixelBuffer(of: previous)
            else { return .undetermined }

            let w = current.width
            let h = current.height
            let curData = curBuffer.bytePtr
            let prevData = prevBuffer.bytePtr
            // 两帧各自按真实行跨度与长度寻址，避免对齐填充不同时逐行错位。
            let curBytesPerRow = curBuffer.bytesPerRow
            let prevBytesPerRow = prevBuffer.bytesPerRow
            let curTotalBytes = curBuffer.totalBytes
            let prevTotalBytes = prevBuffer.totalBytes

            let rowStart = h * 2 / 10
            let rowEnd = h * 8 / 10
            let rowStep = max(1, (rowEnd - rowStart) / 40)

            var scrollbarWidth = 0
            var sawMotion = false
            var hitQuietBoundary = false
            let maxScanCols = min(50, w / 8)

            for colOffset in 0..<maxScanCols {
                let col = w - 1 - colOffset
                var sad: UInt64 = 0
                var samples = 0

                for row in stride(from: rowStart, to: rowEnd, by: rowStep) {
                    let curIdx = row * curBytesPerRow + col * 4
                    let prevIdx = row * prevBytesPerRow + col * 4
                    guard curIdx + 2 < curTotalBytes, prevIdx + 2 < prevTotalBytes else { continue }
                    sad += UInt64(
                        abs(Int(curData[curIdx]) - Int(prevData[prevIdx]))
                            + abs(Int(curData[curIdx + 1]) - Int(prevData[prevIdx + 1]))
                            + abs(Int(curData[curIdx + 2]) - Int(prevData[prevIdx + 2]))
                    )
                    samples += 1
                }
                guard samples > 0 else { continue }
                if sad / UInt64(samples) > 8 {
                    scrollbarWidth = colOffset + 1
                    sawMotion = true
                } else if scrollbarWidth > 0 {
                    hitQuietBoundary = true
                    break
                }
            }

            if scrollbarWidth > 0 {
                // 窄选区 w<=320 时 maxScanCols<=40，必须确认在上限前遇到静止边界，
                // 否则整段滚动正文都会被误判成滚动条裁掉。
                if hitQuietBoundary, scrollbarWidth >= 3, scrollbarWidth <= 40 {
                    return .detected(scrollbarWidth + 4)
                }
                return .none
            }

            // 右缘无动区时抽样主区确认画面确实发生过滚动变化；静止帧不锁死检测。
            let bodyEnd = max(0, w - maxScanCols)
            if bodyEnd > 0 {
                let sampleCount = min(5, bodyEnd)
                let colStep = max(1, bodyEnd / sampleCount)
                for col in stride(from: colStep / 2, to: bodyEnd, by: colStep) {
                    var sad: UInt64 = 0
                    var samples = 0
                    for row in stride(from: rowStart, to: rowEnd, by: rowStep) {
                        let curIdx = row * curBytesPerRow + col * 4
                        let prevIdx = row * prevBytesPerRow + col * 4
                        guard curIdx + 2 < curTotalBytes, prevIdx + 2 < prevTotalBytes else { continue }
                        sad += UInt64(
                            abs(Int(curData[curIdx]) - Int(prevData[prevIdx]))
                                + abs(Int(curData[curIdx + 1]) - Int(prevData[prevIdx + 1]))
                                + abs(Int(curData[curIdx + 2]) - Int(prevData[prevIdx + 2]))
                        )
                        samples += 1
                    }
                    if samples > 0, sad / UInt64(samples) > 8 {
                        sawMotion = true
                        break
                    }
                }
            }

            return sawMotion ? .none : .undetermined
        }
    }

    /// 吸顶头部检测（单次采纳）：有效位移 >5 触发；自顶向下逐行 SAD，
    /// 首个动行为冻结区下界；行数 ≥10 且 <60% 帧高即采纳。
    private func detectHeader(current: CGImage, previous: CGImage, shiftPx: Int) async {
        guard shiftPx > 5 else { return }
        let frozenRows = await detectHeaderValue(
            current: current,
            previous: previous,
            rightMarginPx: rightMarginPx
        )
        guard isActive, !isCancelled else { return }
        guard let frozenRows else {
            // 整帧冻结（两帧无可区分内容）：留待下次再测。
            return
        }

        headerDetectionDone = true
        if frozenRows >= 10, frozenRows < (current.height * 6 / 10) {
            headerHeightPx = frozenRows
            log("header-detection", metadata: ["frozenRows": frozenRows, "committed": true])
        } else {
            // 冻结区过小（无头部）或占帧高六成以上（不可信）都按无头部处理。
            headerHeightPx = 0
            log("header-detection", metadata: ["frozenRows": frozenRows, "committed": false])
        }
    }

    /// 返回自顶向下的首个动行（整帧无动行返回 nil）。行内横向每 4 像素采样。
    private nonisolated func detectHeaderValue(
        current: CGImage,
        previous: CGImage,
        rightMarginPx: Int
    ) async -> Int? {
        await computeOnQueue {
            guard current.width == previous.width,
                  current.height == previous.height,
                  let curBuffer = Self.pixelBuffer(of: current),
                  let prevBuffer = Self.pixelBuffer(of: previous)
            else { return nil }

            let w = current.width
            let h = current.height
            let curData = curBuffer.bytePtr
            let prevData = prevBuffer.bytePtr
            // 两帧各自按真实行跨度与长度寻址，避免对齐填充不同时逐行错位。
            let curBytesPerRow = curBuffer.bytesPerRow
            let prevBytesPerRow = prevBuffer.bytesPerRow
            let curTotalBytes = curBuffer.totalBytes
            let prevTotalBytes = prevBuffer.totalBytes
            let compareBytes = max(4, w - rightMarginPx) * 4
            let colByteStep = 4 * 4 // 每 4 像素采样一列

            for row in 0..<h {
                var rowSAD: UInt64 = 0
                var samples = 0
                let curRowOffset = row * curBytesPerRow
                let prevRowOffset = row * prevBytesPerRow
                for col in stride(from: 0, to: compareBytes, by: colByteStep) {
                    let curIdx = curRowOffset + col
                    let prevIdx = prevRowOffset + col
                    guard curIdx + 2 < curTotalBytes, prevIdx + 2 < prevTotalBytes else { continue }
                    rowSAD += UInt64(
                        abs(Int(curData[curIdx]) - Int(prevData[prevIdx]))
                            + abs(Int(curData[curIdx + 1]) - Int(prevData[prevIdx + 1]))
                            + abs(Int(curData[curIdx + 2]) - Int(prevData[prevIdx + 2]))
                    )
                    samples += 1
                }
                guard samples > 0 else { continue }
                if rowSAD / UInt64(samples) > 8 {
                    return row
                }
            }
            return nil
        }
    }

    /// CGImage 原始像素的受控访问缓冲：持有 CFData 所有者与真实行跨度。
    /// 消费者在作用域内持有本值即可保证字节指针有效（修复仅返回裸指针导致的释放后访问）。
    private struct PixelBuffer {
        let data: CFData
        let bytesPerRow: Int
        let width: Int
        let height: Int

        var bytePtr: UnsafePointer<UInt8> { CFDataGetBytePtr(data) }
        var totalBytes: Int { CFDataGetLength(data) }
    }

    /// 取图像像素缓冲：32 位/像素直接取数据提供器（保留真实行跨度），
    /// 其他格式统一绘制到受控 BGRA 上下文转换。
    private nonisolated static func pixelBuffer(of image: CGImage) -> PixelBuffer? {
        if image.bitsPerPixel == 32 {
            guard let provider = image.dataProvider,
                  let data = provider.data,
                  image.bytesPerRow > 0,
                  image.width > 0, image.height > 0,
                  CFDataGetLength(data) >= image.bytesPerRow * image.height
            else { return nil }
            return PixelBuffer(
                data: data,
                bytesPerRow: image.bytesPerRow,
                width: image.width,
                height: image.height
            )
        }
        return convertedPixelBuffer(of: image)
    }

    /// 非预期格式（非 32bpp）的兜底：绘制到受控 BGRA 上下文取得统一缓冲。
    private nonisolated static func convertedPixelBuffer(of image: CGImage) -> PixelBuffer? {
        let width = image.width
        let height = image.height
        guard width > 0, height > 0 else { return nil }
        let bytesPerRow = width * 4
        let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue
            | CGBitmapInfo.byteOrder32Little.rawValue
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: bitmapInfo
        ) else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let raw = context.data else { return nil }
        let cfData = CFDataCreate(
            nil,
            raw.assumingMemoryBound(to: UInt8.self),
            bytesPerRow * height
        )
        return cfData.map {
            PixelBuffer(data: $0, bytesPerRow: bytesPerRow, width: width, height: height)
        }
    }

    // MARK: - 增量合并

    /// 立即增量合并：旧图在上、新内容在下。检出吸顶头部或发生预算截断时，
    /// 从新内容起始行（`height - requestedRows`）精确裁取 `newRows` 行贴入底部，
    /// 避免截断时覆盖旧图或跳过中间内容；否则整帧绘制（自然覆盖重叠区）。
    /// 返回是否成功合入；画布创建失败或预算耗尽返回 false（保留最近有效结果）。
    private func mergeNewContent(currentFrame: CGImage, offsetPx: Int) async -> Bool {
        guard let existing = mergedImage else {
            mergedImage = currentFrame
            stitchedPixelSize = CGSize(width: currentFrame.width, height: currentFrame.height)
            return true
        }

        let width = currentFrame.width
        let existingHeight = existing.height
        let requestedRows = offsetPx
        guard requestedRows > 0, requestedRows <= currentFrame.height else { return false }

        // 高度与字节预算：已到上限不再合并；超出部分只接收预算内的行。
        let allowedTotalHeight = allowedStitchHeight(width: width)
        guard existingHeight < allowedTotalHeight else {
            log("height-budget-exhausted", metadata: ["allowed": allowedTotalHeight])
            return false
        }
        let newRows = min(requestedRows, allowedTotalHeight - existingHeight)

        let cropStripOnly = (headerDetectionDone && headerHeightPx > 0) || (newRows < requestedRows)
        guard let merged = await renderMerged(
            existing: existing,
            currentFrame: currentFrame,
            width: width,
            existingHeight: existingHeight,
            requestedRows: requestedRows,
            newRows: newRows,
            cropStripOnly: cropStripOnly
        ) else { return false }
        guard isActive, !isCancelled else { return false }

        mergedImage = merged
        stitchedPixelSize = CGSize(width: width, height: existingHeight + newRows)
        return true
    }

    /// 预算内允许的拼接总高（px）：高度上限与总字节预算（BGRA）取小，乘法带溢出检查。
    private func allowedStitchHeight(width: Int) -> Int {
        var allowed = config.maxScrollHeight
        guard width > 0 else { return 0 }
        let (bytesPerRow, rowOverflow) = width.multipliedReportingOverflow(by: 4)
        guard !rowOverflow else { return 0 }
        let byteCapHeight = config.maxTotalBytes / max(bytesPerRow, 1)
        allowed = min(allowed, Int(clamping: byteCapHeight))
        return max(allowed, 0)
    }

    /// 首帧预算裁剪：视口本身超预算（超大屏 + 极端缩放的罕见组合）时保留顶部、裁掉底部。
    /// `CGImage.cropping(to:)` 为左上原点，因此从 `y: 0` 起裁。
    private func frameCappedToBudget(_ frame: CGImage) -> CGImage {
        let allowed = allowedStitchHeight(width: frame.width)
        guard frame.height > allowed else { return frame }
        log(
            "first-frame-capped",
            metadata: [
                "pixelSize": "\(frame.width)x\(frame.height)",
                "allowed": allowed,
            ]
        )
        return frame.cropping(
            to: CGRect(x: 0, y: 0, width: frame.width, height: allowed)
        ) ?? frame
    }

    private nonisolated func renderMerged(
        existing: CGImage,
        currentFrame: CGImage,
        width: Int,
        existingHeight: Int,
        requestedRows: Int,
        newRows: Int,
        cropStripOnly: Bool
    ) async -> CGImage? {
        await computeOnQueue {
            let totalHeight = existingHeight + newRows
            // 画布色彩空间固定 sRGB（不取 existing.colorSpace）：灰度等非 RGB 空间
            // 与 32bpp BGRA 位图组合不被 Quartz 支持，会使上下文创建失败静默丢帧。
            let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)
                ?? CGColorSpaceCreateDeviceRGB()
            let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue
                | CGBitmapInfo.byteOrder32Little.rawValue

            guard let context = CGContext(
                data: nil,
                width: width,
                height: totalHeight,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: colorSpace,
                bitmapInfo: bitmapInfo
            ) else { return nil }

            // CGContext 原点在左下：旧图画在高位（顶部），新内容在低位（底部）。
            context.draw(existing, in: CGRect(x: 0, y: newRows, width: width, height: existingHeight))

            if cropStripOnly {
                // 有吸顶头部或预算截断：从新内容起始行（左上原点 y = height - requestedRows）
                // 取紧接旧图末尾的 newRows 行贴入底部，既不重复吸顶区也不跳过中间内容。
                let stripY = currentFrame.height - requestedRows
                guard stripY >= 0,
                      let strip = currentFrame.cropping(
                          to: CGRect(x: 0, y: stripY, width: width, height: newRows)
                      )
                else { return nil }
                context.draw(strip, in: CGRect(x: 0, y: 0, width: width, height: newRows))
            } else {
                context.draw(
                    currentFrame,
                    in: CGRect(x: 0, y: 0, width: width, height: currentFrame.height)
                )
            }

            return context.makeImage()
        }
    }

    // MARK: - 预览

    private func emitPreview() {
        guard let mergedImage else { return }
        let ptSize = NSSize(
            width: CGFloat(mergedImage.width) / backingScale,
            height: CGFloat(mergedImage.height) / backingScale
        )
        onPreviewUpdated?(NSImage(cgImage: mergedImage, size: ptSize))
    }

    // MARK: - 队列桥与日志

    /// 把重计算派发到串行队列（TIFF/Vision/合并/像素检测），返回结果值。
    private nonisolated func computeOnQueue<T: Sendable>(
        _ work: @escaping @Sendable () -> T
    ) async -> T {
        await withCheckedContinuation { continuation in
            computeQueue.async {
                continuation.resume(returning: work())
            }
        }
    }

    private func log(_ event: String, metadata: [String: Any] = [:]) {
        var fields = metadata
        fields["session"] = diagnosticID
        fields["strips"] = stripCount
        let summary = fields
            .map { "\($0.key)=\($0.value)" }
            .sorted()
            .joined(separator: " ")
        Self.logger.debug("scroll-capture \(event, privacy: .public) \(summary, privacy: .public)")
    }
}
