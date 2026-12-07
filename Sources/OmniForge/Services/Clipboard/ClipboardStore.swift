import Foundation

protocol ClipboardStore {
    /// 最近一次存储层错误（nil = 健康）。失败必须可见可重试，
    /// 不得伪装为空库后继续静默丢弃写入（审查 R19，对齐 QuickPhraseStore）。
    var storageErrorMessage: String? { get }

    func loadEntries() -> [ClipboardEntry]
    func saveEntry(_ entry: ClipboardEntry)
    func deleteEntries(ids: Set<UUID>)
    func loadFullContent(for entryID: UUID) -> ClipboardContent?
    func releaseMemory()
    /// 只更新条目的最近使用时间，不重写内容。
    ///
    /// 默认空实现仅供不关心置顶的测试替身使用；生产实现 `GRDBClipboardStore` 必须显式实现。
    func touchEntry(id: UUID, lastUsedAt: Date)
}

extension ClipboardStore {
    func touchEntry(id: UUID, lastUsedAt: Date) {}
}
