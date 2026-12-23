import Combine
import Foundation

/// 设置侧栏选中页与子分段的单一来源；窗口复用或搜索直达时由外部写入。
final class SettingsNavigationModel: ObservableObject {
    @Published var selectedTab: SettingsToolbarTab
    @Published var performanceSection: PerformanceSettingsSection = .monitor
    @Published var tokenUsageSection: TokenUsageSettingsSection = .general
    @Published var featureHubTab: FeatureHubTab = .overview

    init(selectedTab: SettingsToolbarTab = .general) {
        self.selectedTab = selectedTab
    }

    /// 将选中项解析到当前可见 tab；不可见时回退到第一个可见项。
    func select(
        _ tab: SettingsToolbarTab?,
        isAvailable: (AppFeature) -> Bool
    ) {
        let visible = SettingsToolbarTab.visibleCases(isAvailable: isAvailable)
        if let tab,
           let resolved = SettingsToolbarTab.resolvedSelection(tab, in: visible) {
            selectedTab = resolved
            return
        }
        if let first = visible.first {
            selectedTab = first
        }
    }

    /// 应用搜索结果：切换目标页面并同步落位到命中的子分段。
    func selectSearchMatch(
        _ match: SettingsSearchMatch,
        isAvailable: (AppFeature) -> Bool
    ) {
        select(match.tab, isAvailable: isAvailable)
        guard selectedTab == match.tab else { return }
        if let performanceSection = match.performanceSection {
            self.performanceSection = performanceSection
        }
        if let tokenSection = match.tokenSection {
            self.tokenUsageSection = tokenSection
        }
        if let featureHubTab = match.featureHubTab {
            self.featureHubTab = featureHubTab
        }
    }
}
