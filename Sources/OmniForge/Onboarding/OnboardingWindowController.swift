import AppKit
import Combine
import SwiftUI

/// Onboarding 窗口管理器 — 创建并管理独立的 NSWindow，
/// 监听 OnboardingCoordinator 的状态变化自动显示/关闭窗口。
/// 同时担任窗口 delegate：用户经标题栏红钮关闭时等同「跳过引导」
/// （首次跳过记住完成并定锚，重跑跳过不改偏好），
/// 避免 `isWindowVisible` 残留 true 或下次启动反复弹出。
/// 系统因权限授权强杀进程不会触发 `windowWillClose`，因此步骤中断恢复不受影响。
@MainActor
final class OnboardingWindowController: NSObject, NSWindowDelegate {
    static let shared = OnboardingWindowController()

    private var onboardingWindow: NSWindow?
    private var whatsNewWindow: NSWindow?
    private weak var observedCoordinator: OnboardingCoordinator?
    private var isClosingOnboardingProgrammatically = false
    private var subscriptions = Set<AnyCancellable>()
    private var l10n: L10n?
    private weak var appearance: AppearanceSettings?

    var onboardingWindowForTesting: NSWindow? { onboardingWindow }

    override init() {
        super.init()
    }

    /// 开始监听 coordinator 状态，自动管理窗口
    func startObserving(_ coordinator: OnboardingCoordinator, l10n: L10n, appearance: AppearanceSettings) {
        self.observedCoordinator = coordinator
        self.l10n = l10n
        self.appearance = appearance
        subscriptions.removeAll()

        coordinator.$isWindowVisible
            .removeDuplicates()
            .sink { [weak self] visible in
                if visible {
                    self?.showOnboardingWindow(coordinator: coordinator)
                } else {
                    self?.closeOnboardingWindow()
                }
            }
            .store(in: &subscriptions)

        coordinator.$bringToFrontToken
            .dropFirst()
            .sink { [weak self] _ in
                guard let window = self?.onboardingWindow else { return }
                PanelKeySuppression.end()
                window.makeKeyAndOrderFront(nil)
                NSApp.activate(ignoringOtherApps: true)
            }
            .store(in: &subscriptions)

        coordinator.$isWhatsNewVisible
            .removeDuplicates()
            .sink { [weak self] visible in
                if visible {
                    self?.showWhatsNewWindow(coordinator: coordinator)
                } else {
                    self?.closeWhatsNewWindow()
                }
            }
            .store(in: &subscriptions)
    }

    private func showOnboardingWindow(coordinator: OnboardingCoordinator) {
        guard onboardingWindow == nil else { return }
        guard let l10n else { return }

        let view = OnboardingView(coordinator: coordinator, l10n: l10n)
        let hostingController = NSHostingController(rootView: view)

        let window = SuppressibleKeyWindow(contentViewController: hostingController)
        window.title = ""
        window.styleMask = [.titled, .closable]
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isMovableByWindowBackground = true
        window.center()
        window.isReleasedWhenClosed = false

        onboardingWindow = window
        window.delegate = self
        appearance?.attach(window)
        PanelKeySuppression.end()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// 区分代码驱动关闭与用户点红钮关闭：红钮关闭等同调用 coordinator.skip()。
    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        if window === onboardingWindow {
            onboardingWindow = nil
            if !isClosingOnboardingProgrammatically, observedCoordinator?.isWindowVisible == true {
                observedCoordinator?.skip()
            }
        } else if window === whatsNewWindow {
            whatsNewWindow = nil
            observedCoordinator?.skipWhatsNew()
        }
    }

    private func closeOnboardingWindow() {
        guard let window = onboardingWindow else { return }
        isClosingOnboardingProgrammatically = true
        window.orderOut(nil)
        window.close()
        onboardingWindow = nil
        isClosingOnboardingProgrammatically = false
    }

    private func showWhatsNewWindow(coordinator: OnboardingCoordinator) {
        guard whatsNewWindow == nil else { return }
        guard let l10n else { return }

        let view = WhatsNewView(
            strings: l10n.s,
            lastSeenVersion: coordinator.lastSeenVersion,
            onClose: { [weak coordinator] in coordinator?.skipWhatsNew() }
        )
        let hostingController = NSHostingController(rootView: view)

        let window = SuppressibleKeyWindow(contentViewController: hostingController)
        window.title = l10n.s.whatsNewTitle
        window.styleMask = [.titled, .closable]
        window.center()
        window.isReleasedWhenClosed = false

        whatsNewWindow = window
        window.delegate = self
        appearance?.attach(window)
        PanelKeySuppression.end()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func closeWhatsNewWindow() {
        whatsNewWindow?.orderOut(nil)
        whatsNewWindow = nil
    }

    func closeAllWindows() {
        closeOnboardingWindow()
        closeWhatsNewWindow()
    }
}
