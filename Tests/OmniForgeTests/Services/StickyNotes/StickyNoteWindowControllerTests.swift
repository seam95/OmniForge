import AppKit
import XCTest
@testable import OmniForge

/// 便签窗口选中态层级：窗口成为 key（含调度中心等系统代选路径）时临时抬升，
/// 失焦回落；置顶便签恒为 floating。
@MainActor
final class StickyNoteWindowControllerTests: XCTestCase {
    private var controllers: [StickyNoteWindowController] = []

    override func tearDown() {
        for controller in controllers {
            controller.close()
        }
        controllers.removeAll()
        super.tearDown()
    }

    // MARK: - 未置顶便签

    func test_becomeKey_promotesUnpinnedNoteLevel() {
        let controller = makeController(note: StickyNote())
        guard let panel = panel(of: controller) else { return XCTFail("便签窗口未创建") }

        XCTAssertEqual(panel.level, .normal)
        XCTAssertFalse(controller.isSelectionPromoted)

        controller.windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification))

        XCTAssertTrue(controller.isSelectionPromoted)
        XCTAssertEqual(panel.level, StickyNoteWindowLevelPolicy.selectionPromotedLevel)
        XCTAssertTrue(
            panel.collectionBehavior.contains(.managed),
            "抬升到 .normal + 1 后必须显式保持 .managed，确保调度中心（三指上滑）仍可见"
        )
        XCTAssertFalse(
            panel.collectionBehavior.contains(.canJoinAllSpaces),
            "选中态只抬层级，不得变成跨 Space 的事实置顶"
        )
    }

    func test_resignKey_withoutUserInput_keepsPromotedLevel() {
        let controller = makeController(note: StickyNote())
        guard let panel = panel(of: controller) else { return XCTFail("便签窗口未创建") }
        controller.windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification))

        // 调度中心退场：系统把前台还给原应用导致过渡性失焦，期间没有任何
        // 用户输入（诊断日志 2026-11-09 实证：becomeKey 后约 250ms 无鼠标
        // 事件即 resignKey）。该失焦不得撤销抬升，否则便签被原窗口重新覆盖。
        controller.windowDidResignKey(Notification(name: NSWindow.didResignKeyNotification))

        XCTAssertTrue(controller.isSelectionPromoted)
        XCTAssertEqual(panel.level, StickyNoteWindowLevelPolicy.selectionPromotedLevel)
    }

    func test_demoteSelection_restoresNormalLevel() {
        let controller = makeController(note: StickyNote())
        guard let panel = panel(of: controller) else { return XCTFail("便签窗口未创建") }
        controller.windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification))

        // 用户点击便签以外的窗口：撤销抬升，恢复「可被其他窗口遮挡」语义。
        controller.demoteSelection()

        XCTAssertFalse(controller.isSelectionPromoted)
        XCTAssertEqual(panel.level, .normal)
    }

    func test_hide_resetsSelectionPromoted() {
        let controller = makeController(note: StickyNote())
        controller.windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification))

        controller.hide()

        XCTAssertFalse(controller.isSelectionPromoted, "隐藏即退出选中态，下次 show 不得带出旧抬升层级")
    }

    func test_repeatedBecomeKey_keepsPromotedLevel() {
        let controller = makeController(note: StickyNote())
        guard let panel = panel(of: controller) else { return XCTFail("便签窗口未创建") }

        controller.windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification))
        controller.windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification))

        XCTAssertTrue(controller.isSelectionPromoted)
        XCTAssertEqual(panel.level, StickyNoteWindowLevelPolicy.selectionPromotedLevel)
    }

    // MARK: - 置顶便签

    func test_pinnedNoteStaysFloatingWhenSelected() {
        let controller = makeController(note: StickyNote(pinned: true))
        guard let panel = panel(of: controller) else { return XCTFail("便签窗口未创建") }

        XCTAssertEqual(panel.level, .floating)

        controller.windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification))

        XCTAssertEqual(panel.level, .floating, "置顶便签层级不受选中态影响")
        XCTAssertTrue(panel.collectionBehavior.contains(.canJoinAllSpaces))
        XCTAssertTrue(
            panel.collectionBehavior.contains(.managed),
            "置顶便签在调度中心（三指上滑）仍应可见"
        )
    }

    // MARK: - 置顶切换与选中态叠加

    func test_unpinningWhileSelected_keepsPromotedLevel() {
        var note = StickyNote(pinned: true)
        let controller = makeController(note: note)
        guard let panel = panel(of: controller) else { return XCTFail("便签窗口未创建") }
        controller.windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification))

        note.pinned = false
        controller.apply(note: note)

        XCTAssertTrue(controller.isSelectionPromoted)
        XCTAssertEqual(
            panel.level,
            StickyNoteWindowLevelPolicy.selectionPromotedLevel,
            "取消置顶时仍处于选中态：应回到抬升层级而不是普通层级"
        )
        XCTAssertFalse(panel.collectionBehavior.contains(.canJoinAllSpaces))
    }

    func test_pinningWhileSelected_usesFloatingLevel() {
        var note = StickyNote()
        let controller = makeController(note: note)
        guard let panel = panel(of: controller) else { return XCTFail("便签窗口未创建") }
        controller.windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification))

        note.pinned = true
        controller.apply(note: note)

        XCTAssertEqual(panel.level, .floating)
        XCTAssertTrue(panel.collectionBehavior.contains(.canJoinAllSpaces))
    }

    func test_keyablePanelInit_explicitlyParticipatesInMissionControl() {
        let panel = StickyNoteKeyablePanel(contentRect: NSRect(x: 0, y: 0, width: 320, height: 260))
        defer { panel.close() }

        XCTAssertTrue(
            panel.collectionBehavior.contains(.managed),
            "面板初始集合行为应与策略一致，避免首次同步前隐式退化为 transient"
        )
    }

    // MARK: - 正文编辑区回归契约

    func test_editor_disablesAutomaticTextSubstitutionsAndPreservesASCIIQuotes() {
        let controller = makeController(note: StickyNote(content: ""))
        guard let textView = renderedTextView(in: controller) else {
            return XCTFail("未找到便签正文 NSTextView")
        }

        XCTAssertFalse(textView.isAutomaticQuoteSubstitutionEnabled, "不得把英文直引号自动替换成中文样式弯引号")
        XCTAssertFalse(textView.isAutomaticDashSubstitutionEnabled, "不得把 -- 自动替换成破折号")
        XCTAssertFalse(textView.isAutomaticTextReplacementEnabled, "不得启用系统自动文本替换")
        XCTAssertFalse(textView.isAutomaticSpellingCorrectionEnabled, "不得自动纠错改写输入")
        XCTAssertFalse(textView.isGrammarCheckingEnabled, "不得启用语法检查")
        XCTAssertFalse(textView.isContinuousSpellCheckingEnabled, "不得启用连续拼写检查")
        XCTAssertFalse(textView.isAutomaticTextCompletionEnabled, "不得启用系统自动文本补全")
        XCTAssertFalse(textView.smartInsertDeleteEnabled, "不得在删改/粘贴时自动增删空格")
        XCTAssertFalse(textView.usesFontPanel)
        XCTAssertFalse(textView.usesRuler)
        XCTAssertEqual(textView.enabledTextCheckingTypes, 0)

        let raw = "\"hello\" 'world' -- wait..."
        textView.insertText(raw, replacementRange: NSRange(location: NSNotFound, length: 0))
        textView.checkTextInDocument(nil)
        drainMainRunLoop()

        XCTAssertEqual(textView.string, raw, "英文引号、双短横与省略号必须原样保留")
    }

    func test_editor_lineHeightChangeImmediatelyUpdatesExistingAndTypedText() {
        var note = StickyNote(content: "Line 1\nLine 2\nLine 3", fontSize: 13, lineHeight: 1.0)
        let controller = makeController(note: note)
        guard let textView = renderedTextView(in: controller),
              let layoutManager = textView.layoutManager,
              let textContainer = textView.textContainer else {
            return XCTFail("未找到便签正文布局组件")
        }

        layoutManager.ensureLayout(for: textContainer)
        let heightAt1x = layoutManager.usedRect(for: textContainer).height

        note.lineHeight = 2.0
        controller.apply(note: note)
        drainMainRunLoop()
        layoutManager.ensureLayout(for: textContainer)
        let heightAt2x = layoutManager.usedRect(for: textContainer).height

        XCTAssertGreaterThan(heightAt2x, heightAt1x + 20, "已有正文切换行高 1.0 -> 2.0 后布局高度必须立刻增加")
        let storagePS = textView.textStorage?.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle
        let typingPS = textView.typingAttributes[.paragraphStyle] as? NSParagraphStyle
        XCTAssertEqual(storagePS?.lineSpacing ?? -1, 13, accuracy: 0.01)
        XCTAssertEqual(typingPS?.lineSpacing ?? -1, 13, accuracy: 0.01)
    }

    func test_editor_blankNoteWithCustomLineHeight_appliesLineSpacingWhenTyping() {
        let note = StickyNote(content: "", fontSize: 13, lineHeight: 2.0)
        let controller = makeController(note: note)
        guard let textView = renderedTextView(in: controller) else {
            return XCTFail("未找到便签正文 NSTextView")
        }

        textView.insertText("A\nB\nC", replacementRange: NSRange(location: NSNotFound, length: 0))
        let storagePS = textView.textStorage?.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle

        XCTAssertEqual(storagePS?.lineSpacing ?? -1, 13, accuracy: 0.01, "空便签预设行高 2.0 后直接打字必须立即带出对应行距")
    }

    func test_editor_collapseAndExpand_preservesTextViewInstanceAndUndoHistory() {
        var note = StickyNote(content: "")
        let controller = makeController(note: note)
        guard let panel = panel(of: controller),
              let textView = renderedTextView(in: controller) else {
            return XCTFail("未找到便签窗口或正文 NSTextView")
        }

        panel.makeFirstResponder(textView)
        textView.insertText("第一段", replacementRange: NSRange(location: NSNotFound, length: 0))
        textView.breakUndoCoalescing()
        textView.insertText("第二段", replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertTrue(textView.undoManager?.canUndo ?? false)

        note.content = textView.string
        note.collapsed = true
        controller.apply(note: note)
        drainMainRunLoop()

        XCTAssertFalse(textView.isEditable, "折叠后正文不得继续接收编辑")
        XCTAssertFalse(panel.firstResponder === textView, "折叠后必须解除正文焦点，避免盲打字")

        note.collapsed = false
        controller.apply(note: note)
        drainMainRunLoop()

        let expandedTextView = renderedTextView(in: controller)
        XCTAssertTrue(expandedTextView === textView, "折叠再展开应保留同一 NSTextView 实例")
        XCTAssertTrue(textView.isEditable, "展开后应恢复可编辑")
        XCTAssertTrue(textView.undoManager?.canUndo ?? false, "折叠再展开不得清空撤销栈")
    }

    func test_editor_collapseAndExpand_preservesScrollOffset() {
        let longText = (1...40).map { "第 \($0) 行便签正文内容" }.joined(separator: "\n")
        var note = StickyNote(content: longText)
        let controller = makeController(note: note)
        guard let textView = renderedTextView(in: controller),
              let scrollView = textView.enclosingScrollView else {
            return XCTFail("未找到便签正文或滚动容器")
        }

        textView.layoutManager?.ensureLayout(for: textView.textContainer!)
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: 120))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        let beforeScrollY = scrollView.contentView.bounds.origin.y
        XCTAssertGreaterThan(beforeScrollY, 80, "前置滚动位置应已离开顶部")

        note.collapsed = true
        controller.apply(note: note)
        drainMainRunLoop(0.25)

        note.collapsed = false
        controller.apply(note: note)
        drainMainRunLoop(0.25)

        let afterScrollY = scrollView.contentView.bounds.origin.y
        XCTAssertEqual(afterScrollY, beforeScrollY, accuracy: 2.0, "折叠再展开应保留正文滚动位置")
    }

    func test_editor_deleteAllAndRetype_retainsConfiguredLineHeight() {
        let note = StickyNote(content: "旧内容\n第二行", fontSize: 13, lineHeight: 2.0)
        let controller = makeController(note: note)
        guard let textView = renderedTextView(in: controller) else {
            return XCTFail("未找到便签正文 NSTextView")
        }

        // 模拟全选删除清空正文后再重新输入
        textView.setSelectedRange(NSRange(location: 0, length: (textView.string as NSString).length))
        textView.deleteBackward(nil)
        XCTAssertEqual(textView.string, "")
        XCTAssertTrue(textView.shouldDrawPlaceholder, "全选删空后占位提示必须恢复")

        textView.insertText("新第一行\n新第二行", replacementRange: NSRange(location: NSNotFound, length: 0))
        let storagePS = textView.textStorage?.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle
        XCTAssertEqual(storagePS?.lineSpacing ?? -1, 13, accuracy: 0.01, "全选删空再重新打字必须保持当前行高")
    }

    func test_editor_fontSizeChangeUpdatesLineSpacingProportionally() {
        var note = StickyNote(content: "Line 1\nLine 2", fontSize: 13, lineHeight: 2.0)
        let controller = makeController(note: note)
        guard let textView = renderedTextView(in: controller) else {
            return XCTFail("未找到便签正文 NSTextView")
        }

        note.fontSize = 20
        controller.apply(note: note)
        drainMainRunLoop()

        let storagePS = textView.textStorage?.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle
        let typingPS = textView.typingAttributes[.paragraphStyle] as? NSParagraphStyle
        XCTAssertEqual(storagePS?.lineSpacing ?? -1, 20, accuracy: 0.01, "字号增大时行间距必须按 (lineHeight - 1) * fontSize 联动更新")
        XCTAssertEqual(typingPS?.lineSpacing ?? -1, 20, accuracy: 0.01)
    }

    func test_editor_markSavedDoesNotRewriteTextStorageAttributes() {
        final class StorageEditCounter: NSObject, NSTextStorageDelegate {
            var count = 0
            func textStorage(
                _ textStorage: NSTextStorage,
                didProcessEditing editedMask: NSTextStorageEditActions,
                range editedRange: NSRange,
                changeInLength delta: Int
            ) {
                count += 1
            }
        }

        let controller = makeController(note: StickyNote(content: "稳定内容"))
        guard let textView = renderedTextView(in: controller) else {
            return XCTFail("未找到便签正文 NSTextView")
        }

        let counter = StorageEditCounter()
        textView.textStorage?.delegate = counter
        counter.count = 0

        // 模拟落库完成复位状态栏：样式与文本均未变，不得触碰 textStorage。
        controller.markSaved()
        drainMainRunLoop()

        XCTAssertEqual(counter.count, 0, "样式未变化时的状态栏刷新不得重复覆写 textStorage 属性")
    }

    func test_editor_initiallyCollapsedNoteExpandsWithValidContainerWidth() {
        var note = StickyNote(content: "重启恢复的折叠便签", collapsed: true)
        let controller = makeController(note: note)
        guard let textView = renderedTextView(in: controller) else {
            return XCTFail("未找到便签正文 NSTextView")
        }
        XCTAssertFalse(textView.isEditable)

        note.collapsed = false
        controller.apply(note: note)
        drainMainRunLoop()
        panel(of: controller)?.contentView?.layoutSubtreeIfNeeded()
        drainMainRunLoop()

        XCTAssertTrue(textView.isEditable)
        XCTAssertGreaterThan(textView.frame.width, 100, "初始折叠态便签展开后正文宽度不得塌缩为 0")
        XCTAssertGreaterThan(textView.textContainer?.containerSize.width ?? 0, 100)
    }

    // MARK: - Markdown 预览快捷键与焦点策略

    func test_panel_commandETogglesPreviewOnlyWhenExpandedAndIgnoresOtherModifiers() {
        let note = StickyNote(content: "# 标题", isMarkdownPreview: false)
        var toggleCount = 0
        let actions = StickyNoteViewActions(
            onContentChanged: { _, _ in },
            onColorSelected: { _, _ in },
            onTogglePin: { _ in },
            onToggleCollapse: { _ in },
            onToggleMarkdownPreview: { _ in toggleCount += 1 },
            onSetMarkdownPreview: { _, _ in },
            onToggleTaskItem: { _, _ in },
            onSetFontSize: { _, _ in },
            onSetLineHeight: { _, _ in },
            onComplete: { _ in },
            onCreateNew: {},
            onSetReminder: { _, _ in .failure(.noteNotFound) },
            onClearReminder: { _ in }
        )
        let controller = StickyNoteWindowController(
            note: note,
            actionsProvider: { actions },
            stringsProvider: { .en }
        )
        controllers.append(controller)
        guard let panel = panel(of: controller) else { return XCTFail("便签窗口未创建") }

        let cmdE = NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: .command,
            timestamp: 0,
            windowNumber: panel.windowNumber,
            context: nil,
            characters: "e",
            charactersIgnoringModifiers: "e",
            isARepeat: false,
            keyCode: 14
        )!
        let cmdShiftE = NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.command, .shift],
            timestamp: 0,
            windowNumber: panel.windowNumber,
            context: nil,
            characters: "E",
            charactersIgnoringModifiers: "e",
            isARepeat: false,
            keyCode: 14
        )!
        let plainE = NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: panel.windowNumber,
            context: nil,
            characters: "e",
            charactersIgnoringModifiers: "e",
            isARepeat: false,
            keyCode: 14
        )!

        XCTAssertTrue(panel.performKeyEquivalent(with: cmdE))
        XCTAssertEqual(toggleCount, 1)

        XCTAssertFalse(panel.performKeyEquivalent(with: cmdShiftE))
        XCTAssertFalse(panel.performKeyEquivalent(with: plainE))
        XCTAssertEqual(toggleCount, 1)

        var collapsedNote = note
        collapsedNote.collapsed = true
        controller.apply(note: collapsedNote)
        XCTAssertFalse(panel.performKeyEquivalent(with: cmdE), "折叠态不得响应 ⌘E")
        XCTAssertEqual(toggleCount, 1)
    }

    func test_enteringPreview_resignsTextViewFirstResponderAndBlocksTypingFocus() {
        var note = StickyNote(content: "- [ ] 任务", isMarkdownPreview: false)
        let controller = makeController(note: note)
        guard let panel = panel(of: controller),
              let textView = renderedTextView(in: controller) else {
            return XCTFail("未找到便签面板或正文 NSTextView")
        }

        panel.makeFirstResponder(textView)
        XCTAssertTrue(panel.firstResponder === textView)

        note.isMarkdownPreview = true
        controller.apply(note: note)
        drainMainRunLoop()

        XCTAssertFalse(panel.firstResponder is NSTextView, "进入预览态后必须释放输入框第一响应者")
        XCTAssertFalse(textView.isEditable, "预览态隐藏的 NSTextView 不得保持可编辑")

        controller.activateForTyping()
        drainMainRunLoop()
        XCTAssertFalse(panel.firstResponder is NSTextView, "预览态调用 activateForTyping 不得聚焦隐藏输入框")
    }

    func test_panel_commandEWorksWithCapsLockEnabled() {
        var toggleCount = 0
        let actions = StickyNoteViewActions(
            onContentChanged: { _, _ in },
            onColorSelected: { _, _ in },
            onTogglePin: { _ in },
            onToggleCollapse: { _ in },
            onToggleMarkdownPreview: { _ in toggleCount += 1 },
            onSetMarkdownPreview: { _, _ in },
            onToggleTaskItem: { _, _ in },
            onSetFontSize: { _, _ in },
            onSetLineHeight: { _, _ in },
            onComplete: { _ in },
            onCreateNew: {},
            onSetReminder: { _, _ in .failure(.noteNotFound) },
            onClearReminder: { _ in }
        )
        let controller = StickyNoteWindowController(
            note: StickyNote(content: "hello"),
            actionsProvider: { actions },
            stringsProvider: { .en }
        )
        controllers.append(controller)
        guard let panel = panel(of: controller) else { return XCTFail("便签窗口未创建") }

        let cmdEWithCapsLock = NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.command, .capsLock],
            timestamp: 0,
            windowNumber: panel.windowNumber,
            context: nil,
            characters: "E",
            charactersIgnoringModifiers: "E",
            isARepeat: false,
            keyCode: 14
        )!

        XCTAssertTrue(panel.performKeyEquivalent(with: cmdEWithCapsLock), "开启 Caps Lock 时 ⌘E 仍应生效")
        XCTAssertEqual(toggleCount, 1)
    }

    func test_exitingPreview_restoresFocusToSameTextViewAndPreservesUndoStackAfterTaskToggle() {
        var note = StickyNote(content: "- [ ] 任务", isMarkdownPreview: false)
        let controller = makeController(note: note)
        guard let panel = panel(of: controller),
              let textView = renderedTextView(in: controller) else {
            return XCTFail("未找到便签面板或正文 NSTextView")
        }

        panel.makeFirstResponder(textView)
        // 1. 模拟用户在编辑态追加内容（进入 undoManager 撤销栈）
        textView.setSelectedRange(NSRange(location: (textView.string as NSString).length, length: 0))
        textView.insertText("A", replacementRange: textView.selectedRange())
        XCTAssertEqual(textView.string, "- [ ] 任务A")
        let textViewID = ObjectIdentifier(textView)

        // 2. 切到预览态并轻量勾选待办
        note.content = "- [ ] 任务A"
        note.isMarkdownPreview = true
        controller.apply(note: note)
        drainMainRunLoop()
        controller.applyContent("- [x] 任务A")
        drainMainRunLoop()
        XCTAssertEqual(textView.string, "- [x] 任务A")

        // 3. 切回编辑态：仍是同一个 NSTextView 实例，且自动归还焦点
        note.content = "- [x] 任务A"
        note.isMarkdownPreview = false
        controller.apply(note: note)
        drainMainRunLoop()

        XCTAssertEqual(ObjectIdentifier(textView), textViewID)
        XCTAssertTrue(panel.firstResponder === textView, "退出预览态后必须自动归还焦点")
        XCTAssertTrue(textView.isEditable)

        // 4. 连续两次撤销应先撤销待办勾选、再撤销编辑态追加的字符
        textView.undoManager?.undo()
        XCTAssertEqual(textView.string, "- [ ] 任务A", "第一次撤销应撤销预览态待办勾选")
        textView.undoManager?.undo()
        XCTAssertEqual(textView.string, "- [ ] 任务", "第二次撤销应保留并撤销编辑态历史")
    }

    func test_rapidPreviewSwitch_cancelsPendingAsyncTypingFocus() {
        var note = StickyNote(content: "快速切换", isMarkdownPreview: false)
        let controller = makeController(note: note)
        guard let panel = panel(of: controller),
              let textView = renderedTextView(in: controller) else {
            return XCTFail("未找到便签面板或正文 NSTextView")
        }

        // 先排队异步聚焦，再在异步执行前立刻切入预览态
        controller.activateForTyping()
        note.isMarkdownPreview = true
        controller.apply(note: note)
        drainMainRunLoop()

        XCTAssertFalse(panel.firstResponder === textView, "快速切入预览态后，排队的异步聚焦不得抢回焦点")
    }

    // MARK: - Helpers

    private func makeController(note: StickyNote) -> StickyNoteWindowController {
        let controller = StickyNoteWindowController(
            note: note,
            actionsProvider: { .noop },
            stringsProvider: { .en }
        )
        controllers.append(controller)
        return controller
    }

    private func renderedTextView(in controller: StickyNoteWindowController) -> StickyNoteActivatableTextView? {
        guard let panel = panel(of: controller),
              let contentView = panel.contentView else { return nil }
        contentView.layoutSubtreeIfNeeded()
        drainMainRunLoop()
        return findTextView(in: contentView)
    }

    private func findTextView(in view: NSView) -> StickyNoteActivatableTextView? {
        if let tv = view as? StickyNoteActivatableTextView {
            return tv
        }
        for subview in view.subviews {
            if let found = findTextView(in: subview) {
                return found
            }
        }
        return nil
    }

    private func drainMainRunLoop(_ seconds: TimeInterval = 0.05) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    /// `panel` 为 private 存储：Mirror 读取（与 TranslationWindowControllerTests 同一先例）。
    private func panel(of controller: StickyNoteWindowController) -> StickyNoteKeyablePanel? {
        let mirror = Mirror(reflecting: controller)
        guard let stored = mirror.children.first(where: { $0.label == "panel" }) else { return nil }
        return stored.value as? StickyNoteKeyablePanel
    }
}
