import XCTest
import Combine
@testable import OmniForge

@MainActor
final class StatusBarControllerTests: XCTestCase {
    func test_panelContentIsCreatedOnDemandAndReleasedAfterClose() {
        let state = makeStatusBarState()
        let windowController = ClipboardWindowController(state: state)
        let controller = StatusBarController(
            state: state,
            clipboardWindowController: windowController
        )

        XCTAssertFalse(controller.hasPanelContent)

        let initialHeight = controller.installPanelContentIfNeeded()
        XCTAssertGreaterThan(initialHeight, 0)

        XCTAssertTrue(controller.hasPanelContent)

        controller.closePanel()

        XCTAssertFalse(controller.hasPanelContent)
    }

    func test_composeMainTitle_prefixesCountdownBeforeMetrics() {
        let metrics = NSAttributedString(string: "CPU 10%")
        let composed = StatusBarController.composeMainTitle(
            countdown: "15 min",
            metricsTitle: metrics
        )
        XCTAssertTrue(composed.string.contains("15 min"))
        XCTAssertTrue(composed.string.contains("CPU 10%"))
        XCTAssertLessThan(
            composed.string.range(of: "15 min")!.lowerBound,
            composed.string.range(of: "CPU 10%")!.lowerBound
        )
    }

    func test_composeMainTitle_emptyWhenNoCountdownAndNoMetrics() {
        let composed = StatusBarController.composeMainTitle(
            countdown: "",
            metricsTitle: NSAttributedString(string: "")
        )
        XCTAssertEqual(composed.length, 0)
    }

    func test_menuBarIcon_usesTemplateImage() {
        let image = StatusBarController.menuBarIcon()

        XCTAssertNotNil(image)
        XCTAssertTrue(image?.isTemplate ?? false)
        XCTAssertGreaterThan(image?.size.width ?? 0, 0)
        XCTAssertGreaterThan(image?.size.height ?? 0, 0)
    }

    func test_lockBadge_visibilityFollowsLockState() {
        let state = makeStatusBarState()
        let windowController = ClipboardWindowController(state: state)
        let controller = StatusBarController(
            state: state,
            clipboardWindowController: windowController
        )

        XCTAssertNotNil(controller.lockBadgeView)
        XCTAssertTrue(controller.lockBadgeView?.isHidden ?? false)

        state.lockState?.lock(to: "a")
        waitUntil { !(controller.lockBadgeView?.isHidden ?? true) }
        XCTAssertFalse(controller.lockBadgeView?.isHidden ?? true)

        state.lockState?.unlock()
        waitUntil { controller.lockBadgeView?.isHidden ?? false }
        XCTAssertTrue(controller.lockBadgeView?.isHidden ?? false)
    }

    func test_lockBadgeDotView_sizeAndDrawing() {
        XCTAssertEqual(LockBadgeDotView.size, 6.5)
        let dot = LockBadgeDotView(frame: .zero)
        XCTAssertEqual(dot.frame.width, 6.5)
        XCTAssertEqual(dot.frame.height, 6.5)
        dot.viewDidChangeEffectiveAppearance()
        // verify draw call succeeds without crash
        dot.draw(dot.bounds)
    }

    func test_lockBadgeDotView_allStylesDrawWithoutCrash() {
        // 三种状态圆点（锁定蓝 / 唤醒橙 / 清理红）绘制冒烟。
        for style in [LockBadgeDotView.Style.lock, .keepAwakeActive, .keepAwakeWarning] {
            let dot = LockBadgeDotView(frame: .zero)
            dot.style = style
            XCTAssertEqual(dot.style, style)
            dot.draw(dot.bounds)
        }
    }

    private func waitUntil(timeout: TimeInterval = 1.0, condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
    }

    func test_menuBarIconVisible_overridesHideMainIconWithMetricsAfterMetricRefresh() {
        // 回归锁：总开关开启后，指标刷新（monitor sink）不得把图钉藏回。
        // 旧代码 hideMain 仍叠加 hideMainIconWithMetrics，导致开关打开后
        // 图标短暂出现（keep-awake 路径）又随 2s 指标刷新消失。
        let previousVisible = UserDefaults.standard.object(forKey: UserDefaultsKeys.menuBarIconVisible)
        let wasMonitorAvailable = FeatureRuntime.shared.isAvailable(.systemMonitor)
        defer {
            FeatureRuntime.shared.setAvailable(.systemMonitor, wasMonitorAvailable)
            if let previousVisible {
                UserDefaults.standard.set(previousVisible, forKey: UserDefaultsKeys.menuBarIconVisible)
            } else {
                UserDefaults.standard.removeObject(forKey: UserDefaultsKeys.menuBarIconVisible)
            }
        }

        let state = makeStatusBarState()
        state.monitorPreferences?.update {
            $0.isEnabled = true
            $0.hideMainIconWithMetrics = true
            $0.enabledMenuBarMetrics = [.cpu]
        }
        FeatureRuntime.shared.setAvailable(.systemMonitor, true)

        let windowController = ClipboardWindowController(state: state)
        let controller = StatusBarController(state: state, clipboardWindowController: windowController)

        // 模拟用户在通用设置打开「显示菜单栏图标」。
        UserDefaults.standard.set(true, forKey: UserDefaultsKeys.menuBarIconVisible)

        // 泵 runloop：确保 metrics sink（combineLatest 初推 + defaults 变化链）执行完毕后，图标仍不被藏回。
        state.monitorPreferences?.update { $0.hideMainIconWithMetrics = true }
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        waitUntil { controller.mainButtonImageForTesting != nil }

        XCTAssertNotNil(controller.mainButtonImageForTesting)
    }

    func test_menuBarIconDisabled_hidesIconAfterMetricRefresh() {
        // 关闭方向：总开关关闭时，指标刷新后图钉必须为 nil（即便性能页未开隐藏）。
        let previousVisible = UserDefaults.standard.object(forKey: UserDefaultsKeys.menuBarIconVisible)
        let wasMonitorAvailable = FeatureRuntime.shared.isAvailable(.systemMonitor)
        defer {
            FeatureRuntime.shared.setAvailable(.systemMonitor, wasMonitorAvailable)
            if let previousVisible {
                UserDefaults.standard.set(previousVisible, forKey: UserDefaultsKeys.menuBarIconVisible)
            } else {
                UserDefaults.standard.removeObject(forKey: UserDefaultsKeys.menuBarIconVisible)
            }
        }

        let state = makeStatusBarState()
        state.monitorPreferences?.update {
            $0.isEnabled = true
            $0.enabledMenuBarMetrics = [.cpu]
        }
        FeatureRuntime.shared.setAvailable(.systemMonitor, true)

        let windowController = ClipboardWindowController(state: state)
        let controller = StatusBarController(state: state, clipboardWindowController: windowController)

        UserDefaults.standard.set(false, forKey: UserDefaultsKeys.menuBarIconVisible)

        waitUntil { controller.mainButtonImageForTesting == nil }
        XCTAssertNil(controller.mainButtonImageForTesting)
    }

    func test_menuBarIconDisabled_keepsMainItemVisibleWhileMetricsConfigured() {
        // 启动期回归锁：图标总开关关闭 + 菜单栏指标已配置时，主 item 必须立即可见。
        // renderer 对每个指标恒产出占位块（"--"），composed 非空；若它在首批读数
        // 到达前把整个 item 收起，用户就会看到"启动后菜单栏好几秒不出现"。
        let previousVisible = UserDefaults.standard.object(forKey: UserDefaultsKeys.menuBarIconVisible)
        let wasMonitorAvailable = FeatureRuntime.shared.isAvailable(.systemMonitor)
        defer {
            FeatureRuntime.shared.setAvailable(.systemMonitor, wasMonitorAvailable)
            if let previousVisible {
                UserDefaults.standard.set(previousVisible, forKey: UserDefaultsKeys.menuBarIconVisible)
            } else {
                UserDefaults.standard.removeObject(forKey: UserDefaultsKeys.menuBarIconVisible)
            }
        }

        let state = makeStatusBarState()
        state.monitorPreferences?.update {
            $0.isEnabled = true
            $0.enabledMenuBarMetrics = [.cpu, .cpuTemperature]
        }
        FeatureRuntime.shared.setAvailable(.systemMonitor, true)

        let windowController = ClipboardWindowController(state: state)
        let controller = StatusBarController(state: state, clipboardWindowController: windowController)

        UserDefaults.standard.set(false, forKey: UserDefaultsKeys.menuBarIconVisible)

        // 首个 snapshot 尚未产生任何读数（甚至 monitor 快照还是初始空快照）时就要可见
        waitUntil { controller.mainButtonImageForTesting == nil && controller.mainItemIsVisibleForTesting }
        XCTAssertNil(controller.mainButtonImageForTesting)
        XCTAssertTrue(
            controller.mainItemIsVisibleForTesting,
            "指标已配置时主 item 不得在首批读数到达前收起"
        )
    }

    private func waitUntilAsync(timeout: TimeInterval = 1.0, condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    func test_controlCenterPanelDemand_refreshesTokenAndDeepSeekOnNonTokenPanel_andDeactivatesOnClose() async {
        let wasTokenAvailable = FeatureRuntime.shared.isAvailable(.tokenUsage)
        let wasMonitorAvailable = FeatureRuntime.shared.isAvailable(.systemMonitor)
        let previousPanel = UserDefaults.standard.object(forKey: UserDefaultsKeys.lastControlCenterPanel)
        FeatureRuntime.shared.setAvailable(.tokenUsage, true)
        FeatureRuntime.shared.setAvailable(.systemMonitor, true)
        UserDefaults.standard.set(MenuPanel.systemMonitor.rawValue, forKey: UserDefaultsKeys.lastControlCenterPanel)
        defer {
            FeatureRuntime.shared.setAvailable(.tokenUsage, wasTokenAvailable)
            FeatureRuntime.shared.setAvailable(.systemMonitor, wasMonitorAvailable)
            if let previousPanel {
                UserDefaults.standard.set(previousPanel, forKey: UserDefaultsKeys.lastControlCenterPanel)
            } else {
                UserDefaults.standard.removeObject(forKey: UserDefaultsKeys.lastControlCenterPanel)
            }
        }

        let suite = "StatusBarControllerTests.tokenDemand.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let tokenPreferences = TokenUsagePreferences(userDefaults: defaults)
        let limitsFetcher = StubLimitsFetcher(
            provider: .claude,
            results: [.success(.notConfigured(.claude))]
        )
        let tokenScheduler = FakeRepeatingScheduler()
        let tokenManager = TokenUsageManager(
            preferences: tokenPreferences,
            fetchers: [.claude: limitsFetcher],
            scheduler: tokenScheduler,
            credentialStateReader: { [] }
        )

        var current = Date(timeIntervalSince1970: 1_800_000_000)
        let deepSeekKeyStore = FakeDeepSeekKeyStore()
        deepSeekKeyStore.storedKey = "sk-test"
        let deepSeekFetcher = FakeDeepSeekBalanceFetcher()
        deepSeekFetcher.results = [.success([
            "is_available": true,
            "balance_infos": [
                ["currency": "CNY", "total_balance": "10.00", "granted_balance": "0.00", "topped_up_balance": "10.00"],
            ],
        ])]
        let deepSeekScheduler = FakeRepeatingScheduler()
        let deepSeekManager = DeepSeekBalanceManager(
            preferences: tokenPreferences,
            keyStore: deepSeekKeyStore,
            fetcher: deepSeekFetcher,
            scheduler: deepSeekScheduler,
            notificationClient: FakeTokenUsageNotificationClient(),
            authorizationProvider: { false },
            now: { current }
        )

        tokenManager.start()
        deepSeekManager.start()
        defer {
            tokenManager.stop()
            deepSeekManager.stop()
        }

        let state = makeStatusBarState(
            tokenUsageManager: tokenManager,
            tokenUsagePreferences: tokenPreferences,
            deepSeekBalanceManager: deepSeekManager
        )
        let controller = StatusBarController(
            state: state,
            clipboardWindowController: ClipboardWindowController(state: state)
        )

        // 首显测高期间不应触发 Token/DeepSeek 取数。
        _ = controller.installPanelContentIfNeeded()
        await Task.yield()
        XCTAssertEqual(limitsFetcher.callCount, 0)
        XCTAssertEqual(deepSeekFetcher.callCount, 0)

        // 即使停留在系统监控页，打开面板时也应激活两者需求并立即刷新。
        controller.activateTokenUsagePanelDemandIfAvailable()
        await waitUntilAsync {
            limitsFetcher.callCount == 1
                && deepSeekFetcher.callCount == 1
                && tokenManager.limits[.claude] != nil
                && deepSeekManager.snapshot != nil
        }
        // 等待 Task 尾部的单飞复位完成，避免第 2 轮定时器被高负载下尚未清零的 inFlight/isFetching 吞掉。
        try? await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(limitsFetcher.callCount, 1)
        XCTAssertEqual(deepSeekFetcher.callCount, 1)

        // 面板打开期间定时器正常触发刷新。
        current = current.addingTimeInterval(300)
        tokenScheduler.fire()
        deepSeekScheduler.fire()
        await waitUntilAsync { limitsFetcher.callCount == 2 && deepSeekFetcher.callCount == 2 }
        XCTAssertEqual(limitsFetcher.callCount, 2)
        XCTAssertEqual(deepSeekFetcher.callCount, 2)

        // 关闭面板后需求释放，后续定时器触发不再请求。
        controller.closePanel()
        current = current.addingTimeInterval(300)
        tokenScheduler.fire()
        deepSeekScheduler.fire()
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(limitsFetcher.callCount, 2)
        XCTAssertEqual(deepSeekFetcher.callCount, 2)
    }

    func test_controlCenterPanelDemand_skippedWhenTokenFeatureUnavailable() async {
        let wasTokenAvailable = FeatureRuntime.shared.isAvailable(.tokenUsage)
        FeatureRuntime.shared.setAvailable(.tokenUsage, false)
        defer { FeatureRuntime.shared.setAvailable(.tokenUsage, wasTokenAvailable) }

        let suite = "StatusBarControllerTests.tokenUnavailable.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let tokenPreferences = TokenUsagePreferences(userDefaults: defaults)
        let limitsFetcher = StubLimitsFetcher(
            provider: .claude,
            results: [.success(.notConfigured(.claude))]
        )
        let tokenManager = TokenUsageManager(
            preferences: tokenPreferences,
            fetchers: [.claude: limitsFetcher],
            scheduler: FakeRepeatingScheduler(),
            credentialStateReader: { [] }
        )

        let deepSeekKeyStore = FakeDeepSeekKeyStore()
        deepSeekKeyStore.storedKey = "sk-test"
        let deepSeekFetcher = FakeDeepSeekBalanceFetcher()
        deepSeekFetcher.results = [.success(["is_available": true, "balance_infos": []])]
        let deepSeekManager = DeepSeekBalanceManager(
            preferences: tokenPreferences,
            keyStore: deepSeekKeyStore,
            fetcher: deepSeekFetcher,
            scheduler: FakeRepeatingScheduler(),
            notificationClient: FakeTokenUsageNotificationClient(),
            authorizationProvider: { false }
        )

        tokenManager.start()
        deepSeekManager.start()
        defer {
            tokenManager.stop()
            deepSeekManager.stop()
        }

        let state = makeStatusBarState(
            tokenUsageManager: tokenManager,
            tokenUsagePreferences: tokenPreferences,
            deepSeekBalanceManager: deepSeekManager
        )
        let controller = StatusBarController(
            state: state,
            clipboardWindowController: ClipboardWindowController(state: state)
        )

        controller.activateTokenUsagePanelDemandIfAvailable()
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(limitsFetcher.callCount, 0)
        XCTAssertEqual(deepSeekFetcher.callCount, 0)
    }
}

@MainActor
private func makeStatusBarState(
    tokenUsageManager: TokenUsageManager? = nil,
    tokenUsagePreferences: TokenUsagePreferences? = nil,
    deepSeekBalanceManager: DeepSeekBalanceManager? = nil
) -> AppState {
    let defaults = UserDefaults(suiteName: "StatusBarControllerTests")!
    defaults.removePersistentDomain(forName: "StatusBarControllerTests")
    return AppState(
        l10n: L10n(userDefaults: defaults),
        appearance: AppearanceSettings(userDefaults: defaults),
        launchAtLogin: LaunchAtLoginManager(
            client: FakeLaunchAtLoginClient(),
            userDefaults: defaults
        ),
        inputMethods: InputMethodManager(
            tis: FakeTISClient(inputSources: [], currentID: "a"),
            scheduler: ImmediateScheduler(),
            notifications: FakeNotificationCenterClient()
        ),
        lockState: LockStateManager(userDefaults: defaults),
        clipboardHistory: ClipboardHistoryManager(
            store: StatusBarClipboardStore(),
            userDefaults: defaults
        ),
        clipboardHotkey: ClipboardHotkeyManager(userDefaults: defaults),
        quickPhrases: QuickPhraseManager(store: StatusBarQuickPhraseStore()),
        monitor: makeFakeMonitor(),
        monitorPreferences: MonitorPreferences(userDefaults: defaults),
        tokenUsageManager: tokenUsageManager,
        tokenUsagePreferences: tokenUsagePreferences,
        deepSeekBalanceManager: deepSeekBalanceManager,
        userDefaults: defaults
    )
}

private final class StatusBarClipboardStore: ClipboardStore {
    var storageErrorMessage: String? { nil }
    func loadEntries() -> [ClipboardEntry] { [] }
    func saveEntry(_ entry: ClipboardEntry) -> Bool { true }
    func deleteEntries(ids: Set<UUID>) {}
    func loadFullContent(for entryID: UUID) -> ClipboardContent? { nil }
    func releaseMemory() {}
}

private final class StatusBarQuickPhraseStore: QuickPhraseStore {
    func loadPhrases() -> [QuickPhraseEntry] { [] }
    func savePhrase(_ phrase: QuickPhraseEntry) {}
    func deletePhrase(id: UUID) {}
    func updatePhrase(_ phrase: QuickPhraseEntry) {}
    func releaseMemory() {}
}
