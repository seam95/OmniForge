import AppKit

/// 共享非阻塞目录选择器：优先以 sheet 挂到当前可见窗口，无窗口时降级 `runModal()`。
@MainActor
enum SettingsDirectoryPicker {
    static func chooseDirectory(
        initialPath: String?,
        prompt: String,
        onSelected: @escaping (URL) -> Void
    ) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.prompt = prompt

        if let initialPath, !initialPath.isEmpty {
            let expanded = (initialPath as NSString).expandingTildeInPath
            panel.directoryURL = URL(fileURLWithPath: expanded, isDirectory: true)
        }

        if let window = preferredHostWindow() {
            panel.beginSheetModal(for: window) { response in
                guard response == .OK, let url = panel.url else { return }
                onSelected(url)
            }
        } else if panel.runModal() == .OK, let url = panel.url {
            onSelected(url)
        }
    }

    private static func preferredHostWindow() -> NSWindow? {
        if let key = NSApp.keyWindow, key.isVisible, key.attachedSheet == nil {
            return key
        }
        return NSApp.windows.first { $0.isVisible && !$0.isMiniaturized && $0.attachedSheet == nil && $0.canBecomeKey }
    }
}
