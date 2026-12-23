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
        var unique: [TabPanel] = []
        for tab in availableTabs where !unique.contains(tab) {
            unique.append(tab)
        }
        let resolved = unique.isEmpty ? TabPanel.allCases : unique
        self.availableTabs = resolved
        self.selectedTab = resolved[0]
    }

    func toggleTab() {
        selectNextTab()
    }

    func selectPreviousTab() {
        guard let index = availableTabs.firstIndex(where: { $0 == selectedTab }) else {
            selectedTab = availableTabs[0]
            return
        }
        guard availableTabs.count > 1 else { return }
        selectedTab = index > 0 ? availableTabs[index - 1] : availableTabs[availableTabs.count - 1]
    }

    func selectNextTab() {
        guard let index = availableTabs.firstIndex(where: { $0 == selectedTab }) else {
            selectedTab = availableTabs[0]
            return
        }
        guard availableTabs.count > 1 else { return }
        selectedTab = index < availableTabs.count - 1 ? availableTabs[index + 1] : availableTabs[0]
    }
}
