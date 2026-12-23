import XCTest
@testable import OmniForge

final class OnboardingPermissionPlannerTests: XCTestCase {
    func test_aiDeveloper_plansAccessibilityRequiredAndNotificationsOptional_withoutScreenRecordingOrFDA() {
        let plan = OnboardingPermissionPlanner.plan(for: .aiDeveloper)

        XCTAssertEqual(plan.items.map(\.permission), [.accessibility, .notifications])
        XCTAssertTrue(plan.items[0].isRequired)
        XCTAssertEqual(Set(plan.items[0].features), [.promptOptimizer, .translation])
        XCTAssertFalse(plan.items[1].isRequired)
        XCTAssertEqual(plan.items[1].features, [.tokenUsage])
        XCTAssertFalse(plan.items.contains { $0.permission == .screenRecording })
        XCTAssertFalse(plan.items.contains { $0.permission == .fullDiskAccess })
    }

    func test_productivity_plansScreenRecordingRequired_andOptionalAccessibilityAndNotifications_withoutFDA() {
        let plan = OnboardingPermissionPlanner.plan(for: .productivity)

        XCTAssertEqual(
            plan.items.map(\.permission),
            [.screenRecording, .accessibility, .notifications]
        )
        XCTAssertTrue(plan.items[0].isRequired)
        XCTAssertEqual(plan.items[0].features, [.screenshot])
        XCTAssertFalse(plan.items[1].isRequired)
        XCTAssertEqual(Set(plan.items[1].features), [.rightClickEnhancement, .translation])
        XCTAssertFalse(plan.items[2].isRequired)
        XCTAssertEqual(plan.items[2].features, [.stickyNotes])
        XCTAssertFalse(plan.items.contains { $0.permission == .fullDiskAccess })
    }

    func test_macGeek_plansAccessibilityAndFDARequired_excludesKeepAwakeInactiveAccessibility_andExcludesScreenRecording() {
        let plan = OnboardingPermissionPlanner.plan(for: .macGeek)

        XCTAssertEqual(
            plan.items.map(\.permission),
            [.accessibility, .fullDiskAccess, .notifications]
        )
        XCTAssertTrue(plan.items[0].isRequired)
        XCTAssertEqual(Set(plan.items[0].features), [.mouse, .cleaningMode, .rightClickEnhancement])
        XCTAssertFalse(plan.items[0].features.contains(.keepAwake))
        XCTAssertTrue(plan.items[1].isRequired)
        XCTAssertEqual(Set(plan.items[1].features), [.cleaner, .uninstaller])
        XCTAssertFalse(plan.items[2].isRequired)
        XCTAssertEqual(plan.items[2].features, [.keepAwake])
        XCTAssertFalse(plan.items.contains { $0.permission == .screenRecording })
    }

    func test_allInOne_plansAllFourActivePermissions_requiredBeforeOptional_withoutInputMonitoring() {
        let plan = OnboardingPermissionPlanner.plan(for: .allInOne)

        XCTAssertEqual(
            plan.items.map(\.permission),
            [.accessibility, .screenRecording, .fullDiskAccess, .notifications]
        )
        XCTAssertEqual(plan.items.map(\.isRequired), [true, true, true, false])
        XCTAssertFalse(plan.items.contains { $0.permission == .inputMonitoring })
    }

    func test_readyFeatures_listsOnlyZeroPermissionFeaturesInSelectedPersona() {
        let aiReady = OnboardingPermissionPlanner.plan(for: .aiDeveloper).readyFeatures
        XCTAssertEqual(Set(aiReady), [.systemMonitor, .clipboardHistory, .quickPhrase])

        let productivityReady = OnboardingPermissionPlanner.plan(for: .productivity).readyFeatures
        XCTAssertEqual(Set(productivityReady), [.clipboardHistory, .quickPhrase, .shelf, .colorPicker])

        let geekReady = OnboardingPermissionPlanner.plan(for: .macGeek).readyFeatures
        XCTAssertEqual(Set(geekReady), [.systemMonitor, .networkDiagnostics])

        let allReady = OnboardingPermissionPlanner.plan(for: .allInOne).readyFeatures
        XCTAssertEqual(
            Set(allReady),
            [.clipboardHistory, .quickPhrase, .systemMonitor, .networkDiagnostics, .shelf, .colorPicker]
        )
    }
}
