import SwiftUI

struct SettingsView: View {
    @ObservedObject var state: AppState
    @ObservedObject var navigation: SettingsNavigationModel
    @ObservedObject private var runtime = FeatureRuntime.shared
    /// 固定显示侧栏，避免切换到非 Form 全页 detail 时系统自动收起 primary 列。
    @State private var columnVisibility = NavigationSplitViewVisibility.all
    @State private var searchQuery = ""
    private let translationKeychain = TranslationKeychainStore()

    init(
        state: AppState,
        navigation: SettingsNavigationModel? = nil
    ) {
        self.state = state
        self.navigation = navigation ?? SettingsNavigationModel()
    }

    var body: some View {
        let visibleTabs = SettingsToolbarTab.visibleCases(isAvailable: runtime.isAvailable)
        let visibleSections = SettingsToolbarTab.visibleSections(isAvailable: runtime.isAvailable)
        let trimmedQuery = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let searchMatches = trimmedQuery.isEmpty
            ? []
            : SettingsSearchCatalog.search(
                query: trimmedQuery,
                isAvailable: runtime.isAvailable,
                strings: state.l10n.s
            )

        NavigationSplitView(columnVisibility: $columnVisibility) {
            VStack(spacing: 0) {
                sidebarSearchField
                Divider()

                if trimmedQuery.isEmpty {
                    List(selection: $navigation.selectedTab) {
                        ForEach(visibleTabs.filter { $0.sidebarGroup == nil }) { tab in
                            sidebarRow(for: tab)
                        }

                        ForEach(visibleSections) { section in
                            Section(section.title(in: state.l10n.s)) {
                                ForEach(section.tabs) { tab in
                                    sidebarRow(for: tab)
                                }
                            }
                        }
                    }
                    .listStyle(.sidebar)
                } else if searchMatches.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "magnifyingglass")
                            .font(.title3)
                            .foregroundStyle(.tertiary)
                        Text(state.l10n.s.settingsSearchEmpty)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding()
                } else {
                    List {
                        ForEach(searchMatches) { match in
                            searchResultRow(for: match)
                        }
                    }
                    .listStyle(.sidebar)
                }
            }
            .navigationSplitViewColumnWidth(min: 185, ideal: 210, max: 250)
        } detail: {
            detail(for: navigation.selectedTab)
                .id(navigation.selectedTab)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .navigationSplitViewStyle(.balanced)
        .frame(minWidth: 760, idealWidth: 820, minHeight: 480, idealHeight: 560)
        // detail 切到非 Form 全页时，系统可能通过双向 binding 自动折叠 primary 列；
        // 切换后强制还原侧栏全显，抵消该回写。
        .onChange(of: navigation.selectedTab) { _, _ in
            columnVisibility = .all
        }
        .onChange(of: runtime.revision) { _, _ in
            navigation.select(navigation.selectedTab, isAvailable: runtime.isAvailable)
        }
        .omniNoFocusRing()
    }

    /// 侧边栏内部搜索框：刻意不使用 `.searchable()`，避免 SwiftUI 自动生成 NSToolbar
    /// 撑高标题栏并破坏跨页 chrome 高度稳定性契约。
    private var sidebarSearchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
            TextField("", text: $searchQuery, prompt: Text(state.l10n.s.settingsSearchPlaceholder))
                .textFieldStyle(.plain)
                .font(.system(size: 12))
            if !searchQuery.isEmpty {
                Button {
                    searchQuery = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(Color.primary.opacity(0.06))
        )
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
    }

    /// 侧栏行：彩色圆角徽章图标 + 标题（系统设置风格，选中态徽章保持彩色可读）。
    private func sidebarRow(for tab: SettingsToolbarTab) -> some View {
        Label {
            Text(tab.title(in: state.l10n.s))
        } icon: {
            sidebarIcon(for: tab)
        }
        .tag(tab)
    }

    private func searchResultRow(for match: SettingsSearchMatch) -> some View {
        let isSelected = navigation.selectedTab == match.tab
        return Button {
            navigation.selectSearchMatch(match, isAvailable: runtime.isAvailable)
        } label: {
            HStack(alignment: .center, spacing: 8) {
                sidebarIcon(for: match.tab)
                VStack(alignment: .leading, spacing: 2) {
                    Text(match.tab.title(in: state.l10n.s))
                        .font(.body)
                        .foregroundStyle(isSelected ? Color.accentColor : Color.primary)
                    if !match.matchedKeywords.isEmpty {
                        Text(
                            String(
                                format: state.l10n.s.settingsSearchMatchedPrefix,
                                match.matchedKeywords.joined(separator: " / ")
                            )
                        )
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.vertical, 2)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func sidebarIcon(for tab: SettingsToolbarTab) -> some View {
        Image(systemName: tab.systemImage)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(.white)
            .frame(width: 20, height: 20)
            .background(tab.sidebarTint, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
    }

    @ViewBuilder
    private func detail(for tab: SettingsToolbarTab) -> some View {
        switch tab {
        case .general:
            GeneralSettingsView(state: state)
                .navigationTitle(tab.title(in: state.l10n.s))
        case .inputMethod:
            InputMethodSettingsView(state: state)
                .navigationTitle(tab.title(in: state.l10n.s))
        case .clipboard:
            ClipboardSettingsView(state: state)
                .navigationTitle(tab.title(in: state.l10n.s))
        case .shelf:
            ShelfSettingsView(state: state)
                .navigationTitle(tab.title(in: state.l10n.s))
        case .screenshot:
            ScreenshotSettingsView(state: state)
                .navigationTitle(tab.title(in: state.l10n.s))
        case .mouse:
            MouseSettingsView(state: state)
                .navigationTitle(tab.title(in: state.l10n.s))
        case .rightClick:
            RightClickSettingsView(state: state)
                .navigationTitle(tab.title(in: state.l10n.s))
        case .performance:
            PerformanceSettingsView(
                state: state,
                selectedSection: $navigation.performanceSection,
                onOpenFeatures: openFeaturesOverview
            )
            .navigationTitle(tab.title(in: state.l10n.s))
        case .tokenUsage:
            TokenUsageSettingsView(
                state: state,
                selectedSection: $navigation.tokenUsageSection,
                onOpenFeatures: openFeaturesOverview
            )
            .navigationTitle(tab.title(in: state.l10n.s))
        case .keepAwake:
            KeepAwakeSettingsView(state: state)
                .navigationTitle(tab.title(in: state.l10n.s))
        case .promptOptimizer:
            PromptOptimizerSettingsView(state: state)
                .navigationTitle(tab.title(in: state.l10n.s))
        case .translation:
            if let manager = FeatureRuntime.shared.manager(
                for: .translation,
                as: TranslationManager.self
            ), let preferences = FeatureRuntime.shared.manager(
                for: .translation,
                as: TranslationPreferences.self
            ) {
                TranslationSettingsView(
                    preferences: preferences,
                    manager: manager,
                    keychain: translationKeychain,
                    l10n: state.l10n,
                    hotkeyManager: FeatureRuntime.shared.manager(
                        for: .translation,
                        as: TranslationHotkeyManager.self
                    )
                )
                .navigationTitle(tab.title(in: state.l10n.s))
            } else {
                featureUnavailableFallback(for: tab)
            }
        case .features:
            FeatureHubView(l10n: state.l10n, selectedTab: $navigation.featureHubTab)
                .navigationTitle(tab.title(in: state.l10n.s))
        }
    }

    private func openFeaturesOverview() {
        navigation.featureHubTab = .overview
        navigation.select(.features, isAvailable: runtime.isAvailable)
    }

    private func featureUnavailableFallback(for tab: SettingsToolbarTab) -> some View {
        VStack(spacing: 12) {
            Text(state.l10n.s.settingsFeatureUnavailableFallback)
                .font(.callout)
                .foregroundStyle(.secondary)
            Button(state.l10n.s.featureHubGoToInstall) {
                openFeaturesOverview()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationTitle(tab.title(in: state.l10n.s))
    }
}
