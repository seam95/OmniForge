import AppKit
import XCTest
@testable import OmniForge

/// 便签正文 `StickyNoteActivatableTextView` 与纯文本基座契约测试：
/// - 内建占位符随输入法组合态（marked text）与内容为空自动显隐，且与文本容器原点严格对齐；
/// - 纯文本配置基座关闭智能引号/破折号/替换/纠错/智能空格；
/// - 外部文本回写组合态守卫 + 缩短时安全钳制选区不越界；
/// - 首次点击透传（acceptsFirstMouse）与幂等激活判定。
@MainActor
final class StickyNoteTextViewTests: XCTestCase {

    // MARK: - 内建占位符与输入法组合态

    func test_setMarkedText_hidesBuiltInPlaceholder() {
        let textView = makeConfiguredTextView(placeholder: "写下就好…")
        XCTAssertTrue(textView.shouldDrawPlaceholder, "空文本非组合态应显示占位提示")

        textView.setMarkedText(
            "s'da'da",
            selectedRange: NSRange(location: 7, length: 0),
            replacementRange: NSRange(location: 0, length: 0)
        )

        XCTAssertTrue(textView.hasMarkedText())
        XCTAssertFalse(textView.shouldDrawPlaceholder, "进入组合态后占位提示必须让位")
    }

    func test_setMarkedText_withEmptyString_restoresPlaceholderWhenBlank() {
        let textView = makeConfiguredTextView(placeholder: "写下就好…")
        textView.setMarkedText(
            "s'da",
            selectedRange: NSRange(location: 4, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )

        // 取消组合（Esc）：输入法以空串 + NSNotFound replacementRange 替换当前组合串。
        textView.setMarkedText(
            "",
            selectedRange: NSRange(location: 0, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )

        XCTAssertEqual(textView.string, "")
        XCTAssertFalse(textView.hasMarkedText())
        XCTAssertTrue(textView.shouldDrawPlaceholder, "取消组合且正文为空时占位提示必须恢复")
    }

    func test_unmarkText_commitsTextAndKeepsPlaceholderHiddenUntilCleared() {
        let textView = makeConfiguredTextView(placeholder: "写下就好…")
        textView.setMarkedText(
            "s'da",
            selectedRange: NSRange(location: 4, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )

        // AppKit unmarkText 语义是将当前组合串转为普通正文，此时正文非空不得显示占位提示。
        textView.unmarkText()

        XCTAssertFalse(textView.hasMarkedText())
        XCTAssertEqual(textView.string, "s'da")
        XCTAssertFalse(textView.shouldDrawPlaceholder, "unmarkText 保留了已落入正文的字符，占位提示不得与其重叠")

        textView.replaceTextPreservingClampedSelection("")
        XCTAssertTrue(textView.shouldDrawPlaceholder, "清空正文后占位提示恢复")
    }

    func test_insertText_hidesPlaceholderAndClearingRestoresIt() {
        let textView = makeConfiguredTextView(placeholder: "写下就好…")
        textView.setMarkedText(
            "s'da",
            selectedRange: NSRange(location: 4, length: 0),
            replacementRange: NSRange(location: 0, length: 0)
        )

        textView.insertText("是哒", replacementRange: NSRange(location: 0, length: 0))

        XCTAssertFalse(textView.hasMarkedText())
        XCTAssertFalse(textView.shouldDrawPlaceholder, "上屏有内容后占位提示隐藏")

        textView.replaceTextPreservingClampedSelection("")
        XCTAssertTrue(textView.shouldDrawPlaceholder, "清空正文后占位提示恢复")
    }

    func test_placeholderDrawRect_alignsExactlyWithTextContainerOrigin() {
        let textView = makeConfiguredTextView(placeholder: "写下就好…")
        textView.textContainerInset = NSSize(width: 6, height: 8)
        textView.textContainer?.lineFragmentPadding = 0

        let drawRect = textView.placeholderDrawRect()

        XCTAssertEqual(drawRect.origin.x, textView.textContainerOrigin.x, accuracy: 0.01)
        XCTAssertEqual(drawRect.origin.y, textView.textContainerOrigin.y, accuracy: 0.01)
    }

    // MARK: - 纯文本编辑基座与外部回写安全

    func test_configureForPlainTextEditing_disablesSmartSubstitutions() {
        let textView = makeConfiguredTextView(placeholder: "")

        XCTAssertFalse(textView.isRichText)
        XCTAssertTrue(textView.allowsUndo)
        XCTAssertFalse(textView.isAutomaticQuoteSubstitutionEnabled)
        XCTAssertFalse(textView.isAutomaticDashSubstitutionEnabled)
        XCTAssertFalse(textView.isAutomaticTextReplacementEnabled)
        XCTAssertFalse(textView.isAutomaticSpellingCorrectionEnabled)
        XCTAssertFalse(textView.isContinuousSpellCheckingEnabled)
        XCTAssertFalse(textView.isGrammarCheckingEnabled)
        XCTAssertFalse(textView.isAutomaticTextCompletionEnabled)
        XCTAssertFalse(textView.isAutomaticLinkDetectionEnabled)
        XCTAssertFalse(textView.isAutomaticDataDetectionEnabled)
        XCTAssertFalse(textView.smartInsertDeleteEnabled)
        XCTAssertFalse(textView.usesFontPanel)
        XCTAssertFalse(textView.usesRuler)
        XCTAssertEqual(textView.enabledTextCheckingTypes, 0)
    }

    func test_replaceTextPreservingClampedSelection_clampsWhenShortenedAndSkipsDuringMarkedText() {
        let textView = makeConfiguredTextView(placeholder: "")
        textView.string = "1234567890"
        textView.setSelectedRange(NSRange(location: 10, length: 0))

        let changed = textView.replaceTextPreservingClampedSelection("123")
        XCTAssertTrue(changed)
        XCTAssertEqual(textView.string, "123")
        XCTAssertEqual(textView.selectedRange(), NSRange(location: 3, length: 0), "外部文本变短时旧选区必须安全钳制到末尾")

        // 相同文本不重复回写
        XCTAssertFalse(textView.replaceTextPreservingClampedSelection("123"))

        // 组合态期间绝不回写
        textView.setMarkedText(
            "ni",
            selectedRange: NSRange(location: 2, length: 0),
            replacementRange: NSRange(location: 3, length: 0)
        )
        XCTAssertFalse(textView.replaceTextPreservingClampedSelection("外部覆盖"))
        XCTAssertTrue(textView.hasMarkedText())
    }

    // MARK: - 点击激活与 acceptsFirstMouse

    func test_acceptsFirstMouse_returnsTrueForDirectClickPlacement() {
        let textView = makeConfiguredTextView(placeholder: "")
        XCTAssertTrue(textView.acceptsFirstMouse(for: nil))
    }

    func test_needsActivationForTyping_skipsWhenAlreadyActiveKeyAndFirstResponder() {
        final class KeyTestWindow: NSWindow {
            var stubbedKeyWindow = false
            override var isKeyWindow: Bool { stubbedKeyWindow }
        }

        let window = KeyTestWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 240),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }

        let textView = makeConfiguredTextView(placeholder: "")
        var appActive = false
        textView.isAppActiveProvider = { appActive }
        window.contentView = textView

        XCTAssertTrue(textView.needsActivationForTyping, "应用未激活时需要激活")

        appActive = true
        XCTAssertTrue(textView.needsActivationForTyping, "窗口未成为 key 时需要激活")

        window.stubbedKeyWindow = true
        XCTAssertTrue(textView.needsActivationForTyping, "文本框还不是第一响应者时需要激活")

        window.makeFirstResponder(textView)
        XCTAssertFalse(textView.needsActivationForTyping, "应用已激活、窗口为 key 且已聚焦正文时无需重复激活")
    }

    // MARK: - Helpers

    private func makeConfiguredTextView(placeholder: String) -> StickyNoteActivatableTextView {
        let textView = StickyNoteActivatableTextView(frame: NSRect(x: 0, y: 0, width: 280, height: 180))
        textView.configureForPlainTextEditing()
        textView.placeholderText = placeholder
        return textView
    }
}
