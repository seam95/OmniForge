import SwiftUI

/// SPEC §8.2 页面表面样式：由 Host 统一持有，页面内容根视图不得再自铺背景。
struct PageSurface: Equatable {
    /// 页面背景色；nil = 透明（沿用壳层默认底）。
    var background: Color?

    static let clear = PageSurface()
}

/// 转场阶段事件：仅供观测（signpost / 测试 / 页脚联动），不是控制流。
enum PageSwitchPhaseEvent: Equatable {
    case exitStarted
    case routeSwapped
    /// 挂载屏障完成（自适应尺寸宿主的测量/改高就绪；无屏障时与
    /// routeSwapped 同拍）。自适应转场协议（SPEC §4.1）的 preparing/resizing
    /// 结束点。
    case mountPrepared
    case enterCompleted
}

/// SPEC §6.1 Page Switch 深模块宿主：单活动树、分阶段淡出后淡入。
///
/// 调用方只提供：请求 route、(旧, 新) → 切换语义、route → 表面样式、
/// 内容构造闭包；可选提供挂载屏障（`onRouteMountedBarrier`）。阶段推进、
/// latest-wins 合并、动画参数、Reduce Motion 降级、背景切换时机、内容区
/// hit-testing 门控均为模块内部实现。
///
/// 单活动树不变量（SPEC §6.3）：`body` 中内容仅有一个构造调用点，只消费
/// `displayedRoute`；route 替换发生在禁用动画的 `Transaction` 中；不使用
/// 双分支 ZStack 叠放，也不依赖 `.id(selection)` 强制重建。
///
/// 阶段时钟：退出/进入的完成由显式 `Task.sleep`（等于动效时长）驱动，
/// 不依赖 SwiftUI 动画 completion —— 离屏/测试环境同样确定性推进；
/// 视觉插值仍由 `withAnimation` 承担。宿主销毁时在途转场收敛到最后
/// 请求 route（SPEC §14.2）。
struct PageSwitchHost<Route: Equatable, Content: View>: View {
    let requestedRoute: Route
    let semantics: (_ from: Route, _ to: Route) -> PageSwitchSemantics
    let surface: (Route) -> PageSurface
    /// Reduce Motion 注入口：nil 读系统设置；测试与预览可显式指定。
    var reduceMotionOverride: Bool? = nil
    /// 内容树挂载计数观测（测试配置用；+1 onAppear / -1 onDisappear）。
    var contentMountObserver: (@MainActor (Int) -> Void)? = nil
    var onPhaseEvent: (@MainActor (PageSwitchPhaseEvent) -> Void)? = nil
    var onDisplayedSurfaceChange: (@MainActor (Route, PageSurface) -> Void)? = nil
    /// 挂载屏障：route 已在透明状态下挂载、准备就绪前调用；屏障完成
    /// 必要准备（自适应宿主的测量与壳层改高）后必须调用 `proceed` 淡入。
    /// nil（默认）= 挂载后立即淡入，与固定尺寸时代行为一致。
    /// 屏障闭包由调用方负责 latest-wins：过期挂载的 proceed 会被宿主
    /// 静默忽略，不会误启动旧目标淡入。
    var onRouteMountedBarrier: (@MainActor (_ route: Route, _ proceed: @escaping @MainActor () -> Void) -> Void)? = nil
    /// 阶段时钟注入口（测试用）：nil 时沿用真实 `Task.sleep`。
    var phaseSleep: (@MainActor (TimeInterval) async -> Void)? = nil
    @ViewBuilder let content: (Route) -> Content

    enum VisualState {
        /// 稳定：opacity 1，无位移。
        case settled
        /// 退出终点：opacity 0，位于退出位移处。
        case exited
        /// 进入起点：opacity 0，位于进入位移处。
        case enteringStart
    }

    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion

    private var effectiveReduceMotion: Bool {
        reduceMotionOverride ?? systemReduceMotion
    }

    @State private var machine: PageSwitchStateMachine<Route>
    @State private var visual: VisualState = .settled
    @State private var displayedSurface: PageSurface
    @State private var transitionMotion: PageSwitchMotion?
    @State private var transitionTask: Task<Void, Never>?

    init(
        requestedRoute: Route,
        semantics: @escaping (_ from: Route, _ to: Route) -> PageSwitchSemantics,
        surface: @escaping (Route) -> PageSurface,
        reduceMotionOverride: Bool? = nil,
        contentMountObserver: (@MainActor (Int) -> Void)? = nil,
        onPhaseEvent: (@MainActor (PageSwitchPhaseEvent) -> Void)? = nil,
        onDisplayedSurfaceChange: (@MainActor (Route, PageSurface) -> Void)? = nil,
        onRouteMountedBarrier: (@MainActor (_ route: Route, _ proceed: @escaping @MainActor () -> Void) -> Void)? = nil,
        phaseSleep: (@MainActor (TimeInterval) async -> Void)? = nil,
        @ViewBuilder content: @escaping (Route) -> Content
    ) {
        self.requestedRoute = requestedRoute
        self.semantics = semantics
        self.surface = surface
        self.reduceMotionOverride = reduceMotionOverride
        self.contentMountObserver = contentMountObserver
        self.onPhaseEvent = onPhaseEvent
        self.onDisplayedSurfaceChange = onDisplayedSurfaceChange
        self.onRouteMountedBarrier = onRouteMountedBarrier
        self.phaseSleep = phaseSleep
        self.content = content
        _machine = State(initialValue: PageSwitchStateMachine(initial: requestedRoute))
        _displayedSurface = State(initialValue: surface(requestedRoute))
    }

    var body: some View {
        ZStack {
            content(machine.displayedRoute)
                .opacity(visual == .settled ? 1 : 0)
                .offset(x: visualOffset)
                // SPEC §11.1：转场期间内容区禁用 hit-testing，导航区继续接受最新请求。
                .allowsHitTesting(machine.phase.isIdle)
                .onAppear { contentMountObserver?(1) }
                .onDisappear { contentMountObserver?(-1) }
        }
        .background(displayedSurface.background)
        .onAppear {
            onDisplayedSurfaceChange?(machine.displayedRoute, displayedSurface)
        }
        .onChange(of: requestedRoute) { _, newRoute in
            request(newRoute)
        }
        .onDisappear {
            // 宿主销毁：丢弃在途转场时钟，状态机收敛到最后请求 route。
            transitionTask?.cancel()
            transitionTask = nil
            machine.handle(.cancel)
        }
    }

    // MARK: - 转场编排

    private func request(_ route: Route) {
        let before = machine.phase
        machine.handle(.request(route))
        guard machine.phase != before else { return }
        switch machine.phase {
        case .exiting:
            // 已在 exiting 中（仅替换 pending）：不重启退出动画（SPEC §6.2）。
            if case .exiting = before { return }
            startExit()
        case .mounting(let displayed):
            // mounting 中新请求直接透明替换挂载目标（SPEC §6.2）：
            // 立即重挂新目标并重启屏障。进入动效按「旧挂载目标→新目标」解析。
            if case .mounting(let previous) = before {
                mountRoute(displayed, from: previous)
            }
        default:
            break
        }
    }

    private func startExit() {
        guard case .exiting(let displayed, let pending) = machine.phase else { return }
        let motion = PageSwitchMotion.resolved(
            semantics: semantics(displayed, pending),
            reduceMotion: effectiveReduceMotion
        )
        transitionMotion = motion
        onPhaseEvent?(.exitStarted)
        withAnimation(motion.exitAnimation) {
            visual = .exited
        }
        transitionTask?.cancel()
        transitionTask = Task { @MainActor in
            await sleepPhase(motion.exitDuration)
            guard !Task.isCancelled else { return }
            swapRoute()
        }
    }

    private func swapRoute() {
        guard case .exiting(let displayed, let pending) = machine.phase else { return }
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            // exiting → mounting：route 无动画替换，内容保持透明（§4.1 preparing）。
            machine.handle(.exitCompleted)
            visual = .enteringStart
        }
        onPhaseEvent?(.routeSwapped)
        PageSwitchSignpost.emit(PageSwitchSignpost.Event.routeSwapped)

        mountRoute(pending, from: displayed)
    }

    /// 透明状态下挂载 route 并启动进入前置屏障；无屏障时立即淡入
    ///（与固定尺寸路径行为一致）。表面样式与展示回调在每个挂载点同步
    /// 更新——透明替换链的挂载点同样是合法交换点（SPEC §8.2.3）。
    /// 进入动效必须按「旧 route → 新 route」解析：exitCompleted 后
    /// displayedRoute 已是新值，若取 semantics(displayedRoute, route)
    /// 等于 semantics(新,新)，lateral 恒为 peer（进入位移归零）、
    /// 层级返回方向反转——故由调用方显式传入旧 route。
    private func mountRoute(_ route: Route, from previousRoute: Route) {
        let motion = PageSwitchMotion.resolved(
            semantics: semantics(previousRoute, route),
            reduceMotion: effectiveReduceMotion
        )
        transitionMotion = motion

        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            displayedSurface = surface(route)
        }
        onDisplayedSurfaceChange?(route, displayedSurface)

        if let barrier = onRouteMountedBarrier {
            barrier(route) { proceedFromBarrier(route: route) }
        } else {
            machine.handle(.mountCompleted)
            beginEnter(motion)
        }
    }

    /// 屏障完成回调：仅对当前挂载 route 有效（过期挂载静默忽略，
    /// SPEC §6 latest-wins）。
    private func proceedFromBarrier(route: Route) {
        guard case .mounting(let displayed) = machine.phase, displayed == route else { return }
        machine.handle(.mountCompleted)
        onPhaseEvent?(.mountPrepared)
        beginEnter(transitionMotion ?? PageSwitchMotion.resolved(
            semantics: .peer,
            reduceMotion: effectiveReduceMotion
        ))
    }

    private func beginEnter(_ motion: PageSwitchMotion) {
        withAnimation(motion.enterAnimation) {
            visual = .settled
        }
        transitionTask?.cancel()
        transitionTask = Task { @MainActor in
            await sleepPhase(motion.enterDuration)
            guard !Task.isCancelled else { return }
            finishEnter()
        }
    }

    private func sleepPhase(_ duration: TimeInterval) async {
        if let phaseSleep {
            await phaseSleep(duration)
        } else {
            try? await Task.sleep(nanoseconds: UInt64(duration * 1_000_000_000))
        }
    }

    private func finishEnter() {
        machine.handle(.enterCompleted)
        visual = .settled
        onPhaseEvent?(.enterCompleted)
        PageSwitchSignpost.emit(PageSwitchSignpost.Event.enterCompleted)
        // entering 期间排队的下一目标：立即开始下一轮退出。
        if case .exiting = machine.phase {
            startExit()
        }
    }

    private var visualOffset: CGFloat {
        switch visual {
        case .settled: 0
        case .exited: transitionMotion?.exitOffsetX ?? 0
        case .enteringStart: transitionMotion?.enterStartOffsetX ?? 0
        }
    }
}
