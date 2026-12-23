import SwiftUI

enum FeatureHubTab: String, CaseIterable, Identifiable {
    case overview
    case permissions

    var id: String { rawValue }
}

/// Feature Hub — 权限与会话状态；功能安装/卸载统一收口于此。
struct FeatureHubView: View {
    @ObservedObject var runtime = FeatureRuntime.shared
    @ObservedObject var l10n: L10n
    @ObservedObject private var cleaner = JunkCleaner.shared
    @ObservedObject private var uninstaller = AppUninstaller.shared
    @AppStorage(UserDefaultsKeys.keepAwakeMouseJiggleEnabled) private var keepAwakeMouseJiggleEnabled = false

    @State private var localTab: FeatureHubTab = .overview
    @State private var showingUninstallAllConfirm = false
    private let externalTab: Binding<FeatureHubTab>?

    private var selectedTab: Binding<FeatureHubTab> {
        externalTab ?? $localTab
    }

    init(
        l10n: L10n,
        selectedTab: Binding<FeatureHubTab>? = nil
    ) {
        self.l10n = l10n
        self.externalTab = selectedTab
    }

    private var strings: Strings { l10n.s }

    private var uninstallGuard: UtilityUninstallGuard {
        UtilityUninstallGuard(
            cleanerIsBusy: cleaner.isBusy,
            uninstallerIsBusy: uninstaller.isBusy
        )
    }

    var body: some View {
        // 分段 tab 与性能 / Token 用量页同构：置于页面顶部居中铺满、下接发丝线，
        // 不再嵌进 Form Section（Form 的分组内缩会让 tab 看起来从属于某个分组）。
        VStack(spacing: 0) {
            Picker("", selection: selectedTab) {
                Text(strings.featureHubTabFeatures)
                    .tag(FeatureHubTab.overview)
                Text(strings.featureHubTabPermissions)
                    .tag(FeatureHubTab.permissions)
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier(SettingsAccessibilityID.featureHubSegment.rawValue)
            .labelsHidden()
            .padding(.horizontal, 20)
            .padding(.top, 12)
            .padding(.bottom, 10)

            Divider()

            Group {
                if selectedTab.wrappedValue == .overview {
                    overviewForm
                } else {
                    permissionsForm
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .alert(strings.featureHubUninstallAllConfirmTitle, isPresented: $showingUninstallAllConfirm) {
            Button(strings.keepAwakeAuthCancel, role: .cancel) {}
            Button(strings.featureHubUninstallAllConfirmAction, role: .destructive) {
                Task { @MainActor in
                    for feature in AppFeature.allCases
                    where uninstallGuard.canSetAvailability(of: feature, to: false) {
                        _ = await runtime.setAvailableAsync(feature, false)
                    }
                }
            }
        } message: {
            Text(strings.featureHubUninstallAllConfirmMessage)
        }
    }

    private var overviewForm: some View {
        Form {
            restartBannerSection

            overviewSections
        }
        .settingsPageStyle()
    }

    /// 权限门户直接置于 Form 顶层，避免外层 Section 嵌套内部各权限 Section。
    private var permissionsForm: some View {
        Form {
            restartBannerSection

            PermissionsPortalView(
                runtime: runtime,
                strings: strings,
                mouseJiggleEnabled: keepAwakeMouseJiggleEnabled,
                introFooter: strings.featureHubPermissionsIntro
            )
        }
        .settingsPageStyle()
    }

    @ViewBuilder
    private var restartBannerSection: some View {
        if runtime.needsRestartToUnload {
            Section {
                FeatureRestartBanner(runtime: runtime, strings: strings)
            }
        }
    }

    @ViewBuilder
    private var overviewSections: some View {
        // 计数 + 批量操作同一行：批量动作属于本页内容，留在页内而不进窗口工具栏
        // （工具栏会让标题栏高度随页面切换变化）。
        Section {
            HStack {
                Text(String(format: strings.featureHubActiveCount,
                            runtime.availableCount, AppFeature.allCases.count))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button(strings.featureHubInstallAll) {
                    Task { @MainActor in
                        for feature in AppFeature.allCases {
                            _ = await runtime.setAvailableAsync(feature, true)
                        }
                    }
                }
                .disabled(runtime.availableCount == AppFeature.allCases.count)
                Button(strings.featureHubUninstallAll) {
                    showingUninstallAllConfirm = true
                }
                .disabled(runtime.availableCount == 0 || !uninstallGuard.canUninstallAll)
            }
            .controlSize(.small)

            if !uninstallGuard.canUninstallAll {
                Text(strings.utilityUninstallBusy)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } footer: {
            Text(strings.featureHubIntro)
                .fixedSize(horizontal: false, vertical: true)
        }

        // 安装/卸载开关：真正创建或释放 Manager
        ForEach(FeatureGroup.allCases, id: \.rawValue) { group in
            let features = FeatureGroup.features(in: group)
            if !features.isEmpty {
                Section(group.hubTitle(in: strings)) {
                    ForEach(features, id: \.rawValue) { feature in
                        FeatureRow(
                            feature: feature,
                            runtime: runtime,
                            strings: strings,
                            uninstallGuard: uninstallGuard
                        )
                    }
                }
            }
        }
    }
}
