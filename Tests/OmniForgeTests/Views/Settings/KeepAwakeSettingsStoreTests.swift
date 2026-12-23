import XCTest
@testable import OmniForge

@MainActor
final class KeepAwakeSettingsStoreTests: XCTestCase {
    func test_updatesPersistAndValidateBounds() {
        let suite = "KeepAwakeSettingsStoreTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = KeepAwakeSettingsStore(userDefaults: defaults)
        XCTAssertEqual(store.defaultDurationMinutes, 0)
        XCTAssertEqual(store.batteryLimitPercent, 10)
        XCTAssertTrue(store.shortcutEnabled)
        XCTAssertFalse(store.mouseJiggleEnabled)

        store.setDefaultDurationMinutes(60)
        XCTAssertEqual(store.defaultDurationMinutes, 60)
        XCTAssertNil(store.configError)
        XCTAssertEqual(defaults.integer(forKey: UserDefaultsKeys.keepAwakeDefaultDurationMinutes), 60)

        store.setDefaultDurationMinutes(7)
        XCTAssertNotNil(store.configError)
        XCTAssertEqual(store.defaultDurationMinutes, 60, "非法值不应覆盖原配置")

        store.setShortcutEnabled(false)
        XCTAssertFalse(store.shortcutEnabled)
        XCTAssertFalse(defaults.bool(forKey: UserDefaultsKeys.keepAwakeShortcutEnabled))

        store.setMouseJiggleEnabled(true)
        store.setMouseJiggleIntervalMinutes(10)
        XCTAssertTrue(store.mouseJiggleEnabled)
        XCTAssertEqual(store.mouseJiggleIntervalMinutes, 10)
        XCTAssertNil(store.configError)
    }

    func test_reloadFromDefaults_picksUpExternalChanges() {
        let suite = "KeepAwakeSettingsStoreTests.external.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = KeepAwakeSettingsStore(userDefaults: defaults)
        defaults.set(true, forKey: UserDefaultsKeys.keepAwakeShowCountdown)
        defaults.set(true, forKey: UserDefaultsKeys.keepAwakeAutoStart)
        defaults.set(20, forKey: UserDefaultsKeys.keepAwakeBatteryLimitPercent)

        store.reloadFromDefaults()
        XCTAssertTrue(store.showCountdown)
        XCTAssertTrue(store.autoStart)
        XCTAssertEqual(store.batteryLimitPercent, 20)
    }
}
