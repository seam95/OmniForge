import Foundation

protocol ClipboardStore {
    /// 最近一次存储层错误（nil = 健康）。失败必须可见可重试，
    /// 不得伪装为空库后继续静默丢弃写入（审查 R19，对齐 QuickPhraseStore）。
    var storageErrorMessage: String? { get }

    func loadEntries() -> [ClipboardEntry]
    @discardableResult
    func saveEntry(_ entry: ClipboardEntry) -> Bool
    func deleteEntries(ids: Set<UUID>)
    func loadFullContent(for entryID: UUID) -> ClipboardContent?
    func releaseMemory()
    /// 只更新条目的最近使用时间，不重写内容。
    ///
    /// 默认空实现仅供不关心置顶的测试替身使用；生产实现 `GRDBClipboardStore` 必须显式实现。
    func touchEntry(id: UUID, lastUsedAt: Date)
    /// 错误态重试加载：若底层连接尚未建立则重新建连，再加载历史条目。
    func retryLoading() -> [ClipboardEntry]
    /// 按关键字检索匹配的条目 ID（覆盖完整文本、链接、文件路径与预览）。
    /// 返回 nil 表示当前存储未提供全文检索，调用方回退内存匹配。
    func searchEntryIDs(matching query: String) -> Set<UUID>?
}

extension ClipboardStore {
    func touchEntry(id: UUID, lastUsedAt: Date) {}
    func retryLoading() -> [ClipboardEntry] { loadEntries() }
    func searchEntryIDs(matching query: String) -> Set<UUID>? { nil }
}
