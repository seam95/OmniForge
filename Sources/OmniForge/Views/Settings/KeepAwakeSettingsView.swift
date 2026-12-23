import ApplicationServices
import Combine
import KeyboardShortcuts
import SwiftUI

/// 保持唤醒设置状态源：统一管理全部 7 项 UserDefaults 偏好，消除裸读写导致的界面不刷新，
/// 并监听外部 UserDefaults 变化同步更新。
@MainActor
final class KeepAwakeSettingsStore: ObservableObject {
    @Published private(set) var defaultDurationMinutes: Int
    @Published private(set) var batteryLimitPercent: Int
    @Published private(set) var autoStart: Bool
    @Published private(set) var showCountdown: Bool
    @Published private(set) var shortcutEnabled: Bool
    @Published private(set) var mouseJiggleEnabled: Bool
    @Published private(set) var mouseJiggleIntervalMinutes: Int
    @Published private(set) var clamshellPreferred: Bool
    @Published private(set) var configError: String?

    private let userDefaults: UserDefaults
    private var cancellables = Set<AnyCancellable>()

    init(userDefaults: UserDefaults = .standard) {
        self.userDefaults = userDefaults
        self.defaultDurationMinutes = Self.loadInt(userDefaults, UserDefaultsKeys.keepAwakeDefaultDurationMinutes, default: 0)
        self.batteryLimitPercent = Self.loadInt(userDefaults, UserDefaultsKeys.keepAwakeBatteryLimitPercent, default: 10)
        self.autoStart = Self.loadBool(userDefaults, UserDefaultsKeys.keepAwakeAutoStart, default: false)
        self.showCountdown = Self.loadBool(userDefaults, UserDefaultsKeys.keepAwakeShowCountdown, default: false)
        self.shortcutEnabled = Self.loadBool(userDefaults, UserDefaultsKeys.keepAwakeShortcutEnabled, default: true)
        self.mouseJiggleEnabled = Self.loadBool(userDefaults, UserDefaultsKeys.keepAwakeMouseJiggleEnabled, default: false)
        self.mouseJiggleIntervalMinutes = Self.loadInt(userDefaults, UserDefaultsKeys.keepAwakeMouseJiggleIntervalMinutes, default: 5)
        self.clamshellPreferred = Self.loadBool(userDefaults, UserDefaultsKeys.keepAwakeClamshellPreferred, default: false)

        NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification, object: userDefaults)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.reloadFromDefaults()
            }
            .store(in: &cancellables)
    }

    func reloadFromDefaults() {
        let duration = Self.loadInt(userDefaults, UserDefaultsKeys.keepAwakeDefaultDurationMinutes, default: 0)
        if defaultDurationMinutes != duration { defaultDurationMinutes = duration }

        let battery = Self.loadInt(userDefaults, UserDefaultsKeys.keepAwakeBatteryLimitPercent, default: 10)
        if batteryLimitPercent != battery { batteryLimitPercent = battery }

        let nextAutoStart = Self.loadBool(userDefaults, UserDefaultsKeys.keepAwakeAutoStart, default: false)
        if autoStart != nextAutoStart { autoStart = nextAutoStart }

        let nextCountdown = Self.loadBool(userDefaults, UserDefaultsKeys.keepAwakeShowCountdown, default: false)
        if showCountdown != nextCountdown { showCountdown = nextCountdown }

        let nextShortcut = Self.loadBool(userDefaults, UserDefaultsKeys.keepAwakeShortcutEnabled, default: true)
        if shortcutEnabled != nextShortcut { shortcutEnabled = nextShortcut }

        let nextJiggle = Self.loadBool(userDefaults, UserDefaultsKeys.keepAwakeMouseJiggleEnabled, default: false)
        if mouseJiggleEnabled != nextJiggle { mouseJiggleEnabled = nextJiggle }

        let nextInterval = Self.loadInt(userDefaults, UserDefaultsKeys.keepAwakeMouseJiggleIntervalMinutes, default: 5)
        if mouseJiggleIntervalMinutes != nextInterval { mouseJiggleIntervalMinutes = nextInterval }

        let nextClamshell = Self.loadBool(userDefaults, UserDefaultsKeys.keepAwakeClamshellPreferred, default: false)
        if clamshellPreferred != nextClamshell { clamshellPreferred = nextClamshell }
    }

    func setDefaultDurationMinutes(_ minutes: Int) {
        do {
            _ = try KeepAwakeDuration.parse(minutes)
            defaultDurationMinutes = minutes
            userDefaults.set(minutes, forKey: UserDefaultsKeys.keepAwakeDefaultDurationMinutes)
            configError = nil
        } catch {
            configError = String(describing: error)
        }
    }

    func setBatteryLimitPercent(_ percent: Int) {
        do {
            _ = try KeepAwakeBatteryLimit.parse(percent)
            batteryLimitPercent = percent
            userDefaults.set(percent, forKey: UserDefaultsKeys.keepAwakeBatteryLimitPercent)
            configError = nil
        } catch {
            configError = String(describing: error)
        }
    }

    func setAutoStart(_ enabled: Bool) {
        autoStart = enabled
        userDefaults.set(enabled, forKey: UserDefaultsKeys.keepAwakeAutoStart)
    }

    func setShowCountdown(_ enabled: Bool) {
        showCountdown = enabled
        userDefaults.set(enabled, forKey: UserDefaultsKeys.keepAwakeShowCountdown)
    }

    func setShortcutEnabled(_ enabled: Bool) {
        shortcutEnabled = enabled
        userDefaults.set(enabled, forKey: UserDefaultsKeys.keepAwakeShortcutEnabled)
    }

    func setMouseJiggleEnabled(_ enabled: Bool) {
        mouseJiggleEnabled = enabled
        userDefaults.set(enabled, forKey: UserDefaultsKeys.keepAwakeMouseJiggleEnabled)
    }

    func setMouseJiggleIntervalMinutes(_ minutes: Int) {
        do {
            _ = try KeepAwakePointerInterval.parse(minutes)
            mouseJiggleIntervalMinutes = minutes
            userDefaults.set(minutes, forKey: UserDefaultsKeys.keepAwakeMouseJiggleIntervalMinutes)
            configError = nil
        } catch {
            configError = String(describing: error)
        }
    }

    func setClamshellPreferred(_ enabled: Bool) {
        clamshellPreferred = enabled
        userDefaults.set(enabled, forKey: UserDefaultsKeys.keepAwakeClamshellPreferred)
    }

    private static func loadBool(_ defaults: UserDefaults, _ key: String, default fallback: Bool) -> Bool {
        defaults.object(forKey: key) == nil ? fallback : defaults.bool(forKey: key)
    }

    private static func loadInt(_ defaults: UserDefaults, _ key: String, default fallback: Int) -> Int {
        defaults.object(forKey: key) == nil ? fallback : defaults.integer(forKey: key)
    }
}

/// 保持唤醒设置页：会话 / 电量 / 菜单栏 / 快捷键 / 微动 / 合盖 / 诊断。
struct KeepAwakeSettingsView: View {
    @ObservedObject var state: AppState
    @ObservedObject private var runtime = FeatureRuntime.shared
    @ObservedObject private var permissions = Permissions.shared
    @StateObject private var prefs: KeepAwakeSettingsStore
    private let userDefaults: UserDefaults

    @State private var isAuthorizing = false
    @State private var authorizationMessage: String?
    @State private var capability: ClamshellCapability = .checking
    @State private var showInstallDisclosure = false
    @State private var showRemoveConfirmation = false

    private var s: Strings { state.l10n.s }

    init(state: AppState, userDefaults: UserDefaults = .standard) {
        self.state = state
        self.userDefaults = userDefaults
        self._prefs = StateObject(wrappedValue: KeepAwakeSettingsStore(userDefaults: userDefaults))
    }

    var body: some View {
        Form {
            if let configError = prefs.configError {
                Section {
                    Text(configError)
                        .foregroundStyle(.red)
                        .font(.callout)
                }
            }

            sessionSection
            batterySection
            menuBarSection
            shortcutSection
            pointerSection
            clamshellSection
            diagnosticsSection
        }
        .settingsPageStyle()
        .task {
            await refreshCapability()
        }
        .alert(s.keepAwakeAuthDisclosureTitle, isPresented: $showInstallDisclosure) {
            Button(s.keepAwakeAuthCancel, role: .cancel) {}
            Button(s.keepAwakeAuthContinue) {
                Task { await performInstallAuthorization() }
            }
        } message: {
            Text(s.keepAwakeAuthDisclosureBody)
        }
        .alert(s.keepAwakeAuthRemoveTitle, isPresented: $showRemoveConfirmation) {
            Button(s.keepAwakeAuthCancel, role: .cancel) {}
            Button(s.keepAwakeAuthRemove, role: .destructive) {
                Task { await performRemoveAuthorization() }
            }
        } message: {
            Text(s.keepAwakeAuthRemoveBody)
        }
    }

    // MARK: - Sections

    private var sessionSection: some View {
        Section(s.keepAwakeSectionSession) {
            Picker(s.keepAwakeDefaultDuration, selection: durationBinding) {
                Text(s.keepAwakeDurationIndefinite).tag(0)
                Text(String(format: s.keepAwakeDurationMinutesFormat, 15)).tag(15)
                Text(String(format: s.keepAwakeDurationMinutesFormat, 30)).tag(30)
                Text(String(format: s.keepAwakeDurationHoursFormat, 1)).tag(60)
                Text(String(format: s.keepAwakeDurationHoursFormat, 2)).tag(120)
                Text(String(format: s.keepAwakeDurationHoursFormat, 4)).tag(240)
                Text(String(format: s.keepAwakeDurationHoursFormat, 8)).tag(480)
            }
            .accessibilityIdentifier(SettingsAccessibilityID.keepAwakeDuration.rawValue)
            Toggle(s.keepAwakeAutoStart, isOn: Binding(
                get: { prefs.autoStart },
                set: { prefs.setAutoStart($0) }
            ))
            .accessibilityIdentifier(SettingsAccessibilityID.keepAwakeAutoStart.rawValue)
        }
    }

    private var batterySection: some View {
        Section(s.keepAwakeSectionBattery) {
            Picker(selection: batteryBinding) {
                Text(s.keepAwakeBatteryOff).tag(0)
                Text(String(format: s.keepAwakeBatteryPercentFormat, 5)).tag(5)
                Text(String(format: s.keepAwakeBatteryPercentFormat, 10)).tag(10)
                Text(String(format: s.keepAwakeBatteryPercentFormat, 15)).tag(15)
                Text(String(format: s.keepAwakeBatteryPercentFormat, 20)).tag(20)
            } label: {
                InfoHintLabel(s.keepAwakeBatteryThreshold, hint: s.keepAwakeBatteryCaption)
            }
            .accessibilityIdentifier(SettingsAccessibilityID.keepAwakeBatteryThreshold.rawValue)
        }
    }

    private var menuBarSection: some View {
        Section(s.keepAwakeSectionMenuBar) {
            Toggle(s.keepAwakeShowCountdown, isOn: Binding(
                get: { prefs.showCountdown },
                set: { prefs.setShowCountdown($0) }
            ))
            .accessibilityIdentifier(SettingsAccessibilityID.keepAwakeCountdown.rawValue)
        }
    }

    private var shortcutSection: some View {
        Section(s.keepAwakeSectionShortcut) {
            Toggle(s.keepAwakeEnableShortcut, isOn: Binding(
                get: { prefs.shortcutEnabled },
                set: { enabled in
                    prefs.setShortcutEnabled(enabled)
                    runtime.manager(for: .keepAwake, as: KeepAwakeHotkeyManager.self)?.syncRegistrationWithGates()
                }
            ))
            .accessibilityIdentifier(SettingsAccessibilityID.keepAwakeHotkeyEnabled.rawValue)
            if let hotkeyManager = runtime.manager(for: .keepAwake, as: KeepAwakeHotkeyManager.self) {
                KeepAwakeHotkeyRow(
                    hotkeyManager: hotkeyManager,
                    l10n: state.l10n,
                    isEnabled: prefs.shortcutEnabled
                )
            } else {
                Text(s.keepAwakeHotkeyManagerMissing)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var pointerSection: some View {
        Section(s.keepAwakeSectionPointer) {
            Toggle(isOn: Binding(
                get: { prefs.mouseJiggleEnabled },
                set: { prefs.setMouseJiggleEnabled($0) }
            )) {
                InfoHintLabel(s.keepAwakeEnableJiggle, hint: s.keepAwakeJiggleCaption)
            }
            .accessibilityIdentifier(SettingsAccessibilityID.keepAwakePointerJiggleEnabled.rawValue)
            Picker(s.keepAwakeJiggleInterval, selection: pointerIntervalBinding) {
                Text(String(format: s.keepAwakeDurationMinutesFormat, 1)).tag(1)
                Text(String(format: s.keepAwakeDurationMinutesFormat, 2)).tag(2)
                Text(String(format: s.keepAwakeDurationMinutesFormat, 5)).tag(5)
                Text(String(format: s.keepAwakeDurationMinutesFormat, 10)).tag(10)
                Text(String(format: s.keepAwakeDurationMinutesFormat, 15)).tag(15)
            }
            .disabled(!prefs.mouseJiggleEnabled)
            .accessibilityIdentifier(SettingsAccessibilityID.keepAwakePointerJiggleInterval.rawValue)

            if permissions.accessibility {
                Label(s.featureHubPermStatusGranted, systemImage: "checkmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.green)
            } else {
                Button(s.keepAwakeRequestAccessibility) {
                    permissions.requestAccessibility()
                }
            }
        }
    }

    private var clamshellSection: some View {
        let isUnsupported: Bool = {
            if case .unsupported = capability { return true }
            return false
        }()
        let isChecking: Bool = {
            if case .checking = capability { return true }
            return false
        }()
        let needsAuth: Bool = {
            if case .needsAuthorization = capability { return true }
            return false
        }()

        return Section(s.keepAwakeSectionClamshell) {
            Toggle(isOn: clamshellPreferredBinding) {
                InfoHintLabel(s.keepAwakePreferClamshell, hint: s.keepAwakeAuthDisclosureBody)
            }
            .disabled(isUnsupported)
            .accessibilityIdentifier(SettingsAccessibilityID.keepAwakeClamshellPreferred.rawValue)
            Text("\(s.keepAwakeCapabilityPrefix)：\(capabilitySummary)")
                .font(.caption)
                .foregroundStyle(.secondary)
            if let message = authorizationMessage {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            HStack {
                Button(isAuthorizing ? s.keepAwakeMenuProcessing : s.keepAwakeConfigureAuth) {
                    showInstallDisclosure = true
                }
                .disabled(isAuthorizing || isUnsupported || isChecking)
                Button(s.keepAwakeRemoveAuth) {
                    showRemoveConfirmation = true
                }
                .disabled(isAuthorizing || isUnsupported || isChecking || needsAuth)
                Button(s.keepAwakeRefreshStatus) {
                    Task { await refreshCapability() }
                }
                .disabled(isAuthorizing || isChecking)
            }
        }
    }

    private var diagnosticsSection: some View {
        Section(s.keepAwakeSectionDiagnostics) {
            if let manager = state.keepAwakeManager {
                Text(KeepAwakeDiagnosticText.session(manager.state, strings: s))
                Text(KeepAwakeDiagnosticText.clamshell(manager.clamshellState, strings: s))
                if let err = manager.lastOperationError {
                    Text(String(format: s.keepAwakeDiagErrorFormat, String(describing: err)))
                        .foregroundStyle(.red)
                }
            } else {
                Text(s.keepAwakeDiagManagerMissing)
                    .foregroundStyle(.secondary)
            }
            if let recovery = state.clamshellRecoveryCoordinator {
                KeepAwakeRecoveryDiagnosticRow(recovery: recovery, strings: s)
            }
        }
    }

    // MARK: - Capability summary

    private var capabilitySummary: String {
        switch capability {
        case .checking: return s.keepAwakeCapabilityChecking
        case .unsupported(let reason):
            return String(format: s.keepAwakeCapabilityUnsupportedFormat, reason)
        case .needsAuthorization: return s.keepAwakeCapabilityNeedsAuth
        case .ready: return s.keepAwakeCapabilityReady
        case .conflict(let reason):
            return String(format: s.keepAwakeCapabilityConflictFormat, reason)
        case .invalidAuthorization(let reason):
            return String(format: s.keepAwakeCapabilityInvalidFormat, reason)
        }
    }

    // MARK: - Bindings

    private var durationBinding: Binding<Int> {
        Binding(
            get: { prefs.defaultDurationMinutes },
            set: { prefs.setDefaultDurationMinutes($0) }
        )
    }

    private var batteryBinding: Binding<Int> {
        Binding(
            get: { prefs.batteryLimitPercent },
            set: { prefs.setBatteryLimitPercent($0) }
        )
    }

    private var pointerIntervalBinding: Binding<Int> {
        Binding(
            get: { prefs.mouseJiggleIntervalMinutes },
            set: { prefs.setMouseJiggleIntervalMinutes($0) }
        )
    }

    private var clamshellPreferredBinding: Binding<Bool> {
        Binding(
            get: { prefs.clamshellPreferred },
            set: { newValue in
                prefs.setClamshellPreferred(newValue)
                Task {
                    await state.keepAwakeManager?.setClamshellPreferred(newValue)
                }
            }
        )
    }

    // MARK: - Authorization

    private func refreshCapability() async {
        if let manager = state.keepAwakeManager {
            capability = await manager.refreshClamshellCapability()
        } else {
            capability = .unsupported(reason: s.keepAwakeDiagManagerMissing)
        }
    }

    private func performInstallAuthorization() async {
        guard !isAuthorizing else { return }
        isAuthorizing = true
        defer { isAuthorizing = false }

        guard let manager = state.keepAwakeManager else {
            authorizationMessage = s.keepAwakeAuthManagerMissingInstall
            return
        }
        do {
            try await manager.installClamshellAuthorization()
            authorizationMessage = s.keepAwakeAuthInstallSuccess
            await refreshCapability()
            if prefs.clamshellPreferred {
                await manager.setClamshellPreferred(true)
            }
        } catch let error as KeepAwakeError {
            authorizationMessage = error.localizedDescriptionText(strings: s)
        } catch {
            authorizationMessage = String(describing: error)
        }
    }

    private func performRemoveAuthorization() async {
        guard !isAuthorizing else { return }
        isAuthorizing = true
        defer { isAuthorizing = false }

        do {
            if let manager = state.keepAwakeManager {
                try await manager.removeClamshellAuthorization()
            } else if let recovery = state.clamshellRecoveryCoordinator {
                try await recovery.removeAuthorization()
            } else {
                authorizationMessage = s.keepAwakeAuthNoRemoveEntry
                return
            }
            authorizationMessage = s.keepAwakeAuthRemoveSuccess
            await refreshCapability()
        } catch let error as KeepAwakeError {
            authorizationMessage = error.localizedDescriptionText(strings: s)
        } catch {
            authorizationMessage = String(describing: error)
        }
    }
}

/// 保持唤醒快捷键行：直接观察 `KeepAwakeHotkeyManager` 并复用统一的 `HotkeyRecorderView`。
private struct KeepAwakeHotkeyRow: View {
    @ObservedObject var hotkeyManager: KeepAwakeHotkeyManager
    @ObservedObject var l10n: L10n
    let isEnabled: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(l10n.s.keepAwakeSectionShortcut)
                Spacer()
                HotkeyRecorderView(
                    displayText: hotkeyManager.hotkey.displayString,
                    onShortcutChanged: { shortcut in
                        guard let definition = HotkeyDefinition(shortcut: shortcut) else { return }
                        hotkeyManager.updateHotkey(definition)
                    },
                    l10n: l10n
                )
            }
            .disabled(!isEnabled)

            if isEnabled, let error = hotkeyManager.registrationError {
                Text(String(describing: error))
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
    }
}

private struct KeepAwakeRecoveryDiagnosticRow: View {
    @ObservedObject var recovery: ClamshellRecoveryCoordinator
    let strings: Strings

    var body: some View {
        Text(KeepAwakeDiagnosticText.recovery(recovery.state, strings: strings))
    }
}

enum KeepAwakeDiagnosticText {
    static func make(
        session: KeepAwakeSessionState,
        clamshell: ClamshellState,
        recovery: ClamshellRecoveryUIState,
        strings: Strings
    ) -> String {
        [
            self.session(session, strings: strings),
            self.clamshell(clamshell, strings: strings),
            self.recovery(recovery, strings: strings),
        ].joined(separator: "\n")
    }

    static func session(_ state: KeepAwakeSessionState, strings: Strings) -> String {
        let value: String
        switch state {
        case .inactive: value = strings.keepAwakeStatusNormalSleep
        case .activating: value = strings.keepAwakeStatusStarting
        case let .active(endDate):
            value = endDate == nil
                ? strings.keepAwakeStatusActiveIndefinite
                : strings.keepAwakeStatusActiveTimed
        case .deactivating: value = strings.keepAwakeStatusStopping
        case .cleanupRequired: value = strings.keepAwakeStatusCleanupRequired
        }
        return String(format: strings.keepAwakeDiagSessionFormat, value)
    }

    static func clamshell(_ state: ClamshellState, strings: Strings) -> String {
        switch state {
        case .off:
            return String(format: strings.keepAwakeDiagClamshellFormat, strings.keepAwakeBatteryOff)
        case .checking: return strings.keepAwakeClamshellChecking
        case .authorizing: return strings.keepAwakeClamshellAuthorizing
        case .enabling: return strings.keepAwakeClamshellEnabling
        case .active: return strings.keepAwakeClamshellActive
        case .restoring: return strings.keepAwakeClamshellRestoring
        case .conflict: return strings.keepAwakeClamshellConflict
        case .failed: return strings.keepAwakeClamshellFailed
        }
    }

    static func recovery(_ state: ClamshellRecoveryUIState, strings: Strings) -> String {
        let value: String
        switch state {
        case .idle: value = strings.keepAwakeRecoveryIdle
        case .checking: value = strings.keepAwakeRecoveryCheckingTitle
        case .recovering: value = strings.keepAwakeRecoveryRestoringTitle
        case .recovered: value = strings.keepAwakeRecoveryRecovered
        case .cleanupRequired: value = strings.keepAwakeRecoveryCleanupTitle
        case .conflict: value = strings.keepAwakeRecoveryConflictTitle
        }
        return String(format: strings.keepAwakeDiagRecoveryFormat, value)
    }
}

private extension KeepAwakeError {
    func localizedDescriptionText(strings: Strings) -> String {
        switch self {
        case .administratorAuthorizationCancelled:
            return strings.keepAwakeErrCancelled
        case .sudoersValidationFailed(let detail):
            return String(format: strings.keepAwakeErrSudoersFormat, detail)
        case .authorizationRemovalFailed(let detail):
            return String(format: strings.keepAwakeErrRemovalFormat, detail)
        case .operationInProgress:
            return strings.keepAwakeErrBusy
        case .clamshellUnsupported(let detail):
            return String(format: strings.keepAwakeErrClamshellUnsupportedFormat, detail)
        default:
            return String(describing: self)
        }
    }
}
