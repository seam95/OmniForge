import AppKit
import CoreGraphics
import Foundation
import ScreenCaptureKit

/// ScreenCaptureKit + CGWindowList 实现的屏幕捕获客户端。
final class ScreenCaptureKitClient: ScreenCaptureClient {
    private let preflightAccess: () -> Bool
    /// 枚举来源；生产为仅枚举在屏窗口的 `SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)`，测试注入计数器。
    private let contentProvider: () async throws -> SCShareableContent
    /// 枚举结果缓存：TTL 内复用 + 并发单飞。
    private let contentCache: TTLResultCache<SCShareableContent>

    init(
        preflightAccess: @escaping () -> Bool = { true },
        contentProvider: @escaping () async throws -> SCShareableContent = {
            try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        },
        contentCacheTTL: TimeInterval = 2.0
    ) {
        self.preflightAccess = preflightAccess
        self.contentProvider = contentProvider
        self.contentCache = TTLResultCache(ttl: contentCacheTTL)
    }

    /// 取可共享内容枚举：TTL 内直接复用缓存；已有枚举在飞时挂上去等同一份结果，
    /// 不起第二次枚举；但若要求排除的非零窗口未全部出现在清单中（典型场景：
    /// 取消截图后 2 秒内重开，新建了遮罩窗口），则按版本号作废旧结果并最多刷新一次，
    /// 避免旧缓存漏排除新遮罩窗口导致暗化遮罩被烤进底图。
    ///
    /// 为什么必须仅枚举在屏窗口并复用：全量 `SCShareableContent.current` 会扫描海量离屏
    /// 系统窗口（本机实测 CursorUIViewService 离屏窗口达数千个，总计 4184 个，但在屏仅 24 个），
    /// 耗时随离屏窗口线性涨至 1s+；而真正的 `SCScreenshotManager.captureImage` 只要 ~60ms。
    /// 改为 `excludingDesktopWindows(false, onScreenWindowsOnly: true)` 跳过离屏窗口，同时保留
    /// 桌面/壁纸与在屏遮罩窗口；再叠加 TTL 缓存与并发单飞，避免冻屏与回退重复枚举。
    private func shareableContent(excludingWindowIDs: [CGWindowID]) async throws -> SCShareableContent {
        try await Self.resolveContent(
            cache: contentCache,
            excludingWindowIDs: excludingWindowIDs,
            windowIDs: { Set($0.windows.map(\.windowID)) },
            produce: contentProvider
        )
    }

    /// 从缓存取窗口清单，并在排除目标未完全覆盖时单次强制刷新。
    static func resolveContent<Content>(
        cache: TTLResultCache<Content>,
        excludingWindowIDs: [CGWindowID],
        windowIDs: (Content) -> Set<CGWindowID>,
        produce: @escaping () async throws -> Content
    ) async throws -> Content {
        let first = try await cache.entry(produce)
        let requiredIDs = Set(excludingWindowIDs.filter { $0 != 0 })
        guard !requiredIDs.isEmpty else { return first.value }
        if requiredIDs.isSubset(of: windowIDs(first.value)) {
            return first.value
        }
        return try await cache.refresh(replacing: first.version, produce).value
    }

    private static func excludedWindows(
        in windows: [SCWindow],
        matching excludingWindowIDs: [CGWindowID]
    ) -> [SCWindow] {
        guard !excludingWindowIDs.isEmpty else { return [] }
        let idSet = Set(excludingWindowIDs)
        return windows.filter { idSet.contains($0.windowID) }
    }

    // MARK: - ScreenCaptureClient

    func captureDisplay(displayID: CGDirectDisplayID) async throws -> CGImage {
        guard preflightAccess() else { throw ScreenCaptureError.permissionDenied }

        let content = try await shareableContent(excludingWindowIDs: [])
        guard let display = content.displays.first(where: { $0.displayID == displayID }) else {
            throw ScreenCaptureError.invalidDisplay
        }

        let filter = SCContentFilter(display: display, excludingWindows: [])
        let config = SCStreamConfiguration()
        config.capturesAudio = false
        config.showsCursor = false
        config.captureResolution = .best

        let displayBounds = CGDisplayBounds(displayID)
        let scale = max(CGFloat(filter.pointPixelScale), 1)
        config.width = max(Int(ceil(displayBounds.width * scale)), 1)
        config.height = max(Int(ceil(displayBounds.height * scale)), 1)

        return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
    }

    func captureRegion(
        _ rect: CGRect,
        displayID: CGDirectDisplayID,
        scaleFactor: CGFloat,
        excludingWindowIDs: [CGWindowID]
    ) async throws -> CGImage {
        guard preflightAccess() else { throw ScreenCaptureError.permissionDenied }
        guard rect.width > 0, rect.height > 0 else { throw ScreenCaptureError.invalidRect }

        let content = try await shareableContent(excludingWindowIDs: excludingWindowIDs)
        guard let display = content.displays.first(where: { $0.displayID == displayID }) else {
            throw ScreenCaptureError.invalidDisplay
        }

        let excludedWindows = Self.excludedWindows(in: content.windows, matching: excludingWindowIDs)
        let filter = SCContentFilter(display: display, excludingWindows: excludedWindows)

        // sourceRect 必须在显示器的本地坐标系中（该显示器的左上原点），
        // 而非全局 CG 坐标系。扩展屏的 CGDisplayBounds.origin 非零时，
        // 传入全局坐标会捕获错误区域。
        let displayBounds = CGDisplayBounds(displayID)
        let localRect = CGRect(
            x: rect.origin.x - displayBounds.origin.x,
            y: rect.origin.y - displayBounds.origin.y,
            width: rect.width,
            height: rect.height
        )

        let config = SCStreamConfiguration()
        config.sourceRect = localRect
        let scale = max(scaleFactor, 1)
        config.width = max(Int(ceil(rect.width * scale)), 1)
        config.height = max(Int(ceil(rect.height * scale)), 1)
        config.capturesAudio = false
        config.showsCursor = false

        return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
    }

    func captureSnapshot(
        displayID: CGDirectDisplayID,
        excludingWindowIDs: [CGWindowID]
    ) async throws -> CGImage {
        guard preflightAccess() else { throw ScreenCaptureError.permissionDenied }

        let content = try await shareableContent(excludingWindowIDs: excludingWindowIDs)
        guard let display = content.displays.first(where: { $0.displayID == displayID }) else {
            throw ScreenCaptureError.invalidDisplay
        }

        // 排除 overlay 等已显示的遮罩窗口：冻屏发生在遮罩 orderFront 之后，
        // 不排除会把暗化遮罩烤进底图。与 captureRegion 排除逻辑一致。
        let excludedWindows = Self.excludedWindows(in: content.windows, matching: excludingWindowIDs)
        let filter = SCContentFilter(display: display, excludingWindows: excludedWindows)
        let config = SCStreamConfiguration()
        config.capturesAudio = false
        config.showsCursor = false
        config.captureResolution = .best

        let displayBounds = CGDisplayBounds(displayID)
        let scale = max(CGFloat(filter.pointPixelScale), 1)
        config.width = max(Int(ceil(displayBounds.width * scale)), 1)
        config.height = max(Int(ceil(displayBounds.height * scale)), 1)

        return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
    }
}

// MARK: - 从 CGImage 裁剪选区

extension CGImage {
    /// 从全屏快照中裁剪选区（全局坐标 → 本地坐标 → 像素坐标）。
    func croppingToSelection(globalRect: CGRect, displayID: CGDirectDisplayID) -> CGImage? {
        let displayBounds = CGDisplayBounds(displayID)
        let localRect = CGRect(
            x: globalRect.origin.x - displayBounds.origin.x,
            y: globalRect.origin.y - displayBounds.origin.y,
            width: globalRect.width,
            height: globalRect.height
        )
        let scaleX = CGFloat(width) / displayBounds.width
        let scaleY = CGFloat(height) / displayBounds.height
        let imageRect = CGRect(
            x: localRect.origin.x * scaleX,
            y: localRect.origin.y * scaleY,
            width: localRect.width * scaleX,
            height: localRect.height * scaleY
        )
        return cropping(to: imageRect)
    }
}

// MARK: - TTL 结果缓存 + 并发单飞

/// 带时效的结果缓存，并在生产者在飞时让后来者挂靠同一份结果（单飞）。
/// 每次生产带单调递增版本号，供调用方发现结果过期/缺失时精确作废并单飞刷新。
///
/// 用途：`SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)`
/// 这类可短期复用的系统窗口枚举。截图会话里冻屏与实时回退会在几十毫秒内接连请求
/// 同一份枚举，复用可进一步避免重复 IPC 开销。
final class TTLResultCache<Value> {
    struct Entry {
        let value: Value
        let version: UInt64
    }

    private let ttl: TimeInterval
    private let lock = NSLock()
    private var nextVersion: UInt64 = 0
    private var cached: (value: Value, version: UInt64, at: CFAbsoluteTime)?
    private var inFlight: (task: Task<Entry, Error>, version: UInt64)?

    init(ttl: TimeInterval) {
        self.ttl = ttl
    }

    /// 取缓存值；过期或空缺时用 `produce` 生产一份，并让并发调用共享该次生产。
    func value(_ produce: @escaping () async throws -> Value) async throws -> Value {
        try await entry(produce).value
    }

    /// 取带版本号的缓存条目；语义同 `value(_:)`。
    func entry(_ produce: @escaping () async throws -> Value) async throws -> Entry {
        let task: Task<Entry, Error> = lock.withLock {
            if let cached, CFAbsoluteTimeGetCurrent() - cached.at < ttl {
                return Task { Entry(value: cached.value, version: cached.version) }
            }
            if let inFlight {
                return inFlight.task
            }
            return startFlightLocked(produce)
        }
        return try await task.value
    }

    /// 作废指定旧版本并单飞刷新；若已有更新版本的缓存或在飞生产则直接复用。
    func refresh(replacing staleVersion: UInt64, _ produce: @escaping () async throws -> Value) async throws -> Entry {
        let task: Task<Entry, Error> = lock.withLock {
            if let cached,
               cached.version > staleVersion,
               CFAbsoluteTimeGetCurrent() - cached.at < ttl {
                return Task { Entry(value: cached.value, version: cached.version) }
            }
            if let inFlight, inFlight.version > staleVersion {
                return inFlight.task
            }
            if cached?.version == staleVersion {
                cached = nil
            }
            return startFlightLocked(produce)
        }
        return try await task.value
    }

    private func startFlightLocked(_ produce: @escaping () async throws -> Value) -> Task<Entry, Error> {
        nextVersion &+= 1
        let version = nextVersion
        let task = Task<Entry, Error> { [weak self] in
            do {
                let value = try await produce()
                let entry = Entry(value: value, version: version)
                self?.finishFlight(version: version, entry: entry)
                return entry
            } catch {
                // 失败不写缓存，并清掉在飞引用：后来者重新发起生产，
                // 而不是继承一个已经终结的失败（已挂靠在本次生产上的调用共同承担该错误）。
                self?.finishFlight(version: version, entry: nil)
                throw error
            }
        }
        inFlight = (task, version)
        return task
    }

    private func finishFlight(version: UInt64, entry: Entry?) {
        lock.withLock {
            if let entry, cached == nil || version >= cached!.version {
                cached = (entry.value, version, CFAbsoluteTimeGetCurrent())
            }
            if inFlight?.version == version {
                inFlight = nil
            }
        }
    }
}
