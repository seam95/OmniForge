import XCTest
@testable import OmniForge

@MainActor
final class UpdateManagerTests: XCTestCase {

    /// 共享实例可访问，且 updater 已接线（非 nil、属主 bundle 为当前应用）。
    /// 测试进程不启动 updater：避免 Sparkle 在无有效 appcast 的测试宿主里检查更新并弹错误框。
    func test_shared_exposesUpdaterWithoutStartingInTests() {
        let manager = UpdateManager.shared

        XCTAssertNotNil(manager.updater)
        // 非沙盒、标准 UI 接入下，updater 面向主 bundle。
        XCTAssertEqual(manager.updater.hostBundle.bundleIdentifier, Bundle.main.bundleIdentifier)
        XCTAssertFalse(manager.canCheckForUpdates, "测试进程不启动 updater（不触发检查更新与错误弹窗）")
    }

    /// start() 幂等：测试进程下为 no-op，重复调用不崩溃、不抛错、不启动 updater。
    func test_start_isIdempotent() {
        let manager = UpdateManager.shared
        manager.start()
        manager.start()

        XCTAssertNotNil(manager.updater)
        XCTAssertFalse(manager.canCheckForUpdates, "重复 start 也不得在测试进程启动 updater")
    }

    func test_migrateLegacyAutoDownload_clearsLegacyKeyOnceAndRespectsSubsequentChoice() {
        let suite = "UpdateManagerTests_migrateLegacyAutoDownload"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        defaults.set(true, forKey: UpdateManager.sparkleAutomaticallyUpdateKey)

        UpdateManager.migrateLegacyAutoDownloadIfNeeded(in: defaults)

        XCTAssertNil(defaults.object(forKey: UpdateManager.sparkleAutomaticallyUpdateKey))
        XCTAssertTrue(defaults.bool(forKey: UserDefaultsKeys.updateAutoDownloadMigratedV1))

        defaults.set(true, forKey: UpdateManager.sparkleAutomaticallyUpdateKey)
        UpdateManager.migrateLegacyAutoDownloadIfNeeded(in: defaults)

        XCTAssertTrue(defaults.bool(forKey: UpdateManager.sparkleAutomaticallyUpdateKey))
    }

    func test_userDriverDelegate_supportsGentleRemindersAndTracksDeferredUpdate() {
        let delegate = UpdateUserDriverDelegate()
        var reportedVersions: [String?] = []
        var activateCount = 0

        delegate.onAvailableUpdateChanged = { version in
            reportedVersions.append(version)
        }
        delegate.onActivateForImmediateUpdate = {
            activateCount += 1
        }

        XCTAssertTrue(delegate.supportsGentleScheduledUpdateReminders)
        XCTAssertFalse(delegate.shouldHandleShowingScheduledUpdate(immediateFocus: false))
        XCTAssertTrue(delegate.shouldHandleShowingScheduledUpdate(immediateFocus: true))

        delegate.handleWillShowUpdate(
            handleShowingUpdate: false,
            displayVersion: "4.6.0",
            userInitiated: false
        )
        XCTAssertEqual(reportedVersions, ["4.6.0"])
        XCTAssertEqual(activateCount, 0)

        delegate.handleWillShowUpdate(
            handleShowingUpdate: true,
            displayVersion: "4.6.0",
            userInitiated: false
        )
        XCTAssertEqual(activateCount, 1)

        delegate.handleWillShowUpdate(
            handleShowingUpdate: true,
            displayVersion: "4.6.0",
            userInitiated: true
        )
        XCTAssertEqual(activateCount, 1)

        delegate.handleUserAttentionOrSessionEnd()
        XCTAssertEqual(reportedVersions, ["4.6.0", nil])
    }

    func test_infoPlist_configuresSparkleDefaultsWithoutSilentAutoInstall() {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let plistURL = repoRoot.appendingPathComponent("Resources/Info.plist")
        guard let plist = NSDictionary(contentsOf: plistURL) else {
            XCTFail("无法读取 \(plistURL.path)")
            return
        }

        XCTAssertEqual(plist["SUEnableAutomaticChecks"] as? Bool, true)
        XCTAssertEqual(plist["SUScheduledCheckInterval"] as? Int, 86400)
        XCTAssertEqual(plist["SUAutomaticallyUpdate"] as? Bool, false)

        let feedURL = plist["SUFeedURL"] as? String ?? ""
        XCTAssertFalse(feedURL.isEmpty)
        XCTAssertTrue(feedURL.hasSuffix("releases/latest/download/appcast.xml"))

        let publicKey = plist["SUPublicEDKey"] as? String ?? ""
        XCTAssertFalse(publicKey.isEmpty)
    }

    func test_availableUpdateVersion_trimsAndNormalizesBlankToNil() {
        let manager = UpdateManager.shared
        defer { manager.setAvailableUpdateVersionForTesting(nil) }

        manager.setAvailableUpdateVersionForTesting("  4.7.0 \n")
        XCTAssertEqual(manager.availableUpdateVersion, "4.7.0")

        manager.setAvailableUpdateVersionForTesting("   ")
        XCTAssertNil(manager.availableUpdateVersion)

        manager.setAvailableUpdateVersionForTesting("")
        XCTAssertNil(manager.availableUpdateVersion)
    }
}
