import Combine
import Foundation

/// Onboarding 流程状态管理器 — 控制步骤导航、持久化和中断恢复。
/// macOS 在用户去 System Settings 授予权限后可能强制重启应用，
/// 因此 currentStep 被持久化，重启后从上次位置继续。
@MainActor
final class OnboardingCoordinator: ObservableObject {
    static let shared = OnboardingCoordinator()

    /// Onboarding 总步骤数：场景预设 → 按需权限 → 启航定锚
    static let totalSteps = 3

    @Published var currentStep: Int = 0
    @Published var isWindowVisible: Bool = false
    @Published var isWhatsNewVisible: Bool = false
    @Published var selectedPersona: OnboardingPersona = .allInOne {
        didSet {
            guard !isRestoring, !isRelaunchSession, needsOnboarding else { return }
            userDefaults.set(selectedPersona.rawValue, forKey: UserDefaultsKeys.onboardingSelectedPersona)
        }
    }
    @Published var retainDockIcon: Bool = false
    @Published var launchAtLogin: Bool = true
    /// 当前会话是否由「设置 → 通用 → 重新运行新手引导」触发。
    @Published private(set) var isRelaunchSession: Bool = false
    /// 窗口已可见时再次发起展示，递增此令牌以通知窗口控制器前置激活。
    @Published private(set) var bringToFrontToken: Int = 0

    /// 向导完成（或首次跳过）时的菜单栏锚定回调（如打开控制中心面板）。
    var onCompletionAnchoring: (() -> Void)?
    /// 应用 Dock 偏好回调。
    var onApplyDockIconPreference: ((Bool) -> Void)?
    /// 应用开机自启偏好回调（由 AppDelegate 转发 LaunchAtLoginManager）。
    var onApplyLaunchAtLogin: ((Bool) -> Void)?
    /// 应用场景预设回调（未注入时默认写入 FeatureRuntime.shared）。
    var onApplyPersona: ((OnboardingPersona) async -> Void)?
    /// 重跑引导时读取现有偏好与场景，避免误覆盖老用户设置。
    var readCurrentRetainDockIcon: (() -> Bool)?
    var readCurrentLaunchAtLogin: (() -> Bool)?
    var readCurrentPersona: (() -> OnboardingPersona)?
    /// 菜单栏定锚延迟（纳秒）；生产默认 150ms，单测可置 0。
    var anchoringDelayNanoseconds: UInt64 = 150_000_000

    private let userDefaults: UserDefaults
    private var isRestoring = false

    /// 当前应用版本号（来自 Bundle）
    var currentAppVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.0.0"
    }

    /// 是否需要首次 onboarding
    var needsOnboarding: Bool {
        !userDefaults.bool(forKey: UserDefaultsKeys.hasOnboarded)
    }

    /// 是否需要显示 What's New（已完成 onboarding 但版本不同）
    var needsWhatsNew: Bool {
        guard !needsOnboarding else { return false }
        let completed = userDefaults.string(forKey: UserDefaultsKeys.onboardingCompletedVersion) ?? ""
        return completed != currentAppVersion
    }

    /// 上次查看更新内容的版本号（nil = 从未记录），供 What's New 计算展示范围
    var lastSeenVersion: String? {
        let value = userDefaults.string(forKey: UserDefaultsKeys.onboardingCompletedVersion) ?? ""
        return value.isEmpty ? nil : value
    }

    init(userDefaults: UserDefaults = .standard) {
        self.userDefaults = userDefaults
        restoreStepIfNeeded()
    }

    // MARK: - 启动检查

    /// 应用启动时调用：根据状态显示 onboarding 或 What's New
    func startIfNeeded() {
        if needsOnboarding {
            showOnboarding()
        } else if needsWhatsNew {
            showWhatsNew()
        }
    }

    // MARK: - 步骤导航

    func advanceStep() {
        selectStep(currentStep + 1)
    }

    func goBack() {
        selectStep(currentStep - 1)
    }

    /// 直接跳转到指定步骤并钳制到有效范围；仅在首次引导时持久化步骤。
    func selectStep(_ step: Int) {
        let clamped = min(max(0, step), Self.totalSteps - 1)
        currentStep = clamped
        if !isRelaunchSession {
            userDefaults.set(clamped, forKey: UserDefaultsKeys.onboardingCurrentStep)
        }
    }

    /// 是否在最后一步（完成页）
    var isLastStep: Bool {
        currentStep >= Self.totalSteps - 1
    }

    // MARK: - 跳过与完成

    /// 跳过引导：
    /// - 首次启动：记住已完成并展开控制中心定锚，但不改动任何功能或系统偏好。
    /// - 重跑引导：仅关闭窗口并复位会话状态，不改持久化、不改偏好、不定锚。
    func skip() {
        if isRelaunchSession {
            isWindowVisible = false
            currentStep = 0
            isRelaunchSession = false
            return
        }

        userDefaults.set(true, forKey: UserDefaultsKeys.hasOnboarded)
        userDefaults.set(currentAppVersion, forKey: UserDefaultsKeys.onboardingCompletedVersion)
        userDefaults.removeObject(forKey: UserDefaultsKeys.onboardingCurrentStep)
        userDefaults.removeObject(forKey: UserDefaultsKeys.onboardingSelectedPersona)

        isWindowVisible = false
        currentStep = 0
        scheduleCompletionAnchoring()
    }

    func complete() {
        userDefaults.set(true, forKey: UserDefaultsKeys.hasOnboarded)
        userDefaults.set(currentAppVersion, forKey: UserDefaultsKeys.onboardingCompletedVersion)
        userDefaults.removeObject(forKey: UserDefaultsKeys.onboardingCurrentStep)
        userDefaults.removeObject(forKey: UserDefaultsKeys.onboardingSelectedPersona)

        // 1. 立即标记不可见并重置状态，窗口同步关闭
        isWindowVisible = false
        currentStep = 0
        isRelaunchSession = false
        onApplyDockIconPreference?(retainDockIcon)
        onApplyLaunchAtLogin?(launchAtLogin)

        let persona = selectedPersona
        let applyPersona = onApplyPersona
        let defaults = userDefaults

        // 2. 先串行应用特性预设，完成后再呼出控制中心定锚，避免展开时短暂闪烁旧功能列表。
        Task { @MainActor in
            if let applyPersona {
                await applyPersona(persona)
            } else {
                await persona.apply(to: FeatureRuntime.shared, userDefaults: defaults)
            }
            self.scheduleCompletionAnchoring()
        }
    }

    /// 重新运行新手引导（供设置页调用），回显老用户当前偏好与场景。
    func relaunchOnboarding() {
        isRelaunchSession = true
        currentStep = 0
        if let readCurrentRetainDockIcon {
            retainDockIcon = readCurrentRetainDockIcon()
        }
        if let readCurrentLaunchAtLogin {
            launchAtLogin = readCurrentLaunchAtLogin()
        }
        if let readCurrentPersona {
            selectedPersona = readCurrentPersona()
        }
        showOnboarding()
    }

    // MARK: - What's New

    func skipWhatsNew() {
        userDefaults.set(currentAppVersion, forKey: UserDefaultsKeys.onboardingCompletedVersion)
        isWhatsNewVisible = false
    }

    // MARK: - 窗口控制

    func showOnboarding() {
        if isWindowVisible {
            bringToFrontToken &+= 1
        } else {
            isWindowVisible = true
        }
    }

    func showWhatsNew() {
        isWhatsNewVisible = true
    }

    // MARK: - 内部辅助

    private func scheduleCompletionAnchoring() {
        guard let anchorAction = onCompletionAnchoring else { return }
        if anchoringDelayNanoseconds == 0 {
            DispatchQueue.main.async {
                anchorAction()
            }
        } else {
            let delaySeconds = Double(anchoringDelayNanoseconds) / 1_000_000_000.0
            DispatchQueue.main.asyncAfter(deadline: .now() + delaySeconds) {
                anchorAction()
            }
        }
    }

    /// 从持久化恢复步骤与场景选择——仅在未完成 onboarding 时生效
    private func restoreStepIfNeeded() {
        isRestoring = true
        defer { isRestoring = false }
        guard needsOnboarding else {
            currentStep = 0
            return
        }
        let saved = userDefaults.integer(forKey: UserDefaultsKeys.onboardingCurrentStep)
        currentStep = min(max(0, saved), Self.totalSteps - 1)
        if let rawPersona = userDefaults.string(forKey: UserDefaultsKeys.onboardingSelectedPersona),
           let persona = OnboardingPersona(rawValue: rawPersona) {
            selectedPersona = persona
        }
    }

    // MARK: - 测试支持

    func resetForTesting() {
        currentStep = 0
        isWindowVisible = false
        isWhatsNewVisible = false
        selectedPersona = .allInOne
        retainDockIcon = false
        launchAtLogin = true
        isRelaunchSession = false
        anchoringDelayNanoseconds = 150_000_000
        onCompletionAnchoring = nil
        onApplyDockIconPreference = nil
        onApplyLaunchAtLogin = nil
        onApplyPersona = nil
        readCurrentRetainDockIcon = nil
        readCurrentLaunchAtLogin = nil
        readCurrentPersona = nil
    }
}
