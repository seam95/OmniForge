import XCTest
import Combine
@testable import OmniForge

final class MonitorPreferencesTests: XCTestCase {
    func makeDefaults() -> UserDefaults {
        UserDefaults(suiteName: UUID().uuidString)!
    }

    func test_invalidRefreshIntervalThrowsInsteadOfFallingBack() {
        let defaults = makeDefaults()
        let preferences = MonitorPreferences(userDefaults: defaults)
        XCTAssertThrowsError(try preferences.setRefreshInterval(3))
    }

    func test_validRefreshIntervalSucceeds() throws {
        let defaults = makeDefaults()
        let preferences = MonitorPreferences(userDefaults: defaults)
        XCTAssertNoThrow(try preferences.setRefreshInterval(1))
        XCTAssertNoThrow(try preferences.setRefreshInterval(2))
        XCTAssertNoThrow(try preferences.setRefreshInterval(5))
    }

    func test_monitorConfigurationDefaults() {
        let config = MonitorConfiguration()
        XCTAssertEqual(config.refreshInterval, 2)
        XCTAssertEqual(config.temperatureUnit, .celsius)
        XCTAssertEqual(config.menuBarPreset, .dense)
        XCTAssertTrue(config.isEnabled)
    }

    func test_configurationPersistsAcrossInstances() {
        let suite = "MonitorPreferencesPersistence"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)

        let prefs1 = MonitorPreferences(userDefaults: defaults)
        prefs1.update {
            $0.isEnabled = false
            $0.refreshInterval = 5
        }

        let prefs2 = MonitorPreferences(userDefaults: defaults)
        XCTAssertFalse(prefs2.configuration.isEnabled)
        XCTAssertEqual(prefs2.configuration.refreshInterval, 5)
    }

    func test_setRefreshIntervalUpdatesConfiguration() throws {
        let defaults = makeDefaults()
        let preferences = MonitorPreferences(userDefaults: defaults)
        try preferences.setRefreshInterval(5)
        XCTAssertEqual(preferences.configuration.refreshInterval, 5)
    }

    func test_celsiusTemperatureUnitPersists() {
        let suite = "MonitorPreferencesTempUnit"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)

        let prefs1 = MonitorPreferences(userDefaults: defaults)
        prefs1.configuration.temperatureUnit = .fahrenheit

        let prefs2 = MonitorPreferences(userDefaults: defaults)
        XCTAssertEqual(prefs2.configuration.temperatureUnit, .fahrenheit)
    }

    func test_panelSectionOrder_roundTrips() throws {
        let suite = "MonitorPreferences.panelOrder"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)

        let prefs = MonitorPreferences(userDefaults: defaults)
        prefs.update { config in
            config.panelSectionOrder = [.network, .system, .power, .disk]
            config.visibleSections = [.network, .system]
        }

        let reloaded = MonitorPreferences(userDefaults: defaults)
        XCTAssertEqual(reloaded.configuration.panelSectionOrder, [.network, .system, .power, .disk])
        XCTAssertEqual(reloaded.configuration.visibleSections, [.network, .system])
    }

    func test_update_replacesConfigurationToTriggerPublish() {
        let suite = "MonitorPreferences.updatePublish"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)

        let preferences = MonitorPreferences(userDefaults: defaults)
        var publishedConfigs: [MonitorConfiguration] = []
        let cancellable = preferences.$configuration
            .dropFirst()
            .sink { publishedConfigs.append($0) }

        preferences.update { config in
            config.visibleSections = [.disk]
            config.panelSectionOrder = [.disk, .power, .system, .network]
            config.refreshInterval = 5
        }

        XCTAssertEqual(publishedConfigs.count, 1)
        XCTAssertEqual(publishedConfigs.first?.visibleSections, [.disk])
        XCTAssertEqual(publishedConfigs.first?.panelSectionOrder, [.disk, .power, .system, .network])
        XCTAssertEqual(preferences.configuration.visibleSections, [.disk])
        XCTAssertEqual(preferences.configuration.panelSectionOrder, [.disk, .power, .system, .network])

        // 持久化 sink 应已写入，重载后配置一致
        let reloaded = MonitorPreferences(userDefaults: defaults)
        XCTAssertEqual(reloaded.configuration.visibleSections, [.disk])
        XCTAssertEqual(reloaded.configuration.panelSectionOrder, [.disk, .power, .system, .network])
        XCTAssertEqual(reloaded.configuration.refreshInterval, 5)

        _ = cancellable
    }

    func test_enabledMetricsFollowOrder() {
        var config = MonitorConfiguration()
        config.menuBarMetricOrder = [.memory, .cpu, .gpu]
        config.enabledMenuBarMetrics = [.gpu, .cpu]
        let ordered = config.menuBarMetricOrder.filter { config.enabledMenuBarMetrics.contains($0) }
        XCTAssertEqual(ordered, [.cpu, .gpu])
    }

    func test_legacyJSONWithoutPanelSectionOrder_preservesOtherPrefs() throws {
        let suite = "MonitorPreferences.legacyMigration"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)

        // 模拟升级前无 panelSectionOrder 的已存 JSON
        let legacyJSON = """
        {
          "isEnabled": false,
          "refreshInterval": 5,
          "temperatureUnit": "fahrenheit",
          "visibleSections": ["disk", "network"],
          "visiblePanelMetrics": ["cpu", "memory"],
          "enabledMenuBarMetrics": [],
          "menuBarMetricOrder": ["cpu", "memory", "network", "disk", "power"],
          "menuBarPreset": "dense",
          "menuBarSpacing": "compact",
          "menuBarMemoryStyle": "percent",
          "combineTemperatures": true,
          "separateStatusItems": false,
          "hideMainIconWithMetrics": false,
          "networkUploadFirst": true,
          "alert": {
            "cpuEnabled": true,
            "cpuThreshold": 80,
            "cpuTemperatureEnabled": false,
            "cpuTemperatureThreshold": 90,
            "memoryEnabled": false,
            "diskEnabled": false,
            "diskFreeThreshold": 10,
            "batteryEnabled": false,
            "batteryThreshold": 15,
            "cooldownMinutes": 15
          }
        }
        """.data(using: .utf8)!
        // 模拟改名前用历史 key 写入的配置；MonitorPreferences 应回退读取并迁移到新 key。
        defaults.set(legacyJSON, forKey: "InputLock.monitorConfiguration")

        let preferences = MonitorPreferences(userDefaults: defaults)
        XCTAssertFalse(preferences.configuration.isEnabled)
        XCTAssertEqual(preferences.configuration.refreshInterval, 5)
        XCTAssertEqual(preferences.configuration.temperatureUnit, .fahrenheit)
        XCTAssertEqual(preferences.configuration.visibleSections, [.disk, .network])
        XCTAssertTrue(preferences.configuration.networkUploadFirst)
        // 存量 alert 键已随告警功能下线，解码时忽略且不影响其余偏好。
        XCTAssertEqual(preferences.configuration.panelSectionOrder, Array(MonitorSection.allCases))
        // 迁移：读取后应写入新 key、清除历史 key。
        XCTAssertNotNil(defaults.data(forKey: "OmniForge.monitorConfiguration"))
        XCTAssertNil(defaults.data(forKey: "InputLock.monitorConfiguration"))
    }

    /// 存量 JSON 含已下线菜单栏指标（磁盘/电源/日期）时按 rawValue 剔除，
    /// 不抛错、不丢其余偏好
    func test_legacyJSONWithRemovedMenuBarMetrics_dropsUnknownCasesAndKeepsRest() throws {
        let suite = "MonitorPreferences.removedMenuBarMetrics"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)

        let legacyJSON = """
        {
          "refreshInterval": 5,
          "temperatureUnit": "fahrenheit",
          "enabledMenuBarMetrics": ["cpu", "battery", "disk", "power", "date"],
          "menuBarMetricOrder": ["date", "cpu", "disk", "battery", "power", "fan"]
        }
        """.data(using: .utf8)!
        defaults.set(legacyJSON, forKey: "OmniForge.monitorConfiguration")

        let preferences = MonitorPreferences(userDefaults: defaults)
        XCTAssertEqual(
            preferences.configuration.enabledMenuBarMetrics,
            [.cpu, .battery],
            "已下线指标被剔除，保留仍存在的勾选"
        )
        XCTAssertEqual(
            preferences.configuration.menuBarMetricOrder,
            [.cpu, .battery],
            "排序中已下线指标被剔除，其余保持相对顺序"
        )
        XCTAssertEqual(preferences.configuration.refreshInterval, 5)
        XCTAssertEqual(preferences.configuration.temperatureUnit, .fahrenheit)
    }

    /// 存量 JSON 的分区/面板指标集合含已下线枚举值（风扇 "fan"/"fanSensor"）时
    /// 按 rawValue 剔除，不抛错、不丢其余偏好（直接解码 Set 会让整包回退默认）
    func test_legacyJSONWithRemovedFanSectionsAndMetrics_dropsUnknownCasesAndKeepsRest() throws {
        let suite = "MonitorPreferences.removedFanSections"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)

        let legacyJSON = """
        {
          "refreshInterval": 5,
          "temperatureUnit": "fahrenheit",
          "visibleSections": ["system", "network", "disk", "power", "fan"],
          "panelSectionOrder": ["system", "fan", "network", "disk", "power"],
          "visiblePanelMetrics": ["cpu", "gpu", "fan", "fanSensor", "memory", "network", "disk", "power"]
        }
        """.data(using: .utf8)!
        defaults.set(legacyJSON, forKey: "OmniForge.monitorConfiguration")

        let preferences = MonitorPreferences(userDefaults: defaults)
        XCTAssertEqual(
            preferences.configuration.visibleSections,
            [.system, .network, .disk, .power],
            "已下线分区被剔除，保留仍存在的分区"
        )
        XCTAssertEqual(
            preferences.configuration.panelSectionOrder,
            [.system, .network, .disk, .power],
            "分区顺序中已下线项被剔除，其余保持相对顺序"
        )
        XCTAssertEqual(
            preferences.configuration.visiblePanelMetrics,
            [.cpu, .gpu, .memory, .network, .disk, .power],
            "已下线面板指标被剔除，保留仍存在的指标"
        )
        XCTAssertEqual(preferences.configuration.refreshInterval, 5)
        XCTAssertEqual(preferences.configuration.temperatureUnit, .fahrenheit)
    }

    func test_savedMenuBarMetrics_persistsAndFiltersUnknownLegacyCases() {
        let suite = "MonitorPreferences.savedMenuBarMetrics.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let preferences = MonitorPreferences(userDefaults: defaults)
        preferences.update { config in
            config.savedMenuBarMetrics = [.cpu, .memory]
            config.enabledMenuBarMetrics = []
        }

        let reloaded = MonitorPreferences(userDefaults: defaults)
        XCTAssertEqual(reloaded.configuration.savedMenuBarMetrics, [.cpu, .memory])
        XCTAssertTrue(reloaded.configuration.enabledMenuBarMetrics.isEmpty)

        // 旧数据包含已下线枚举值时过滤而非解码失败。
        let legacyJSON = """
        {
          "enabledMenuBarMetrics": [],
          "savedMenuBarMetrics": ["gpu", "removedMetric"]
        }
        """.data(using: .utf8)!
        defaults.set(legacyJSON, forKey: "OmniForge.monitorConfiguration")

        let migrated = MonitorPreferences(userDefaults: defaults)
        XCTAssertEqual(migrated.configuration.savedMenuBarMetrics, [.gpu])
    }
}
