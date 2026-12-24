import SwiftUI
import XCTest
@testable import OmniForge

final class StickyNoteMarkdownTests: XCTestCase {

    // MARK: - 块级解析

    func test_parseBlocks_headingsClampToLevel3AndStripOptionalClosingHashes() {
        let md = """
        # 一级标题
        ## 二级标题 ##
        ### 三级标题
        #### 四级归入三级
        #没有空格不是标题
        """

        let blocks = StickyNoteMarkdownParser.parseBlocks(md)

        XCTAssertEqual(blocks.map(\.kind), [
            .heading(level: 1, text: "一级标题"),
            .heading(level: 2, text: "二级标题"),
            .heading(level: 3, text: "三级标题"),
            .heading(level: 3, text: "四级归入三级"),
            .paragraph(text: "#没有空格不是标题"),
        ])
    }

    func test_parseBlocks_paragraphsPreserveSingleLineBreakAndSplitOnBlankLine() {
        let md = "第一行\n第二行\n\n第三段"

        let blocks = StickyNoteMarkdownParser.parseBlocks(md)

        XCTAssertEqual(blocks.map(\.kind), [
            .paragraph(text: "第一行\n第二行"),
            .paragraph(text: "第三段"),
        ])
    }

    func test_parseBlocks_listsAndTasksSupportIndentClampingAndExactLineIndices() {
        let md = [
            "清单标题",
            "- [ ] 买牛奶",
            "  - [x] 子任务小写",
            "    * [X] 子任务大写",
            "        + [ ] 深层缩进钳制",
            "- 普通无序",
            "  * 二级无序",
            "1. 第一项",
            "  2) 第二项",
        ].joined(separator: "\n")

        let blocks = StickyNoteMarkdownParser.parseBlocks(md)

        XCTAssertEqual(blocks.map(\.kind), [
            .paragraph(text: "清单标题"),
            .taskItem(lineIndex: 1, indentLevel: 0, isChecked: false, text: "买牛奶"),
            .taskItem(lineIndex: 2, indentLevel: 1, isChecked: true, text: "子任务小写"),
            .taskItem(lineIndex: 3, indentLevel: 2, isChecked: true, text: "子任务大写"),
            .taskItem(lineIndex: 4, indentLevel: 3, isChecked: false, text: "深层缩进钳制"),
            .bulletItem(indentLevel: 0, text: "普通无序"),
            .bulletItem(indentLevel: 1, text: "二级无序"),
            .orderedItem(indentLevel: 0, number: "1", text: "第一项"),
            .orderedItem(indentLevel: 1, number: "2", text: "第二项"),
        ])
    }

    func test_parseBlocks_blockquoteAndThematicBreaksMergeAndParseCleanly() {
        let md = """
        > 引用第一行
        > 引用第二行

        ---
        ***
        _ _ _
        """

        let blocks = StickyNoteMarkdownParser.parseBlocks(md)

        XCTAssertEqual(blocks.map(\.kind), [
            .blockquote(text: "引用第一行\n引用第二行"),
            .thematicBreak,
            .thematicBreak,
            .thematicBreak,
        ])
    }

    func test_parseBlocks_fencedCodeBlockProtectsInnerSyntaxAndHandlesUnclosedFence() {
        let md = """
        ```swift
        # 不是标题
        - [ ] 不是待办
        let x = 1
        ```
        ~~~
        未闭合代码块
        - [x] 仍在代码内
        """

        let blocks = StickyNoteMarkdownParser.parseBlocks(md)

        XCTAssertEqual(blocks.map(\.kind), [
            .codeBlock(language: "swift", code: "# 不是标题\n- [ ] 不是待办\nlet x = 1"),
            .codeBlock(language: nil, code: "未闭合代码块\n- [x] 仍在代码内"),
        ])
    }

    // MARK: - 待办勾选精准回写

    func test_togglingTask_flipsCheckedStateAndPreservesIndentMarkerAndCRLF() {
        let md = "标题\r\n  * [ ] 待办一\r\n- [x] 待办二\r\n+ [X] 待办三"

        let step1 = StickyNoteMarkdownParser.togglingTask(in: md, atLine: 1)
        XCTAssertEqual(step1, "标题\r\n  * [x] 待办一\r\n- [x] 待办二\r\n+ [X] 待办三")

        let step2 = StickyNoteMarkdownParser.togglingTask(in: step1, atLine: 2)
        XCTAssertEqual(step2, "标题\r\n  * [x] 待办一\r\n- [ ] 待办二\r\n+ [X] 待办三")

        let step3 = StickyNoteMarkdownParser.togglingTask(in: step2, atLine: 3)
        XCTAssertEqual(step3, "标题\r\n  * [x] 待办一\r\n- [ ] 待办二\r\n+ [ ] 待办三")
    }

    func test_togglingTask_ignoresOutOfBoundsNonTaskAndCodeBlockLines() {
        let md = "普通文本\n```\n- [ ] 代码里的待办\n```\n- [ ] 真实待办"

        XCTAssertEqual(StickyNoteMarkdownParser.togglingTask(in: md, atLine: -1), md)
        XCTAssertEqual(StickyNoteMarkdownParser.togglingTask(in: md, atLine: 99), md)
        XCTAssertEqual(StickyNoteMarkdownParser.togglingTask(in: md, atLine: 0), md)
        XCTAssertEqual(StickyNoteMarkdownParser.togglingTask(in: md, atLine: 2), md, "不得修改围栏代码块内的伪待办")
        XCTAssertEqual(
            StickyNoteMarkdownParser.togglingTask(in: md, atLine: 4),
            "普通文本\n```\n- [ ] 代码里的待办\n```\n- [x] 真实待办"
        )
    }

    // MARK: - 行内样式渲染

    func test_inlineRenderer_rendersBoldItalicStrikeCodeAndLinks() {
        let palette = StickyNotePalette.palette(for: .yellow)
        let md = "**粗体** *斜体* ~~删除~~ `code` [官网](https://example.com) https://bare.example.com"

        let rendered = StickyNoteMarkdownInlineRenderer.render(
            md,
            fontSize: 13,
            palette: palette,
            colorScheme: .light
        )

        XCTAssertTrue(hasRun(in: rendered, containing: "粗体") { run in
            (run.inlinePresentationIntent ?? []).contains(.stronglyEmphasized)
        }, "**粗体** 必须带 stronglyEmphasized 语义")
        XCTAssertTrue(hasRun(in: rendered, containing: "斜体") { run in
            (run.inlinePresentationIntent ?? []).contains(.emphasized)
        }, "*斜体* 必须带 emphasized 语义")
        XCTAssertTrue(
            StickyNoteMarkdownInlineRenderer.derivedFont(size: 13, baseWeight: .regular, bold: true, italic: false)
                .fontDescriptor.symbolicTraits.contains(.bold),
            "粗体派生字体必须带 bold 特征"
        )
        XCTAssertTrue(
            StickyNoteMarkdownInlineRenderer.derivedFont(size: 13, baseWeight: .regular, bold: false, italic: true)
                .fontDescriptor.symbolicTraits.contains(.italic),
            "斜体派生字体必须带 italic 特征"
        )
        XCTAssertTrue(hasRun(in: rendered, containing: "删除") { run in
            run.strikethroughStyle == .single
        }, "~~删除~~ 必须渲染出单删除线")
        XCTAssertTrue(hasRun(in: rendered, containing: "code") { run in
            run.backgroundColor != nil
        }, "行内代码必须带背景底色")
        XCTAssertTrue(hasRun(in: rendered, containing: "官网") { run in
            run.link == URL(string: "https://example.com")
        })
        XCTAssertTrue(hasRun(in: rendered, containing: "https://bare.example.com") { run in
            run.link == URL(string: "https://bare.example.com")
        })
    }

    func test_inlineRenderer_doesNotLinkifyURLInsideInlineCodeOrItalicizeSnakeCase() {
        let palette = StickyNotePalette.palette(for: .white)
        let md = "`https://code.example.com` foo_bar_baz **未闭合"

        let rendered = StickyNoteMarkdownInlineRenderer.render(
            md,
            fontSize: 13,
            palette: palette,
            colorScheme: .light
        )

        XCTAssertTrue(hasRun(in: rendered, containing: "https://code.example.com") { run in
            run.link == nil && run.backgroundColor != nil
        }, "行内代码里的 URL 不得转为可点击链接")
        let plain = String(rendered.characters)
        XCTAssertTrue(plain.contains("foo_bar_baz"), "词内下划线必须原样保留")
        XCTAssertTrue(plain.contains("未闭合"), "畸形未闭合标记不得吞字")
    }

    func test_inlineRenderer_completedTaskAppliesStrikethrough() {
        let palette = StickyNotePalette.palette(for: .mint)
        let rendered = StickyNoteMarkdownInlineRenderer.render(
            "已完成事项",
            fontSize: 13,
            palette: palette,
            colorScheme: .light,
            isCompletedTask: true
        )

        XCTAssertTrue(hasRun(in: rendered, containing: "已完成事项") { run in
            run.strikethroughStyle == .single
        }, "已完成待办项必须叠加单删除线")
    }

    func test_inlineRenderer_handlesUppercaseAndUnderscoreBareURLs() {
        let palette = StickyNotePalette.palette(for: .blue)
        let rendered = StickyNoteMarkdownInlineRenderer.render(
            "HTTPS://EXAMPLE.COM 和 https://example.com/_test_/doc",
            fontSize: 13,
            palette: palette,
            colorScheme: .light
        )

        XCTAssertTrue(hasRun(in: rendered, containing: "HTTPS://EXAMPLE.COM") { run in
            run.link?.absoluteString.lowercased() == "https://example.com"
        }, "大写协议裸 URL 也须识别为链接")
        XCTAssertTrue(hasRun(in: rendered, containing: "https://example.com/_test_/doc") { run in
            run.link == URL(string: "https://example.com/_test_/doc")
        }, "裸 URL 中的 _test_ 不得被误解析为斜体而损坏链接")
    }

    func test_parseBlocks_andToggleTask_supportMultipleSpacesAfterListMarker() {
        let md = "-  [ ] 多空格待办"
        let blocks = StickyNoteMarkdownParser.parseBlocks(md)

        XCTAssertEqual(blocks.map(\.kind), [
            .taskItem(lineIndex: 0, indentLevel: 0, isChecked: false, text: "多空格待办"),
        ])
        XCTAssertEqual(
            StickyNoteMarkdownParser.togglingTask(in: md, atLine: 0),
            "-  [x] 多空格待办"
        )
    }

    // MARK: - 摘要清洗

    func test_plainSummary_stripsMarkdownSyntaxAndSkipsFencesAndDividers() {
        XCTAssertEqual(StickyNoteMarkdownParser.plainSummary(from: "# 标题"), "标题")
        XCTAssertEqual(StickyNoteMarkdownParser.plainSummary(from: "## **加粗** 标题"), "加粗 标题")
        XCTAssertEqual(StickyNoteMarkdownParser.plainSummary(from: "- [ ] 买牛奶"), "买牛奶")
        XCTAssertEqual(StickyNoteMarkdownParser.plainSummary(from: "> 引用 [链接](https://a.com)"), "引用 链接")
        XCTAssertEqual(
            StickyNoteMarkdownParser.plainSummary(from: "```swift\nlet a = 1\n```\n实际说明"),
            "实际说明"
        )
        XCTAssertEqual(StickyNoteMarkdownParser.plainSummary(from: "---\n***\n第一条有效内容"), "第一条有效内容")
        XCTAssertEqual(StickyNoteMarkdownParser.plainSummary(from: "变量 foo_bar_baz"), "变量 foo_bar_baz")
        XCTAssertEqual(StickyNoteMarkdownParser.plainSummary(from: "   \n\t  "), "")
        XCTAssertEqual(StickyNoteMarkdownParser.plainSummary(from: "---"), "---", "全篇仅有符号时回退首非空行，不误判为空白")
    }

    func test_plainSummary_pureCodeBlockUsesFirstCodeLineAndProtectsInlineCodeStars() {
        let pureCode = """
        ```swift
        let answer = 42
        ```
        """
        XCTAssertEqual(StickyNoteMarkdownParser.plainSummary(from: pureCode), "let answer = 42")
        XCTAssertEqual(
            StickyNoteMarkdownParser.plainSummary(from: "公式 `a * b * c` 保留"),
            "公式 a * b * c 保留"
        )
    }

    func test_stickyNote_summaryUsesCleanerWhileIsBlankChecksRawContent() {
        let dividerNote = StickyNote(content: "---")
        XCTAssertFalse(dividerNote.isBlank, "只含分割线的便签不得被误当空白回收")
        XCTAssertEqual(dividerNote.summary, "---")

        let headingNote = StickyNote(content: "## **周会** [纪要](https://example.com)")
        XCTAssertEqual(headingNote.summary, "周会 纪要")
    }

    // MARK: - Helper

    private func hasRun(
        in attributed: AttributedString,
        containing substring: String,
        predicate: (AttributedString.Runs.Run) -> Bool
    ) -> Bool {
        attributed.runs.contains { run in
            let text = String(attributed[run.range].characters)
            return text.contains(substring) && predicate(run)
        }
    }
}
