import AppKit
import Combine
import SwiftUI

/// 设置窗口管理器 — 用 NSWindow + NSHostingController 替代 SwiftUI Settings scene。
/// 支持窗口复用（单例窗口）、尺寸与位置记忆（含离屏保护）、最小化自动还原、标题随语言同步。
@MainActor
final class SettingsWindowManager: NSObject, NSWindowDelegate {
    static let defaultContentSize = NSSize(width: 820, height: 560)
    static let minimumWindowSize = NSSize(width: 760, height: 480)

    private(set) var window: NSWindow?
    private let appState: AppState
    private let userDefaults: UserDefaults
    private var cancellables = Set<AnyCancellable>()
    let navigation = SettingsNavigationModel()

    init(appState: AppState, userDefaults: UserDefaults = .standard) {
        self.appState = appState
        self.userDefaults = userDefaults
        super.init()

        appState.l10n.$language
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.window?.title = self.navigation.selectedTab.title(in: self.appState.l10n.s)
            }
            .store(in: &cancellables)
    }

    /// 校验并解析已保存的窗口 frame；尺寸过小、离屏或标题栏顶带不可见时返回 nil。
    static func resolvedInitialFrame(
        savedFrameString: String?,
        minSize: NSSize = minimumWindowSize,
        visibleScreenFrames: [NSRect]
    ) -> NSRect? {
        guard let savedFrameString, !savedFrameString.isEmpty else { return nil }
        let rect = NSRectFromString(savedFrameString)
        guard rect.width >= minSize.width, rect.height >= minSize.height else {
            return nil
        }
        guard !visibleScreenFrames.isEmpty else {
            return rect
        }
        let minVisibleOverlap: CGFloat = 100
        let titleBarHeight: CGFloat = 32
        let titleBarRect = NSRect(
            x: rect.minX,
            y: rect.maxY - titleBarHeight,
            width: rect.width,
            height: titleBarHeight
        )
        let isOnScreen = visibleScreenFrames.contains { screenFrame in
            let intersection = screenFrame.intersection(rect)
            let titleIntersection = screenFrame.intersection(titleBarRect)
            return !intersection.isNull
                && intersection.width >= minVisibleOverlap
                && intersection.height >= minVisibleOverlap
                && !titleIntersection.isNull
                && titleIntersection.width >= minVisibleOverlap
                && titleIntersection.height >= 12
        }
        return isOnScreen ? rect : nil
    }

    /// 显示设置窗口。首次调用时创建窗口，后续调用复用并前置（若已最小化则自动还原）。
    /// - Parameter tab: 可选目标页；不可见时回退到第一个可见 tab。
    func showSettings(tab: SettingsToolbarTab? = nil) {
        if let tab {
            navigation.select(tab, isAvailable: FeatureRuntime.shared.isAvailable)
        }
        if window == nil {
            let hostingController = NSHostingController(
                rootView: SettingsView(state: appState, navigation: navigation)
            )
            let newWindow = SuppressibleKeyWindow(contentViewController: hostingController)
            // .miniaturizable 让窗口菜单的 Cmd+M 最小化生效
            newWindow.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            newWindow.title = appState.l10n.s.settingsTitle
            newWindow.minSize = Self.minimumWindowSize
            let visibleFrames = NSScreen.screens.map(\.visibleFrame)
            if let restored = Self.resolvedInitialFrame(
                savedFrameString: userDefaults.string(forKey: UserDefaultsKeys.settingsWindowFrame),
                minSize: Self.minimumWindowSize,
                visibleScreenFrames: visibleFrames
            ) {
                newWindow.setFrame(restored, display: false)
            } else {
                newWindow.setContentSize(Self.defaultContentSize)
                newWindow.center()
            }
            newWindow.isReleasedWhenClosed = false
            newWindow.isRestorable = false
            newWindow.hidesOnDeactivate = false
            newWindow.delegate = self
            window = newWindow
            // 设置窗口在外观白名单：偏好切换即时生效。
            appState.appearance.attach(newWindow)
        }
        if let existing = window, existing.isMiniaturized {
            existing.deminiaturize(nil)
        }
        PanelKeySuppression.end()
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    /// 主动结束编辑态以触发聚焦输入框失焦提交（窗口关闭或应用直接 Cmd+Q 退出前调用）。
    func flushPendingEdits() {
        window?.makeFirstResponder(nil)
    }

    /// 关闭设置窗口并释放引用，避免设置页视图树长期驻留。
    func closeSettings() {
        window?.close()
    }

    func windowDidResize(_ notification: Notification) {
        persistWindowFrameIfNeeded(notification)
    }

    func windowDidMove(_ notification: Notification) {
        persistWindowFrameIfNeeded(notification)
    }

    func windowWillClose(_ notification: Notification) {
        guard let closingWindow = notification.object as? NSWindow,
              closingWindow === window else { return }
        closingWindow.makeFirstResponder(nil)
        persistFrame(of: closingWindow)
        closingWindow.delegate = nil
        window = nil
    }

    private func persistWindowFrameIfNeeded(_ notification: Notification) {
        guard let movingWindow = notification.object as? NSWindow,
              movingWindow === window else { return }
        persistFrame(of: movingWindow)
    }

    private func persistFrame(of target: NSWindow) {
        guard !target.styleMask.contains(.fullScreen) else { return }
        userDefaults.set(NSStringFromRect(target.frame), forKey: UserDefaultsKeys.settingsWindowFrame)
    }
}
