import XCTest
@testable import OmniForge

@MainActor
final class ClipboardHistoryManagerTests: XCTestCase {
    func test_defaultsPersistToUserDefaults() {
        let defaults = UserDefaults(suiteName: "ClipboardHistoryManagerTests")!
        defaults.removePersistentDomain(forName: "ClipboardHistoryManagerTests")

        let store = FakeClipboardStore(entries: [])
        let manager = ClipboardHistoryManager(store: store, userDefaults: defaults)

        XCTAssertEqual(manager.retentionDays, ClipboardHistoryLimits.defaultRetentionDays)
        XCTAssertEqual(manager.maxEntries, ClipboardHistoryLimits.defaultMaxEntries)

        manager.retentionDays = 3
        manager.maxEntries = 120

        let reloaded = ClipboardHistoryManager(store: store, userDefaults: defaults)
        XCTAssertEqual(reloaded.retentionDays, 3)
        XCTAssertEqual(reloaded.maxEntries, 120)
    }

    func test_limitsClampRetentionAndMaxEntries() {
        let defaults = UserDefaults(suiteName: "ClipboardHistoryManagerTests_limits")!
        defaults.removePersistentDomain(forName: "ClipboardHistoryManagerTests_limits")
        let manager = ClipboardHistoryManager(store: FakeClipboardStore(entries: []), userDefaults: defaults)

        manager.retentionDays = 0
        XCTAssertEqual(manager.retentionDays, ClipboardHistoryLimits.minRetentionDays)
        manager.retentionDays = 999
        XCTAssertEqual(manager.retentionDays, ClipboardHistoryLimits.maxRetentionDays)

        manager.maxEntries = 1
        XCTAssertEqual(manager.maxEntries, ClipboardHistoryLimits.minMaxEntries)
        manager.maxEntries = 10_000
        XCTAssertEqual(manager.maxEntries, ClipboardHistoryLimits.maxMaxEntries)
    }

    func test_limitConstantsMatchProductContract() {
        XCTAssertEqual(ClipboardHistoryLimits.maxRetentionDays, 30)
        XCTAssertEqual(ClipboardHistoryLimits.maxMaxEntries, 1500)
        XCTAssertEqual(ClipboardHistoryLimits.minMaxEntries, 50)
        XCTAssertEqual(ClipboardHistoryLimits.defaultMaxEntries, 250)
        XCTAssertEqual(ClipboardHistoryLimits.defaultRetentionDays, 7)
    }

    func test_addEntryDeduplicatesLatest() {
        let store = FakeClipboardStore(entries: [])
        let defaults = UserDefaults(suiteName: "ClipboardHistoryManagerTests_dedup")!
        defaults.removePersistentDomain(forName: "ClipboardHistoryManagerTests_dedup")
        let manager = ClipboardHistoryManager(store: store, userDefaults: defaults)

        let entry = ClipboardEntry(
            id: UUID(uuidString: "cccccccc-cccc-cccc-cccc-cccccccccccc")!,
            createdAt: Date(),
            type: .text,
            preview: "Same",
            sourceAppBundleID: nil,
            sourceAppName: nil,
            content: .text("Same")
        )

        manager.addEntry(entry)
        manager.addEntry(entry)

        XCTAssertEqual(manager.entries.count, 1)
    }

    func test_pruneRemovesExpiredAndLimitsCount() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let entries = [
            ClipboardEntry(id: UUID(), createdAt: now, type: .text, preview: "1", sourceAppBundleID: nil, sourceAppName: nil, content: .text("1")),
            ClipboardEntry(id: UUID(), createdAt: now.addingTimeInterval(-60 * 60 * 24 * 10), type: .text, preview: "old", sourceAppBundleID: nil, sourceAppName: nil, content: .text("old")),
            ClipboardEntry(id: UUID(), createdAt: now.addingTimeInterval(-60 * 60 * 24 * 2), type: .text, preview: "2", sourceAppBundleID: nil, sourceAppName: nil, content: .text("2")),
            ClipboardEntry(id: UUID(), createdAt: now.addingTimeInterval(-60 * 60 * 24 * 1), type: .text, preview: "3", sourceAppBundleID: nil, sourceAppName: nil, content: .text("3"))
        ]

        let pruned = ClipboardHistoryManager.pruneEntries(
            entries,
            retentionDays: 7,
            maxEntries: 2,
            now: now
        )

        XCTAssertEqual(pruned.count, 2)
        XCTAssertTrue(pruned.allSatisfy { $0.createdAt >= now.addingTimeInterval(-60 * 60 * 24 * 7) })
    }

    func test_makeDefaultStoreUsesGRDBClipboardStore() {
        let store = ClipboardHistoryManager.makeDefaultStore()

        XCTAssertTrue(store is GRDBClipboardStore)
    }

    func test_duplicateLightweightTextSavesIncomingFullContent() {
        let original = makeTextEntry(id: UUID(), text: "same")
        let store = FakeClipboardStore(entries: [original.lightweight()])
        let defaults = UserDefaults(suiteName: "ClipboardHistoryManagerTests_duplicateText")!
        defaults.removePersistentDomain(forName: "ClipboardHistoryManagerTests_duplicateText")
        let manager = ClipboardHistoryManager(store: store, userDefaults: defaults)

        manager.addEntry(makeTextEntry(id: UUID(), text: "other"))
        manager.addEntry(makeTextEntry(id: UUID(), text: "same"))

        XCTAssertEqual(store.savedEntries.last?.content, .text("same"))
        XCTAssertEqual(manager.entries.first?.content, .text(nil))
    }

    func test_releaseMemory_forwardsToStore() {
        let store = FakeClipboardStore(entries: [])
        let defaults = UserDefaults(suiteName: "ClipboardHistoryManagerTests_releaseMemory")!
        defaults.removePersistentDomain(forName: "ClipboardHistoryManagerTests_releaseMemory")
        let manager = ClipboardHistoryManager(store: store, userDefaults: defaults)

        manager.releaseMemory()

        XCTAssertEqual(store.releaseMemoryCallCount, 1)
    }

    // MARK: - 采集分类顺序（图片数据优先于文件 URL）

    func test_capture_prefersImageWhenBothImageDataAndFileURLPresent() {
        let pasteboard = FakeHistoryPasteboardClient()
        let manager = ClipboardHistoryManager(
            store: FakeClipboardStore(entries: []),
            userDefaults: UserDefaults(suiteName: "ClipboardHistoryManagerTests_imgfirst")!,
            pasteboard: pasteboard
        )
        pasteboard.imageData = Self.tinyPNG()
        pasteboard.fileURLs = [URL(fileURLWithPath: "/tmp/shot.png")]

        pasteboard.changeCountValue += 1
        manager.pollPasteboard()

        XCTAssertEqual(manager.entries.count, 1)
        XCTAssertEqual(manager.entries.first?.type, .image, "PNG 数据 + 文件 URL 双写应按图片归档")
        XCTAssertNotNil(manager.entries.first?.thumbnailData, "图片条目必须有缩略图")
        guard case .image = manager.entries.first?.content else {
            return XCTFail("content 应为 .image")
        }
    }

    func test_capture_fileEntryWhenOnlyFileURL() {
        let pasteboard = FakeHistoryPasteboardClient()
        let manager = ClipboardHistoryManager(
            store: FakeClipboardStore(entries: []),
            userDefaults: UserDefaults(suiteName: "ClipboardHistoryManagerTests_fileonly")!,
            pasteboard: pasteboard
        )
        pasteboard.fileURLs = [URL(fileURLWithPath: "/tmp/doc.pdf")]

        pasteboard.changeCountValue += 1
        manager.pollPasteboard()

        XCTAssertEqual(manager.entries.count, 1)
        XCTAssertEqual(manager.entries.first?.type, .file, "纯文件复制仍按文件归档")
    }

    func test_capture_rejectsUndecodableImageStub() {
        let pasteboard = FakeHistoryPasteboardClient()
        let manager = ClipboardHistoryManager(
            store: FakeClipboardStore(entries: []),
            userDefaults: UserDefaults(suiteName: "ClipboardHistoryManagerTests_stub")!,
            pasteboard: pasteboard
        )
        // 微信式占位符：.png 槽位只放 4 字节魔数（真实读取层会过滤掉；
        // 此处直接经假件注入，验证采集层的第二道防线）。
        pasteboard.imageData = Data([0x89, 0x50, 0x4E, 0x47])

        pasteboard.changeCountValue += 1
        manager.pollPasteboard()

        XCTAssertTrue(manager.entries.isEmpty, "不可解码的图片数据不得入库（否则永远无法预览）")
    }

    /// 8×8 合法 PNG（远大于 32 字节阈值）。
    static func tinyPNG() -> Data {
        tinyPNG(edge: 8)
    }

    /// 指定边长的合法纯色 PNG：不同边长得到字节不同的图片，用于模拟「写回后重新编码」。
    static func tinyPNG(edge: Int) -> Data {
        let image = NSImage(size: NSSize(width: edge, height: edge))
        image.lockFocus()
        NSColor.systemBlue.setFill()
        NSRect(x: 0, y: 0, width: edge, height: edge).fill()
        image.unlockFocus()
        guard let tiff = image.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff),
              let png = rep.representation(using: .png, properties: [:]) else {
            fatalError("tinyPNG fixture failed")
        }
        return png
    }

    // MARK: - 采集暂停窗口（⌘C 兜底取词的零污染保障）

    func test_suspendCapture_skipsChangesAndResumeDiscardsThem() {
        let pasteboard = FakeHistoryPasteboardClient()
        let manager = ClipboardHistoryManager(
            store: FakeClipboardStore(entries: []),
            userDefaults: UserDefaults(suiteName: "ClipboardHistoryManagerTests_suspend")!,
            pasteboard: pasteboard
        )

        // 暂停窗口内：临时写入（模拟 ⌘C 的选中内容 + 恢复原内容）一律不采集。
        manager.suspendCapture()
        pasteboard.changeCountValue += 1
        pasteboard.text = "模拟 ⌘C 的临时内容"
        manager.pollPasteboard()
        XCTAssertTrue(manager.entries.isEmpty, "暂停期间不采集")

        pasteboard.changeCountValue += 1
        pasteboard.text = "恢复的原内容"
        manager.resumeCapture()
        // 基线在后台队列对齐：完成前的新一轮轮询必须直接跳过，不得以旧基线把恢复的内容采回来。
        XCTAssertTrue(manager.isPasteboardBaselineSyncing, "resume 后基线尚在后台对齐")
        manager.pollPasteboard()
        XCTAssertTrue(manager.entries.isEmpty, "基线对齐完成前不采集")
        XCTAssertEqual(pasteboard.contentReadCount, 0, "对齐完成前不得读取任何内容")

        waitUntilBaselineSynced(manager)
        manager.pollPasteboard()
        XCTAssertTrue(manager.entries.isEmpty, "resume 拉平基线，暂停期间变化整体丢弃")

        // 恢复后：新变化正常采集。
        pasteboard.changeCountValue += 1
        pasteboard.text = "用户真实复制"
        manager.pollPasteboard()
        XCTAssertEqual(manager.entries.count, 1)
        XCTAssertEqual(manager.entries.first?.preview, "用户真实复制")
    }

    func test_suspendCapture_isReentrant() {
        let pasteboard = FakeHistoryPasteboardClient()
        let manager = ClipboardHistoryManager(
            store: FakeClipboardStore(entries: []),
            userDefaults: UserDefaults(suiteName: "ClipboardHistoryManagerTests_suspend2")!,
            pasteboard: pasteboard
        )

        manager.suspendCapture()
        manager.suspendCapture()
        manager.resumeCapture()
        XCTAssertFalse(manager.isPasteboardBaselineSyncing, "嵌套计数未归零时不重新对齐基线")
        pasteboard.changeCountValue += 1
        pasteboard.text = "仍处于暂停"
        manager.pollPasteboard()
        XCTAssertTrue(manager.entries.isEmpty, "嵌套计数未归零时保持暂停")

        manager.resumeCapture()
        // 窗口关闭后才发生的复制才会被采集：先等基线对齐，再模拟新复制。
        waitUntilBaselineSynced(manager)
        pasteboard.changeCountValue += 1
        pasteboard.text = "归零后恢复采集"
        manager.pollPasteboard()
        XCTAssertEqual(manager.entries.count, 1)
    }

    // MARK: - 本应用自己写入剪贴板（从历史 / 快捷短语粘贴）

    /// 回归：从历史粘贴图片后列表多出一条重复。写回后系统剪贴板里是重新编码的字节，
    /// 摘要与原条目不同，去重兜底接不住；必须从源头识别「这是本应用自己写的」。
    /// 关键时序：「暂停 → 写入 → 恢复」必须成对包住写入本身，而不是写完之后再暂停——
    /// 写入链路内部会先关面板，关面板可能跑 runloop 让在途采集回流。
    func test_selfInitiatedWrite_suspendsDuringWriteAndDiscardsIt() {
        let pasteboard = FakeHistoryPasteboardClient()
        pasteboard.declaredTypesValue = [.png]
        pasteboard.imageData = Self.tinyPNG(edge: 8)
        pasteboard.changeCountValue = 1
        let manager = ClipboardHistoryManager(
            store: FakeClipboardStore(entries: []),
            userDefaults: UserDefaults(suiteName: "ClipboardHistoryManagerTests_selfwrite")!,
            pasteboard: pasteboard
        )

        manager.pollPasteboard()
        XCTAssertEqual(manager.entries.count, 1, "用户复制进入历史")

        // 粘贴把同一张图写回剪贴板：像素一致，文件字节不同。
        pasteboard.imageData = Self.tinyPNG(edge: 9)
        var suspendedDuringWrite: Bool?
        manager.performSelfInitiatedPasteboardWrite {
            suspendedDuringWrite = manager.isCaptureSuspended
            pasteboard.changeCountValue = 2
        }

        XCTAssertEqual(suspendedDuringWrite, true, "写入期间必须处于暂停状态")
        XCTAssertTrue(manager.isPasteboardBaselineSyncing, "写入后基线在后台对齐")

        waitUntilBaselineSynced(manager)
        manager.pollPasteboard()

        XCTAssertEqual(manager.entries.count, 1, "本应用自己写回的内容不得进入历史")
        XCTAssertEqual(pasteboard.imageReadCount, 1, "跳过后不得再读取内容")
    }

    /// 回归：基线对齐完成前，新一轮后台轮询不得以旧基线启动并把写入内容采回。
    func test_selfInitiatedWrite_skipsPollsUntilBaselineRealigned() {
        let pasteboard = FakeHistoryPasteboardClient()
        pasteboard.declaredTypesValue = [.string]
        pasteboard.text = "用户复制的内容"
        pasteboard.changeCountValue = 1
        let manager = ClipboardHistoryManager(
            store: FakeClipboardStore(entries: []),
            userDefaults: UserDefaults(suiteName: "ClipboardHistoryManagerTests_selfwrite_bg")!,
            pasteboard: pasteboard
        )
        manager.startMonitoring()

        let initialDone = expectation(description: "initial poll finished")
        manager.scheduleBackgroundPoll {
            initialDone.fulfill()
        }
        wait(for: [initialDone], timeout: 2.0)
        XCTAssertEqual(manager.entries.count, 1)

        // 卡住 changeCount 读取，把「基线对齐中」的窗口撑开。
        let readStarted = expectation(description: "baseline read started")
        let releaseRead = DispatchSemaphore(value: 0)
        pasteboard.onReadChangeCount = {
            readStarted.fulfill()
            _ = releaseRead.wait(timeout: .now() + 5)   // 断言失败提前退出时不阻塞采集队列
        }
        pasteboard.text = "粘贴出去的内容"
        manager.performSelfInitiatedPasteboardWrite {
            pasteboard.changeCountValue = 2
        }
        XCTAssertTrue(manager.isPasteboardBaselineSyncing)
        wait(for: [readStarted], timeout: 2.0)

        let skippedDone = expectation(description: "poll during realign finished")
        manager.scheduleBackgroundPoll {
            skippedDone.fulfill()
        }
        wait(for: [skippedDone], timeout: 1.0)
        XCTAssertEqual(pasteboard.textReadCount, 1, "对齐完成前的轮询必须直接跳过，不得读取内容")

        releaseRead.signal()
        waitUntilBaselineSynced(manager)

        let afterDone = expectation(description: "poll after realign finished")
        manager.scheduleBackgroundPoll {
            afterDone.fulfill()
        }
        wait(for: [afterDone], timeout: 2.0)
        XCTAssertEqual(pasteboard.textReadCount, 1, "对齐后基线已拉平，同一变化不得补采集")
        XCTAssertEqual(manager.entries.count, 1)
        XCTAssertEqual(manager.entries.first?.preview, "用户复制的内容")
    }

    // MARK: - 最近使用置顶

    /// 回归：基线对齐卡住（采集队列被慢读取占住）后重新开始监控，不得带着旧的「对齐中」状态停摆。
    func test_startMonitoring_clearsStaleBaselineSync() {
        let pasteboard = FakeHistoryPasteboardClient()
        pasteboard.declaredTypesValue = [.string]
        pasteboard.text = "用户复制"
        pasteboard.changeCountValue = 1
        let manager = ClipboardHistoryManager(
            store: FakeClipboardStore(entries: []),
            userDefaults: UserDefaults(suiteName: "ClipboardHistoryManagerTests_staleSync")!,
            pasteboard: pasteboard
        )
        manager.startMonitoring()

        // 卡住基线读取，把「对齐中」撑开。
        let readStarted = expectation(description: "baseline read started")
        let releaseRead = DispatchSemaphore(value: 0)
        pasteboard.onReadChangeCount = {
            readStarted.fulfill()
            _ = releaseRead.wait(timeout: .now() + 5)
        }
        manager.performSelfInitiatedPasteboardWrite {}
        wait(for: [readStarted], timeout: 2.0)
        XCTAssertTrue(manager.isPasteboardBaselineSyncing)

        manager.stopMonitoring()
        manager.startMonitoring()
        defer {
            releaseRead.signal()
            manager.stopMonitoring()
        }

        XCTAssertFalse(manager.isPasteboardBaselineSyncing, "重新开始监控不带着旧的对齐状态")
        // 采集不应再因残留状态停摆。
        pasteboard.changeCountValue += 1
        pasteboard.text = "新复制"
        manager.pollPasteboard()
        XCTAssertEqual(manager.entries.map(\.preview), ["新复制"])
    }

    func test_markEntryUsed_movesEntryToTopAndKeepsCopiedAtAndSource() {
        let now = Date()
        let copiedAt = now.addingTimeInterval(-3 * 24 * 60 * 60)
        let usedAt = now
        let used = ClipboardEntry(
            id: UUID(uuidString: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa")!,
            createdAt: copiedAt,
            type: .image,
            preview: "Image",
            sourceAppBundleID: "com.tencent.xinWeChat",
            sourceAppName: "微信",
            content: .image(nil)
        )
        let newer = ClipboardEntry(
            id: UUID(),
            createdAt: now.addingTimeInterval(-60),
            type: .text,
            preview: "更新的条目",
            sourceAppBundleID: nil,
            sourceAppName: nil,
            content: .text("更新的条目")
        )
        let store = FakeClipboardStore(entries: [newer, used])
        let manager = ClipboardHistoryManager(
            store: store,
            userDefaults: UserDefaults(suiteName: "ClipboardHistoryManagerTests_markused")!
        )

        manager.markEntryUsed(used.id, at: usedAt)

        XCTAssertEqual(manager.entries.first?.id, used.id, "用过的条目置顶")
        XCTAssertEqual(manager.entries.first?.createdAt, copiedAt, "复制时间保持原值")
        XCTAssertEqual(manager.entries.first?.sourceAppName, "微信", "来源应用保持原值")
        XCTAssertEqual(manager.entries.first?.lastUsedAt, usedAt)
        XCTAssertEqual(manager.entries.first?.lightweight().lastUsedAt, usedAt, "轻量副本须保留最近使用时间")
        XCTAssertEqual(store.touchedEntryIDs, [used.id], "置顶只更新最近使用时间")
        XCTAssertEqual(store.savedEntries.count, 0, "置顶不得整行重写：轻量条目的内容为空，会清掉图片本体")

        manager.addEntry(ClipboardEntry(
            id: UUID(),
            createdAt: usedAt.addingTimeInterval(60),
            type: .text,
            preview: "更晚复制",
            sourceAppBundleID: nil,
            sourceAppName: nil,
            content: .text("更晚复制")
        ))
        XCTAssertEqual(manager.entries.map(\.preview), ["更晚复制", "Image", "更新的条目"])
    }

    func test_addEntry_duplicateKeepsExistingLastUsedAt() {
        let copiedAt = Date().addingTimeInterval(-3 * 24 * 60 * 60)
        let usedAt = copiedAt.addingTimeInterval(60)
        let original = ClipboardEntry(
            id: UUID(),
            createdAt: copiedAt,
            type: .text,
            preview: "same",
            sourceAppBundleID: nil,
            sourceAppName: nil,
            content: .text("same"),
            lastUsedAt: usedAt
        )
        // 前面还有一条更新的内容：重复内容不在首位，才会走到「移到首位」分支。
        let newer = ClipboardEntry(
            id: UUID(),
            createdAt: Date().addingTimeInterval(-60),
            type: .text,
            preview: "other",
            sourceAppBundleID: nil,
            sourceAppName: nil,
            content: .text("other")
        )
        let manager = ClipboardHistoryManager(
            store: FakeClipboardStore(entries: [newer, original]),
            userDefaults: UserDefaults(suiteName: "ClipboardHistoryManagerTests_dedup_used")!
        )

        // 用户再次复制相同内容：既有行为是刷新复制时间，最近使用时间沿用。
        manager.addEntry(makeTextEntry(id: UUID(), text: "same"))

        XCTAssertEqual(manager.entries.count, 2, "去重命中，不新增")
        XCTAssertEqual(manager.entries.first?.id, original.id, "重复内容移到首位")
        XCTAssertNotEqual(manager.entries.first?.createdAt, copiedAt)
        XCTAssertEqual(manager.entries.first?.lastUsedAt, usedAt)
    }

    func test_pruneEntries_keepsRecentlyUsedBeyondRetention() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let day: TimeInterval = 24 * 60 * 60
        let expiredButUsed = ClipboardEntry(
            id: UUID(), createdAt: now.addingTimeInterval(-10 * day), type: .text, preview: "used",
            sourceAppBundleID: nil, sourceAppName: nil, content: .text("used"), lastUsedAt: now.addingTimeInterval(-day)
        )
        let expired = ClipboardEntry(
            id: UUID(), createdAt: now.addingTimeInterval(-10 * day), type: .text, preview: "expired",
            sourceAppBundleID: nil, sourceAppName: nil, content: .text("expired")
        )
        let fresh = ClipboardEntry(
            id: UUID(), createdAt: now.addingTimeInterval(-3600), type: .text, preview: "fresh",
            sourceAppBundleID: nil, sourceAppName: nil, content: .text("fresh")
        )

        let pruned = ClipboardHistoryManager.pruneEntries(
            [expired, expiredButUsed, fresh],
            retentionDays: 7,
            maxEntries: 50,
            now: now
        )

        XCTAssertEqual(pruned.map(\.id), [fresh.id, expiredButUsed.id], "过期裁剪与排序都以最近活动时间为准")
    }

    // MARK: - 敏感内容跳过（密码管理器 concealed 标记）

    func test_poll_skipsConcealedContent_andAdvancesChangeCount() {
        let pasteboard = FakeHistoryPasteboardClient()
        let defaults = UserDefaults(suiteName: "ClipboardHistoryManagerTests_concealed")!
        defaults.removePersistentDomain(forName: "ClipboardHistoryManagerTests_concealed")
        let manager = ClipboardHistoryManager(
            store: FakeClipboardStore(entries: []),
            userDefaults: defaults,
            pasteboard: pasteboard
        )

        // 模拟密码管理器复制密码：明文与 concealed 标记同时存在于剪贴板。
        pasteboard.isConcealed = true
        pasteboard.text = "s3cret-password"
        pasteboard.changeCountValue += 1
        manager.pollPasteboard()

        XCTAssertTrue(manager.entries.isEmpty, "concealed 标记的内容不得进入历史")
        XCTAssertEqual(pasteboard.contentReadCount, 0, "concealed 检查必须发生在读取任何剪贴板内容之前")

        // lastChangeCount 应已推进：即使密码管理器随后清除 concealed 标记，
        // 同一 changeCount 对应的这轮内容也不得在后续 poll 中被补采集。
        pasteboard.isConcealed = false
        manager.pollPasteboard()
        XCTAssertTrue(manager.entries.isEmpty, "已跳过的变更不得重复判定")

        // 标记清除后的新一轮变更恢复正常采集。
        pasteboard.changeCountValue += 1
        pasteboard.text = "正常复制"
        manager.pollPasteboard()
        XCTAssertEqual(manager.entries.count, 1)
        XCTAssertEqual(manager.entries.first?.preview, "正常复制")
    }

    // MARK: - 文本 URL 分类（scheme 白名单）

    /// 表驱动：含冒号的普通文本不得因 Foundation 的宽容解析被误判为 URL
    /// （否则粘贴回会变成 "Re:%20Meeting%20tomorrow" 这类被百分号编码的乱码）。
    func test_capture_classifiesTextBySchemeWhitelist() {
        let cases: [(text: String, expected: ClipboardContentType, note: String)] = [
            ("Re: Meeting tomorrow", .text, "含冒号的普通文本不得判为 URL"),
            ("TODO: fix", .text, "含冒号的普通文本不得判为 URL"),
            ("https://a.b/c", .url, "白名单 https 且有 host"),
            ("mailto:a@b.c", .url, "白名单 mailto 直接收"),
            ("file:///tmp/x", .url, "白名单 file 直接收"),
            ("myapp://x", .text, "非白名单 scheme 归文本原样保存"),
            ("http://", .text, "http 无 host 归文本原样保存"),
        ]

        for testCase in cases {
            let pasteboard = FakeHistoryPasteboardClient()
            let defaults = UserDefaults(suiteName: "ClipboardHistoryManagerTests_urlclass")!
            defaults.removePersistentDomain(forName: "ClipboardHistoryManagerTests_urlclass")
            let store = FakeClipboardStore(entries: [])
            let manager = ClipboardHistoryManager(
                store: store,
                userDefaults: defaults,
                pasteboard: pasteboard
            )

            pasteboard.text = testCase.text
            pasteboard.changeCountValue += 1
            manager.pollPasteboard()

            XCTAssertEqual(manager.entries.count, 1, "「\(testCase.text)」应被采集：\(testCase.note)")
            XCTAssertEqual(manager.entries.first?.type, testCase.expected, "「\(testCase.text)」\(testCase.note)")

            // 入库内容验证：.text 必须原样保存（不被百分号编码），.url 保持解析结果。
            let saved = store.savedEntries.last?.content
            switch testCase.expected {
            case .text:
                XCTAssertEqual(saved, .text(testCase.text), "「\(testCase.text)」必须原样保存为文本")
            case .url:
                guard case .url = saved else {
                    return XCTFail("「\(testCase.text)」应保存为 URL")
                }
            default:
                break
            }
        }
    }

    // MARK: - public.url 槽位分类（scheme 白名单 + 原文回退）

    /// 表驱动：public.url 槽位同样要过 scheme 白名单。
    /// 坑：源应用（如 Otty）会把「单词+冒号」的普通文本塞进 public.url 槽位，
    /// 若不校验就按 URL 归档，URL(string:) 的自动百分号编码会把原文毁掉
    /// （"INFO: …" → "INFO:%20…"），且原文不再落库、粘贴回也是编码串。
    func test_capture_classifiesURLSlotBySchemeWhitelist() {
        let cases: [(urlString: String, expected: ClipboardContentType, note: String)] = [
            ("INFO:     127.0.0.1:50280 - \"GET /utils/model_info\" 404 Not Found", .text, "Otty 案例：日志文本塞进 URL 槽位必须按纯文本归档"),
            ("Re: Meeting tomorrow", .text, "含冒号的普通文本塞进 URL 槽位按纯文本归档"),
            ("myapp://x", .text, "非白名单 scheme 塞进 URL 槽位按纯文本归档"),
            ("http://", .text, "http 无 host 塞进 URL 槽位按纯文本归档"),
            ("https://a.b/c", .url, "白名单 https 且有 host 按 URL 归档"),
            ("mailto:a@b.c", .url, "白名单 mailto 按 URL 归档"),
        ]

        for testCase in cases {
            let pasteboard = FakeHistoryPasteboardClient()
            let defaults = UserDefaults(suiteName: "ClipboardHistoryManagerTests_urlslot")!
            defaults.removePersistentDomain(forName: "ClipboardHistoryManagerTests_urlslot")
            let store = FakeClipboardStore(entries: [])
            let manager = ClipboardHistoryManager(
                store: store,
                userDefaults: defaults,
                pasteboard: pasteboard
            )

            pasteboard.urlString = testCase.urlString
            pasteboard.changeCountValue += 1
            manager.pollPasteboard()

            XCTAssertEqual(manager.entries.count, 1, "「\(testCase.urlString)」应被采集：\(testCase.note)")
            XCTAssertEqual(manager.entries.first?.type, testCase.expected, "「\(testCase.urlString)」\(testCase.note)")

            // 入库内容验证：.text 必须原样保存（不被百分号编码），preview 保留原文。
            let saved = store.savedEntries.last?.content
            switch testCase.expected {
            case .text:
                XCTAssertEqual(saved, .text(testCase.urlString), "「\(testCase.urlString)」必须原样保存为文本，不得被百分号编码")
                XCTAssertEqual(manager.entries.first?.preview, testCase.urlString, "preview 应为槽位原始串")
            case .url:
                guard case .url = saved else {
                    return XCTFail("「\(testCase.urlString)」应保存为 URL")
                }
                XCTAssertEqual(manager.entries.first?.preview, testCase.urlString, "URL 条目 preview 也应用槽位原始串")
            default:
                break
            }
        }
    }

    /// 兜底：剪贴板只有 public.url 槽位且内容非标准 URL（无纯文本槽位可回退）时，
    /// 用槽位原始串按纯文本归档，不丢内容。
    func test_capture_fallsBackToTextWhenOnlyNonWhitelistedURLSlot() {
        let pasteboard = FakeHistoryPasteboardClient()
        let store = FakeClipboardStore(entries: [])
        let manager = ClipboardHistoryManager(
            store: store,
            userDefaults: UserDefaults(suiteName: "ClipboardHistoryManagerTests_urlslot2")!,
            pasteboard: pasteboard
        )
        pasteboard.urlString = "INFO: only url slot, no text slot"

        pasteboard.changeCountValue += 1
        manager.pollPasteboard()

        XCTAssertEqual(manager.entries.count, 1)
        XCTAssertEqual(manager.entries.first?.type, .text, "无纯文本槽位时应用 URL 槽位原始串兜底")
        // 内存条目是 lightweight 版（content 清空），完整内容看 DB 保存值。
        XCTAssertEqual(store.savedEntries.last?.content, .text("INFO: only url slot, no text slot"))
    }

    // MARK: - 类型预检剪枝与去重读

    func test_capture_prunesUnrelatedTypes_whenDeclaredTypesProvided() {
        let pasteboard = FakeHistoryPasteboardClient()
        pasteboard.declaredTypesValue = [.string]
        pasteboard.text = "纯文本"
        let manager = ClipboardHistoryManager(
            store: FakeClipboardStore(entries: []),
            userDefaults: UserDefaults(suiteName: "ClipboardHistoryManagerTests_pruneTypes")!,
            pasteboard: pasteboard
        )

        pasteboard.changeCountValue += 1
        manager.pollPasteboard()

        XCTAssertEqual(manager.entries.count, 1)
        XCTAssertEqual(pasteboard.imageReadCount, 0, "未声明图片类型时不得读取图片")
        XCTAssertEqual(pasteboard.fileURLReadCount, 0, "未声明文件类型时不得读取文件 URL")
        XCTAssertEqual(pasteboard.urlStringReadCount, 0, "未声明 URL 类型时不得读取 URL 槽位")
        XCTAssertEqual(pasteboard.textReadCount, 1, "只读取声明过的纯文本槽位")
        XCTAssertEqual(pasteboard.rtfReadCount, 0, "未声明 RTF 类型时不得读取 RTF")
    }

    func test_capture_readsURLSlotOnlyOnce_whenNonWhitelistedURLFallback() {
        let pasteboard = FakeHistoryPasteboardClient()
        pasteboard.declaredTypesValue = [.URL]
        pasteboard.urlString = "INFO: single read fallback"
        let store = FakeClipboardStore(entries: [])
        let manager = ClipboardHistoryManager(
            store: store,
            userDefaults: UserDefaults(suiteName: "ClipboardHistoryManagerTests_urlOnce")!,
            pasteboard: pasteboard
        )

        pasteboard.changeCountValue += 1
        manager.pollPasteboard()

        XCTAssertEqual(manager.entries.count, 1)
        XCTAssertEqual(manager.entries.first?.type, .text)
        XCTAssertEqual(store.savedEntries.last?.content, .text("INFO: single read fallback"))
        XCTAssertEqual(pasteboard.urlStringReadCount, 1, "兜底分支应复用缓存，不得二次读取 public.url")
    }

    func test_poll_skipsTransientAndAutoGeneratedTypes_withoutReadingContent() {
        for marker in ["org.nspasteboard.TransientType", "org.nspasteboard.AutoGeneratedType"] {
            let pasteboard = FakeHistoryPasteboardClient()
            pasteboard.declaredTypesValue = [.string, NSPasteboard.PasteboardType(marker)]
            pasteboard.text = "临时内容"
            let manager = ClipboardHistoryManager(
                store: FakeClipboardStore(entries: []),
                userDefaults: UserDefaults(suiteName: "ClipboardHistoryManagerTests_marker")!,
                pasteboard: pasteboard
            )

            pasteboard.changeCountValue += 1
            manager.pollPasteboard()

            XCTAssertTrue(manager.entries.isEmpty, "\(marker) 不得进入历史")
            XCTAssertEqual(pasteboard.contentReadCount, 0, "\(marker) 检查必须先于任何内容读取")

            // 移除标记但 changeCount 未变时，不得补采集。
            pasteboard.declaredTypesValue = [.string]
            manager.pollPasteboard()
            XCTAssertTrue(manager.entries.isEmpty, "已推进 changeCount，同轮变更不得补采集")
        }
    }

    // MARK: - 后台异步采集（防堆积、非阻塞、代际丢弃）

    func test_backgroundPoll_skipsWhenInFlight_andRunsOffMainThread() {
        let pasteboard = FakeHistoryPasteboardClient()
        pasteboard.declaredTypesValue = [.string]
        pasteboard.text = "后台采集结果"
        pasteboard.changeCountValue = 1

        let readStarted = expectation(description: "background read started")
        let releaseRead = DispatchSemaphore(value: 0)
        var readOnMainThread: Bool?
        pasteboard.onReadText = {
            readOnMainThread = Thread.isMainThread
            readStarted.fulfill()
            releaseRead.wait()
        }

        let store = FakeClipboardStore(entries: [])
        let manager = ClipboardHistoryManager(
            store: store,
            userDefaults: UserDefaults(suiteName: "ClipboardHistoryManagerTests_bg")!,
            pasteboard: pasteboard
        )
        manager.startMonitoring()

        let firstDone = expectation(description: "first poll finished")
        manager.scheduleBackgroundPoll {
            firstDone.fulfill()
        }

        wait(for: [readStarted], timeout: 2.0)
        XCTAssertEqual(readOnMainThread, false, "剪贴板读取必须在后台线程执行，不得阻塞主线程")
        XCTAssertTrue(manager.isCaptureInFlight, "在途采集期间应标记 isCaptureInFlight")

        // 在途期间再次调度必须直接跳过，不得排队堆积。
        let secondDone = expectation(description: "second skipped poll finished")
        manager.scheduleBackgroundPoll {
            secondDone.fulfill()
        }
        wait(for: [secondDone], timeout: 1.0)
        XCTAssertEqual(pasteboard.textReadCount, 1, "防堆积：在途期间后续周期不得再次发起读取")

        releaseRead.signal()
        wait(for: [firstDone], timeout: 2.0)

        XCTAssertFalse(manager.isCaptureInFlight)
        XCTAssertEqual(manager.entries.count, 1)
        XCTAssertEqual(manager.entries.first?.preview, "后台采集结果")
    }

    func test_backgroundPoll_discardsStaleResult_whenSuspendedMidFlight() {
        let pasteboard = FakeHistoryPasteboardClient()
        pasteboard.declaredTypesValue = [.string]
        pasteboard.text = "慢读取期间的旧内容"
        pasteboard.changeCountValue = 1

        let readStarted = expectation(description: "slow read started")
        let releaseRead = DispatchSemaphore(value: 0)
        pasteboard.onReadText = {
            readStarted.fulfill()
            releaseRead.wait()
        }

        let store = FakeClipboardStore(entries: [])
        let manager = ClipboardHistoryManager(
            store: store,
            userDefaults: UserDefaults(suiteName: "ClipboardHistoryManagerTests_epoch")!,
            pasteboard: pasteboard
        )
        manager.startMonitoring()

        let pollDone = expectation(description: "slow poll returned")
        manager.scheduleBackgroundPoll {
            pollDone.fulfill()
        }
        wait(for: [readStarted], timeout: 2.0)

        // 慢读取进行到一半时，发生暂停与恢复（例如 ⌘C 取词窗口）。
        manager.suspendCapture()
        manager.resumeCapture()

        releaseRead.signal()
        wait(for: [pollDone], timeout: 2.0)

        XCTAssertTrue(manager.entries.isEmpty, "跨越暂停窗口的迟到采集结果必须被代际校验丢弃")
        XCTAssertTrue(store.savedEntries.isEmpty)
    }

    // MARK: - 严格 URL 判定（防自动百分号编码 / Punycode 改写原文）

    func test_capture_preservesOriginalTextWithoutPercentOrPunycodeEncoding() {
        let cases: [(text: String, expected: ClipboardContentType, note: String)] = [
            ("https://example.com/docs\n请帮忙看下这个问题", .text, "链接加换行说明不得被编码"),
            ("https://example.com/a 这是说明文字", .text, "链接加空格说明不得被编码"),
            ("https://example.com（看这个）", .text, "链接紧跟中文标点不得被 Punycode 编码"),
            ("https://a.com，https://b.com", .text, "中文逗号连接多个链接不得被破坏"),
            ("https://zh.wikipedia.org/wiki/剪贴板", .text, "含中文路径的链接原样保留文字"),
            ("file: Sources/App.swift:42 error: missing return", .text, "file: 开头的报错日志不得判为 URL"),
            ("file:测试.md", .text, "缺少 file:// 的文本不得判为 URL"),
            ("file://", .text, "空路径 file:// 不得判为 URL"),
            ("file:///Users/seam/文档/测试.txt", .text, "含中文本地文件路径原样保存"),
            ("mailto: 张三 <a@b.com>", .text, "mailto: 加空格说明不得被编码"),
            ("mailto:负责人", .text, "无邮箱地址的 mailto 不得判为 URL"),
            ("mailto:", .text, "空 mailto 不得判为 URL"),
            ("https://example.com/search?q=hello%20world", .url, "纯 ASCII 合法链接仍归 URL"),
            ("file:///tmp/x", .url, "纯 ASCII file:// 链接仍归 URL"),
            ("mailto:a@b.c", .url, "合法 mailto 仍归 URL"),
        ]

        for testCase in cases {
            let pasteboard = FakeHistoryPasteboardClient()
            let store = FakeClipboardStore(entries: [])
            let manager = ClipboardHistoryManager(
                store: store,
                userDefaults: UserDefaults(suiteName: "ClipboardHistoryManagerTests_stricturl")!,
                pasteboard: pasteboard
            )

            pasteboard.text = testCase.text
            pasteboard.changeCountValue += 1
            manager.pollPasteboard()

            XCTAssertEqual(manager.entries.count, 1, "「\(testCase.text)」应被采集：\(testCase.note)")
            XCTAssertEqual(manager.entries.first?.type, testCase.expected, "「\(testCase.text)」\(testCase.note)")

            let saved = store.savedEntries.last?.content
            switch testCase.expected {
            case .text:
                XCTAssertEqual(saved, .text(testCase.text), "「\(testCase.text)」必须原样保存，不得编码改写")
            case .url:
                guard case .url(let url) = saved else {
                    return XCTFail("「\(testCase.text)」应归档为 URL")
                }
                XCTAssertEqual(url.absoluteString, testCase.text, "归档 URL 不得改写原始字符串")
            default:
                break
            }
        }
    }

    func test_capture_prefersPlainTextOverURLSlotWhenBothPresent() {
        // 场景 1：带超链接的普通文字（纯文本是原文字，public.url 是编码过的链接）
        do {
            let pasteboard = FakeHistoryPasteboardClient()
            pasteboard.declaredTypesValue = [.string, .URL]
            pasteboard.text = "人工智能 - 维基百科"
            pasteboard.urlString = "https://zh.wikipedia.org/wiki/%E4%BA%BA%E5%B7%A5%E6%99%BA%E8%83%BD"
            let store = FakeClipboardStore(entries: [])
            let manager = ClipboardHistoryManager(
                store: store,
                userDefaults: UserDefaults(suiteName: "ClipboardHistoryManagerTests_textOverURL1")!,
                pasteboard: pasteboard
            )

            pasteboard.changeCountValue += 1
            manager.pollPasteboard()

            XCTAssertEqual(manager.entries.first?.type, .text, "同时有纯文本和链接槽位时应保留原文字")
            XCTAssertEqual(store.savedEntries.last?.content, .text("人工智能 - 维基百科"))
            XCTAssertEqual(pasteboard.urlStringReadCount, 0, "纯文本已命中时无需读取 public.url")
        }

        // 场景 2：纯文本为未编码中文网址，public.url 为百分号编码网址
        do {
            let pasteboard = FakeHistoryPasteboardClient()
            pasteboard.declaredTypesValue = [.string, .URL]
            pasteboard.text = "https://zh.wikipedia.org/wiki/剪贴板"
            pasteboard.urlString = "https://zh.wikipedia.org/wiki/%E5%89%AA%E8%B4%B4%E6%9D%BF"
            let store = FakeClipboardStore(entries: [])
            let manager = ClipboardHistoryManager(
                store: store,
                userDefaults: UserDefaults(suiteName: "ClipboardHistoryManagerTests_textOverURL2")!,
                pasteboard: pasteboard
            )

            pasteboard.changeCountValue += 1
            manager.pollPasteboard()

            XCTAssertEqual(manager.entries.first?.type, .text)
            XCTAssertEqual(store.savedEntries.last?.content, .text("https://zh.wikipedia.org/wiki/剪贴板"))
        }

        // 场景 3：纯文本与链接槽位都是纯 ASCII 标准网址 → 仍归为 .url
        do {
            let pasteboard = FakeHistoryPasteboardClient()
            pasteboard.declaredTypesValue = [.string, .URL]
            pasteboard.text = "https://example.com/docs"
            pasteboard.urlString = "https://example.com/docs"
            let store = FakeClipboardStore(entries: [])
            let manager = ClipboardHistoryManager(
                store: store,
                userDefaults: UserDefaults(suiteName: "ClipboardHistoryManagerTests_textOverURL3")!,
                pasteboard: pasteboard
            )

            pasteboard.changeCountValue += 1
            manager.pollPasteboard()

            XCTAssertEqual(manager.entries.first?.type, .url)
            XCTAssertEqual(store.savedEntries.last?.content, .url(URL(string: "https://example.com/docs")!))
        }
    }

    func test_capture_fallsBackToURLSlotWhenPlainTextIsEmpty() {
        let pasteboard = FakeHistoryPasteboardClient()
        pasteboard.declaredTypesValue = [.string, .URL]
        pasteboard.text = ""
        pasteboard.urlString = "https://example.com/only-url"
        let store = FakeClipboardStore(entries: [])
        let manager = ClipboardHistoryManager(
            store: store,
            userDefaults: UserDefaults(suiteName: "ClipboardHistoryManagerTests_emptyTextFallback")!,
            pasteboard: pasteboard
        )

        pasteboard.changeCountValue += 1
        manager.pollPasteboard()

        XCTAssertEqual(manager.entries.first?.type, .url)
        XCTAssertEqual(store.savedEntries.last?.content, .url(URL(string: "https://example.com/only-url")!))
    }

    func test_systemPasteboardClient_readTextFallsBackToPublicText() {
        let pb = NSPasteboard(name: NSPasteboard.Name("omniforge.readtext.\(UUID().uuidString)"))
        defer { pb.releaseGlobally() }

        pb.clearContents()
        pb.setString("仅 public.text 内容", forType: NSPasteboard.PasteboardType("public.text"))

        let client = SystemPasteboardClient(pasteboard: pb)
        XCTAssertEqual(client.readText(), "仅 public.text 内容")
    }

    // MARK: - 异步落库竞态保护（待落库缓冲）

    func test_asyncPersist_fullContentAndImageLoaderHitPendingCacheBeforeDBWriteCompletes() {
        let saveStarted = expectation(description: "save started")
        let saveFinished = expectation(description: "save finished")
        let releaseSave = DispatchSemaphore(value: 0)

        let store = BlockingSaveClipboardStore(
            onSaveStart: { saveStarted.fulfill() },
            onSaveFinish: { saveFinished.fulfill() },
            releaseSemaphore: releaseSave
        )
        let manager = ClipboardHistoryManager(
            store: store,
            userDefaults: UserDefaults(suiteName: "ClipboardHistoryManagerTests_pending")!,
            persistSynchronously: false
        )

        let longText = String(repeating: "前缀占位内容", count: 25) + "尾部唯一关键词"
        let entry = makeTextEntry(id: UUID(), text: longText)
        manager.addEntry(entry)

        wait(for: [saveStarted], timeout: 2.0)

        // 此时后台写库被阻塞尚未完成，数据库中尚无记录；
        // 主线程 fullContent、后台 loader 和全文搜索均必须命中待落库缓冲，不得返回 nil。
        XCTAssertNil(store.loadFullContent(for: entry.id), "写库未完成前 DB 中尚无该条目")
        XCTAssertEqual(manager.fullContent(for: entry.id), .text(longText))
        XCTAssertEqual(manager.imagePayloadLoader()(entry.id), .text(longText))
        XCTAssertEqual(manager.matchingEntryIDs(for: "尾部唯一关键词")?.contains(entry.id), true)

        releaseSave.signal()
        wait(for: [saveFinished], timeout: 2.0)

        // 写库完成后，从 DB 仍能正常读到完整内容。
        XCTAssertEqual(store.loadFullContent(for: entry.id), .text(longText))
        XCTAssertEqual(manager.fullContent(for: entry.id), .text(longText))
    }

    func test_retryLoading_usesStoreRetryAndPrunesExpiredEntries() {
        let now = Date()
        let fresh = makeTextEntry(id: UUID(), text: "新鲜条目")
        let expired = ClipboardEntry(
            id: UUID(),
            createdAt: now.addingTimeInterval(-30 * 24 * 60 * 60),
            type: .text,
            preview: "过期条目",
            sourceAppBundleID: nil,
            sourceAppName: nil,
            content: .text("过期条目")
        )
        let store = FakeClipboardStore(entries: [])
        store.storageErrorMessageValue = "init failed"
        let manager = ClipboardHistoryManager(
            store: store,
            userDefaults: UserDefaults(suiteName: "ClipboardHistoryManagerTests_retry")!
        )
        XCTAssertEqual(manager.storageError, "init failed")

        store.retryResultEntries = [fresh, expired]
        store.storageErrorMessageValue = nil
        manager.retryLoading()

        XCTAssertEqual(store.retryCallCount, 1)
        XCTAssertNil(manager.storageError)
        XCTAssertEqual(manager.entries.map(\.id), [fresh.id], "重试加载后应同步按保留期裁剪")
        XCTAssertTrue(store.deletedIDs.contains(expired.id))
    }

    func test_addEntry_saveFailureRetainsPendingContentAndSearchMatches() {
        let suite = "ClipboardHistoryManagerTests.saveFailure.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = FakeClipboardStore(entries: [])
        store.shouldFailSave = true
        let manager = ClipboardHistoryManager(store: store, userDefaults: defaults)

        let body = String(repeating: "X", count: 120) + "FailedSaveNeedle"
        let entry = makeTextEntry(id: UUID(), text: body)
        manager.addEntry(entry)

        XCTAssertEqual(manager.fullContent(for: entry.id), .text(body), "写库失败时仍应保留内存正文缓冲")
        XCTAssertEqual(manager.matchingEntryIDs(for: "FailedSaveNeedle"), [entry.id])
        XCTAssertNotNil(manager.storageError)
    }

    func test_matchingEntryIDs_cachesRepeatedQueriesUntilEntriesChange() {
        let suite = "ClipboardHistoryManagerTests.searchCache.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let entry = makeTextEntry(id: UUID(), text: "CacheableSearchToken")
        let store = FakeClipboardStore(entries: [entry])
        let manager = ClipboardHistoryManager(store: store, userDefaults: defaults)

        XCTAssertEqual(manager.matchingEntryIDs(for: "Cacheable"), [entry.id])
        XCTAssertEqual(manager.matchingEntryIDs(for: "Cacheable"), [entry.id])
        XCTAssertEqual(store.searchCallCount, 1, "相同查询在 entries 未变时必须命中缓存")

        manager.addEntry(makeTextEntry(id: UUID(), text: "CacheableSecond"))
        let updated = manager.matchingEntryIDs(for: "Cacheable")
        XCTAssertEqual(updated?.count, 2)
        XCTAssertEqual(store.searchCallCount, 2, "entries 变更后缓存必须失效重查")
    }

    private func makeTextEntry(id: UUID, text: String) -> ClipboardEntry {
        ClipboardEntry(
            id: id,
            createdAt: Date(),
            type: .text,
            preview: text,
            sourceAppBundleID: nil,
            sourceAppName: nil,
            content: .text(text)
        )
    }

    /// 基线在后台队列对齐、回主线程落地：需跑 runloop 才能等到。
    private func waitUntilBaselineSynced(
        _ manager: ClipboardHistoryManager,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let deadline = Date().addingTimeInterval(2)
        while manager.isPasteboardBaselineSyncing, Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.005))
        }
        XCTAssertFalse(manager.isPasteboardBaselineSyncing, "基线对齐超时", file: file, line: line)
    }
}

/// 可控 changeCount / 文本 / 图片 / 文件 URL 的 PasteboardClient 假件。
private final class FakeHistoryPasteboardClient: PasteboardClient {
    var changeCountValue = 0
    var text: String?
    var imageData: Data?
    var fileURLs: [URL] = []
    /// public.url 槽位的原始字符串（模拟源应用写入的槽位内容）。
    var urlString: String?
    var declaredTypesValue: [NSPasteboard.PasteboardType]?
    /// 模拟 org.nspasteboard.ConcealedType 标记（密码管理器声明的敏感内容）。
    var isConcealed = false
    /// 内容读取调用计数：验证 concealed 检查先于任何内容读取。
    private(set) var contentReadCount = 0
    private(set) var fileURLReadCount = 0
    private(set) var urlStringReadCount = 0
    private(set) var imageReadCount = 0
    private(set) var textReadCount = 0
    private(set) var rtfReadCount = 0
    private(set) var changeCountReadCount = 0
    var onReadText: (() -> Void)?
    var onReadChangeCount: (() -> Void)?

    var changeCount: Int {
        changeCountReadCount += 1
        // 钩子只触发一次：基线对齐与后续轮询都会读 changeCount，反复回调会让同一个 expectation 被多次 fulfill。
        let hook = onReadChangeCount
        onReadChangeCount = nil
        hook?()
        return changeCountValue
    }
    var declaredTypes: [NSPasteboard.PasteboardType]? { declaredTypesValue }

    func readFileURLs() -> [URL] {
        contentReadCount += 1
        fileURLReadCount += 1
        return fileURLs
    }

    func readURLString() -> String? {
        contentReadCount += 1
        urlStringReadCount += 1
        return urlString
    }

    func readImageData() -> Data? {
        contentReadCount += 1
        imageReadCount += 1
        return imageData
    }

    func readText() -> String? {
        contentReadCount += 1
        textReadCount += 1
        onReadText?()
        return text
    }

    func readRTFData() -> Data? {
        contentReadCount += 1
        rtfReadCount += 1
        return nil
    }
}

private final class FakeClipboardStore: ClipboardStore {
    private(set) var entries: [ClipboardEntry]
    private(set) var savedEntries: [ClipboardEntry] = []
    private(set) var deletedIDs: Set<UUID> = []
    private(set) var releaseMemoryCallCount = 0
    private(set) var touchedEntryIDs: [UUID] = []
    private(set) var retryCallCount = 0
    var retryResultEntries: [ClipboardEntry]?
    var storageErrorMessageValue: String?
    var shouldFailSave = false
    private(set) var searchCallCount = 0

    init(entries: [ClipboardEntry]) {
        self.entries = entries
    }

    var storageErrorMessage: String? { storageErrorMessageValue }

    func loadEntries() -> [ClipboardEntry] {
        entries
    }

    func retryLoading() -> [ClipboardEntry] {
        retryCallCount += 1
        if let retryResultEntries {
            entries = retryResultEntries
        }
        return entries
    }

    func saveEntry(_ entry: ClipboardEntry) -> Bool {
        if shouldFailSave {
            storageErrorMessageValue = "simulated write failure"
            return false
        }
        entries.removeAll { $0.id == entry.id }
        entries.insert(entry, at: 0)
        savedEntries.append(entry)
        return true
    }

    func searchEntryIDs(matching query: String) -> Set<UUID>? {
        searchCallCount += 1
        let hits = entries.compactMap { entry -> UUID? in
            if entry.preview.localizedCaseInsensitiveContains(query) { return entry.id }
            if case .text(let text?) = entry.content, text.localizedCaseInsensitiveContains(query) {
                return entry.id
            }
            return nil
        }
        return Set(hits)
    }

    func touchEntry(id: UUID, lastUsedAt: Date) {
        touchedEntryIDs.append(id)
    }

    func deleteEntries(ids: Set<UUID>) {
        entries.removeAll { ids.contains($0.id) }
        deletedIDs.formUnion(ids)
    }

    func loadFullContent(for entryID: UUID) -> ClipboardContent? {
        entries.first { $0.id == entryID }?.content
    }

    func releaseMemory() {
        releaseMemoryCallCount += 1
    }
}

/// 模拟慢写库的线程安全 Store，用于确定性验证异步落库竞态。
private final class BlockingSaveClipboardStore: ClipboardStore {
    private let lock = NSLock()
    private var entries: [UUID: ClipboardEntry] = [:]
    private let onSaveStart: () -> Void
    private let onSaveFinish: () -> Void
    private let releaseSemaphore: DispatchSemaphore

    init(
        onSaveStart: @escaping () -> Void,
        onSaveFinish: @escaping () -> Void,
        releaseSemaphore: DispatchSemaphore
    ) {
        self.onSaveStart = onSaveStart
        self.onSaveFinish = onSaveFinish
        self.releaseSemaphore = releaseSemaphore
    }

    var storageErrorMessage: String? { nil }

    func loadEntries() -> [ClipboardEntry] {
        lock.withLock { Array(entries.values) }
    }

    func saveEntry(_ entry: ClipboardEntry) -> Bool {
        onSaveStart()
        _ = releaseSemaphore.wait(timeout: .now() + 5)
        lock.withLock {
            entries[entry.id] = entry
        }
        onSaveFinish()
        return true
    }

    func deleteEntries(ids: Set<UUID>) {
        lock.withLock {
            for id in ids { entries.removeValue(forKey: id) }
        }
    }

    func loadFullContent(for entryID: UUID) -> ClipboardContent? {
        lock.withLock { entries[entryID]?.content }
    }

    func searchEntryIDs(matching query: String) -> Set<UUID>? {
        lock.withLock {
            Set(entries.values.compactMap { entry in
                if case .text(let text?) = entry.content, text.localizedCaseInsensitiveContains(query) {
                    return entry.id
                }
                return nil
            })
        }
    }

    func releaseMemory() {}
}
