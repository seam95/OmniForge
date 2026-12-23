import Foundation

/// 设置侧栏搜索结果项，携带目标页面与可选子分段路由。
struct SettingsSearchMatch: Equatable, Identifiable {
    var id: String { tab.rawValue }
    let tab: SettingsToolbarTab
    let matchedKeywords: [String]
    let performanceSection: PerformanceSettingsSection?
    let tokenSection: TokenUsageSettingsSection?
    let featureHubTab: FeatureHubTab?
}

/// 设置侧栏纯函数搜索目录：支持中英文标题、核心设置项关键词与同义词匹配，
/// 自动过滤当前不可见（未安装）的特性页面，并支持子分段路由命中。
enum SettingsSearchCatalog {
    private struct Entry {
        let tab: SettingsToolbarTab
        let keywords: (Strings) -> [Keyword]
    }

    private struct Keyword {
        let display: String
        let terms: [String]
        var performanceSection: PerformanceSettingsSection? = nil
        var tokenSection: TokenUsageSettingsSection? = nil
        var featureHubTab: FeatureHubTab? = nil
    }

    static func search(
        query: String,
        isAvailable: (AppFeature) -> Bool,
        strings: Strings
    ) -> [SettingsSearchMatch] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let lowered = trimmed.lowercased()
        let visibleTabs = Set(SettingsToolbarTab.visibleCases(isAvailable: isAvailable))

        var titleMatches: [SettingsSearchMatch] = []
        var keywordMatches: [SettingsSearchMatch] = []

        for entry in entries where visibleTabs.contains(entry.tab) {
            let localizedTitle = entry.tab.title(in: strings)
            let enTitle = entry.tab.title(in: .en)
            let zhTitle = entry.tab.title(in: .zhHans)
            let isTitleMatch = [localizedTitle, enTitle, zhTitle].contains {
                $0.lowercased().contains(lowered)
            }

            let matched = entry.keywords(strings).filter { keyword in
                keyword.display.lowercased().contains(lowered)
                    || keyword.terms.contains { $0.lowercased().contains(lowered) }
            }

            if isTitleMatch || !matched.isEmpty {
                var seen = Set<String>()
                let displays = matched.map(\.display).filter { seen.insert($0).inserted }
                let firstSubtarget = matched.first {
                    $0.performanceSection != nil || $0.tokenSection != nil || $0.featureHubTab != nil
                }
                let match = SettingsSearchMatch(
                    tab: entry.tab,
                    matchedKeywords: Array(displays.prefix(3)),
                    performanceSection: firstSubtarget?.performanceSection,
                    tokenSection: firstSubtarget?.tokenSection,
                    featureHubTab: firstSubtarget?.featureHubTab
                )
                if isTitleMatch {
                    titleMatches.append(match)
                } else {
                    keywordMatches.append(match)
                }
            }
        }

        return titleMatches + keywordMatches
    }

    private static let entries: [Entry] = [
        Entry(tab: .general) { s in
            [
                Keyword(display: s.settingsLanguage, terms: ["language", "语言", "中文", "english", "locale"]),
                Keyword(display: s.settingsAppearance, terms: ["appearance", "theme", "dark", "light", "外观", "主题", "深色", "暗黑", "浅色"]),
                Keyword(display: s.settingsLaunchAtLogin, terms: ["launch", "login", "startup", "开机", "自启", "启动"]),
                Keyword(display: s.settingsHideDockIcon, terms: ["dock", "icon", "隐藏"]),
                Keyword(display: s.settingsMenuBarIcon, terms: ["menubar", "menu bar", "icon", "菜单栏", "图标"]),
                Keyword(display: s.settingsCheckForUpdates, terms: ["update", "version", "sparkle", "更新", "版本"]),
                Keyword(display: s.onboardingRelaunchButton, terms: ["onboarding", "welcome", "guide", "引导", "向导"]),
            ]
        },
        Entry(tab: .features) { s in
            [
                Keyword(display: s.featureHubTabFeatures, terms: ["feature", "install", "uninstall", "module", "功能", "安装", "卸载"], featureHubTab: .overview),
                Keyword(display: s.featureHubTabPermissions, terms: ["permission", "accessibility", "fda", "disk", "screen", "notification", "权限", "辅助功能", "完全磁盘", "屏幕录制", "通知", "输入监控"], featureHubTab: .permissions),
            ]
        },
        Entry(tab: .inputMethod) { s in
            [
                Keyword(display: s.settingsInputMethodSection, terms: ["input", "ime", "keyboard", "lock", "pinyin", "输入法", "锁定", "拼音", "键盘"]),
            ]
        },
        Entry(tab: .clipboard) { s in
            [
                Keyword(display: s.settingsClipboardHotkey, terms: ["hotkey", "shortcut", "paste", "快捷键", "热键", "剪贴板"]),
                Keyword(display: s.settingsClipboardRetentionDays, terms: ["retention", "days", "expire", "保留", "天数", "清理"]),
                Keyword(display: s.settingsClipboardMaxEntries, terms: ["max", "entries", "limit", "最大", "条数", "上限"]),
            ]
        },
        Entry(tab: .shelf) { s in
            [
                Keyword(display: s.shelfHotkeyLabel, terms: ["shelf", "hotkey", "shortcut", "暂存架", "货架", "快捷键", "热键"]),
                Keyword(display: s.shelfShakeToggle, terms: ["shake", "drag", "晃动", "拖拽", "拖动"]),
                Keyword(display: s.shelfDropZoneToggle, terms: ["drop", "zone", "投放"]),
                Keyword(display: s.shelfExclusionsTitle, terms: ["exclude", "exclusion", "app", "排除", "应用"]),
            ]
        },
        Entry(tab: .screenshot) { s in
            [
                Keyword(display: s.screenshotHotkeysSection, terms: ["screenshot", "hotkey", "shortcut", "pin", "截图", "贴图", "快捷键", "热键"]),
                Keyword(display: s.screenshotSaveDirectory, terms: ["directory", "folder", "path", "prefix", "保存", "目录", "前缀"]),
                Keyword(display: s.recordingSection, terms: ["record", "video", "mp4", "gif", "录屏", "录制", "视频"]),
                Keyword(display: s.screenshotScrollSection, terms: ["scroll", "long", "长截图", "滚动"]),
                Keyword(display: s.clotheslineSectionTitle, terms: ["clothesline", "inbox", "hang", "晾衣绳", "挂绳"]),
                Keyword(display: s.screenshotPermissionSection, terms: ["screen", "permission", "屏幕录制", "权限"]),
            ]
        },
        Entry(tab: .mouse) { s in
            [
                Keyword(display: s.invertMouseScroll, terms: ["scroll", "invert", "reverse", "wheel", "反转", "滚轮", "滚动"]),
                Keyword(display: s.smoothScrollName, terms: ["smooth", "step", "平滑", "步长"]),
                Keyword(display: s.mouseNavigationSection, terms: ["back", "forward", "side", "button", "侧键", "前进", "后退"]),
                Keyword(display: s.dockClickSection, terms: ["dock", "minimize", "cycle", "最小化", "切换窗口"]),
            ]
        },
        Entry(tab: .rightClick) { s in
            [
                Keyword(display: s.rightClickExtensionStatusSection, terms: ["finder", "extension", "pluginkit", "访达", "扩展", "右键"]),
                Keyword(display: s.rightClickMenuHierarchySection, terms: ["menu", "submenu", "collapse", "菜单", "折叠"]),
                Keyword(display: s.rightClickFileExtensionsSection, terms: ["file", "extension", "txt", "md", "新建", "后缀", "扩展名"]),
                Keyword(display: s.rightClickFavoriteDirectoriesSection, terms: ["favorite", "directory", "folder", "常用", "目录", "文件夹"]),
            ]
        },
        Entry(tab: .performance) { s in
            [
                Keyword(display: s.monitorSettingsRefreshInterval, terms: ["monitor", "monitoring", "performance", "refresh", "interval", "cpu", "gpu", "memory", "ram", "监控", "性能", "刷新", "间隔", "采样", "内存"], performanceSection: .monitor),
                Keyword(display: s.monitorSettingsTemperatureUnit, terms: ["temperature", "celsius", "fahrenheit", "温度", "摄氏", "华氏"], performanceSection: .monitor),
                Keyword(display: s.monitorPanelSectionsTitle, terms: ["disk", "network", "power", "battery", "磁盘", "网络", "电源", "电池"], performanceSection: .monitor),
                Keyword(display: s.menubarSettingsTitle, terms: ["menubar", "menu bar", "metric", "spacing", "upload", "separate", "菜单栏", "指标", "间距", "预览", "合并温度", "隐藏主图标"], performanceSection: .menuBar),
            ]
        },
        Entry(tab: .tokenUsage) { s in
            [
                Keyword(display: s.tokenSettingsRefreshInterval, terms: ["refresh", "interval", "period", "unit", "刷新", "周期", "单位", "万", "亿"], tokenSection: .general),
                Keyword(display: s.tokenSettingsProvidersSection, terms: ["provider", "deepseek", "trae", "opencode", "ark", "stepfun", "ollama", "claude", "codex", "api key", "jwt", "提供商", "钥匙串", "额度", "余额"], tokenSection: .providers),
                Keyword(display: s.tokenSettingsAlertsSection, terms: ["alert", "threshold", "pace", "notification", "告警", "阈值", "步速", "通知"], tokenSection: .alerts),
            ]
        },
        Entry(tab: .keepAwake) { s in
            [
                Keyword(display: s.keepAwakeDefaultDuration, terms: ["duration", "awake", "sleep", "auto", "时长", "休眠", "防休眠", "启动"]),
                Keyword(display: s.keepAwakeBatteryThreshold, terms: ["battery", "low", "电量", "低电量"]),
                Keyword(display: s.keepAwakeShowCountdown, terms: ["countdown", "menubar", "倒计时", "菜单栏"]),
                Keyword(display: s.keepAwakeSectionShortcut, terms: ["hotkey", "shortcut", "快捷键", "热键"]),
                Keyword(display: s.keepAwakeSectionPointer, terms: ["jiggle", "mouse", "pointer", "微动", "鼠标", "指针"]),
                Keyword(display: s.keepAwakeSectionClamshell, terms: ["clamshell", "lid", "sudo", "auth", "合盖", "授权"]),
            ]
        },
        Entry(tab: .promptOptimizer) { s in
            [
                Keyword(display: s.promptOptimizerModelSection, terms: ["prompt", "ai", "url", "base url", "model", "api key", "deepseek", "test", "提示词", "模型", "密钥", "测试连接"]),
                Keyword(display: s.promptOptimizerAutoReplace, terms: ["replace", "paste", "自动替换", "替换"]),
                Keyword(display: s.promptOptimizerHotkeySection, terms: ["hotkey", "shortcut", "快捷键", "热键"]),
            ]
        },
        Entry(tab: .translation) { s in
            [
                Keyword(display: s.translationSettingsEngineSection, terms: ["translate", "engine", "system", "ai", "翻译", "引擎", "系统翻译"]),
                Keyword(display: s.translationSettingsModelSection, terms: ["url", "base url", "model", "api key", "test", "模型", "密钥", "接口", "测试连接"]),
                Keyword(display: s.translationSettingsLanguageSection, terms: ["source", "target", "language", "源语言", "目标语言", "语言"]),
                Keyword(display: s.translationSettingsHotkeySection, terms: ["hotkey", "shortcut", "快捷键", "热键"]),
            ]
        },
    ]
}
