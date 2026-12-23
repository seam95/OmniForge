import XCTest
@testable import OmniForge

@MainActor
final class OnboardingCoordinatorTests: XCTestCase {
    private var coordinator: OnboardingCoordinator!
    private let suite = "OnboardingCoordinatorTests"

    override func setUp() {
        super.setUp()
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        Defaults.register(in: defaults)
        coordinator = OnboardingCoordinator(userDefaults: defaults)
        coordinator.anchoringDelayNanoseconds = 0
        coordinator.onApplyPersona = { _ in }
    }

    override func tearDown() {
        coordinator.resetForTesting()
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        coordinator = nil
        super.tearDown()
    }

    // MARK: - 初始状态

    func test_totalSteps_isThree() {
        XCTAssertEqual(OnboardingCoordinator.totalSteps, 3)
    }

    func test_needsOnboarding_trueWhenNotOnboarded() {
        XCTAssertTrue(coordinator.needsOnboarding)
    }

    func test_needsOnboarding_falseAfterComplete() {
        coordinator.complete()
        XCTAssertFalse(coordinator.needsOnboarding)
    }

    func test_needsWhatsNew_falseWhenNotOnboarded() {
        XCTAssertFalse(coordinator.needsWhatsNew)
    }

    // MARK: - 步骤导航

    func test_initialStep_isZero() {
        XCTAssertEqual(coordinator.currentStep, 0)
    }

    func test_advanceStep_incrementsAndPersists() {
        let defaults = UserDefaults(suiteName: suite)!
        coordinator.advanceStep()
        XCTAssertEqual(coordinator.currentStep, 1)
        XCTAssertEqual(defaults.integer(forKey: UserDefaultsKeys.onboardingCurrentStep), 1)
    }

    func test_advanceStep_clampsToLastStep() {
        for _ in 0..<10 { coordinator.advanceStep() }
        XCTAssertEqual(coordinator.currentStep, OnboardingCoordinator.totalSteps - 1)
        XCTAssertEqual(coordinator.currentStep, 2)
    }

    func test_goBack_decrementsAndPersists() {
        let defaults = UserDefaults(suiteName: suite)!
        coordinator.advanceStep()
        coordinator.goBack()
        XCTAssertEqual(coordinator.currentStep, 0)
        XCTAssertEqual(defaults.integer(forKey: UserDefaultsKeys.onboardingCurrentStep), 0)
    }

    func test_goBack_clampsToZero() {
        coordinator.goBack()
        XCTAssertEqual(coordinator.currentStep, 0)
    }

    func test_selectStep_clampsAndPersistsOnlyWhenFirstRun() {
        let defaults = UserDefaults(suiteName: suite)!
        coordinator.selectStep(2)
        XCTAssertEqual(coordinator.currentStep, 2)
        XCTAssertEqual(defaults.integer(forKey: UserDefaultsKeys.onboardingCurrentStep), 2)

        coordinator.selectStep(99)
        XCTAssertEqual(coordinator.currentStep, 2)
        coordinator.selectStep(-5)
        XCTAssertEqual(coordinator.currentStep, 0)

        coordinator.complete()
        coordinator.relaunchOnboarding()
        coordinator.selectStep(1)
        XCTAssertEqual(coordinator.currentStep, 1)
        XCTAssertEqual(defaults.integer(forKey: UserDefaultsKeys.onboardingCurrentStep), 0)
    }

    // MARK: - 完成

    func test_complete_setsHasOnboardedAndVersion() {
        let defaults = UserDefaults(suiteName: suite)!
        coordinator.complete()
        XCTAssertTrue(defaults.bool(forKey: UserDefaultsKeys.hasOnboarded))
        XCTAssertEqual(
            defaults.string(forKey: UserDefaultsKeys.onboardingCompletedVersion),
            coordinator.currentAppVersion
        )
    }

    func test_complete_clearsCurrentStep() {
        let defaults = UserDefaults(suiteName: suite)!
        coordinator.advanceStep()
        coordinator.advanceStep()
        coordinator.complete()
        XCTAssertEqual(defaults.integer(forKey: UserDefaultsKeys.onboardingCurrentStep), 0)
        XCTAssertEqual(coordinator.currentStep, 0)
    }

    func test_complete_closesWindow() {
        coordinator.showOnboarding()
        XCTAssertTrue(coordinator.isWindowVisible)
        coordinator.complete()
        XCTAssertFalse(coordinator.isWindowVisible)
    }

    func test_complete_invokesCallbacksAndAnchoring() async {
        var appliedDock: Bool?
        var appliedLaunchAtLogin: Bool?
        var appliedPersona: OnboardingPersona?
        let anchorExpectation = expectation(description: "anchoring called")

        coordinator.selectedPersona = .productivity
        coordinator.retainDockIcon = true
        coordinator.launchAtLogin = false
        coordinator.onApplyDockIconPreference = { appliedDock = $0 }
        coordinator.onApplyLaunchAtLogin = { appliedLaunchAtLogin = $0 }
        coordinator.onApplyPersona = { appliedPersona = $0 }
        coordinator.onCompletionAnchoring = { anchorExpectation.fulfill() }

        coordinator.complete()
        await fulfillment(of: [anchorExpectation], timeout: 1.0)
        await Task.yield()

        XCTAssertEqual(appliedDock, true)
        XCTAssertEqual(appliedLaunchAtLogin, false)
        XCTAssertEqual(appliedPersona, .productivity)
        XCTAssertFalse(coordinator.isRelaunchSession)
    }

    // MARK: - 跳过引导

    func test_skip_onFirstRun_marksCompleted_anchors_andDoesNotApplyPreferences() async {
        let defaults = UserDefaults(suiteName: suite)!
        var appliedDock = false
        var appliedLaunch = false
        var appliedPersona = false
        let anchorExpectation = expectation(description: "first-run skip anchors")

        coordinator.showOnboarding()
        coordinator.advanceStep()
        coordinator.onApplyDockIconPreference = { _ in appliedDock = true }
        coordinator.onApplyLaunchAtLogin = { _ in appliedLaunch = true }
        coordinator.onApplyPersona = { _ in appliedPersona = true }
        coordinator.onCompletionAnchoring = { anchorExpectation.fulfill() }

        coordinator.skip()
        await fulfillment(of: [anchorExpectation], timeout: 1.0)

        XCTAssertTrue(defaults.bool(forKey: UserDefaultsKeys.hasOnboarded))
        XCTAssertEqual(
            defaults.string(forKey: UserDefaultsKeys.onboardingCompletedVersion),
            coordinator.currentAppVersion
        )
        XCTAssertEqual(defaults.integer(forKey: UserDefaultsKeys.onboardingCurrentStep), 0)
        XCTAssertFalse(coordinator.isWindowVisible)
        XCTAssertEqual(coordinator.currentStep, 0)
        XCTAssertFalse(appliedDock)
        XCTAssertFalse(appliedLaunch)
        XCTAssertFalse(appliedPersona)
    }

    func test_skip_onRelaunch_closesWithoutChangingStateOrAnchoring() async {
        let defaults = UserDefaults(suiteName: suite)!
        defaults.set(true, forKey: UserDefaultsKeys.hasOnboarded)
        defaults.set("1.0.0", forKey: UserDefaultsKeys.onboardingCompletedVersion)

        var appliedDock = false
        var appliedLaunch = false
        var appliedPersona = false
        var anchored = false

        coordinator.onApplyDockIconPreference = { _ in appliedDock = true }
        coordinator.onApplyLaunchAtLogin = { _ in appliedLaunch = true }
        coordinator.onApplyPersona = { _ in appliedPersona = true }
        coordinator.onCompletionAnchoring = { anchored = true }

        coordinator.relaunchOnboarding()
        XCTAssertTrue(coordinator.isRelaunchSession)
        coordinator.advanceStep()

        coordinator.skip()
        try? await Task.sleep(nanoseconds: 30_000_000)

        XCTAssertFalse(coordinator.isWindowVisible)
        XCTAssertFalse(coordinator.isRelaunchSession)
        XCTAssertEqual(coordinator.currentStep, 0)
        XCTAssertEqual(defaults.string(forKey: UserDefaultsKeys.onboardingCompletedVersion), "1.0.0")
        XCTAssertFalse(appliedDock)
        XCTAssertFalse(appliedLaunch)
        XCTAssertFalse(appliedPersona)
        XCTAssertFalse(anchored)
    }

    // MARK: - 中断恢复

    func test_resumeFromInterruption_restoresStepFromPersistence() {
        let defaults = UserDefaults(suiteName: suite)!
        defaults.set(1, forKey: UserDefaultsKeys.onboardingCurrentStep)
        defaults.set(false, forKey: UserDefaultsKeys.hasOnboarded)

        let resumed = OnboardingCoordinator(userDefaults: defaults)
        XCTAssertEqual(resumed.currentStep, 1)
        XCTAssertTrue(resumed.needsOnboarding)
    }

    func test_resumeFromInterruption_clampsLegacyStepThreeToLastStep() {
        let defaults = UserDefaults(suiteName: suite)!
        defaults.set(3, forKey: UserDefaultsKeys.onboardingCurrentStep)
        defaults.set(false, forKey: UserDefaultsKeys.hasOnboarded)

        let resumed = OnboardingCoordinator(userDefaults: defaults)
        XCTAssertEqual(resumed.currentStep, 2)
    }

    func test_resumeFromInterruption_doesNotRestoreAfterComplete() {
        let defaults = UserDefaults(suiteName: suite)!
        defaults.set(2, forKey: UserDefaultsKeys.onboardingCurrentStep)
        defaults.set(true, forKey: UserDefaultsKeys.hasOnboarded)

        let resumed = OnboardingCoordinator(userDefaults: defaults)
        XCTAssertEqual(resumed.currentStep, 0, "已完成 onboarding 的用户不应恢复步骤")
    }

    // MARK: - What's New

    func test_needsWhatsNew_trueAfterVersionChange() {
        let defaults = UserDefaults(suiteName: suite)!
        defaults.set(true, forKey: UserDefaultsKeys.hasOnboarded)
        defaults.set("0.9.0", forKey: UserDefaultsKeys.onboardingCompletedVersion)

        let resumed = OnboardingCoordinator(userDefaults: defaults)
        XCTAssertTrue(resumed.needsWhatsNew)
    }

    func test_needsWhatsNew_falseAfterSkip() {
        let defaults = UserDefaults(suiteName: suite)!
        defaults.set(true, forKey: UserDefaultsKeys.hasOnboarded)
        defaults.set("0.9.0", forKey: UserDefaultsKeys.onboardingCompletedVersion)

        let resumed = OnboardingCoordinator(userDefaults: defaults)
        resumed.skipWhatsNew()
        XCTAssertFalse(resumed.needsWhatsNew)
    }

    // MARK: - 窗口控制

    func test_startIfNeeded_showsOnboardingWhenNeeded() {
        coordinator.startIfNeeded()
        XCTAssertTrue(coordinator.isWindowVisible)
    }

    func test_startIfNeeded_doesNotShowWhenNotNeeded() {
        coordinator.complete()
        coordinator.startIfNeeded()
        XCTAssertFalse(coordinator.isWindowVisible)
    }

    // MARK: - 场景与重温引导

    func test_persona_defaultsToAllInOne() {
        XCTAssertEqual(coordinator.selectedPersona, .allInOne)
    }

    func test_relaunchOnboarding_syncsCurrentPreferencesAndShowsWindow() {
        coordinator.readCurrentRetainDockIcon = { true }
        coordinator.readCurrentLaunchAtLogin = { false }
        coordinator.readCurrentPersona = { .macGeek }

        coordinator.advanceStep()
        coordinator.advanceStep()
        XCTAssertEqual(coordinator.currentStep, 2)

        coordinator.relaunchOnboarding()
        XCTAssertTrue(coordinator.isRelaunchSession)
        XCTAssertEqual(coordinator.currentStep, 0)
        XCTAssertTrue(coordinator.isWindowVisible)
        XCTAssertTrue(coordinator.retainDockIcon)
        XCTAssertFalse(coordinator.launchAtLogin)
        XCTAssertEqual(coordinator.selectedPersona, .macGeek)
    }

    func test_complete_invokesDockIconCallback() {
        var appliedDock: Bool?
        coordinator.onApplyDockIconPreference = { appliedDock = $0 }
        coordinator.retainDockIcon = true

        coordinator.complete()
        XCTAssertEqual(appliedDock, true)
    }

    func test_personaSelectionPersistsDuringFirstRunAndClearsOnCompleteAndSkip() {
        let defaults = UserDefaults(suiteName: suite)!
        coordinator.selectedPersona = .macGeek
        XCTAssertEqual(defaults.string(forKey: UserDefaultsKeys.onboardingSelectedPersona), OnboardingPersona.macGeek.rawValue)

        let resumed = OnboardingCoordinator(userDefaults: defaults)
        resumed.anchoringDelayNanoseconds = 0
        resumed.onApplyPersona = { _ in }
        XCTAssertEqual(resumed.selectedPersona, .macGeek)

        resumed.complete()
        XCTAssertNil(defaults.string(forKey: UserDefaultsKeys.onboardingSelectedPersona))

        defaults.set(false, forKey: UserDefaultsKeys.hasOnboarded)
        defaults.set(OnboardingPersona.aiDeveloper.rawValue, forKey: UserDefaultsKeys.onboardingSelectedPersona)
        let skipped = OnboardingCoordinator(userDefaults: defaults)
        skipped.anchoringDelayNanoseconds = 0
        skipped.onApplyPersona = { _ in }
        XCTAssertEqual(skipped.selectedPersona, .aiDeveloper)
        skipped.skip()
        XCTAssertNil(defaults.string(forKey: UserDefaultsKeys.onboardingSelectedPersona))
    }

    func test_complete_waitsForApplyPersonaBeforeAnchoring() async {
        var events: [String] = []
        let anchorExpectation = expectation(description: "anchoring after persona applied")
        coordinator.onApplyPersona = { _ in
            events.append("applyStart")
            try? await Task.sleep(nanoseconds: 30_000_000)
            events.append("applyEnd")
        }
        coordinator.onCompletionAnchoring = {
            events.append("anchor")
            anchorExpectation.fulfill()
        }

        coordinator.complete()
        await fulfillment(of: [anchorExpectation], timeout: 1.0)
        XCTAssertEqual(events, ["applyStart", "applyEnd", "anchor"])
    }
}
