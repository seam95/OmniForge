import XCTest
@testable import OmniForge

@MainActor
final class OnboardingPersonaTests: XCTestCase {
    private let suite = "OnboardingPersonaTests"

    override func tearDown() {
        FeatureRuntime.shared.resetForTesting()
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    func test_allPersonas_haveNonEmptyFeatures() {
        for persona in OnboardingPersona.allCases {
            XCTAssertFalse(persona.features.isEmpty, "\(persona) features should not be empty")
        }
    }

    func test_allInOne_containsAllAppFeatures() {
        let allInOneFeatures = OnboardingPersona.allInOne.features
        XCTAssertEqual(allInOneFeatures, Set(AppFeature.allCases))
        XCTAssertEqual(allInOneFeatures.count, 18)
    }

    func test_aiDeveloper_matchesExpectedFeatures() {
        XCTAssertEqual(
            OnboardingPersona.aiDeveloper.features,
            [.tokenUsage, .promptOptimizer, .translation, .systemMonitor, .clipboardHistory, .quickPhrase]
        )
    }

    func test_productivity_matchesExpectedFeatures() {
        XCTAssertEqual(
            OnboardingPersona.productivity.features,
            [
                .clipboardHistory,
                .quickPhrase,
                .shelf,
                .stickyNotes,
                .screenshot,
                .colorPicker,
                .translation,
                .rightClickEnhancement,
            ]
        )
    }

    func test_macGeek_matchesExpectedFeatures() {
        XCTAssertEqual(
            OnboardingPersona.macGeek.features,
            [
                .systemMonitor,
                .keepAwake,
                .cleaner,
                .uninstaller,
                .networkDiagnostics,
                .mouse,
                .cleaningMode,
                .rightClickEnhancement,
            ]
        )
    }

    func test_previewFeatures_areNonEmptySubsetsOfPersonaFeatures() {
        for persona in OnboardingPersona.allCases {
            XCTAssertFalse(persona.previewFeatures.isEmpty)
            XCTAssertLessThanOrEqual(persona.previewFeatures.count, 3)
            for feature in persona.previewFeatures {
                XCTAssertTrue(
                    persona.features.contains(feature),
                    "\(persona) previewFeature \(feature) must belong to persona.features"
                )
            }
        }
    }

    func test_quickShortcuts_nonEmptyAndMatchDefaults() {
        let zh = Strings.zhHans
        let en = Strings.en

        for persona in OnboardingPersona.allCases {
            let zhHints = persona.quickShortcuts(in: zh)
            let enHints = persona.quickShortcuts(in: en)
            XCTAssertFalse(zhHints.isEmpty, "\(persona) zh quickShortcuts should not be empty")
            XCTAssertEqual(zhHints.count, enHints.count)
            for hint in zhHints {
                XCTAssertFalse(hint.title.isEmpty)
                XCTAssertFalse(hint.keys.isEmpty)
            }
            for hint in enHints {
                XCTAssertFalse(hint.title.isEmpty)
                XCTAssertFalse(hint.keys.isEmpty)
            }
        }

        let geekKeys = OnboardingPersona.macGeek.quickShortcuts(in: zh).map(\.keys)
        XCTAssertTrue(geekKeys.contains(["⌃", "⌥", "⌘", "K"]))
    }

    func test_safeActivationDefaultsKey_onlyMapsApprovedFeatures() {
        XCTAssertEqual(
            OnboardingPersona.safeActivationDefaultsKey(for: .clipboardHistory),
            UserDefaultsKeys.clipboardFeatureEnabled
        )
        XCTAssertEqual(
            OnboardingPersona.safeActivationDefaultsKey(for: .screenshot),
            UserDefaultsKeys.screenshotEnabled
        )
        XCTAssertEqual(
            OnboardingPersona.safeActivationDefaultsKey(for: .shelf),
            UserDefaultsKeys.shelfEnabled
        )
        XCTAssertNil(OnboardingPersona.safeActivationDefaultsKey(for: .inputLock))
        XCTAssertNil(OnboardingPersona.safeActivationDefaultsKey(for: .mouse))
    }

    func test_apply_productivity_enablesSafeSecondarySwitchesAndSyncsAlreadyAvailableFeatures() async {
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        Defaults.register(in: defaults)

        FeatureRuntime.shared.setDefaultsForTesting(defaults)
        var synced: [AppFeature] = []
        FeatureRuntime.shared.overrideBindingsForTesting { feature in
            synced.append(feature)
        }

        await OnboardingPersona.productivity.apply(to: FeatureRuntime.shared, userDefaults: defaults)

        XCTAssertTrue(defaults.bool(forKey: UserDefaultsKeys.clipboardFeatureEnabled))
        XCTAssertTrue(defaults.bool(forKey: UserDefaultsKeys.screenshotEnabled))
        XCTAssertTrue(defaults.bool(forKey: UserDefaultsKeys.shelfEnabled))
        XCTAssertFalse(defaults.bool(forKey: UserDefaultsKeys.isLocked))
        XCTAssertFalse(defaults.bool(forKey: UserDefaultsKeys.scrollInverterEnabled))
        XCTAssertFalse(defaults.bool(forKey: UserDefaultsKeys.smoothScrollEnabled))
        XCTAssertFalse(defaults.bool(forKey: UserDefaultsKeys.mouseNavigationEnabled))
        XCTAssertFalse(defaults.bool(forKey: UserDefaultsKeys.dockClickMinimize))
        XCTAssertFalse(defaults.bool(forKey: UserDefaultsKeys.dockClickCycleWindows))

        XCTAssertTrue(synced.contains(.clipboardHistory))
        XCTAssertTrue(synced.contains(.screenshot))
        XCTAssertTrue(synced.contains(.shelf))

        for feature in AppFeature.allCases {
            XCTAssertEqual(
                FeatureRuntime.shared.isAvailable(feature),
                OnboardingPersona.productivity.features.contains(feature),
                "Availability mismatch for \(feature)"
            )
        }
    }

    func test_apply_macGeek_doesNotEnableScreenshotShelfInputLockOrMouseSwitches() async {
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        Defaults.register(in: defaults)

        FeatureRuntime.shared.setDefaultsForTesting(defaults)
        FeatureRuntime.shared.overrideBindingsForTesting { _ in }

        await OnboardingPersona.macGeek.apply(to: FeatureRuntime.shared, userDefaults: defaults)

        XCTAssertFalse(defaults.bool(forKey: UserDefaultsKeys.screenshotEnabled))
        XCTAssertFalse(defaults.bool(forKey: UserDefaultsKeys.shelfEnabled))
        XCTAssertFalse(defaults.bool(forKey: UserDefaultsKeys.isLocked))
        XCTAssertFalse(defaults.bool(forKey: UserDefaultsKeys.scrollInverterEnabled))
        XCTAssertFalse(defaults.bool(forKey: UserDefaultsKeys.smoothScrollEnabled))
        XCTAssertFalse(defaults.bool(forKey: UserDefaultsKeys.mouseNavigationEnabled))
        XCTAssertFalse(defaults.bool(forKey: UserDefaultsKeys.dockClickMinimize))
        XCTAssertFalse(defaults.bool(forKey: UserDefaultsKeys.dockClickCycleWindows))
    }

    func test_apply_allInOne_enablesOnlySafeSwitches_andNeverInputLockOrMouse() async {
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        Defaults.register(in: defaults)

        FeatureRuntime.shared.setDefaultsForTesting(defaults)
        FeatureRuntime.shared.overrideBindingsForTesting { _ in }

        await OnboardingPersona.allInOne.apply(to: FeatureRuntime.shared, userDefaults: defaults)

        XCTAssertTrue(defaults.bool(forKey: UserDefaultsKeys.clipboardFeatureEnabled))
        XCTAssertTrue(defaults.bool(forKey: UserDefaultsKeys.screenshotEnabled))
        XCTAssertTrue(defaults.bool(forKey: UserDefaultsKeys.shelfEnabled))
        XCTAssertFalse(defaults.bool(forKey: UserDefaultsKeys.isLocked))
        XCTAssertFalse(defaults.bool(forKey: UserDefaultsKeys.scrollInverterEnabled))
        XCTAssertFalse(defaults.bool(forKey: UserDefaultsKeys.smoothScrollEnabled))
        XCTAssertFalse(defaults.bool(forKey: UserDefaultsKeys.mouseNavigationEnabled))
        XCTAssertFalse(defaults.bool(forKey: UserDefaultsKeys.dockClickMinimize))
        XCTAssertFalse(defaults.bool(forKey: UserDefaultsKeys.dockClickCycleWindows))
    }

    func test_matchingPersona_returnsExactMatchOrFallsBackToAllInOne() {
        for persona in OnboardingPersona.allCases {
            let matched = OnboardingPersona.matching { persona.features.contains($0) }
            XCTAssertEqual(matched, persona)
        }

        let custom: Set<AppFeature> = [.clipboardHistory, .cleaner]
        XCTAssertEqual(
            OnboardingPersona.matching { custom.contains($0) },
            .allInOne
        )
    }

    func test_persona_displayTitleAndDesc_nonEmpty() {
        let zhStrings = Strings.zhHans
        let enStrings = Strings.en

        for persona in OnboardingPersona.allCases {
            XCTAssertFalse(persona.title(in: zhStrings).isEmpty)
            XCTAssertFalse(persona.title(in: enStrings).isEmpty)
            XCTAssertFalse(persona.description(in: zhStrings).isEmpty)
            XCTAssertFalse(persona.description(in: enStrings).isEmpty)
        }
    }
}
