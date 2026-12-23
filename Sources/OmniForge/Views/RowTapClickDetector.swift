import AppKit
import Foundation

/// 列表行单击/双击判定器（替代相互竞争的 SwiftUI 单击 + 双击手势）：
/// 保证单击 0 延迟选中、双击 100% 触发粘贴，且跨行快点或三击不会误触发。
struct RowTapClickDetector {
    enum Action: Equatable {
        case select
        case paste
        case ignore
    }

    /// 安全提取点击次数：AppKit 中仅鼠标按键事件支持 `clickCount`，
    /// 对键盘/滚轮/移动事件访问会触发 `NSInternalInconsistencyException` 闪退。
    /// 返回 `nil` 表示本次应忽略（右键或 Control 点击交由上下文菜单处理）。
    static func safeClickCount(from event: NSEvent?) -> Int? {
        guard let event else { return 1 }
        if event.modifierFlags.contains(.control) {
            return nil
        }
        switch event.type {
        case .rightMouseDown, .rightMouseUp:
            return nil
        case .leftMouseDown, .leftMouseUp, .otherMouseDown, .otherMouseUp:
            return max(1, event.clickCount)
        default:
            return 1
        }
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

        if isSameRowWithinInterval || (clickCount == 2 && lastSelectedID == entryID) {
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
