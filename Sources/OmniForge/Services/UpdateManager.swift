import AppKit
import Combine
import os
import Sparkle

/// Sparkle 标准界面驱动代理：为 LSUIElement 菜单栏应用接入温和更新提醒。
///
/// - 声明 `supportsGentleScheduledUpdateReminders = true`，抑制后台弹窗警告。
/// - `immediateFocus == true` 时交由 Sparkle 弹窗并前置激活应用，避免更新窗口垫在其他窗口后。
/// - `immediateFocus == false` 时先透出可用版本号，由控制中心横幅与通用设置页持续提示。
final class UpdateUserDriverDelegate: NSObject, SPUStandardUserDriverDelegate {
    var onAvailableUpdateChanged: (@MainActor (String?) -> Void)?
    var onActivateForImmediateUpdate: (@MainActor () -> Void)?

    var supportsGentleScheduledUpdateReminders: Bool { true }

    func shouldHandleShowingScheduledUpdate(immediateFocus: Bool) -> Bool {
        immediateFocus
    }

    @MainActor
    func handleWillShowUpdate(
        handleShowingUpdate: Bool,
        displayVersion: String,
        userInitiated: Bool
    ) {
        if !handleShowingUpdate {
            onAvailableUpdateChanged?(displayVersion)
        } else if !userInitiated {
            onActivateForImmediateUpdate?()
        }
    }

    @MainActor
    func handleUserAttentionOrSessionEnd() {
        onAvailableUpdateChanged?(nil)
    }

    func standardUserDriverShouldHandleShowingScheduledUpdate(
        _ update: SUAppcastItem,
        andInImmediateFocus immediateFocus: Bool
    ) -> Bool {
        shouldHandleShowingScheduledUpdate(immediateFocus: immediateFocus)
    }

    func standardUserDriverWillHandleShowingUpdate(
        _ handleShowingUpdate: Bool,
        forUpdate update: SUAppcastItem,
        state: SPUUserUpdateState
    ) {
        MainActor.assumeIsolated {
            handleWillShowUpdate(
                handleShowingUpdate: handleShowingUpdate,
                displayVersion: update.displayVersionString,
                userInitiated: state.userInitiated
            )
        }
    }

    func standardUserDriverDidReceiveUserAttention(forUpdate update: SUAppcastItem) {
        MainActor.assumeIsolated {
            handleUserAttentionOrSessionEnd()
        }
    }

    func standardUserDriverWillFinishUpdateSession() {
        MainActor.assumeIsolated {
            handleUserAttentionOrSessionEnd()
        }
    }
}

/// 自动更新管理器（Sparkle 2 接线）。
///
/// 契约：
/// - 非沙盒应用，用 `SPUStandardUpdaterController` 编程式接入标准更新 UI；
///   更新校验仅依赖 EdDSA 签名与代码签名一致性，与是否公证无关。
/// - 默认检查策略由 `Resources/Info.plist` 声明（`SUEnableAutomaticChecks = true`、
///   `SUScheduledCheckInterval = 86400`、`SUAutomaticallyUpdate = false`），
///   启动前先执行一次存量迁移，清理旧版强制写入的 `SUAutomaticallyUpdate = true`。
/// - 强持有 `UpdateUserDriverDelegate`，为 LSUIElement 菜单栏应用接入温和提醒。
/// - 单元测试进程**不启动** updater：测试宿主没有有效 appcast / 签名环境，
///   启动 updater 会立即发起检查并弹出「无法检查更新」错误框，阻塞测试。
@MainActor
final class UpdateManager: NSObject, ObservableObject {

    static let sparkleAutomaticallyUpdateKey = "SUAutomaticallyUpdate"
    private static let logger = Logger(subsystem: "com.omniforge.app", category: "Update")

    /// 共享实例。构造函数不自动启动 updater，由 `start()` 在完成迁移后再启动。
    static let shared = UpdateManager()

    /// 强引用用户驱动代理：Sparkle 内部仅 weak 持有 delegate。
    private let userDriverDelegate: UpdateUserDriverDelegate

    /// 更新控制器；持有即驱动 Sparkle 生命周期。
    private let controller: SPUStandardUpdaterController

    /// 是否运行在单元测试进程。测试进程不启动 updater、不发起任何检查。
    private let isRunningUnitTests: Bool

    /// 监听 Sparkle `canCheckForUpdates` 变化，驱动菜单栏与设置页按钮状态。
    private var canCheckCancellable: AnyCancellable?

    /// 是否已成功调用 `updater.start()`。
    private(set) var hasStarted = false

    /// updater 快捷访问（测试与内部使用）。
    var updater: SPUUpdater { controller.updater }

    /// 是否可发起检查（供菜单项 `validateMenuItem` 与设置页按钮使用）。
    @Published private(set) var canCheckForUpdates: Bool = false

    /// 温和提醒阶段待用户查看的新版本号（为空表示无待处理温和提醒）。
    @Published private(set) var availableUpdateVersion: String?

    /// 是否正在执行检查/下载流程（仅在 updater 已启动后判断，避免测试态误标进行中）。
    var isCheckInProgress: Bool { hasStarted && !canCheckForUpdates }

    /// 清理旧版（3.11~4.5）每次启动强制写入的 `SUAutomaticallyUpdate = true`。
    /// 仅执行一次：移除该持久化键使 Sparkle 回落至 Info.plist 默认值（false），
    /// 同时不覆盖用户后续在 Sparkle 界面自主调整的偏好。
    static func migrateLegacyAutoDownloadIfNeeded(in defaults: UserDefaults = .standard) {
        guard !defaults.bool(forKey: UserDefaultsKeys.updateAutoDownloadMigratedV1) else { return }
        defaults.removeObject(forKey: sparkleAutomaticallyUpdateKey)
        defaults.set(true, forKey: UserDefaultsKeys.updateAutoDownloadMigratedV1)
    }

    private override init() {
        let isUnitTest = Self.detectUnitTestProcess()
        isRunningUnitTests = isUnitTest
        // 在构造 SPUStandardUpdaterController 之前先完成旧版自动下载偏好的存量迁移，
        // 避免 Sparkle 初始化时读取到旧版强制写入的 SUAutomaticallyUpdate = true。
        if !isUnitTest {
            Self.migrateLegacyAutoDownloadIfNeeded()
        }
        let delegate = UpdateUserDriverDelegate()
        userDriverDelegate = delegate
        // 统一以 startingUpdater: false 构造：生产进程需在 start() 中确认迁移后启动。
        controller = SPUStandardUpdaterController(
            startingUpdater: false,
            updaterDelegate: nil,
            userDriverDelegate: delegate
        )
        super.init()

        delegate.onAvailableUpdateChanged = { [weak self] version in
            self?.availableUpdateVersion = Self.normalizedVersion(version)
        }
        delegate.onActivateForImmediateUpdate = {
            NSApp.activate(ignoringOtherApps: true)
        }

        canCheckForUpdates = controller.updater.canCheckForUpdates
        canCheckCancellable = controller.updater
            .publisher(for: \.canCheckForUpdates, options: [.new])
            .receive(on: DispatchQueue.main)
            .sink { [weak self] canCheck in
                self?.canCheckForUpdates = canCheck
            }
    }

    /// 启动 updater（幂等）。先完成旧版自动下载偏好的存量迁移，再启动调度。
    /// 测试进程 no-op。
    func start() {
        guard !isRunningUnitTests, !hasStarted else { return }
        Self.migrateLegacyAutoDownloadIfNeeded()
        do {
            try updater.start()
            hasStarted = true
            canCheckForUpdates = updater.canCheckForUpdates
        } catch {
            Self.logger.error("updater.start() failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// 菜单与设置页「检查更新…」入口。测试进程 no-op（不触碰 Sparkle 更新 UI）。
    func checkForUpdates() {
        guard !isRunningUnitTests else { return }
        if !hasStarted {
            start()
        }
        guard updater.canCheckForUpdates else { return }
        updater.checkForUpdates()
    }

    /// 仅用于测试验证可用更新提示 UI。
    func setAvailableUpdateVersionForTesting(_ version: String?) {
        availableUpdateVersion = Self.normalizedVersion(version)
    }

    private static func normalizedVersion(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    /// 测试进程判定：`swift test` 下 `XCTestConfigurationFilePath` 可能不存在，
    /// 需同时按进程名识别（与 Token 采集器的既有守卫同口径）。
    private static func detectUnitTestProcess() -> Bool {
        let hasXCTestEnvironment = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        return hasXCTestEnvironment || ProcessInfo.processInfo.processName == "xctest"
    }
}
