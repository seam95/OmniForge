import SwiftUI

/// 设置侧栏三大类分组（独立于 `FeatureGroup`，不改变功能中心的原有分类语义）。
enum SettingsSidebarGroup: String, CaseIterable, Identifiable {
    case productivity
    case system
    case ai

    var id: String { rawValue }

    func title(in strings: Strings) -> String {
        switch self {
        case .productivity: return strings.settingsGroupProductivity
        case .system: return strings.settingsGroupSystem
        case .ai: return strings.settingsGroupAI
        }
    }

    var orderedTabs: [SettingsToolbarTab] {
        switch self {
        case .productivity: return [.clipboard, .shelf, .screenshot, .inputMethod]
        case .system: return [.performance, .mouse, .rightClick, .keepAwake]
        case .ai: return [.tokenUsage, .promptOptimizer, .translation]
        }
    }
}

/// 设置侧边栏导航项（顶层信息架构）。
enum SettingsToolbarTab: String, CaseIterable, Identifiable {
    case general
    case features
    case inputMethod
    case clipboard
    case shelf
    case screenshot
    case mouse
    case rightClick
    case performance
    case tokenUsage
    case keepAwake
    case promptOptimizer
    case translation

    static func visibleCases(isAvailable: (AppFeature) -> Bool) -> [SettingsToolbarTab] {
        allCases.filter { tab in
            switch tab {
            case .general, .features:
                return true
            case .inputMethod:
                return isAvailable(.inputLock)
            case .clipboard:
                return isAvailable(.clipboardHistory)
            case .shelf:
                return isAvailable(.shelf)
            case .screenshot:
                return isAvailable(.screenshot)
            case .mouse:
                return isAvailable(.mouse)
            case .rightClick:
                return isAvailable(.rightClickEnhancement)
            case .performance:
                return isAvailable(.systemMonitor)
            case .tokenUsage:
                return isAvailable(.tokenUsage)
            case .keepAwake:
                return isAvailable(.keepAwake)
            case .promptOptimizer:
                return isAvailable(.promptOptimizer)
            case .translation:
                return isAvailable(.translation)
            }
        }
    }

    static func visibleSections(isAvailable: (AppFeature) -> Bool) -> [SettingsSidebarSection] {
        let visibleSet = Set(visibleCases(isAvailable: isAvailable))
        return SettingsSidebarGroup.allCases.compactMap { group in
            let tabs = group.orderedTabs.filter { visibleSet.contains($0) }
            guard !tabs.isEmpty else { return nil }
            return SettingsSidebarSection(group: group, tabs: tabs)
        }
    }

    static func resolvedSelection(
        _ selection: SettingsToolbarTab?,
        in visibleCases: [SettingsToolbarTab]
    ) -> SettingsToolbarTab? {
        guard let first = visibleCases.first else { return nil }
        guard let selection, visibleCases.contains(selection) else { return first }
        return selection
    }

    var id: String { rawValue }

    var sidebarGroup: SettingsSidebarGroup? {
        switch self {
        case .general, .features:
            return nil
        case .clipboard, .shelf, .screenshot, .inputMethod:
            return .productivity
        case .performance, .mouse, .rightClick, .keepAwake:
            return .system
        case .tokenUsage, .promptOptimizer, .translation:
            return .ai
        }
    }

    var systemImage: String {
        switch self {
        case .general: return "gearshape"
        case .inputMethod: return "keyboard"
        case .clipboard: return "doc.on.doc"
        case .shelf: return "tray.full"
        case .screenshot: return "camera.viewfinder"
        case .mouse: return "computermouse"
        case .rightClick: return "cursorarrow.click.2"
        case .performance: return "gauge.with.dots.needle.33percent"
        case .tokenUsage: return "chart.line.uptrend.xyaxis"
        case .keepAwake: return "moon.zzz.fill"
        case .promptOptimizer: return "wand.and.stars"
        case .translation: return "character.bubble"
        case .features: return "puzzlepiece.extension"
        }
    }

    /// 侧栏图标徽章底色（系统设置风格：彩色圆角方块 + 白色符号）。
    var sidebarTint: Color {
        switch self {
        case .general: return .gray
        case .features: return .purple
        case .inputMethod: return .blue
        case .clipboard: return .green
        case .shelf: return .orange
        case .screenshot: return .teal
        case .mouse: return .indigo
        case .rightClick: return .blue
        case .performance: return .green
        case .tokenUsage: return .orange
        case .keepAwake: return .purple
        case .promptOptimizer: return .purple
        case .translation: return .teal
        }
    }

    func title(in strings: Strings) -> String {
        switch self {
        case .general: return strings.settingsTabGeneral
        case .inputMethod: return strings.settingsTabInputMethod
        case .clipboard: return strings.settingsTabClipboard
        case .shelf: return strings.settingsTabShelf
        case .screenshot: return strings.settingsTabScreenshot
        case .mouse: return strings.settingsTabMouse
        case .rightClick: return strings.rightClickSettingsTitle
        case .performance: return strings.settingsTabPerformance
        case .tokenUsage: return strings.settingsTabTokenUsage
        case .keepAwake: return strings.featureHubNameKeepAwake
        case .promptOptimizer: return strings.settingsTabPromptOptimizer
        case .translation: return strings.settingsTabTranslation
        case .features: return strings.settingsTabFeatures
        }
    }
}

struct SettingsSidebarSection: Identifiable, Equatable {
    let group: SettingsSidebarGroup
    let tabs: [SettingsToolbarTab]

    var id: SettingsSidebarGroup { group }

    func title(in strings: Strings) -> String {
        group.title(in: strings)
    }
}

/// Token 用量设置页内部分段（通用 / 提供商 / 告警）。
enum TokenUsageSettingsSection: String, CaseIterable, Identifiable {
    case general
    case providers
    case alerts

    var id: String { rawValue }

    func title(in strings: Strings) -> String {
        switch self {
        case .general: return strings.tokenSettingsGenericSection
        case .providers: return strings.tokenSettingsProvidersSection
        case .alerts: return strings.tokenSettingsAlertsSection
        }
    }
}

/// 性能页内部分段（监控 / 菜单栏）。
enum PerformanceSettingsSection: String, CaseIterable, Identifiable {
    case monitor
    case menuBar

    var id: String { rawValue }

    func title(in strings: Strings) -> String {
        switch self {
        case .monitor: return strings.settingsTabMonitor
        case .menuBar: return strings.settingsTabMenuBar
        }
    }
}
