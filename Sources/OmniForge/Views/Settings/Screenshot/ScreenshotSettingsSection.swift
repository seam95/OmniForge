import AppKit
import KeyboardShortcuts
import SwiftUI

/// 截图设置分段（通过子视图直接观察 `ScreenshotFeatureManager`，确保热键与错误即时刷新）。
struct ScreenshotSettingsSection: View {
    @ObservedObject var state: AppState
    let manager: ScreenshotFeatureManager?

    @ObservedObject private var permissions = Permissions.shared
    @AppStorage(UserDefaultsKeys.screenshotEnabled) private var enabled = false

    private var strings: Strings { state.l10n.s }

    var body: some View {
        Section(strings.featureHubNameScreenshot) {
            Toggle(isOn: $enabled) {
                InfoHintLabel(strings.screenshotEnable, hint: strings.screenshotEnableCaption)
            }
            .onChange(of: enabled) { _, _ in
                manager?.syncWithPreferences()
            }
        }

        permissionSection

        if let manager {
            ScreenshotConfiguredSettingsSection(
                state: state,
                manager: manager,
                enabled: enabled
            )
        }
    }

    private var permissionSection: some View {
        Section {
            HStack {
                Text(strings.featureHubPermNameScreenRecording)
                Spacer()
                Text(
                    permissions.screenRecording
                        ? strings.featureHubPermStatusGranted
                        : strings.featureHubPermStatusMissing
                )
                .foregroundStyle(permissions.screenRecording ? .green : .orange)
            }
            HStack {
                Button(strings.screenshotRequestPermission) {
                    _ = Permissions.shared.requestScreenRecordingAccess()
                }
                Button(strings.featureHubPermOpenSettings) {
                    Permissions.shared.openScreenRecordingSettings()
                }
            }
        } header: {
            HStack(spacing: 5) {
                Text(strings.screenshotPermissionSection)
                InfoHintButton(text: strings.screenshotPermissionCaption)
            }
        }
    }
}

private struct ScreenshotConfiguredSettingsSection: View {
    @ObservedObject var state: AppState
    @ObservedObject var manager: ScreenshotFeatureManager
    let enabled: Bool

    @AppStorage(UserDefaultsKeys.screenshotSaveDirectoryPath) private var saveDirectoryPath =
        ScreenshotOutputConfiguration.defaultDirectoryPath
    @AppStorage(UserDefaultsKeys.screenshotFileNamePrefix) private var fileNamePrefix =
        ScreenshotOutputConfiguration.defaultPrefix
    @AppStorage(UserDefaultsKeys.recordingSaveDirectoryPath) private var recordingSaveDirectoryPath =
        RecordingOutputConfiguration.defaultDirectoryPath
    @AppStorage(UserDefaultsKeys.recordingSavePreference) private var recordingSavePreferenceRaw =
        RecordingOutputConfiguration.defaultSavePreference.rawValue
    @AppStorage(UserDefaultsKeys.screenshotScrollMaxHeight) private var scrollMaxHeight = 30_000
    @AppStorage(UserDefaultsKeys.screenshotScrollFrozenDetection) private var scrollFrozenDetection = true
    @AppStorage(UserDefaultsKeys.screenshotClotheslineEnabled) private var clotheslineEnabled = true
    @AppStorage(UserDefaultsKeys.screenshotClotheslineInboxEnabled) private var clotheslineInboxEnabled = false
    @AppStorage(UserDefaultsKeys.screenshotClotheslineSoundOn) private var clotheslineSoundOn = false
    @AppStorage(UserDefaultsKeys.screenshotClotheslineCapacity) private var clotheslineCapacity = 12
    @AppStorage(UserDefaultsKeys.screenshotClotheslineEditorConfirmHang) private var clotheslineEditorConfirmHang = true

    @State private var fileNamePrefixDraft = ""
    @State private var prefixInitialized = false
    @FocusState private var prefixFieldFocused: Bool

    private var strings: Strings { state.l10n.s }

    private var recordingSavePreference: Binding<RecordingSavePreference> {
        Binding(
            get: {
                RecordingSavePreference(rawValue: recordingSavePreferenceRaw)
                    ?? RecordingOutputConfiguration.defaultSavePreference
            },
            set: { recordingSavePreferenceRaw = $0.rawValue }
        )
    }

    var body: some View {
        hotkeysSection
            .disabled(!enabled)
        outputSection
            .disabled(!enabled)
        recordingSection
            .disabled(!enabled)
        scrollCaptureSection
            .disabled(!enabled)
        clotheslineSection
            .disabled(!enabled)
        if let lastError = manager.lastError, !lastError.isEmpty {
            Section {
                Text(lastError)
                    .font(.callout)
                    .foregroundStyle(.orange)
            }
        }
    }

    private var hotkeysSection: some View {
        Section(strings.screenshotHotkeysSection) {
            ForEach(ScreenshotHotkeyEntry.allCases, id: \.rawValue) { entry in
                HStack {
                    Text(entry.label(in: strings))
                    Spacer()
                    HotkeyRecorderView(
                        displayText: manager.hotkey(for: entry).displayString,
                        onShortcutChanged: { shortcut in
                            manager.handleRecorderChange(entry, shortcut: shortcut)
                        },
                        l10n: state.l10n
                    )
                }
            }
        }
    }

    private var outputSection: some View {
        Section(strings.screenshotOutputSection) {
            VStack(alignment: .leading, spacing: 6) {
                Text(strings.screenshotSaveDirectory)
                Text(saveDirectoryPath)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                Button(strings.screenshotChooseDirectory) {
                    SettingsDirectoryPicker.chooseDirectory(
                        initialPath: saveDirectoryPath,
                        prompt: strings.screenshotChooseDirectory
                    ) { url in
                        saveDirectoryPath = url.path
                    }
                }
            }
            // 用 LabeledContent + 无标题 TextField，避免 Form 把 title 再渲染成一行「文件名前缀」。
            LabeledContent {
                TextField("", text: $fileNamePrefixDraft)
                    .textFieldStyle(.roundedBorder)
                    .labelsHidden()
                    .frame(maxWidth: 220)
                    .focused($prefixFieldFocused)
                    .onSubmit { commitFileNamePrefix() }
                    .onChange(of: prefixFieldFocused) { _, focused in
                        if !focused { commitFileNamePrefix() }
                    }
                    .onAppear {
                        if !prefixInitialized {
                            fileNamePrefixDraft = fileNamePrefix
                            prefixInitialized = true
                        }
                    }
                    .onChange(of: fileNamePrefix) { _, next in
                        if !prefixFieldFocused {
                            fileNamePrefixDraft = next
                        }
                    }
                    .onDisappear {
                        if prefixInitialized {
                            commitFileNamePrefix()
                        }
                    }
            } label: {
                InfoHintLabel(
                    strings.screenshotFileNamePrefixLabel,
                    hint: strings.screenshotFileNamePrefixCaption
                )
            }
        }
        // 保存目录变化 → 重挂监听 + 重写 Inbox 接管；挂在整段一次，
        // 统一覆盖 sheet 选择等全部写入来源，勿在子控件重复挂。
        .onChange(of: saveDirectoryPath) { _, _ in
            manager.clothesline?.syncWithPreferences()
        }
    }

    /// 长截图（滚动截图）偏好：高度上限、固定元素检测。
    private var scrollCaptureSection: some View {
        Section(strings.screenshotScrollSection) {
            Stepper(
                "\(strings.screenshotScrollMaxHeight)：\(scrollMaxHeight)",
                value: $scrollMaxHeight,
                in: 1_000...200_000,
                step: 1_000
            )
            Toggle(isOn: $scrollFrozenDetection) {
                InfoHintLabel(
                    strings.screenshotScrollFrozenDetection,
                    hint: strings.screenshotScrollFrozenDetectionCaption
                )
            }
        }
    }

    /// Inbox 仅在保存目录非桌面时有意义（接管桌面 = 原地不动）。
    private var isClotheslineInboxAvailable: Bool {
        let expanded = (saveDirectoryPath as NSString).expandingTildeInPath
        return URL(fileURLWithPath: expanded, isDirectory: true).standardizedFileURL
            != ScreenshotSaver.defaultDirectory.standardizedFileURL
    }

    /// 晾衣绳分区：总开关 / 音效 / Inbox 接管 / 两个热键。
    private var clotheslineSection: some View {
        Section(strings.clotheslineSectionTitle) {
            Toggle(isOn: $clotheslineEnabled) {
                InfoHintLabel(strings.clotheslineEnabled, hint: strings.clotheslineEnabledCaption)
            }
            .onChange(of: clotheslineEnabled) { _, _ in
                manager.clothesline?.syncWithPreferences()
            }
            Toggle(isOn: $clotheslineSoundOn) {
                InfoHintLabel(strings.clotheslineSound, hint: strings.clotheslineSoundCaption)
            }
            Stepper(value: $clotheslineCapacity, in: 1...20) {
                Text("\(strings.clotheslineCapacity): \(clotheslineCapacity)")
            }
            .onChange(of: clotheslineCapacity) { _, _ in
                manager.clothesline?.applyCapacity()
            }
            Toggle(isOn: $clotheslineEditorConfirmHang) {
                InfoHintLabel(strings.clotheslineEditorConfirmHang,
                              hint: strings.clotheslineEditorConfirmHangCaption)
            }
            Toggle(isOn: $clotheslineInboxEnabled) {
                InfoHintLabel(strings.clotheslineInbox, hint: strings.clotheslineInboxCaption)
            }
            .onChange(of: clotheslineInboxEnabled) { _, on in
                manager.clothesline?.setInboxEnabled(on)
            }
            .disabled(!isClotheslineInboxAvailable)
            if !isClotheslineInboxAvailable {
                Text(strings.clotheslineInboxDesktopConflict)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            // 用自研 HotkeyRecorderView（与上方截图热键行同款）：
            // KeyboardShortcuts.Recorder 需要库的 SPM 资源 bundle，
            // 手动组装的 .app 未打包该 bundle，初始化即断言崩溃。
            HStack {
                Text(strings.clotheslineToggleHotkey)
                Spacer()
                HotkeyRecorderView(
                    displayText: manager.clotheslineHotkey(for: .toggle)?.displayString ?? "–",
                    onShortcutChanged: { shortcut in
                        manager.handleClotheslineRecorderChange(.toggle, shortcut: shortcut)
                    },
                    l10n: state.l10n
                )
            }
            HStack {
                Text(strings.clotheslineHangHotkey)
                Spacer()
                HotkeyRecorderView(
                    displayText: manager.clotheslineHotkey(for: .hang)?.displayString ?? "–",
                    onShortcutChanged: { shortcut in
                        manager.handleClotheslineRecorderChange(.hang, shortcut: shortcut)
                    },
                    l10n: state.l10n
                )
            }
        }
    }

    private var recordingSection: some View {
        Section(strings.recordingSection) {
            VStack(alignment: .leading, spacing: 6) {
                Text(strings.recordingSaveDirectory)
                Text(recordingSaveDirectoryPath)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                Button(strings.recordingChooseDirectory) {
                    SettingsDirectoryPicker.chooseDirectory(
                        initialPath: recordingSaveDirectoryPath,
                        prompt: strings.recordingChooseDirectory
                    ) { url in
                        recordingSaveDirectoryPath = url.path
                    }
                }
            }
            Picker(strings.recordingFormatPreference, selection: recordingSavePreference) {
                Text(strings.recordingFormatManual).tag(RecordingSavePreference.manual)
                Text(strings.recordingFormatMP4).tag(RecordingSavePreference.mp4)
                Text(strings.recordingFormatGIF).tag(RecordingSavePreference.gif)
            }
        }
    }

    /// 提交（回车 / 失焦 / 离页）时校验前缀：非法（空/含分隔符）回退默认并提示错误。
    private func commitFileNamePrefix() {
        let trimmed = fileNamePrefixDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let validated = ScreenshotOutputConfiguration.validatedPrefix(fileNamePrefixDraft)
        if validated != trimmed {
            manager.recordMenuError(strings.screenshotFileNamePrefixInvalid)
        } else {
            manager.clearMenuError(matching: strings.screenshotFileNamePrefixInvalid)
        }
        fileNamePrefix = validated
        fileNamePrefixDraft = validated
    }
}
