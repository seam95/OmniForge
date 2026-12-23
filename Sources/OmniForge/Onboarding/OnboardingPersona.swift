import Foundation
import SwiftUI

/// 引导尾页快捷键速览条目。
struct OnboardingShortcutHint: Identifiable, Equatable {
    let id: String
    let title: String
    let keys: [String]
}

/// 新手引导场景预设 — 帮助首次启动的用户根据实际场景快速初始化特性集合。
enum OnboardingPersona: String, CaseIterable, Identifiable {
    case aiDeveloper
    case productivity
    case macGeek
    case allInOne

    var id: String { rawValue }

    var icon: String {
        switch self {
        case .aiDeveloper:
            return "brain.head.profile"
        case .productivity:
            return "bolt.square.fill"
        case .macGeek:
            return "wrench.and.screwdriver.fill"
        case .allInOne:
            return "sparkles"
        }
    }

    var accentColor: Color {
        switch self {
        case .aiDeveloper:
            return .purple
        case .productivity:
            return .orange
        case .macGeek:
            return .blue
        case .allInOne:
            return .green
        }
    }

    func title(in strings: Strings) -> String {
        switch self {
        case .aiDeveloper:
            return strings.onboardingPersonaAIDeveloperTitle
        case .productivity:
            return strings.onboardingPersonaProductivityTitle
        case .macGeek:
            return strings.onboardingPersonaMacGeekTitle
        case .allInOne:
            return strings.onboardingPersonaAllInOneTitle
        }
    }

    func description(in strings: Strings) -> String {
        switch self {
        case .aiDeveloper:
            return strings.onboardingPersonaAIDeveloperDesc
        case .productivity:
            return strings.onboardingPersonaProductivityDesc
        case .macGeek:
            return strings.onboardingPersonaMacGeekDesc
        case .allInOne:
            return strings.onboardingPersonaAllInOneDesc
        }
    }

    /// 预设重点启用的特性集合（覆盖全部 18 项现存特性）。
    var features: Set<AppFeature> {
        switch self {
        case .aiDeveloper:
            return [
                .tokenUsage,
                .promptOptimizer,
                .translation,
                .systemMonitor,
                .clipboardHistory,
                .quickPhrase,
            ]
        case .productivity:
            return [
                .clipboardHistory,
                .quickPhrase,
                .shelf,
                .stickyNotes,
                .screenshot,
                .colorPicker,
                .translation,
                .rightClickEnhancement,
            ]
        case .macGeek:
            return [
                .systemMonitor,
                .keepAwake,
                .cleaner,
                .uninstaller,
                .networkDiagnostics,
                .mouse,
                .cleaningMode,
                .rightClickEnhancement,
            ]
        case .allInOne:
            return Set(AppFeature.allCases)
        }
    }

    /// 场景卡片中展示的 3 个代表性功能标签。
    var previewFeatures: [AppFeature] {
        switch self {
        case .aiDeveloper:
            return [.tokenUsage, .promptOptimizer, .translation]
        case .productivity:
            return [.clipboardHistory, .screenshot, .shelf]
        case .macGeek:
            return [.systemMonitor, .cleaner, .mouse]
        case .allInOne:
            return [.clipboardHistory, .tokenUsage, .screenshot]
        }
    }

    /// 尾页「常用快捷键速览」条目（直接复用 `HotkeyDefinition` 默认键位）。
    func quickShortcuts(in strings: Strings) -> [OnboardingShortcutHint] {
        switch self {
        case .aiDeveloper:
            return [
                Self.shortcutHint(
                    id: "clipboard",
                    title: strings.onboardingShortcutClipboard,
                    hotkey: .defaultClipboard
                ),
                Self.shortcutHint(
                    id: "promptOptimizer",
                    title: strings.onboardingShortcutPromptOptimizer,
                    hotkey: .defaultPromptOptimizer
                ),
                Self.shortcutHint(
                    id: "translation",
                    title: strings.onboardingShortcutTranslation,
                    hotkey: .defaultTranslation
                ),
            ]
        case .productivity:
            return [
                Self.shortcutHint(
                    id: "clipboard",
                    title: strings.onboardingShortcutClipboard,
                    hotkey: .defaultClipboard
                ),
                Self.shortcutHint(
                    id: "screenshot",
                    title: strings.onboardingShortcutScreenshot,
                    hotkey: .defaultScreenshotAllInOne
                ),
                Self.shortcutHint(
                    id: "translation",
                    title: strings.onboardingShortcutTranslation,
                    hotkey: .defaultTranslation
                ),
            ]
        case .macGeek:
            return [
                Self.shortcutHint(
                    id: "keepAwake",
                    title: strings.onboardingShortcutKeepAwake,
                    hotkey: .defaultKeepAwake
                ),
            ]
        case .allInOne:
            return [
                Self.shortcutHint(
                    id: "clipboard",
                    title: strings.onboardingShortcutClipboard,
                    hotkey: .defaultClipboard
                ),
                Self.shortcutHint(
                    id: "screenshot",
                    title: strings.onboardingShortcutScreenshot,
                    hotkey: .defaultScreenshotAllInOne
                ),
                Self.shortcutHint(
                    id: "translation",
                    title: strings.onboardingShortcutTranslation,
                    hotkey: .defaultTranslation
                ),
            ]
        }
    }

    /// 允许随场景自动开启的安全二级开关映射。
    /// 严禁自动开启输入法锁定（`isLocked`）或任何鼠标子开关。
    static func safeActivationDefaultsKey(for feature: AppFeature) -> String? {
        switch feature {
        case .clipboardHistory:
            return UserDefaultsKeys.clipboardFeatureEnabled
        case .screenshot:
            return UserDefaultsKeys.screenshotEnabled
        case .shelf:
            return UserDefaultsKeys.shelfEnabled
        default:
            return nil
        }
    }

    /// 重跑引导时从当前已开启特性反推最匹配的场景预设；未精确命中时回退 `.allInOne`。
    static func matching(isAvailable: (AppFeature) -> Bool) -> OnboardingPersona {
        let active = Set(AppFeature.allCases.filter(isAvailable))
        return allCases.first { $0.features == active } ?? .allInOne
    }

    /// 将选定场景的特性集合与安全二级开关应用到 FeatureRuntime。
    @MainActor
    func apply(to runtime: FeatureRuntime, userDefaults: UserDefaults = .standard) async {
        let desired = features
        var needsSync: [AppFeature] = []

        for feature in AppFeature.allCases where desired.contains(feature) {
            if let key = Self.safeActivationDefaultsKey(for: feature) {
                userDefaults.set(true, forKey: key)
                if runtime.isAvailable(feature) {
                    needsSync.append(feature)
                }
            }
        }

        for feature in AppFeature.allCases {
            let shouldEnable = desired.contains(feature)
            if runtime.isAvailable(feature) != shouldEnable {
                _ = await runtime.setAvailableAsync(feature, shouldEnable)
            }
        }

        // 新用户默认全部特性为 available，只切换差异项会漏掉已 available 项的二级开关同步。
        if !needsSync.isEmpty {
            runtime.sync(needsSync)
        }
    }

    private static func shortcutHint(
        id: String,
        title: String,
        hotkey: HotkeyDefinition
    ) -> OnboardingShortcutHint {
        OnboardingShortcutHint(
            id: id,
            title: title,
            keys: keyCaps(for: hotkey)
        )
    }

    private static func keyCaps(for hotkey: HotkeyDefinition) -> [String] {
        var caps: [String] = []
        if hotkey.modifiers.contains(.control) { caps.append("⌃") }
        if hotkey.modifiers.contains(.option) { caps.append("⌥") }
        if hotkey.modifiers.contains(.shift) { caps.append("⇧") }
        if hotkey.modifiers.contains(.command) { caps.append("⌘") }

        let modifierPrefix = hotkey.modifiers.symbolString
        let display = hotkey.displayString
        let mainKey = display.hasPrefix(modifierPrefix)
            ? String(display.dropFirst(modifierPrefix.count))
            : display
        if !mainKey.isEmpty {
            caps.append(mainKey)
        }
        return caps
    }
}
