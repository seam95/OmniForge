import AppKit
import SwiftUI

/// Markdown 行内渲染器（供预览视图与单元测试共用）。
enum StickyNoteMarkdownInlineRenderer {
    private static let linkDetector = try? NSDataDetector(
        types: NSTextCheckingResult.CheckingType.link.rawValue
    )

    /// 将单块行内 Markdown 文本渲染为带纸质色板样式、字号缩放与裸 URL 链接的 `AttributedString`。
    static func render(
        _ text: String,
        fontSize: CGFloat,
        baseWeight: NSFont.Weight = .regular,
        palette: StickyNotePalette,
        colorScheme: ColorScheme,
        textOpacity: Double = 1.0,
        isCompletedTask: Bool = false
    ) -> AttributedString {
        guard !text.isEmpty else { return AttributedString("") }

        let baseNSColor = NSColor(palette.text(colorScheme: colorScheme))
        let resolvedOpacity = isCompletedTask ? min(textOpacity, 0.55) : textOpacity
        let effectiveTextNSColor = baseNSColor.withAlphaComponent(baseNSColor.alphaComponent * resolvedOpacity)
        let codeBackgroundColor = NSColor(palette.codeBackground(colorScheme: colorScheme))
        let linkNSColor = NSColor(palette.linkColor(colorScheme: colorScheme))
            .withAlphaComponent(isCompletedTask ? 0.65 : 1.0)

        var attributed = parseInlineMarkdown(text)
        applyFallbackStrikethrough(to: &attributed)
        applyBareURLs(to: &attributed)

        var styled = AttributedString()
        for run in attributed.runs {
            let sliceText = String(attributed[run.range].characters)
            guard !sliceText.isEmpty else { continue }
            var piece = AttributedString(sliceText)

            let intent = run.inlinePresentationIntent ?? []
            let isCode = intent.contains(.code)
            let isBold = intent.contains(.stronglyEmphasized)
            let isItalic = intent.contains(.emphasized)
            let isStrike = intent.contains(.strikethrough) || isCompletedTask

            let resolvedFont: NSFont
            if isCode {
                resolvedFont = .monospacedSystemFont(ofSize: max(fontSize * 0.9, 10), weight: .regular)
            } else {
                resolvedFont = derivedFont(size: fontSize, baseWeight: baseWeight, bold: isBold, italic: isItalic)
            }

            var container = AttributeContainer()
            container.font = Font(resolvedFont)
            if isCode {
                container.backgroundColor = Color(nsColor: codeBackgroundColor)
            }
            if isStrike {
                container.strikethroughStyle = .single
            }
            if let link = run.link {
                container.link = link
                container.foregroundColor = Color(nsColor: linkNSColor)
                container.underlineStyle = .single
            } else {
                container.foregroundColor = Color(nsColor: effectiveTextNSColor)
            }

            piece.setAttributes(container)
            styled.append(piece)
        }
        return styled
    }

    private static func parseInlineMarkdown(_ text: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(
            allowsExtendedAttributes: false,
            interpretedSyntax: .inlineOnlyPreservingWhitespace,
            failurePolicy: .returnPartiallyParsedIfPossible
        )
        return (try? AttributedString(markdown: text, options: options)) ?? AttributedString(text)
    }

    /// 兜底：若当前系统 Foundation 未把 `~~text~~` 标为 `.strikethrough`，显式剥除成对 `~~` 并打删除线属性。
    /// 跳过行内代码 run，避免改写代码字面量。
    private static func applyFallbackStrikethrough(to attributed: inout AttributedString) {
        let alreadyHasStrikethrough = attributed.runs.contains {
            ($0.inlinePresentationIntent ?? []).contains(.strikethrough)
        }
        guard !alreadyHasStrikethrough else { return }
        guard String(attributed.characters).contains("~~") else { return }
        guard let regex = try? NSRegularExpression(pattern: #"~~(.+?)~~"#) else { return }

        // 按 run 处理，避免跨行内代码边界误伤，同时保留原有粗体/斜体/链接等属性。
        var rebuilt = AttributedString()
        for run in attributed.runs {
            let intent = run.inlinePresentationIntent ?? []
            if intent.contains(.code) {
                rebuilt.append(attributed[run.range])
                continue
            }
            let slice = String(attributed[run.range].characters)
            let nsSlice = slice as NSString
            let matches = regex.matches(in: slice, range: NSRange(location: 0, length: nsSlice.length))
            guard !matches.isEmpty else {
                rebuilt.append(attributed[run.range])
                continue
            }

            var cursor = 0
            for match in matches {
                if match.range.location > cursor {
                    let prefixRange = NSRange(location: cursor, length: match.range.location - cursor)
                    var prefix = AttributedString(nsSlice.substring(with: prefixRange))
                    prefix.setAttributes(run.attributes)
                    rebuilt.append(prefix)
                }
                let inner = nsSlice.substring(with: match.range(at: 1))
                var struck = AttributedString(inner)
                var attrs = run.attributes
                attrs.inlinePresentationIntent = intent.union(.strikethrough)
                struck.setAttributes(attrs)
                rebuilt.append(struck)
                cursor = match.range.location + match.range.length
            }
            if cursor < nsSlice.length {
                let tailRange = NSRange(location: cursor, length: nsSlice.length - cursor)
                var tail = AttributedString(nsSlice.substring(with: tailRange))
                tail.setAttributes(run.attributes)
                rebuilt.append(tail)
            }
        }
        attributed = rebuilt
    }

    /// 识别 `http` / `https` 裸网址；跳过已有链接或行内代码区间。
    private static func applyBareURLs(to attributed: inout AttributedString) {
        guard let detector = linkDetector else { return }
        let fullText = String(attributed.characters)
        guard fullText.contains("http://") || fullText.contains("https://") else { return }

        let nsString = fullText as NSString
        let matches = detector.matches(in: fullText, options: [], range: NSRange(location: 0, length: nsString.length))
        guard !matches.isEmpty else { return }

        for match in matches {
            guard let url = match.url,
                  let scheme = url.scheme?.lowercased(),
                  scheme == "http" || scheme == "https",
                  let stringRange = Range(match.range, in: fullText),
                  let attrRange = Range(stringRange, in: attributed) else {
                continue
            }
            let intersectsProtected = attributed[attrRange].runs.contains { run in
                run.link != nil || (run.inlinePresentationIntent ?? []).contains(.code)
            }
            if !intersectsProtected {
                attributed[attrRange].link = url
            }
        }
    }

    private static func derivedFont(
        size: CGFloat,
        baseWeight: NSFont.Weight,
        bold: Bool,
        italic: Bool
    ) -> NSFont {
        let resolvedWeight: NSFont.Weight = bold ? .bold : baseWeight
        var font = NSFont.systemFont(ofSize: size, weight: resolvedWeight)
        if italic {
            let descriptor = font.fontDescriptor.withSymbolicTraits(
                font.fontDescriptor.symbolicTraits.union(.italic)
            )
            if let italicFont = NSFont(descriptor: descriptor, size: size) {
                font = italicFont
            }
        }
        return font
    }
}

/// 桌面便签纯原生精简 Markdown 预览视图。
struct StickyNoteMarkdownPreviewView: View {
    let content: String
    let emptyPlaceholder: String
    let fontSize: CGFloat
    let lineHeight: Double
    let palette: StickyNotePalette
    let colorScheme: ColorScheme
    let onActivateWindow: () -> Void
    let onToggleTask: (Int) -> Void
    let onDoubleTapToEdit: () -> Void
    var onOpenURL: (URL) -> Void = { NSWorkspace.shared.open($0) }

    private var blocks: [StickyNoteMarkdownBlock] {
        StickyNoteMarkdownParser.parseBlocks(content)
    }

    private var lineSpacing: CGFloat {
        CGFloat((lineHeight - 1) * Double(fontSize))
    }

    private var blockSpacing: CGFloat {
        max(fontSize * 0.45, 5)
    }

    var body: some View {
        ScrollView(.vertical, showsIndicators: true) {
            ZStack(alignment: .topLeading) {
                // 铺底空白热区：支持单击激活窗口、双击空白处切回编辑。
                Color.clear
                    .frame(maxWidth: .infinity, minHeight: 120)
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) {
                        onDoubleTapToEdit()
                    }
                    .onTapGesture(count: 1) {
                        onActivateWindow()
                    }

                if content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Text(emptyPlaceholder)
                        .font(.system(size: fontSize))
                        .foregroundStyle(palette.text(colorScheme: colorScheme).opacity(0.45))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                        .onTapGesture(count: 2) {
                            onDoubleTapToEdit()
                        }
                        .onTapGesture(count: 1) {
                            onActivateWindow()
                        }
                } else {
                    VStack(alignment: .leading, spacing: blockSpacing) {
                        ForEach(blocks) { block in
                            blockView(block)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .simultaneousGesture(
                        TapGesture(count: 1).onEnded {
                            onActivateWindow()
                        }
                    )
                    .simultaneousGesture(
                        TapGesture(count: 2).onEnded {
                            onDoubleTapToEdit()
                        }
                    )
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 8)
            .padding(.bottom, 12)
        }
        .environment(\.openURL, OpenURLAction { url in
            onOpenURL(url)
            return .handled
        })
    }

    @ViewBuilder
    private func blockView(_ block: StickyNoteMarkdownBlock) -> some View {
        switch block.kind {
        case let .heading(level, text):
            headingView(level: level, text: text)
        case let .taskItem(lineIndex, indentLevel, isChecked, text):
            taskItemView(lineIndex: lineIndex, indentLevel: indentLevel, isChecked: isChecked, text: text)
        case let .bulletItem(indentLevel, text):
            bulletItemView(indentLevel: indentLevel, text: text)
        case let .orderedItem(indentLevel, number, text):
            orderedItemView(indentLevel: indentLevel, number: number, text: text)
        case let .blockquote(text):
            blockquoteView(text: text)
        case let .codeBlock(language, code):
            codeBlockView(language: language, code: code)
        case .thematicBreak:
            Rectangle()
                .fill(palette.dividerColor(colorScheme: colorScheme))
                .frame(height: 1)
                .padding(.vertical, 4)
        case let .paragraph(text):
            renderedText(text, size: fontSize)
                .lineSpacing(lineSpacing)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func headingView(level: Int, text: String) -> some View {
        let scale: CGFloat
        let weight: NSFont.Weight
        let topPadding: CGFloat
        switch level {
        case 1:
            scale = 1.45
            weight = .bold
            topPadding = 4
        case 2:
            scale = 1.25
            weight = .semibold
            topPadding = 3
        default:
            scale = 1.12
            weight = .semibold
            topPadding = 2
        }
        return renderedText(text, size: fontSize * scale, baseWeight: weight)
            .lineSpacing(max(lineSpacing * 0.7, 0))
            .textSelection(.enabled)
            .padding(.top, topPadding)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func taskItemView(
        lineIndex: Int,
        indentLevel: Int,
        isChecked: Bool,
        text: String
    ) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Button {
                onActivateWindow()
                onToggleTask(lineIndex)
            } label: {
                Image(systemName: isChecked ? "checkmark.square.fill" : "square")
                    .font(.system(size: max(fontSize * 1.02, 12), weight: .medium))
                    .foregroundStyle(
                        isChecked
                            ? palette.accent
                            : palette.checkboxUncheckedColor(colorScheme: colorScheme)
                    )
                    .frame(width: 20, height: 20)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .highPriorityGesture(TapGesture(count: 2).onEnded {
                // 吞掉勾选框上的双击，避免误触发「双击切回编辑」。
            })
            .alignmentGuide(.firstTextBaseline) { dimensions in
                dimensions[VerticalAlignment.center] + fontSize * 0.25
            }

            renderedText(text, size: fontSize, isCompletedTask: isChecked)
                .lineSpacing(lineSpacing)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.leading, CGFloat(indentLevel) * 14)
    }

    private func bulletItemView(indentLevel: Int, text: String) -> some View {
        let marker: String
        switch indentLevel {
        case 0: marker = "•"
        case 1: marker = "◦"
        default: marker = "▪"
        }
        return HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(marker)
                .font(.system(size: fontSize, weight: .semibold))
                .foregroundStyle(palette.text(colorScheme: colorScheme).opacity(0.65))
                .frame(width: 10, alignment: .center)
            renderedText(text, size: fontSize)
                .lineSpacing(lineSpacing)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.leading, CGFloat(indentLevel) * 14)
    }

    private func orderedItemView(indentLevel: Int, number: String, text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text("\(number).")
                .font(.system(size: fontSize, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(palette.text(colorScheme: colorScheme).opacity(0.68))
            renderedText(text, size: fontSize)
                .lineSpacing(lineSpacing)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.leading, CGFloat(indentLevel) * 14)
    }

    private func blockquoteView(text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                .fill(palette.quoteBar(colorScheme: colorScheme))
                .frame(width: 3)
            renderedText(text, size: fontSize, textOpacity: 0.78)
                .lineSpacing(lineSpacing)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 1)
    }

    private func codeBlockView(language: String?, code: String) -> some View {
        ZStack(alignment: .topTrailing) {
            ScrollView(.horizontal, showsIndicators: false) {
                Text(code)
                    .font(.system(size: max(fontSize * 0.88, 10), design: .monospaced))
                    .foregroundStyle(palette.text(colorScheme: colorScheme))
                    .lineSpacing(max(lineSpacing * 0.75, 1))
                    .textSelection(.enabled)
                    .padding(.horizontal, 10)
                    .padding(.top, language == nil ? 8 : 18)
                    .padding(.bottom, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            if let language, !language.isEmpty {
                Text(language)
                    .font(.system(size: 9, weight: .medium, design: .monospaced))
                    .foregroundStyle(palette.text(colorScheme: colorScheme).opacity(0.5))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .allowsHitTesting(false)
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(palette.codeBackground(colorScheme: colorScheme))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(palette.codeBorder(colorScheme: colorScheme), lineWidth: 0.5)
        )
    }

    private func renderedText(
        _ text: String,
        size: CGFloat,
        baseWeight: NSFont.Weight = .regular,
        textOpacity: Double = 1.0,
        isCompletedTask: Bool = false
    ) -> Text {
        Text(
            StickyNoteMarkdownInlineRenderer.render(
                text,
                fontSize: size,
                baseWeight: baseWeight,
                palette: palette,
                colorScheme: colorScheme,
                textOpacity: textOpacity,
                isCompletedTask: isCompletedTask
            )
        )
    }
}
