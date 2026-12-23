import KeyboardShortcuts
import SwiftUI

struct ShelfSettingsSection: View {
    @ObservedObject var state: AppState
    let shelf: ShelfService?

    @AppStorage(UserDefaultsKeys.shelfEnabled) private var enabled = false

    var body: some View {
        Section(state.l10n.s.featureHubNameShelf) {
            Toggle(isOn: $enabled) {
                InfoHintLabel(
                    state.l10n.s.shelfEnable,
                    hint: state.l10n.s.shelfEnableCaption + "\n" + state.l10n.s.shelfNoPermission
                )
            }
            .onChange(of: enabled) { _, _ in
                shelf?.syncWithPreferences()
            }
        }

        if let shelf {
            ShelfRegisteredSettingsSection(state: state, shelf: shelf)
                .disabled(!enabled)
        }
    }
}

private struct ShelfRegisteredSettingsSection: View {
    @ObservedObject var state: AppState
    @ObservedObject var shelf: ShelfService

    @AppStorage(UserDefaultsKeys.shelfShortcutEnabled) private var shortcutEnabled = true
    @AppStorage(UserDefaultsKeys.shelfShakeToOpen) private var shake = true
    @AppStorage(UserDefaultsKeys.shelfDropZoneEnabled) private var dropZone = true
    @AppStorage(UserDefaultsKeys.shelfCloseAfterDrop) private var closeAfterDrop = false
    @AppStorage(UserDefaultsKeys.shelfRemoveAfterDrop) private var removeAfterDrop = true

    @State private var showingAppPicker = false
    @State private var resolvedExclusions: [ResolvedExclusionApp] = []

    private var strings: Strings { state.l10n.s }

    private struct ResolvedExclusionApp: Identifiable {
        let id: String
        let name: String
        let icon: NSImage
    }

    var body: some View {
        Section {
            Toggle(strings.shelfShortcutToggle, isOn: $shortcutEnabled)
                .onChange(of: shortcutEnabled) { _, _ in shelf.syncHotkey() }

            HStack {
                Text(strings.shelfHotkeyLabel)
                Spacer()
                HotkeyRecorderView(
                    displayText: shelf.hotkey.displayString,
                    onShortcutChanged: shelf.handleRecorderChange,
                    l10n: state.l10n
                )
            }
            .disabled(!shortcutEnabled)

            Toggle(isOn: $shake) {
                InfoHintLabel(strings.shelfShakeToggle, hint: strings.shelfShakeCaption)
            }
            .onChange(of: shake) { _, _ in shelf.syncDragMonitor() }

            Toggle(isOn: $dropZone) {
                InfoHintLabel(strings.shelfDropZoneToggle, hint: strings.shelfDropZoneCaption)
            }
            .onChange(of: dropZone) { _, _ in shelf.syncDragMonitor() }

            Button {
                shelf.summon()
            } label: {
                Label(strings.shelfOpenNow, systemImage: "tray.and.arrow.down")
            }
        }

        Section(strings.shelfBehaviorTitle) {
            Toggle(isOn: $closeAfterDrop) {
                InfoHintLabel(strings.shelfCloseAfterDrop, hint: strings.shelfCloseAfterDropCaption)
            }
            Toggle(isOn: $removeAfterDrop) {
                InfoHintLabel(strings.shelfRemoveAfterDrop, hint: strings.shelfRemoveAfterDropCaption)
            }
        }

        Section {
            if shelf.automaticExclusions.isEmpty {
                Text(strings.shelfExclusionsEmpty)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(resolvedExclusions) { app in
                    HStack(spacing: 9) {
                        Image(nsImage: app.icon)
                            .resizable()
                            .frame(width: 20, height: 20)
                        Text(app.name)
                        Spacer()
                        Button {
                            shelf.removeAutomaticExclusion(app.id)
                        } label: {
                            Image(systemName: "minus.circle.fill")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            Button {
                showingAppPicker = true
            } label: {
                Label(strings.shelfAddApp, systemImage: "plus")
            }
        } header: {
            HStack(spacing: 5) {
                Text(strings.shelfExclusionsTitle)
                InfoHintButton(text: strings.shelfExclusionsCaption)
            }
        }
        .task(id: shelf.automaticExclusions) {
            let bundleIDs = shelf.automaticExclusions
            let sortedPairs = await Task.detached(priority: .utility) {
                bundleIDs.map { id in
                    (id: id, name: InstalledApps.name(for: id))
                }
                .sorted {
                    $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
                }
            }.value
            guard !Task.isCancelled else { return }
            resolvedExclusions = sortedPairs.map { pair in
                ResolvedExclusionApp(
                    id: pair.id,
                    name: pair.name,
                    icon: InstalledApps.icon(for: pair.id)
                )
            }
        }
        .sheet(isPresented: $showingAppPicker) { appPickerSheet }
    }

    private var appPickerSheet: some View {
        let excluded = Set(shelf.automaticExclusions)
        return InstalledAppPickerView(
            title: strings.shelfAppPickerTitle,
            cancelTitle: strings.shelfAppPickerCancel,
            searchPlaceholder: strings.shelfAppPickerSearch,
            loadingText: strings.shelfAppPickerLoading,
            emptyText: strings.shelfAppPickerEmpty,
            loadApps: { InstalledApps.installedBundleApplications(excluding: excluded) },
            onCancel: { showingAppPicker = false },
            onSelect: { url in
                showingAppPicker = false
                guard let bundleID = Bundle(url: url)?.bundleIdentifier else { return }
                shelf.addAutomaticExclusion(bundleID)
            }
        )
    }
}
