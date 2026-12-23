import Foundation

/// 列表行单击/双击判定器（替代相互竞争的 SwiftUI 单击 + 双击手势）：
/// 保证单击 0 延迟选中、双击 100% 触发粘贴，且跨行快点或三击不会误触发。
struct RowTapClickDetector {
    enum Action: Equatable {
        case select
        case paste
        case ignore
    }

    private var lastSelectedID: UUID?
    private var lastSelectedTimestamp: TimeInterval?
    private var lastPastedID: UUID?
    private var lastPastedTimestamp: TimeInterval?

    mutating func registerTap(
        entryID: UUID,
        clickCount: Int,
        timestamp: TimeInterval,
        doubleClickInterval: TimeInterval
    ) -> Action {
        // 三击及以上（或刚粘贴后的极短同一连击尾音）直接忽略，防止重复触发粘贴。
        if clickCount >= 3 {
            return .ignore
        }
        if let pastedID = lastPastedID,
           let pastedTime = lastPastedTimestamp,
           pastedID == entryID,
           timestamp - pastedTime <= doubleClickInterval,
           clickCount > 1 {
            return .ignore
        }

        let isSameRowWithinInterval: Bool
        if let lastID = lastSelectedID,
           let lastTime = lastSelectedTimestamp,
           lastID == entryID,
           timestamp - lastTime <= doubleClickInterval {
            isSameRowWithinInterval = true
        } else {
            isSameRowWithinInterval = false
        }

        if clickCount == 2 || isSameRowWithinInterval {
            lastSelectedID = nil
            lastSelectedTimestamp = nil
            lastPastedID = entryID
            lastPastedTimestamp = timestamp
            return .paste
        }

        lastSelectedID = entryID
        lastSelectedTimestamp = timestamp
        lastPastedID = nil
        lastPastedTimestamp = nil
        return .select
    }

    mutating func reset() {
        lastSelectedID = nil
        lastSelectedTimestamp = nil
        lastPastedID = nil
        lastPastedTimestamp = nil
    }
}
