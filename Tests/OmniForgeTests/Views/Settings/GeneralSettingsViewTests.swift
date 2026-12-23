import XCTest
import SwiftUI
@testable import OmniForge

@MainActor
final class GeneralSettingsViewTests: XCTestCase {

    func test_softwareUpdateStrings_existInBothLanguages() {
        for s in [Strings.zhHans, Strings.en] {
            XCTAssertFalse(s.settingsSoftwareUpdateSection.isEmpty)
            XCTAssertTrue(s.settingsVersionFormat.contains("%@"))
            XCTAssertFalse(s.settingsSoftwareUpdateHint.isEmpty)
            XCTAssertFalse(s.settingsCheckForUpdates.isEmpty)
            XCTAssertTrue(s.settingsUpdateAvailableHintFormat.contains("%@"))
            XCTAssertFalse(s.settingsViewUpdate.isEmpty)
            XCTAssertTrue(s.updateAvailableBannerTitleFormat.contains("%@"))
            XCTAssertFalse(s.updateAvailableBannerAction.isEmpty)
        }
    }

    func test_updateAvailableBannerModel_hidesWhenNilOrBlankAndShowsVersion() {
        XCTAssertEqual(UpdateAvailableBannerModel.from(version: nil, strings: .zhHans), .hidden)
        XCTAssertEqual(UpdateAvailableBannerModel.from(version: "", strings: .zhHans), .hidden)
        XCTAssertEqual(UpdateAvailableBannerModel.from(version: "   ", strings: .zhHans), .hidden)

        let model = UpdateAvailableBannerModel.from(version: " 4.6.0 ", strings: .zhHans)
        XCTAssertTrue(model.isVisible)
        XCTAssertTrue(model.title.contains("4.6.0"))
        XCTAssertEqual(model.actionLabel, Strings.zhHans.updateAvailableBannerAction)
    }

    func test_generalSettingsView_triggersInjectedUpdateAction() {
        let appState = AppCompositionRoot.compose().appState
        var updateTriggered = false

        let view = GeneralSettingsView(state: appState) {
            updateTriggered = true
        }

        XCTAssertFalse(updateTriggered)
        view.onCheckForUpdates()
        XCTAssertTrue(updateTriggered)
    }

    func test_generalSettingsView_bodyCanBeInstantiated() {
        let appState = AppCompositionRoot.compose().appState
        let view = GeneralSettingsView(state: appState)

        // 验证 body 属性可正常计算（不崩溃、View 层次正常展开）
        _ = view.body
    }

    func test_generalSettingsView_defaultActionUsesInjectedUpdateManager() {
        let appState = AppCompositionRoot.compose().appState
        let view = GeneralSettingsView(state: appState, updateManager: .shared)
        // 测试进程下 checkForUpdates() 为安全 no-op，确认默认闭包无崩溃。
        view.onCheckForUpdates()
    }
}
