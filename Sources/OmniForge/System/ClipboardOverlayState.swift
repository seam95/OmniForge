import Combine
import Foundation

@MainActor
final class ClipboardOverlayState: ObservableObject {
    @Published var searchText: String = ""
    @Published var filter: ClipboardFilter = .all
    @Published var selectedEntryID: UUID?
    @Published var pasteTargetAppName: String?
    @Published private(set) var searchFocusToken: Int = 0
    @Published private(set) var sessionResetToken: Int = 0
    /// 键盘 ↑↓ 导航时递增；View 据此滚动到选中项（避免依赖 View 级 NSEvent monitor）。
    @Published private(set) var keyboardSelectionToken: Int = 0

    func resetForNewSession() {
        searchText = ""
        filter = .all
        selectedEntryID = nil
        sessionResetToken += 1
    }

    func moveSelection(in entries: [ClipboardEntry], direction: Int) {
        selectedEntryID = ClipboardSelectionNavigator.nextSelection(
            in: entries,
            currentID: selectedEntryID,
            direction: direction
        )
        keyboardSelectionToken += 1
    }

    func filteredEntries(from entries: [ClipboardEntry]) -> [ClipboardEntry] {
        filteredEntries(from: entries, matchingIDs: nil)
    }

    func filteredEntries(
        from entries: [ClipboardEntry],
        matchingIDs: Set<UUID>?
    ) -> [ClipboardEntry] {
        entries.filter { entry in
            filter.matches(entry.type)
        }.filter { entry in
            guard !searchText.isEmpty else { return true }
            if let matchingIDs {
                return matchingIDs.contains(entry.id)
                    || entry.preview.localizedCaseInsensitiveContains(searchText)
            }
            if entry.preview.localizedCaseInsensitiveContains(searchText) {
                return true
            }
            switch entry.content {
            case .text(let text?):
                return text.localizedCaseInsensitiveContains(searchText)
            case .url(let url):
                return url.absoluteString.localizedCaseInsensitiveContains(searchText)
            case .files(let urls):
                return urls.contains {
                    $0.lastPathComponent.localizedCaseInsensitiveContains(searchText)
                        || $0.path.localizedCaseInsensitiveContains(searchText)
                }
            default:
                return false
            }
        }
    }

    func updateSelectionIfNeeded(in entries: [ClipboardEntry]) {
        guard !entries.isEmpty else {
            selectedEntryID = nil
            return
        }

        if let selectedEntryID, entries.contains(where: { $0.id == selectedEntryID }) {
            return
        }

        selectedEntryID = entries.first?.id
    }

    func requestSearchFocus() {
        searchFocusToken += 1
    }

}
