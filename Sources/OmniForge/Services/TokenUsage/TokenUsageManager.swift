import Combine
import Foundation

/// Token 用量运行时 — 调度限额取数 / 用量采集 / 告警，聚合为面板快照。
///
/// #02：限额侧接入（多 provider 并行、单家失败不拖垮整体、单飞合并）；
/// #04：用量侧接入（采集器启停 + 后台回填 + 今日用量快照发布）；
/// 告警（#11）按 issue 逐步接入。
@MainActor
final class TokenUsageManager: ObservableObject {
    @Published private(set) var isActive = false
    /// 各 provider 最新限额快照（含未配置/错误态条目）。
    @Published private(set) var limits: [TokenUsageProvider: ProviderUsageLimits] = [:]
    /// 最近一次任何成功取数时间（来源标注「X 分钟前更新」）。
    @Published private(set) var limitUpdateAt: Date?

    // MARK: #04 — 用量侧
    /// 聚合用量快照（全部已配置 provider；nil = 窗口内无任何数据）。
    /// 菜单栏「今日 token」消费此快照（保持既有路径不变）。
    @Published private(set) var usageOverview: TokenUsageOverview?
    /// 回填中（首次启用后台全量回填；回填中 UI 显示「正在统计历史用量…」）。
    @Published private(set) var usageBackfilling = false
    /// 全历史日聚合缓存（按本地日 × provider；仪表盘汇总卡/热力图/趋势的单一数据源）。
    /// 在 `refreshUsageSnapshot()` 随用量变更全量刷新一次，避免每次渲染重复扫全历史。
    @Published private(set) var usageDailyProviderAggregates: [UsageDayProviderAggregate] = []
    /// 仪表盘展示快照（SPEC §9.2）：后台算齐全部周期，渲染只读内存，
    /// 不在 body / section 切换中访问存储。nil = 尚未完成首次构建。
    @Published private(set) var dashboardSnapshot: TokenUsageDashboardSnapshot?
    /// 已配置凭证的 provider（Keychain/环境变量判定）。进入页面只读此缓存，
    /// 缓存在功能启动与手动刷新时重建（SPEC §9.2.4）。
    @Published private(set) var credentialConfiguredProviders: Set<TokenUsageProvider> = []

    /// 用量区块显隐（SPEC 4.3）：有数据或回填中才显示。
    var showingUsageBlock: Bool {
        hasUsageData || usageBackfilling
    }

    /// 是否有任何本地用量数据（日聚合缓存非空）。
    var hasUsageData: Bool {
        !usageDailyProviderAggregates.isEmpty
    }

    private let preferences: TokenUsagePreferences
    private let fetchers: [TokenUsageProvider: LimitsFetching]
    private let scheduler: RepeatingScheduling
    private let usageStore: UsageStoring?
    private let usageCollectors: [TokenUsageProvider: UsageCollecting]
    /// #11：告警触发器 — 随限额刷新同频评估（阈值/步速）。
    private let alerts: TokenUsageAlertManager?
    /// 限额重置监控 — 窗口 rollover 后触发庆祝（toast/撒花，按用户开关）。
    private let resetMonitor: TokenLimitResetMonitor?
    /// 重置静默闹钟 — 面板关闭期间按窗口 resetAt 到点校准/提醒（SPEC 2026-11-11）。
    private let resetAlarmScheduler: TokenResetAlarmScheduler?
    /// 凭证状态读取（Keychain/环境变量判定）。注入而非直接调用静态方法：
    /// 单元测试注入空集合，避免测试进程访问真实用户钥匙串触发授权弹窗。
    private let credentialStateReader: () -> Set<TokenUsageProvider>

    /// 追加订阅限额重置事件（多播；烟花走既有 `onCelebrate`，附加订阅者走此处）。
    func addLimitResetObserver(
        _ observer: @escaping (LimitResetEvent, _ showsToast: Bool, _ showsConfetti: Bool) -> Void
    ) {
        resetMonitor?.addCelebrateObserver(observer)
    }
    private var refreshTimer: AnyCancellable?
    /// 用户需求门控：控制中心面板打开（或手动刷新）后才允许后台定时刷新访问钥匙串。
    /// 启动与面板关闭期间保持 false，保证后台不触发钥匙串授权弹窗。
    private var hasDemand = false
    /// 单飞合并：并发未命中共享同一次上游拉取，避免打爆 Claude OAuth 端点。
    private var inFlight = Set<TokenUsageProvider>()
    private var cancellables = Set<AnyCancellable>()
    /// 仪表盘快照代际：每次发起重建自增，晚到结果不覆盖新代际（SPEC §9.2.3）。
    private var dashboardGeneration = 0
    /// usageOverview / usageDailyProviderAggregates 后台重建的代际令牌。
    private var overviewGeneration = 0
    /// 已落定（主线程赋值完成）的代际；与 overviewGeneration 相等 = 无在途重建。
    private var overviewSettledGeneration = 0
    /// Magpie 首轮回填完成前挂起其余采集器，确保跨源去重键优先落库。
    private var nonMagpieCollectorsStarted = false
    /// 记录 Magpie 是否已完成过首轮回填（stop → start 重启时避免因不再重发回调而漏启其余采集器）。
    private var magpieBackfillCompleted = false

    init(
        preferences: TokenUsagePreferences,
        fetchers: [TokenUsageProvider: LimitsFetching] = [:],
        scheduler: RepeatingScheduling = TimerRepeatingScheduler(),
        usageStore: UsageStoring? = nil,
        usageCollectors: [TokenUsageProvider: UsageCollecting] = [:],
        alerts: TokenUsageAlertManager? = nil,
        resetMonitor: TokenLimitResetMonitor? = nil,
        resetAlarmScheduler: TokenResetAlarmScheduler? = nil,
        credentialStateReader: @escaping () -> Set<TokenUsageProvider> = { [] }
    ) {
        self.preferences = preferences
        self.fetchers = fetchers
        self.scheduler = scheduler
        self.usageStore = usageStore
        self.usageCollectors = usageCollectors
        self.alerts = alerts
        self.resetMonitor = resetMonitor
        self.resetAlarmScheduler = resetAlarmScheduler
        self.credentialStateReader = credentialStateReader

        // 静默闹钟接线：校准点单 provider force 拉取；到点先提醒再拉取建新周期基线。
        resetAlarmScheduler?.onCalibrate = { [weak self] provider in
            self?.refreshProvider(provider, force: true)
        }
        resetAlarmScheduler?.onFire = { [weak self] record in
            self?.resetMonitor?.fireAlarm(
                provider: record.provider,
                windowKey: record.windowKey,
                windowLabel: record.windowLabel,
                previousPercent: record.usedPercent
            )
            self?.refreshProvider(record.provider, force: true)
        }

        for (provider, collector) in usageCollectors {
            collector.onUsageDidChange = { [weak self] changed in
                guard let self else { return }
                self.usageDidChange(changed)
            }
            collector.onBackfillStateChange = { [weak self] value in
                guard let self, self.isActive else { return }
                self.usageBackfilling = value
                if provider == .magpie, !value, collector.hasCompletedBackfill {
                    self.magpieBackfillCompleted = true
                    if !self.nonMagpieCollectorsStarted {
                        self.startNonMagpieCollectors()
                    }
                }
            }
        }

        preferences.$configuration
            .map(\.limitRefreshMinutes)
            .removeDuplicates()
            .sink { [weak self] _ in
                self?.rescheduleRefreshTimer()
            }
            .store(in: &cancellables)
    }

    /// 已配置凭证的 provider（按用户偏好顺序）。
    var configuredProviders: [TokenUsageProvider] {
        let configured = Set(limits.filter { $0.value.configured }.map(\.key))
        return preferences.configuration.providerOrder.filter { configured.contains($0) }
    }

    /// 有任何 provider 配置了凭证（限额区块显隐判断）。
    var hasAnyConfiguredProvider: Bool {
        limits.values.contains { $0.configured }
    }

    /// 启用：开始用量采集（由 FeatureRuntime binding 驱动）。
    ///
    /// 启动**不读取钥匙串**：控制中心面板未打开前不刷新限额、不读凭证。这样每次启动
    /// 不会触发系统钥匙串授权弹窗（密钥只在真正取数时读取）。首次读取由
    /// `demandDidAppear()`（用户打开控制中心面板）或 `refreshNow()`（手动刷新）触发。
    func start() {
        guard !isActive else { return }
        isActive = true
        rescheduleRefreshTimer()
        // 重置闹钟：冷启动从持久化记录恢复（不触网、不读 Keychain）。
        resetAlarmScheduler?.restore()
        // #04：启动采集器（若存在 Magpie 网关采集器，先等其首轮回填完成再启动其余采集器，
        // 确保 xsrc:* 跨源去重键先于直连采集器落盘）。
        if let magpieCollector = usageCollectors[.magpie] {
            nonMagpieCollectorsStarted = false
            magpieCollector.start()
            if magpieBackfillCompleted {
                startNonMagpieCollectors()
            }
        } else {
            startNonMagpieCollectors()
        }
        refreshUsageSnapshot()
    }

    private func startNonMagpieCollectors() {
        guard !nonMagpieCollectorsStarted else { return }
        nonMagpieCollectorsStarted = true
        for (provider, collector) in usageCollectors where provider != .magpie {
            collector.start()
        }
    }

    /// 停用：停止所有后台刷新与监听。
    func stop() {
        guard isActive else { return }
        isActive = false
        hasDemand = false
        nonMagpieCollectorsStarted = false
        refreshTimer?.cancel()
        refreshTimer = nil
        inFlight.removeAll()
        usageBackfilling = false
        resetAlarmScheduler?.suspend()
        for collector in usageCollectors.values {
            collector.stop()
        }
    }

    /// 手动刷新入口（底栏「刷新」）：force 穿透内存/磁盘新鲜缓存，但 429 冷却不可穿透（#03）。
    /// 不改变 `hasDemand`——后台定时刷新严格由控制中心面板开合门控。
    func refreshNow(force: Bool = false) {
        guard isActive else { return }
        refreshCredentialCache()
        rebuildDashboardSnapshot()
        refreshLimits(force: force)
    }

    /// 用户打开控制中心面板：此时才允许访问钥匙串并刷新限额。
    /// 面板关闭后调用 `demandDidDisappear()`，后台定时器不再读取钥匙串。
    func demandDidAppear() {
        guard isActive else { return }
        hasDemand = true
        refreshCredentialCache()
        refreshLimits(force: false)
    }

    /// 用户关闭控制中心面板：后台定时刷新不再读取钥匙串（控制中心面板打开期间才读）。
    func demandDidDisappear() {
        hasDemand = false
    }

    /// 重建 Keychain/环境变量凭证缓存（读取较重，只在启动与显式刷新时执行）。
    private func refreshCredentialCache() {
        credentialConfiguredProviders = credentialStateReader()
    }

    // MARK: - 限额取数

    private func refreshLimits(force: Bool) {
        for provider in fetchers.keys {
            refreshProvider(provider, force: force)
        }
    }

    /// 单 provider 限额刷新（闹钟校准 / 到点后拉取走这里；复用 inFlight 单飞）。
    private func refreshProvider(_ provider: TokenUsageProvider, force: Bool) {
        guard let fetcher = fetchers[provider], !inFlight.contains(provider) else { return }
        inFlight.insert(provider)
        Task { [weak self] in
            guard let self else { return }
            let result = await self.fetchOne(provider: provider, fetcher: fetcher, force: force)
            self.apply(result, provider: provider)
            self.inFlight.remove(provider)
            // 单轮并发刷新归空后再汇总刷新一次凭证缓存，避免打开面板主线程连扫 13 次 Keychain。
            if self.inFlight.isEmpty {
                self.refreshCredentialCache()
            }
        }
    }

    private func fetchOne(
        provider: TokenUsageProvider,
        fetcher: LimitsFetching,
        force: Bool
    ) async -> ProviderUsageLimits {
        do {
            if let limits = try await fetcher.fetchLimits(force: force) {
                return limits
            }
            return .notConfigured(provider)
        } catch let error as LimitError {
            return ProviderUsageLimits(
                provider: provider,
                configured: true,
                subscriptionStatus: .unknown,
                planLabel: nil,
                windows: [:],
                confidence: .official,
                capturedAt: Date(),
                stale: false,
                issue: error
            )
        } catch {
            return ProviderUsageLimits(
                provider: provider,
                configured: true,
                subscriptionStatus: .unknown,
                planLabel: nil,
                windows: [:],
                confidence: .official,
                capturedAt: Date(),
                stale: false,
                issue: .network(String(describing: error))
            )
        }
    }

    /// 记录快照并维护「更新时间」语义（#03）：取最近一次**有数据/回退**快照的 `capturedAt`；
    /// 纯错误态（无窗口、非 stale 回退）不推进时间，错误时来源标注对齐缓存。
    private func apply(_ result: ProviderUsageLimits, provider: TokenUsageProvider) {
        limits[provider] = result
        // #11：告警随限额刷新同频评估（内部按窗口 resetAt 防抖）。
        alerts?.evaluate(result)
        // 重置监控同频评估（内部按窗口 resetAt 前进 + 用量下降判定，快照防抖）。
        resetMonitor?.evaluate(limits: limits)
        // 静默闹钟同步（漂移重设 / 新窗口布防 / 消失移除，持久化）。
        resetAlarmScheduler?.sync(limits: limits)
        // 仅当有实际数据（新鲜成功或 last-good 回退）时推进「更新时间」，且取两者较新者。
        guard result.configured, result.issue == nil || !result.windows.isEmpty else { return }
        let captured = result.capturedAt
        if limitUpdateAt == nil || limitUpdateAt! < captured {
            limitUpdateAt = captured
        }
    }

    // MARK: - 用量侧（#04 / 仪表盘重设计）

    /// 汇总卡快照（今日/7天/30天/总计），按 provider 过滤（nil = 全部）。无数据时为零值卡。
    /// 主要供单元测试单项断言；面板渲染读 `dashboardSnapshot`（后台预计算）。
    func summaryCards(filteredBy provider: TokenUsageProvider?) -> UsageSummaryCards {
        TokenUsageDashboardSnapshotBuilder.summaryCards(
            filteredBy: provider,
            daily: usageDailyProviderAggregates,
            now: Date(),
            calendar: .current
        )
    }

    /// 活跃度年度热力图，按 provider 过滤。无数据 → nil（视图显示占位）。
    func activityHeatmap(filteredBy provider: TokenUsageProvider?) -> UsageActivityHeatmap? {
        TokenUsageDashboardSnapshotBuilder.heatmap(
            filteredBy: provider,
            daily: usageDailyProviderAggregates,
            now: Date(),
            calendar: .current
        )
    }

    /// 趋势点序列，按 provider 过滤 + 周期。对应周期无数据 → 空序列（视图显示占位）。
    func trendPoints(filteredBy provider: TokenUsageProvider?, period: TokenTrendPeriod) -> [UsageTrendPoint] {
        TokenUsageDashboardSnapshotBuilder.trendPoints(
            filteredBy: provider,
            period: period,
            daily: usageDailyProviderAggregates,
            store: usageStore,
            now: Date(),
            calendar: .current
        )
    }

    /// 模型 Top 列表，按 provider 过滤 + 周期窗口。无数据 → 空（视图隐藏该区）。
    func topModels(filteredBy provider: TokenUsageProvider?, period: TokenTrendPeriod) -> [UsageTopModelEntry] {
        TokenUsageDashboardSnapshotBuilder.topModels(
            filteredBy: provider,
            period: period,
            store: usageStore,
            now: Date(),
            calendar: .current
        )
    }

    /// 后台重建仪表盘快照（数据变化 / 显式刷新时调用）：
    /// 存储读取与全周期聚合在后台执行，主线程只赋值结果（SPEC §9.2.3）。
    private func rebuildDashboardSnapshot() {
        dashboardGeneration &+= 1
        let daily = usageDailyProviderAggregates
        let store = usageStore
        let generation = dashboardGeneration
        Task.detached(priority: .utility) { [weak self] in
            let snapshot = TokenUsageDashboardSnapshotBuilder.make(
                daily: daily,
                store: store,
                now: Date()
            )
            await MainActor.run { [weak self] in
                guard let self, self.dashboardGeneration == generation else { return }
                self.dashboardSnapshot = snapshot
            }
        }
    }

    /// 采集器回调（主线程）：重新计算面板快照。
    private func usageDidChange(_ provider: TokenUsageProvider) {
        refreshUsageSnapshot()
    }

    private func refreshUsageSnapshot() {
        guard let usageStore else { return }
        // 存储读取与全历史聚合移出主线程（SPEC §9.2.3，对齐 rebuildDashboardSnapshot）：
        // loadBuckets（7 日窗口全行物化）+ loadDailyAggregates（全历史 GROUP BY）
        // 是同步 DB I/O，多采集器每 5 分钟回调时在主线程执行会卡面板与菜单栏。
        let store = usageStore
        overviewGeneration &+= 1
        let generation = overviewGeneration
        Task.detached(priority: .utility) { [weak self] in
            let now = Date()
            let (start, end) = Self.snapshotWindow(now: now)
            let buckets = store.loadBuckets(from: start, to: end, providers: nil)
            let overview = UsageOverviewBuilder.make(buckets: buckets, now: now, calendar: .current)
            // 全历史日聚合缓存（仪表盘汇总卡/热力图/趋势数据源；1970 起覆盖全部历史）。
            let historyStart = Date(timeIntervalSince1970: 0)
            let tomorrow = Self.calendarTomorrow(now: now)
            let daily = store.loadDailyAggregates(
                from: historyStart,
                to: tomorrow,
                providers: nil
            )
            await MainActor.run { [weak self] in
                guard let self, self.overviewGeneration == generation else { return }
                self.usageOverview = overview
                self.usageDailyProviderAggregates = daily
                self.overviewSettledGeneration = generation
                // dashboard 快照的数据源是 daily 聚合：必须在 daily 落定之后构建，
                // 否则读到上一轮旧值（后台化前同步顺序保证了这一点）。
                self.rebuildDashboardSnapshot()
            }
        }
    }

    /// 测试用：自旋主 RunLoop 直到在途的 overview 后台重建落回主线程
    ///（refreshUsageSnapshot 已后台化，同步断言前须等待）。
    func waitForOverviewSettledForTesting(timeout: TimeInterval = 2) {
        let deadline = Date().addingTimeInterval(timeout)
        while overviewSettledGeneration != overviewGeneration, Date() < deadline {
            RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 0.01))
        }
    }

    nonisolated private static func calendarTomorrow(now: Date) -> Date {
        let calendar = Calendar.current
        let todayStart = calendar.startOfDay(for: now)
        return calendar.date(byAdding: .day, value: 1, to: todayStart) ?? now.addingTimeInterval(86_400)
    }

    /// 快照窗口：近 7 日（今日起往前 6 天）~ 明日 0 点。
    nonisolated private static func snapshotWindow(now: Date) -> (start: Date, end: Date) {
        let calendar = Calendar.current
        let todayStart = calendar.startOfDay(for: now)
        let weekStart = calendar.date(
            byAdding: .day,
            value: -(UsageOverviewBuilder.trendDays - 1),
            to: todayStart
        ) ?? todayStart
        let tomorrowStart = calendar.date(byAdding: .day, value: 1, to: todayStart)
            ?? now.addingTimeInterval(86_400)
        return (weekStart, tomorrowStart)
    }

    private func rescheduleRefreshTimer() {
        refreshTimer?.cancel()
        refreshTimer = nil
        guard isActive else { return }
        let interval = TimeInterval(preferences.configuration.limitRefreshMinutes * 60)
        refreshTimer = scheduler.schedule(every: interval) { [weak self] in
            // 控制中心面板未打开（无用户需求）时不读取钥匙串，避免后台弹授权窗。
            guard let self, self.hasDemand else { return }
            self.refreshLimits(force: false)
        }
    }
}
