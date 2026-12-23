import AppKit
import CoreGraphics
import Foundation
import os.log

/// 单钉图生命周期与交互：状态全部挂在实例上。
/// 窗口形态参考 Shelf 浮动面板（borderless / floating / canJoinAllSpaces）。
@MainActor
final class PinnedScreenshotWindowController: NSObject, NSWindowDelegate {
    private static let logger = Logger(subsystem: "com.omniforge.app", category: "PinnedScreenshot")
    private static let scaleIndicatorDuration: TimeInterval = 0.8
    private static let shadowInset: CGFloat = PinnedScreenshotGeometry.shadowInset

    let id: UUID
    let createdAt: Date
    private let image: CGImage
    private let pointPixelScale: CGFloat
    private let baseResult: ScreenshotResult?
    private let pipeline: ScreenshotResultPipeline
    private let onClose: (UUID) -> Void

    private(set) var state: PinnedScreenshotState
    private(set) var isSelected = false
    private(set) var isClosed = false
    /// 最近一次用户可见操作错误（右键复制/保存失败等）；成功时清空。
    private(set) var lastError: String?
    /// T15 L10n 注入（默认英文，Factory 注入运行时语言）。
    var stringsProvider: () -> Strings = { .en }
    /// 单击/触摸通知：Registry 据此选中钉图，使其成为唯一的 ESC 关闭目标。
    var onTouch: ((UUID) -> Void)?

    private var panel: NSPanel?
    private var contentView: PinnedScreenshotContentView?
    /// 外观偏好注入（Registry 接线）；nil=未接线，窗口跟随系统。
    weak var appearance: AppearanceSettings?
    private var dragStartOrigin: CGPoint?
    private var dragStartEventLocation: CGPoint?
    private var scaleIndicatorHideWorkItem: DispatchWorkItem?

    init(
        id: UUID,
        image: CGImage,
        pointPixelScale: CGFloat,
        baseResult: ScreenshotResult?,
        pipeline: ScreenshotResultPipeline,
        createdAt: Date = Date(),
        initialState: PinnedScreenshotState = PinnedScreenshotState(),
        suppressesWindowDisplay: Bool = (NSClassFromString("XCTestCase") != nil),
        onClose: @escaping (UUID) -> Void
    ) {
        self.id = id
        self.image = image
        self.pointPixelScale = pointPixelScale
        self.baseResult = baseResult
        self.pipeline = pipeline
        self.createdAt = createdAt
        self.state = initialState
        self.suppressesWindowDisplay = suppressesWindowDisplay
        self.onClose = onClose
        super.init()
    }

    let suppressesWindowDisplay: Bool

    var handle: PinnedScreenshotHandle {
        PinnedScreenshotHandle(
            id: id,
            createdAt: createdAt,
            isLocked: state.isLocked,
            isClickThrough: state.isClickThrough,
            opacity: state.opacity,
            scale: state.scale,
            pixelWidth: image.width,
            pixelHeight: image.height
        )
    }

    var isVisible: Bool { panel?.isVisible == true }

    /// 判断本地鼠标事件是否由当前贴图面板接收，供注册表维护 ESC 选中状态。
    func owns(_ window: NSWindow?) -> Bool {
        panel === window
    }

    /// 展示钉图；几何无效时明确失败。
    /// - Parameters:
    ///   - preferredScreenFrame: 结果所属屏（决定可见区）。
    ///   - preferredOrigin: 可选的屏幕原点（AppKit 坐标）。非 nil 时按原位钉住，
    ///     仅 clamp 到可见区，不强制居中（参照 capcap `PinLauncher.pin(image:at:)`）。
    func present(preferredScreenFrame: CGRect?, preferredOrigin: NSPoint? = nil) throws {
        guard !isClosed else {
            throw PinnedScreenshotError.alreadyClosed(id)
        }
        guard let natural = PinnedScreenshotGeometry.naturalDisplaySize(
            pixelWidth: image.width,
            pixelHeight: image.height,
            pointPixelScale: pointPixelScale
        ) else {
            throw PinnedScreenshotError.invalidGeometry
        }

        // 参照 capcap：只缩小适应屏幕，不放大（ratio ≤ 1）。
        // state.scale 初值默认为 1，故初始 displaySize = natural（自然尺寸）。
        let visible = Self.visibleFrame(preferredScreenFrame: preferredScreenFrame)
        let displaySize = CGSize(
            width: natural.width * state.scale,
            height: natural.height * state.scale
        )
        let clampedSize = PinnedScreenshotGeometry.fittedSize(for: displaySize, in: visible)
        guard clampedSize.width > 0, clampedSize.height > 0 else {
            throw PinnedScreenshotError.invalidGeometry
        }
        // 同步 scale 到缩放后尺寸（只可能 ≤ 1）
        if let synced = PinnedScreenshotGeometry.scale(
            displaySize: clampedSize,
            pixelWidth: image.width,
            pixelHeight: image.height,
            pointPixelScale: pointPixelScale
        ) {
            state.scale = synced
        }

        guard let imageFrame = PinnedScreenshotGeometry.frameFittingVisibleArea(
            size: clampedSize,
            preferredOrigin: preferredOrigin,
            visibleFrame: visible
        ) else {
            throw PinnedScreenshotError.invalidGeometry
        }

        // 外扩透明边距承载双层描边与自绘柔和阴影，保持图片本体精确对齐可见区与原位原点。
        let panelFrame = PinnedScreenshotGeometry.panelFrame(
            forImageFrame: imageFrame,
            shadowInset: Self.shadowInset
        )
        let panel = makePanel(frame: panelFrame)
        let content = PinnedScreenshotContentView(frame: NSRect(origin: .zero, size: panelFrame.size))
        content.image = image
        content.pointPixelScale = pointPixelScale
        content.shadowInset = Self.shadowInset
        content.imageOpacity = state.opacity
        content.isLocked = state.isLocked
        content.isClickThrough = state.isClickThrough
        content.isSelected = isSelected
        content.alphaValue = 1
        content.onDrag = { [weak self] event in
            self?.handleDrag(event)
        }
        content.onScrollWheel = { [weak self] event in
            self?.handleScroll(event)
        }
        content.onMagnify = { [weak self] event in
            self?.handleMagnify(event)
        }
        content.onRightMouseDown = { [weak self] event in
            self?.showContextMenu(event)
        }
        content.menuProvider = { [weak self] in
            self?.buildContextMenu()
        }
        content.onDoubleClick = { [weak self] in
            self?.close()
        }
        content.onTouch = { [weak self] in
            guard let self else { return }
            self.onTouch?(self.id)
        }

        panel.contentView = content
        panel.alphaValue = 1
        applyClickThrough(state.isClickThrough, to: panel)

        self.panel = panel
        self.contentView = content
        // 钉图窗口在外观白名单：偏好切换即时传导（截图业务固定色豁免）。
        appearance?.attach(panel)
        if !suppressesWindowDisplay {
            panel.orderFront(nil)
        }
    }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        cancelScaleIndicatorTimer()
        panel?.delegate = nil
        panel?.close()
        panel = nil
        contentView = nil
        onClose(id)
    }

    // MARK: - 状态 API

    func setLocked(_ locked: Bool) {
        state.setLocked(locked)
        contentView?.isLocked = locked
        contentView?.needsDisplay = true
    }

    func setClickThrough(_ clickThrough: Bool) {
        state.setClickThrough(clickThrough)
        contentView?.isClickThrough = clickThrough
        contentView?.needsDisplay = true
        if let panel {
            applyClickThrough(clickThrough, to: panel)
        }
    }

    func setSelected(_ selected: Bool) {
        guard isSelected != selected else { return }
        isSelected = selected
        contentView?.isSelected = selected
        contentView?.needsDisplay = true
    }

    func setOpacity(_ opacity: CGFloat) {
        state.setOpacity(opacity)
        // 仅淡化图片本体，保留边框与状态角标的可辨识度。
        contentView?.imageOpacity = state.opacity
        contentView?.alphaValue = 1
        contentView?.needsDisplay = true
    }

    func applyTranslation(_ delta: CGPoint) -> Bool {
        guard let applied = state.proposedTranslation(delta), let panel else { return false }
        var frame = panel.frame
        frame.origin.x += applied.x
        frame.origin.y += applied.y
        panel.setFrame(frame, display: true)
        return true
    }

    func applyScaleFactor(_ factor: CGFloat, anchor: PinnedScreenshotGeometry.ScaleAnchor = .windowCenter) -> Bool {
        guard factor.isFinite, factor > 0 else { return false }
        return applyScale(to: state.scale * factor, anchor: anchor)
    }

    /// 以原始自然尺寸为基准缩放到目标绝对比例，消除连乘漂移并与边长约束保持同步。
    func applyScale(
        to targetScale: CGFloat,
        anchor: PinnedScreenshotGeometry.ScaleAnchor = .windowCenter,
        showIndicator: Bool = true
    ) -> Bool {
        guard state.proposedScale(to: targetScale) != nil,
              let panel,
              let natural = PinnedScreenshotGeometry.naturalDisplaySize(
                  pixelWidth: image.width,
                  pixelHeight: image.height,
                  pointPixelScale: pointPixelScale
              ) else {
            return false
        }
        let currentImageFrame = PinnedScreenshotGeometry.imageFrame(
            forPanelFrame: panel.frame,
            shadowInset: Self.shadowInset
        )
        let imageAnchor: PinnedScreenshotGeometry.ScaleAnchor
        switch anchor {
        case .windowCenter:
            imageAnchor = .windowCenter
        case .localPoint(let point):
            imageAnchor = .localPoint(CGPoint(x: point.x - Self.shadowInset, y: point.y - Self.shadowInset))
        }
        guard let result = PinnedScreenshotGeometry.frameForScale(
            naturalSize: natural,
            currentFrame: currentImageFrame,
            targetScale: targetScale,
            anchor: imageAnchor
        ),
        abs(result.scale - state.scale) >= PinnedScreenshotGeometry.scaleEpsilon else {
            return false
        }
        _ = state.applyScale(result.scale)
        let newPanelFrame = PinnedScreenshotGeometry.panelFrame(
            forImageFrame: result.frame,
            shadowInset: Self.shadowInset
        )
        panel.setFrame(newPanelFrame, display: true)
        contentView?.frame = NSRect(origin: .zero, size: newPanelFrame.size)
        if showIndicator {
            showScaleIndicator(for: result.scale)
        }
        contentView?.needsDisplay = true
        return true
    }

    /// 还原到原始自然尺寸（100%）；超大图受最大边长约束。
    func resetScale(anchor: PinnedScreenshotGeometry.ScaleAnchor = .windowCenter) -> Bool {
        applyScale(to: PinnedScreenshotGeometry.defaultScale, anchor: anchor, showIndicator: true)
    }

    // MARK: - 复制 / 保存（复用 T3 管线）

    func copyImage() throws {
        do {
            _ = try pipeline.run(result: makeResultForPipeline(), intent: .copy)
        } catch let error as ScreenshotPipelineError {
            throw PinnedScreenshotError.copyFailed(String(describing: error))
        } catch {
            throw PinnedScreenshotError.copyFailed(String(describing: error))
        }
    }

    func saveImage() throws {
        do {
            _ = try pipeline.run(result: makeResultForPipeline(), intent: .save)
        } catch let error as ScreenshotPipelineError {
            throw PinnedScreenshotError.saveFailed(String(describing: error))
        } catch {
            throw PinnedScreenshotError.saveFailed(String(describing: error))
        }
    }

    // MARK: - NSWindowDelegate

    func windowWillClose(_ notification: Notification) {
        guard !isClosed else { return }
        isClosed = true
        cancelScaleIndicatorTimer()
        panel = nil
        contentView = nil
        onClose(id)
    }

    // MARK: - Private

    private func makePanel(frame: CGRect) -> NSPanel {
        let panel = NSPanel(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        // 阴影由内容视图在透明边距内自绘，关闭系统默认阴影避免双影发脏。
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        // macOS 26+ 起 orderFront/orderOut 默认带系统淡入淡出，钉图要求即时显隐。
        panel.animationBehavior = .none
        panel.isMovableByWindowBackground = false
        panel.delegate = self
        return panel
    }

    private func applyClickThrough(_ enabled: Bool, to panel: NSPanel) {
        panel.ignoresMouseEvents = enabled
    }

    private func handleDrag(_ event: NSEvent) {
        guard !state.isLocked, !state.isClickThrough, let panel else { return }
        switch event.type {
        case .leftMouseDown:
            dragStartOrigin = panel.frame.origin
            dragStartEventLocation = event.locationInWindow
            // 转全局
            dragStartEventLocation = panel.convertPoint(toScreen: event.locationInWindow)
        case .leftMouseDragged:
            guard let startOrigin = dragStartOrigin,
                  let startLoc = dragStartEventLocation else { return }
            let current = panel.convertPoint(toScreen: event.locationInWindow)
            let delta = CGPoint(x: current.x - startLoc.x, y: current.y - startLoc.y)
            guard state.proposedTranslation(delta) != nil else { return }
            var frame = panel.frame
            frame.origin = CGPoint(x: startOrigin.x + delta.x, y: startOrigin.y + delta.y)
            panel.setFrame(frame, display: true)
        case .leftMouseUp:
            dragStartOrigin = nil
            dragStartEventLocation = nil
        default:
            break
        }
    }

    private func handleScroll(_ event: NSEvent) {
        guard !state.isLocked, !state.isClickThrough else { return }
        // 忽略松手后的惯性阶段及结束/取消帧，避免手停图仍暴冲。
        let isMomentumOrFinished = !event.momentumPhase.isEmpty
            || event.phase == .ended
            || event.phase == .cancelled
        // 与 AnnotationCanvasView 一致：仅用 scrollingDeltaY 判向与取幅，不做设备方向二次反转。
        guard let targetScale = PinnedScreenshotGeometry.targetScaleAfterScroll(
            currentScale: state.scale,
            scrollingDeltaY: event.scrollingDeltaY,
            hasPreciseScrollingDeltas: event.hasPreciseScrollingDeltas,
            isMomentum: isMomentumOrFinished
        ) else {
            return
        }
        _ = applyScale(to: targetScale, anchor: .windowCenter, showIndicator: true)
    }

    private func handleMagnify(_ event: NSEvent) {
        guard !state.isLocked, !state.isClickThrough else { return }
        guard event.phase != .ended, event.phase != .cancelled else { return }
        guard let targetScale = PinnedScreenshotGeometry.targetScaleAfterMagnify(
            currentScale: state.scale,
            magnification: event.magnification
        ) else {
            return
        }
        _ = applyScale(to: targetScale, anchor: .windowCenter, showIndicator: true)
    }

    private func showScaleIndicator(for scale: CGFloat) {
        let percent = Int((scale * 100).rounded())
        contentView?.scaleIndicatorText = "\(percent)%"
        cancelScaleIndicatorTimer()
        let workItem = DispatchWorkItem { [weak self] in
            guard let self, !self.isClosed else { return }
            self.scaleIndicatorHideWorkItem = nil
            self.contentView?.scaleIndicatorText = nil
            self.contentView?.needsDisplay = true
        }
        scaleIndicatorHideWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.scaleIndicatorDuration, execute: workItem)
    }

    private func cancelScaleIndicatorTimer() {
        scaleIndicatorHideWorkItem?.cancel()
        scaleIndicatorHideWorkItem = nil
    }

    private var canResetToActualSize: Bool {
        guard !state.isLocked,
              let panel,
              let natural = PinnedScreenshotGeometry.naturalDisplaySize(
                  pixelWidth: image.width,
                  pixelHeight: image.height,
                  pointPixelScale: pointPixelScale
              ) else {
            return false
        }
        let currentImageFrame = PinnedScreenshotGeometry.imageFrame(
            forPanelFrame: panel.frame,
            shadowInset: Self.shadowInset
        )
        guard let result = PinnedScreenshotGeometry.frameForScale(
            naturalSize: natural,
            currentFrame: currentImageFrame,
            targetScale: PinnedScreenshotGeometry.defaultScale
        ) else {
            return false
        }
        return abs(result.scale - state.scale) >= PinnedScreenshotGeometry.scaleEpsilon
    }

    private func showContextMenu(_ event: NSEvent) {
        guard !state.isClickThrough, let contentView else { return }
        guard let menu = buildContextMenu() else { return }
        NSMenu.popUpContextMenu(menu, with: event, for: contentView)
    }

    private func buildContextMenu() -> NSMenu? {
        guard !state.isClickThrough else { return nil }
        let strings = stringsProvider()
        let menu = NSMenu()

        let copyItem = NSMenuItem(title: strings.screenshotPinMenuCopy, action: #selector(menuCopy), keyEquivalent: "")
        copyItem.target = self
        menu.addItem(copyItem)

        let saveItem = NSMenuItem(title: strings.screenshotPinMenuSave, action: #selector(menuSave), keyEquivalent: "")
        saveItem.target = self
        menu.addItem(saveItem)

        menu.addItem(.separator())

        let actualSizeItem = NSMenuItem(
            title: strings.screenshotPinMenuActualSize,
            action: #selector(menuResetScale),
            keyEquivalent: ""
        )
        actualSizeItem.target = self
        actualSizeItem.isEnabled = canResetToActualSize
        menu.addItem(actualSizeItem)

        let lockTitle = state.isLocked ? strings.screenshotPinMenuUnlock : strings.screenshotPinMenuLock
        let lockItem = NSMenuItem(title: lockTitle, action: #selector(menuToggleLock), keyEquivalent: "")
        lockItem.target = self
        menu.addItem(lockItem)

        let throughTitle = state.isClickThrough
            ? strings.screenshotPinMenuDisableClickThrough
            : strings.screenshotPinMenuClickThrough
        let throughItem = NSMenuItem(title: throughTitle, action: #selector(menuToggleClickThrough), keyEquivalent: "")
        throughItem.target = self
        menu.addItem(throughItem)

        // 透明度步进
        let opacityMenu = NSMenu()
        for value in [1.0, 0.8, 0.6, 0.4, 0.2] as [CGFloat] {
            let item = NSMenuItem(
                title: "\(Int(value * 100))%",
                action: #selector(menuSetOpacity(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = value
            item.state = abs(state.opacity - value) < 0.05 ? .on : .off
            opacityMenu.addItem(item)
        }
        let opacityItem = NSMenuItem(title: strings.screenshotPinMenuOpacity, action: nil, keyEquivalent: "")
        opacityItem.submenu = opacityMenu
        menu.addItem(opacityItem)

        menu.addItem(.separator())

        let closeItem = NSMenuItem(title: strings.screenshotPinMenuClose, action: #selector(menuClose), keyEquivalent: "")
        closeItem.target = self
        menu.addItem(closeItem)

        return menu
    }

    @objc private func menuCopy() {
        do {
            try copyImage()
            lastError = nil
        } catch {
            presentUserError(error, context: "pin copy failed")
        }
    }

    @objc private func menuSave() {
        do {
            try saveImage()
            lastError = nil
        } catch {
            presentUserError(error, context: "pin save failed")
        }
    }

    /// 右键菜单等用户操作失败：可观察 lastError + 系统蜂鸣，禁止仅日志静默。
    private func presentUserError(_ error: Error, context: String) {
        let message = String(describing: error)
        lastError = message
        Self.logger.error("\(context, privacy: .public): \(message, privacy: .public)")
        NSSound.beep()
    }

    @objc private func menuResetScale() {
        _ = resetScale()
    }

    @objc private func menuToggleLock() {
        setLocked(!state.isLocked)
    }

    @objc private func menuToggleClickThrough() {
        setClickThrough(!state.isClickThrough)
    }

    @objc private func menuSetOpacity(_ sender: NSMenuItem) {
        guard let value = sender.representedObject as? CGFloat else { return }
        setOpacity(value)
    }

    @objc private func menuClose() {
        close()
    }

    private func makeResultForPipeline() throws -> ScreenshotResult {
        if let baseResult {
            return try ScreenshotResult(
                mode: baseResult.mode,
                targetScreen: baseResult.targetScreen,
                selection: baseResult.selection,
                timestamp: baseResult.timestamp,
                pixelImage: image,
                windowInfo: baseResult.windowInfo
            )
        }
        let screen = CaptureTargetScreen(
            displayID: 0,
            frameInAppKitPoints: panel?.screen?.frame
                ?? NSScreen.main?.frame
                ?? CGRect(x: 0, y: 0, width: 1440, height: 900),
            pointPixelScale: pointPixelScale
        )
        return try ScreenshotResult(
            mode: .fullScreen,
            targetScreen: screen,
            selection: nil,
            timestamp: createdAt,
            pixelImage: image,
            windowInfo: nil
        )
    }

    /// 可见区域：优先结果所属屏，否则鼠标所在屏。
    private static func visibleFrame(preferredScreenFrame: CGRect?) -> CGRect {
        if let preferred = preferredScreenFrame,
           let match = NSScreen.screens.first(where: { $0.frame.equalTo(preferred) }) {
            return match.visibleFrame
        }
        if let preferred = preferredScreenFrame {
            // displayID/frame 可能因配置变化不完全相等：取含中心点的屏
            let center = CGPoint(x: preferred.midX, y: preferred.midY)
            if let match = NSScreen.screens.first(where: { $0.frame.contains(center) }) {
                return match.visibleFrame
            }
        }
        return screenWithMouse.visibleFrame
    }

    private static var screenWithMouse: NSScreen {
        let mouse = NSEvent.mouseLocation
        return NSScreen.screens.first { $0.frame.contains(mouse) }
            ?? NSScreen.main
            ?? NSScreen.screens[0]
    }
}

// MARK: - 内容视图

/// 绘制截图、透明外阴影、双层状态边框与状态角标；处理拖动/滚轮/右键。
final class PinnedScreenshotContentView: NSView {
    private static let badgeSize: CGFloat = 18
    private static let badgeInset: CGFloat = 6
    private static let badgeSpacing: CGFloat = 4
    private static let hitPadding: CGFloat = 3
    private static let dashPattern: [CGFloat] = [5, 3]

    var image: CGImage?
    var pointPixelScale: CGFloat = 2
    /// 图片外围透明阴影边距（默认 0 以兼容零边距直接构造视图的场景）。
    var shadowInset: CGFloat = 0
    /// 仅作用于图片本体的不透明度；边框与角标保持清晰可辨。
    var imageOpacity: CGFloat = 1
    var isLocked: Bool = false
    var isClickThrough: Bool = false
    var isSelected: Bool = false

    var onDrag: ((NSEvent) -> Void)?
    var onScrollWheel: ((NSEvent) -> Void)?
    var onMagnify: ((NSEvent) -> Void)?
    var onRightMouseDown: ((NSEvent) -> Void)?
    var menuProvider: (() -> NSMenu?)?
    /// 缩放时短暂显示的百分比提示文案（nil 时不绘制）
    var scaleIndicatorText: String?
    /// 双击关闭回调
    var onDoubleClick: (() -> Void)?
    /// 单击/触摸：用于选中钉图（ESC 关闭目标）
    var onTouch: (() -> Void)?

    override var isOpaque: Bool { false }
    override var acceptsFirstResponder: Bool { true }

    /// 截图本体在视图坐标系中的矩形。
    var imageRect: NSRect {
        guard shadowInset > 0 else { return bounds }
        let safeInset = min(shadowInset, max(0, min(bounds.width, bounds.height) / 2 - 1))
        return bounds.insetBy(dx: safeInset, dy: safeInset)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard shadowInset > 0 else { return super.hitTest(point) }
        // 仅图片本体与紧贴边框响应交互，纯透明阴影区放行。
        let local = superview.map { convert(point, from: $0) } ?? point
        guard imageRect.insetBy(dx: -Self.hitPadding, dy: -Self.hitPadding).contains(local) else {
            return nil
        }
        return super.hitTest(point)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let image else { return }

        let targetRect = imageRect
        guard targetRect.width > 0, targetRect.height > 0 else { return }
        let clampedOpacity = PinnedScreenshotGeometry.clampedOpacity(imageOpacity)

        if shadowInset > 0 {
            drawDropShadow(around: targetRect, imageOpacity: clampedOpacity)
        }

        // 与冻屏 / 标注预览一致：NSImage 负责 CGImage → AppKit 方向。
        // 禁止对正确方向的 CGImage 再做 translate + scale(y:-1)，否则钉图上下翻转。
        let nsImage = NSImage(cgImage: image, size: targetRect.size)
        nsImage.draw(in: targetRect, from: .zero, operation: .sourceOver, fraction: clampedOpacity)

        drawBorder(around: targetRect, imageOpacity: clampedOpacity)
        drawStatusBadges(in: targetRect)
        drawScaleIndicator(in: targetRect)
    }

    /// 双层柔和外阴影：先用 even-odd 裁剪剔除图片内部，防止半透明图片下透出阴影底色块。
    private func drawDropShadow(around targetRect: NSRect, imageOpacity: CGFloat) {
        let stateFactor: CGFloat = isClickThrough ? 0.55 : (isSelected ? 1.18 : 1.0)
        let opacityFactor = max(0.45, imageOpacity)
        let shadowScale = stateFactor * opacityFactor

        let layers: [(offsetY: CGFloat, blur: CGFloat, alpha: CGFloat)] = [
            // 环境悬浮影：建立远离桌面的浮层层次。
            (isSelected ? -6 : -5, isSelected ? 12 : 11, min(0.50, 0.36 * shadowScale)),
            // 接触影：强化图片边缘与底面边界。
            (-1.5, 3.0, min(0.44, 0.28 * shadowScale))
        ]

        guard let context = NSGraphicsContext.current else { return }
        context.saveGraphicsState()
        let clipPath = NSBezierPath()
        clipPath.appendRect(bounds)
        clipPath.appendRect(targetRect)
        clipPath.windingRule = .evenOdd
        clipPath.addClip()

        let caster = NSBezierPath(rect: targetRect)
        NSColor.black.setFill()
        for layer in layers {
            let shadow = NSShadow()
            shadow.shadowOffset = NSSize(width: 0, height: layer.offsetY)
            shadow.shadowBlurRadius = layer.blur
            shadow.shadowColor = NSColor.black.withAlphaComponent(layer.alpha)
            shadow.set()
            caster.fill()
        }
        context.restoreGraphicsState()
    }

    /// 双层高对比描边：有阴影边距时画在图片外侧（零像素遮挡），无边距时退回内侧兼容旧视图。
    private func drawBorder(around targetRect: NSRect, imageOpacity: CGFloat) {
        let borderAlpha = max(0.70, imageOpacity)
        let innerColor = NSColor.white.withAlphaComponent(0.88 * borderAlpha)
        let outerColor: NSColor
        let outerWidth: CGFloat

        if isLocked {
            outerColor = NSColor.systemOrange.withAlphaComponent(borderAlpha)
            outerWidth = 2.0
        } else if isClickThrough {
            outerColor = NSColor.systemTeal.withAlphaComponent(min(1.0, 0.95 * borderAlpha))
            outerWidth = 2.0
        } else if isSelected {
            outerColor = NSColor.controlAccentColor.withAlphaComponent(min(1.0, 0.95 * borderAlpha))
            outerWidth = 2.0
        } else {
            outerColor = NSColor.black.withAlphaComponent(0.32 * borderAlpha)
            outerWidth = 1.0
        }

        let dashed = isClickThrough
        if shadowInset >= 2 {
            // 外层描边：1pt 时居中 -1.5pt（覆盖 1~2pt），2pt 时居中 -2pt（覆盖 1~3pt），均不压住内层白边。
            let outerOffset = outerWidth >= 2 ? 2.0 : 1.5
            let outerPath = NSBezierPath(
                roundedRect: targetRect.insetBy(dx: -outerOffset, dy: -outerOffset),
                xRadius: outerWidth >= 2 ? 3.5 : 3.0,
                yRadius: outerWidth >= 2 ? 3.5 : 3.0
            )
            strokePath(outerPath, color: outerColor, lineWidth: outerWidth, dashed: dashed)

            let innerPath = NSBezierPath(
                roundedRect: targetRect.insetBy(dx: -0.5, dy: -0.5),
                xRadius: 2.0,
                yRadius: 2.0
            )
            strokePath(innerPath, color: innerColor, lineWidth: 1.0, dashed: dashed)
        } else {
            // 零边距兼容路径：绘于边界内侧 0.5pt，避免绘制溢出视图范围。
            let fallbackPath = NSBezierPath(
                roundedRect: targetRect.insetBy(dx: 0.5, dy: 0.5),
                xRadius: 2.0,
                yRadius: 2.0
            )
            let fallbackColor = (isLocked || isClickThrough || isSelected)
                ? outerColor
                : NSColor.white.withAlphaComponent(0.55 * borderAlpha)
            let fallbackWidth: CGFloat = (isLocked || isClickThrough || isSelected) ? 2.0 : 1.0
            strokePath(fallbackPath, color: fallbackColor, lineWidth: fallbackWidth, dashed: dashed)
        }
    }

    private func strokePath(_ path: NSBezierPath, color: NSColor, lineWidth: CGFloat, dashed: Bool) {
        path.lineWidth = lineWidth
        if dashed {
            path.setLineDash(Self.dashPattern, count: Self.dashPattern.count, phase: 0)
        }
        color.setStroke()
        path.stroke()
    }

    /// 右上角状态角标（独立于图片透明度），锁定与穿透共存时横向并排不重叠。
    private func drawStatusBadges(in targetRect: NSRect) {
        guard isLocked || isClickThrough else { return }
        guard min(targetRect.width, targetRect.height) >= Self.badgeSize + Self.badgeInset + 2 else {
            return
        }

        var nextRightX = targetRect.maxX - Self.badgeInset
        let topY = targetRect.maxY - Self.badgeInset - Self.badgeSize

        if isLocked {
            let rect = NSRect(x: nextRightX - Self.badgeSize, y: topY, width: Self.badgeSize, height: Self.badgeSize)
            drawBadge(
                in: rect,
                fillColor: NSColor.systemOrange,
                ringColor: NSColor.white.withAlphaComponent(0.6),
                symbolName: "lock.fill",
                fallbackText: "L"
            )
            nextRightX = rect.minX - Self.badgeSpacing
        }

        if isClickThrough, nextRightX - Self.badgeSize >= targetRect.minX + Self.badgeInset {
            let rect = NSRect(x: nextRightX - Self.badgeSize, y: topY, width: Self.badgeSize, height: Self.badgeSize)
            drawBadge(
                in: rect,
                fillColor: NSColor.black.withAlphaComponent(0.72),
                ringColor: NSColor.white.withAlphaComponent(0.75),
                symbolName: "cursorarrow.slash",
                fallbackText: "T"
            )
        }
    }

    private func drawBadge(
        in rect: NSRect,
        fillColor: NSColor,
        ringColor: NSColor,
        symbolName: String,
        fallbackText: String
    ) {
        guard let context = NSGraphicsContext.current else { return }
        context.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowOffset = NSSize(width: 0, height: -1)
        shadow.shadowBlurRadius = 2
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.32)
        shadow.set()

        let circle = NSBezierPath(ovalIn: rect)
        fillColor.setFill()
        circle.fill()
        context.restoreGraphicsState()

        ringColor.setStroke()
        circle.lineWidth = 0.75
        circle.stroke()

        let config = NSImage.SymbolConfiguration(pointSize: 10, weight: .semibold)
            .applying(NSImage.SymbolConfiguration(paletteColors: [.white]))
        if let symbol = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
            .withSymbolConfiguration(config) {
            let iconSize = symbol.size
            let maxSide: CGFloat = 11
            let scale = min(1.0, min(maxSide / max(iconSize.width, 1), maxSide / max(iconSize.height, 1)))
            let drawSize = NSSize(width: iconSize.width * scale, height: iconSize.height * scale)
            let iconRect = NSRect(
                x: rect.midX - drawSize.width / 2,
                y: rect.midY - drawSize.height / 2,
                width: drawSize.width,
                height: drawSize.height
            )
            symbol.draw(in: iconRect, from: .zero, operation: .sourceOver, fraction: 1.0)
        } else {
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.boldSystemFont(ofSize: 11),
                .foregroundColor: NSColor.white
            ]
            let str = fallbackText as NSString
            let size = str.size(withAttributes: attrs)
            str.draw(
                at: CGPoint(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2),
                withAttributes: attrs
            )
        }
    }

    private func drawScaleIndicator(in targetRect: NSRect) {
        guard let text = scaleIndicatorText, !text.isEmpty else { return }
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .semibold),
            .foregroundColor: NSColor.white
        ]
        let nsText = text as NSString
        let textSize = nsText.size(withAttributes: attrs)
        let padX: CGFloat = 7
        let padY: CGFloat = 3
        let pillWidth = min(textSize.width + padX * 2, max(0, targetRect.width - 4))
        let pillHeight = min(textSize.height + padY * 2, max(0, targetRect.height - 4))
        if pillWidth > 0, pillHeight > 0 {
            let pill = NSRect(
                x: targetRect.midX - pillWidth / 2,
                y: targetRect.midY - pillHeight / 2,
                width: pillWidth,
                height: pillHeight
            )
            NSColor.black.withAlphaComponent(0.68).setFill()
            NSBezierPath(roundedRect: pill, xRadius: pillHeight / 2, yRadius: pillHeight / 2).fill()
            nsText.draw(
                at: CGPoint(
                    x: pill.midX - textSize.width / 2,
                    y: pill.midY - textSize.height / 2
                ),
                withAttributes: attrs
            )
        }
    }

    override func mouseDown(with event: NSEvent) {
        // 双击直接关闭；单击先标记最近交互，再进入拖拽流程
        if event.clickCount >= 2 {
            onDoubleClick?()
            return
        }
        onTouch?()
        onDrag?(event)
    }

    override func mouseDragged(with event: NSEvent) {
        onDrag?(event)
    }

    override func mouseUp(with event: NSEvent) {
        onDrag?(event)
    }

    override func scrollWheel(with event: NSEvent) {
        onScrollWheel?(event)
    }

    override func magnify(with event: NSEvent) {
        onMagnify?(event)
    }

    override func rightMouseDown(with event: NSEvent) {
        onTouch?()
        onRightMouseDown?(event)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        menuProvider?()
    }
}

// MARK: - 测试钩子

extension PinnedScreenshotWindowController {
    /// 测试用：暴露钉图面板建窗产物（与 present 同一建窗路径）。
    func makePanelForTesting(frame: CGRect) -> NSPanel {
        makePanel(frame: frame)
    }

    var panelFrameForTesting: CGRect? { panel?.frame }
    var imageFrameForTesting: CGRect? {
        panel.map {
            PinnedScreenshotGeometry.imageFrame(forPanelFrame: $0.frame, shadowInset: Self.shadowInset)
        }
    }
    var panelHasShadowForTesting: Bool? { panel?.hasShadow }
    var isSelectedForTesting: Bool { isSelected }
    var isClickThroughForTesting: Bool { contentView?.isClickThrough == true }
    var imageOpacityForTesting: CGFloat? { contentView?.imageOpacity }
    var contentAlphaForTesting: CGFloat? { contentView?.alphaValue }
    var scaleIndicatorTextForTesting: String? { contentView?.scaleIndicatorText }

    func buildContextMenuForTesting() -> NSMenu? {
        buildContextMenu()
    }
}
