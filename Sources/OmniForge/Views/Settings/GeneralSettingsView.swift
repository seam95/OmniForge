import AppKit
import SwiftUI

@MainActor
struct GeneralSettingsView: View {
    let state: AppState
    @ObservedObject private var appearance: AppearanceSettings
    @ObservedObject private var updateManager: UpdateManager
    let onCheckForUpdates: @MainActor () -> Void

    @MainActor
    init(
        state: AppState,
        updateManager: UpdateManager = .shared,
        onCheckForUpdates: @escaping @MainActor () -> Void = {
            NSApp.activate(ignoringOtherApps: true)
            UpdateManager.shared.checkForUpdates()
        }
    ) {
        self.state = state
        self.updateManager = updateManager
        self.onCheckForUpdates = onCheckForUpdates
        _appearance = ObservedObject(wrappedValue: state.appearance)
    }

    private var currentVersionText: String {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.0"
        return String(format: state.l10n.s.settingsVersionFormat, version)
    }

    var body: some View {
        Form {
            Section(state.l10n.s.settingsGeneralSection) {
                Picker(state.l10n.s.settingsLanguage, selection: Binding(
                    get: { state.l10n.language == .systemDefault ? "" : state.l10n.language.rawValue },
                    set: { newValue in
                        if newValue.isEmpty {
                            state.l10n.setLanguage(nil)
                        } else if let lang = AppLanguage(rawValue: newValue) {
                            state.l10n.setLanguage(lang)
                        }
                        // 输入源显示名对齐应用语言，切换后立即刷新列表。
                        state.refreshInputSources()
                    }
                )) {
                    Text(state.l10n.s.settingsSystem).tag("")
                    Text(AppLanguage.en.displayName).tag(AppLanguage.en.rawValue)
                    Text(AppLanguage.zhHans.displayName).tag(AppLanguage.zhHans.rawValue)
                }
                .accessibilityIdentifier(SettingsAccessibilityID.generalLanguage.rawValue)

                Picker(selection: Binding(
                    get: { appearance.mode.rawValue },
                    set: { newValue in
                        if let mode = AppearanceMode(rawValue: newValue) {
                            appearance.setMode(mode)
                        }
                    }
                )) {
                    Text(state.l10n.s.settingsAppearanceSystem).tag(AppearanceMode.system.rawValue)
                    Text(state.l10n.s.settingsAppearanceLight).tag(AppearanceMode.light.rawValue)
                    Text(state.l10n.s.settingsAppearanceDark).tag(AppearanceMode.dark.rawValue)
                } label: {
                    // 既定规范：新设置项说明不平铺，走 InfoHint 气泡。
                    InfoHintLabel(state.l10n.s.settingsAppearance, hint: state.l10n.s.settingsAppearanceHint)
                }
                .accessibilityIdentifier(SettingsAccessibilityID.generalAppearance.rawValue)

                Toggle(state.l10n.s.settingsLaunchAtLogin, isOn: Binding(
                    get: { state.launchAtLogin.isEnabled },
                    set: { state.launchAtLogin.setEnabled($0) }
                ))
                .accessibilityIdentifier(SettingsAccessibilityID.generalLaunchAtLogin.rawValue)

                if let error = state.launchAtLogin.lastError {
                    Label(error.localizedDescription, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                        .accessibilityIdentifier(SettingsAccessibilityID.generalLaunchAtLoginError.rawValue)
                }

                Toggle(isOn: Binding(
                    get: { state.hideDockIcon },
                    set: { state.setHideDockIcon($0) }
                )) {
                    InfoHintLabel(state.l10n.s.settingsHideDockIcon, hint: state.l10n.s.settingsHideDockIconHint)
                }
                .accessibilityIdentifier(SettingsAccessibilityID.generalHideDockIcon.rawValue)

                Toggle(isOn: Binding(
                    get: {
                        UserDefaults.standard.object(forKey: UserDefaultsKeys.menuBarIconVisible) == nil
                            ? true
                            : UserDefaults.standard.bool(forKey: UserDefaultsKeys.menuBarIconVisible)
                    },
                    set: { value in
                        UserDefaults.standard.set(value, forKey: UserDefaultsKeys.menuBarIconVisible)
                        // 总开关开启即要图标：清掉性能页冲突的「有指标时隐藏主图标」，
                        // 避免该开关残留为「开着却不生效」的迷惑状态。
                        if value, state.monitorPreferences?.configuration.hideMainIconWithMetrics == true {
                            state.monitorPreferences?.update { $0.hideMainIconWithMetrics = false }
                        }
                    }
                )) {
                    InfoHintLabel(state.l10n.s.settingsMenuBarIcon, hint: state.l10n.s.settingsMenuBarIconHint)
                }
                .accessibilityIdentifier(SettingsAccessibilityID.generalMenuBarIcon.rawValue)
            }

            Section(state.l10n.s.settingsSoftwareUpdateSection) {
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(currentVersionText)
                            .font(.body)
                        if let availableVersion = updateManager.availableUpdateVersion {
                            Text(String(format: state.l10n.s.settingsUpdateAvailableHintFormat, availableVersion))
                                .font(.caption)
                                .foregroundStyle(Color.accentColor)
                        } else {
                            Text(state.l10n.s.settingsSoftwareUpdateHint)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    Button(
                        updateManager.availableUpdateVersion != nil
                            ? state.l10n.s.settingsViewUpdate
                            : state.l10n.s.settingsCheckForUpdates
                    ) {
                        onCheckForUpdates()
                    }
                    .disabled(updateManager.isCheckInProgress)
                    .accessibilityIdentifier(SettingsAccessibilityID.generalCheckForUpdates.rawValue)
                }
            }

            Section {
                Button {
                    OnboardingCoordinator.shared.relaunchOnboarding()
                } label: {
                    HStack {
                        Label(state.l10n.s.onboardingRelaunchButton, systemImage: "sparkles")
                        Spacer()
                    }
                }
            } footer: {
                Text(state.l10n.s.onboardingRelaunchHint)
            }
        }
        .settingsPageStyle()
    }
}
