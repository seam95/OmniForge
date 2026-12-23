import Combine
import Foundation
import SwiftUI

enum TabPanel: String, CaseIterable, Identifiable {
    case clipboard = "剪贴板历史"
    case quickPhrase = "快捷用语"

    var id: String { rawValue }
}

@MainActor
final class TabPanelState: ObservableObject {
    let availableTabs: [TabPanel]
    @Published var selectedTab: TabPanel

    init(availableTabs: [TabPanel] = TabPanel.allCases) {
        let resolved = availableTabs.isEmpty ? TabPanel.allCases : availableTabs
        self.availableTabs = resolved
        self.selectedTab = resolved[0]
    }

    func toggleTab() {
        selectNextTab()
    }

    func selectPreviousTab() {
        guard availableTabs.count > 1 else { return }
        guard let index = availableTabs.firstIndex(where: { $0 == selectedTab }) else {
            selectedTab = availableTabs[0]
            return
        }
        selectedTab = index > 0 ? availableTabs[index - 1] : availableTabs[availableTabs.count - 1]
    }

    func selectNextTab() {
        guard availableTabs.count > 1 else { return }
        guard let index = availableTabs.firstIndex(where: { $0 == selectedTab }) else {
            selectedTab = availableTabs[0]
            return
        }
        selectedTab = index < availableTabs.count - 1 ? availableTabs[index + 1] : availableTabs[0]
    }
}
