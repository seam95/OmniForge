import XCTest
@testable import OmniForge

@MainActor
final class TabPanelStateTests: XCTestCase {
    func test_init_deduplicatesAndSelectsFirst() {
        let state = TabPanelState(availableTabs: [.quickPhrase, .quickPhrase, .clipboard])
        XCTAssertEqual(state.availableTabs, [.quickPhrase, .clipboard])
        XCTAssertEqual(state.selectedTab, .quickPhrase)
    }

    func test_singleAvailableTab_correctsInvalidSelection() {
        let state = TabPanelState(availableTabs: [.clipboard])
        state.selectedTab = .quickPhrase

        state.selectNextTab()
        XCTAssertEqual(state.selectedTab, .clipboard)

        state.selectedTab = .quickPhrase
        state.selectPreviousTab()
        XCTAssertEqual(state.selectedTab, .clipboard)
    }
}
