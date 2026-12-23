import SwiftUI

/// 性能设置聚合页：监控 / 菜单栏 两段。
/// 安装 / 卸载统一收口至「功能中心」，本页仅提供运行开关与参数配置。
struct PerformanceSettingsView: View {
    @ObservedObject var state: AppState
    @ObservedObject private var runtime = FeatureRuntime.shared
    @State private var localSection: PerformanceSettingsSection = .monitor
    private let externalSection: Binding<PerformanceSettingsSection>?
    private let onOpenFeatures: (() -> Void)?

    private var sectionBinding: Binding<PerformanceSettingsSection> {
        externalSection ?? $localSection
    }

    init(
        state: AppState,
        selectedSection: Binding<PerformanceSettingsSection>? = nil,
        onOpenFeatures: (() -> Void)? = nil
    ) {
        self.state = state
        self.externalSection = selectedSection
        self.onOpenFeatures = onOpenFeatures
    }

    private var isInstalled: Bool {
        runtime.isAvailable(.systemMonitor)
    }

    private var isMonitorEnabled: Bool {
        isInstalled && (state.monitorPreferences?.configuration.isEnabled == true)
    }

    var body: some View {
        VStack(spacing: 0) {
            if !isInstalled {
                Form {
                    Section {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(state.l10n.s.settingsFeatureUnavailableFallback)
                                .font(.callout)
                                .foregroundStyle(.secondary)
                            if let onOpenFeatures {
                                Button(state.l10n.s.featureHubGoToInstall) {
                                    onOpenFeatures()
                                }
                                .accessibilityIdentifier(SettingsAccessibilityID.performanceMonitorEnabled.rawValue)
                            }
                        }
                        .padding(.vertical, 4)
                    } footer: {
                        Text(state.l10n.s.featureHubDescSystemMonitor)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .settingsPageStyle()
            } else if let preferences = state.monitorPreferences,
                      let monitor = state.monitor {
                Picker("", selection: sectionBinding) {
                    ForEach(PerformanceSettingsSection.allCases) { item in
                        Text(item.title(in: state.l10n.s)).tag(item)
                    }
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier(SettingsAccessibilityID.performanceSegment.rawValue)
                .labelsHidden()
                .padding(.horizontal, 20)
                .padding(.top, 12)
                .padding(.bottom, 10)

                Divider()

                Group {
                    switch sectionBinding.wrappedValue {
                    case .monitor:
                        Form {
                            MonitorSettingsView(
                                preferences: preferences,
                                strings: state.l10n.s
                            )
                            MonitorPanelConfigurationView(
                                preferences: preferences,
                                strings: state.l10n.s,
                                isMonitorEnabled: isMonitorEnabled
                            )
                        }
                        .settingsPageStyle()
                    case .menuBar:
                        MenuBarMetricsSettingsView(
                            preferences: preferences,
                            monitor: monitor,
                            strings: state.l10n.s,
                            isMonitorEnabled: isMonitorEnabled
                        )
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }
}
