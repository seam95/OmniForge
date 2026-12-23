import AppKit
import SwiftUI

struct MenuBarMetricsSettingsView: View {
    @ObservedObject var preferences: MonitorPreferences
    /// 普通引用而非整页 @ObservedObject：仅预览行订阅 monitor 采样 tick，避免每秒重建整个表单。
    let monitor: SystemMonitorManager
    let strings: Strings
    var isMonitorEnabled: Bool = true

    private var isMenuBarEnabled: Bool {
        isMonitorEnabled && !preferences.configuration.enabledMenuBarMetrics.isEmpty
    }

    var body: some View {
        Form {
            Section {
                Toggle(strings.menubarSettingsEnable, isOn: Binding(
                    get: { isMenuBarEnabled },
                    set: { enabled in
                        guard isMonitorEnabled else { return }
                        preferences.update { config in
                            if enabled {
                                if config.enabledMenuBarMetrics.isEmpty {
                                    // 优先恢复关闭前保存的选择；无历史记录时默认打开 CPU。
                                    if let saved = config.savedMenuBarMetrics, !saved.isEmpty {
                                        config.enabledMenuBarMetrics = saved
                                    } else {
                                        config.enabledMenuBarMetrics = [.cpu]
                                    }
                                }
                            } else {
                                if !config.enabledMenuBarMetrics.isEmpty {
                                    config.savedMenuBarMetrics = config.enabledMenuBarMetrics
                                }
                                config.enabledMenuBarMetrics = []
                            }
                        }
                    }
                ))
                .disabled(!isMonitorEnabled)
                .accessibilityIdentifier(SettingsAccessibilityID.menuBarEnabled.rawValue)
            }

            Section(strings.menubarSettingsPreview) {
                MenuBarMetricsPreviewRow(
                    preferences: preferences,
                    monitor: monitor,
                    isMenuBarEnabled: isMenuBarEnabled
                )
                .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
                .padding(.vertical, 4)
                .accessibilityIdentifier(SettingsAccessibilityID.menuBarPreview.rawValue)
            }
            .disabled(!isMenuBarEnabled)

            Section(strings.menubarSettingsTitle) {
                ForEach(preferences.configuration.menuBarMetricOrder, id: \.self) { metric in
                    HStack {
                        Toggle(metric.title(in: strings), isOn: Binding(
                            get: {
                                isMenuBarEnabled
                                    && preferences.configuration.enabledMenuBarMetrics.contains(metric)
                            },
                            set: { enabled in
                                guard isMenuBarEnabled else { return }
                                preferences.update { config in
                                    if enabled {
                                        config.enabledMenuBarMetrics.insert(metric)
                                    } else {
                                        config.enabledMenuBarMetrics.remove(metric)
                                    }
                                    if !config.enabledMenuBarMetrics.isEmpty {
                                        config.savedMenuBarMetrics = config.enabledMenuBarMetrics
                                    }
                                }
                            }
                        ))
                        .accessibilityIdentifier(SettingsAccessibilityID.menuBarMetricEnabled(metric))
                        Spacer()
                        HStack(spacing: 4) {
                            Button {
                                move(metric, delta: -1)
                            } label: {
                                Image(systemName: "chevron.up")
                                    .font(.system(size: 11, weight: .semibold))
                            }
                            .buttonStyle(.borderless)
                            .help(strings.settingsMoveUp)
                            .accessibilityLabel(strings.settingsMoveUp)
                            .disabled(!isMenuBarEnabled || preferences.configuration.menuBarMetricOrder.first == metric)

                            Button {
                                move(metric, delta: 1)
                            } label: {
                                Image(systemName: "chevron.down")
                                    .font(.system(size: 11, weight: .semibold))
                            }
                            .buttonStyle(.borderless)
                            .help(strings.settingsMoveDown)
                            .accessibilityLabel(strings.settingsMoveDown)
                            .disabled(!isMenuBarEnabled || preferences.configuration.menuBarMetricOrder.last == metric)
                        }
                    }
                }
            }
            .disabled(!isMenuBarEnabled)

            Section(strings.menubarSettingsSpacing) {
                Picker(strings.menubarSettingsSpacing, selection: Binding(
                    get: { preferences.configuration.menuBarSpacing },
                    set: { spacing in
                        preferences.update { $0.menuBarSpacing = spacing }
                    }
                )) {
                    Text(strings.menubarSettingsCompact).tag(MenuBarMetricSpacing.compact)
                    Text(strings.menubarSettingsStandard).tag(MenuBarMetricSpacing.standard)
                }
                .accessibilityIdentifier(SettingsAccessibilityID.menuBarSpacing.rawValue)

                Picker(strings.menubarSettingsMemoryStyle, selection: Binding(
                    get: { preferences.configuration.menuBarMemoryStyle },
                    set: { style in
                        preferences.update { $0.menuBarMemoryStyle = style }
                    }
                )) {
                    Text(strings.menubarSettingsMemoryPercent).tag(MemoryMenuBarStyle.percent)
                    Text(strings.menubarSettingsMemoryUsed).tag(MemoryMenuBarStyle.used)
                    Text(strings.menubarSettingsMemoryPressure).tag(MemoryMenuBarStyle.pressure)
                }
                .accessibilityIdentifier(SettingsAccessibilityID.menuBarMemoryStyle.rawValue)

                Toggle(strings.menubarSettingsNetworkUploadFirst, isOn: Binding(
                    get: { isMenuBarEnabled && preferences.configuration.networkUploadFirst },
                    set: { value in
                        guard isMenuBarEnabled else { return }
                        preferences.update { $0.networkUploadFirst = value }
                    }
                ))
                .accessibilityIdentifier(SettingsAccessibilityID.menuBarNetworkUploadFirst.rawValue)

                Toggle(strings.menubarSettingsCombineTemperatures, isOn: Binding(
                    get: { isMenuBarEnabled && preferences.configuration.combineTemperatures },
                    set: { value in
                        guard isMenuBarEnabled else { return }
                        preferences.update { $0.combineTemperatures = value }
                    }
                ))
                .accessibilityIdentifier(SettingsAccessibilityID.menuBarCombineTemperatures.rawValue)

                Toggle(strings.menubarSettingsSeparateStatusItems, isOn: Binding(
                    get: { isMenuBarEnabled && preferences.configuration.separateStatusItems },
                    set: { value in
                        guard isMenuBarEnabled else { return }
                        preferences.update { $0.separateStatusItems = value }
                    }
                ))
                .accessibilityIdentifier(SettingsAccessibilityID.menuBarSeparateItems.rawValue)

                Toggle(strings.menubarSettingsHideMainIcon, isOn: Binding(
                    get: { isMenuBarEnabled && preferences.configuration.hideMainIconWithMetrics },
                    set: { value in
                        guard isMenuBarEnabled else { return }
                        preferences.update { $0.hideMainIconWithMetrics = value }
                    }
                ))
                .accessibilityIdentifier(SettingsAccessibilityID.menuBarHideMainIcon.rawValue)
            }
            .disabled(!isMenuBarEnabled)
        }
        .settingsPageStyle()
    }

    private func move(_ metric: MenuBarMetric, delta: Int) {
        preferences.update { config in
            guard let index = config.menuBarMetricOrder.firstIndex(of: metric) else { return }
            let target = index + delta
            guard config.menuBarMetricOrder.indices.contains(target) else { return }
            config.menuBarMetricOrder.swapAt(index, target)
        }
    }
}

/// 独立预览行：隔离每秒采样 tick 的重绘范围。
private struct MenuBarMetricsPreviewRow: View {
    @ObservedObject var preferences: MonitorPreferences
    @ObservedObject var monitor: SystemMonitorManager
    let isMenuBarEnabled: Bool

    var body: some View {
        let metrics = isMenuBarEnabled
            ? preferences.configuration.menuBarMetricOrder.filter {
                preferences.configuration.enabledMenuBarMetrics.contains($0)
            }
            : []
        if metrics.isEmpty {
            Text("—")
                .foregroundStyle(.secondary)
        } else {
            let title = MenuBarMetricRenderer.attributedTitle(
                for: monitor.snapshot,
                metrics: metrics,
                configuration: preferences.configuration
            )
            // 显式 2x 光栅化 + 固有点尺寸显示：resizable/scaledToFit 拉伸会破坏
            // 像素对齐，最近邻采样放大后文字发糊（菜单栏本体从不缩放）
            Image(nsImage: MenuBarMetricRenderer.rasterize(title, backingScale: 2))
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityHidden(true)
        }
    }
}
