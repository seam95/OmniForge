import XCTest
@testable import OmniForge

final class SettingsSearchCatalogTests: XCTestCase {
    func test_emptyOrWhitespaceQuery_returnsEmpty() {
        XCTAssertTrue(SettingsSearchCatalog.search(query: "", isAvailable: { _ in true }, strings: .zhHans).isEmpty)
        XCTAssertTrue(SettingsSearchCatalog.search(query: "   ", isAvailable: { _ in true }, strings: .en).isEmpty)
    }

    func test_titleMatchRanksAheadOfKeywordMatch() {
        let matches = SettingsSearchCatalog.search(
            query: "翻译",
            isAvailable: { _ in true },
            strings: .zhHans
        )
        XCTAssertEqual(matches.first?.tab, .translation)
    }

    func test_englishKeywordMatchesChineseUIAndRoutesSubSection() {
        let menuBar = SettingsSearchCatalog.search(
            query: "menubar",
            isAvailable: { _ in true },
            strings: .zhHans
        )
        let performanceHit = menuBar.first { $0.tab == .performance }
        XCTAssertNotNil(performanceHit)
        XCTAssertEqual(performanceHit?.performanceSection, .menuBar)

        let deepseek = SettingsSearchCatalog.search(
            query: "deepseek",
            isAvailable: { _ in true },
            strings: .zhHans
        )
        let tokenHit = deepseek.first { $0.tab == .tokenUsage }
        XCTAssertNotNil(tokenHit)
        XCTAssertEqual(tokenHit?.tokenSection, .providers)

        let perms = SettingsSearchCatalog.search(
            query: "权限",
            isAvailable: { _ in true },
            strings: .zhHans
        )
        XCTAssertEqual(perms.first?.tab, .features)
        XCTAssertEqual(perms.first?.featureHubTab, .permissions)
    }

    func test_unavailableFeatureTabsAreFilteredOut() {
        let matches = SettingsSearchCatalog.search(
            query: "deepseek",
            isAvailable: { $0 == .promptOptimizer },
            strings: .zhHans
        )
        XCTAssertEqual(matches.map(\.tab), [.promptOptimizer])
    }

    func test_unmatchedQuery_returnsEmpty() {
        let matches = SettingsSearchCatalog.search(
            query: "xyznonexistenttoken123",
            isAvailable: { _ in true },
            strings: .en
        )
        XCTAssertTrue(matches.isEmpty)
    }
}
