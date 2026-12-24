import AppKit
import SwiftUI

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

    /// 缓存块级解析结果，避免保存指示/面板开关等无关重绘触发全量重解析。
    @State private var cachedContent = ""
    @State private var cachedBlocks: [StickyNoteMarkdownBlock] = []
    /// 记录最近一次待办勾选或链接点击时刻，防止连点交互控件误触发父级双击切回编辑。
    @State private var lastInteractiveActionAt: Date = .distantPast

    private static let interactiveDoubleTapSuppressionWindow: TimeInterval = 0.45

    private var blocks: [StickyNoteMarkdownBlock] {
        content == cachedContent ? cachedBlocks : StickyNoteMarkdownParser.parseBlocks(content)
    }

    private var lineSpacing: CGFloat {
        CGFloat((lineHeight - 1) * Double(fontSize))
    }

    private var blockSpacing: CGFloat {
        max(fontSize * 0.45, 5)
    }

    var body: some View {
        GeometryReader { proxy in
            let viewportMinHeight = max(proxy.size.height - 20, 0)
            ScrollView(.vertical, showsIndicators: true) {
                ZStack(alignment: .topLeading) {
                    // 铺底全视口热区：空态与短内容下方大片空白均支持单击激活与双击切回编辑。
                    Color.clear
                        .frame(maxWidth: .infinity, minHeight: viewportMinHeight)
                        .contentShape(Rectangle())
                        .onTapGesture(count: 2) {
                            handleDoubleTapToEdit()
                        }
                        .onTapGesture(count: 1) {
                            onActivateWindow()
                        }

                    if content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Text(emptyPlaceholder)
                            .font(.system(size: fontSize))
                            .foregroundStyle(palette.text(colorScheme: colorScheme).opacity(0.45))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .allowsHitTesting(false)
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
                                handleDoubleTapToEdit()
                            }
                        )
                    }
                }
                .padding(.horizontal, 12)
                .padding(.top, 8)
                .padding(.bottom, 12)
            }
        }
        .onAppear {
            syncParsedBlocksCache(for: content)
        }
        .onChange(of: content) { _, newValue in
            syncParsedBlocksCache(for: newValue)
        }
        .environment(\.openURL, OpenURLAction { url in
            lastInteractiveActionAt = Date()
            onOpenURL(url)
            return .handled
        })
    }

    private func syncParsedBlocksCache(for newContent: String) {
        guard cachedContent != newContent else { return }
        cachedContent = newContent
        cachedBlocks = StickyNoteMarkdownParser.parseBlocks(newContent)
    }

    private func handleDoubleTapToEdit() {
        guard Date().timeIntervalSince(lastInteractiveActionAt) > Self.interactiveDoubleTapSuppressionWindow else {
            return
        }
        onDoubleTapToEdit()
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
        let checkboxSize = max(fontSize * 1.45, 20)
        return HStack(alignment: .firstTextBaseline, spacing: 5) {
            Button {
                lastInteractiveActionAt = Date()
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
                    .frame(width: checkboxSize, height: checkboxSize)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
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
        let markerWidth = max(fontSize * 0.8, 10)
        return HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(marker)
                .font(.system(size: fontSize, weight: .semibold))
                .foregroundStyle(palette.text(colorScheme: colorScheme).opacity(0.65))
                .frame(width: markerWidth, alignment: .center)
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
        let nonEmptyLanguage = language?.isEmpty == false ? language : nil
        return ZStack(alignment: .topTrailing) {
            ScrollView(.horizontal, showsIndicators: false) {
                Text(code)
                    .font(.system(size: max(fontSize * 0.88, 10), design: .monospaced))
                    .foregroundStyle(palette.text(colorScheme: colorScheme))
                    .lineSpacing(max(lineSpacing * 0.75, 1))
                    .textSelection(.enabled)
                    .padding(.horizontal, 10)
                    .padding(.top, nonEmptyLanguage == nil ? 8 : 18)
                    .padding(.bottom, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            if let nonEmptyLanguage {
                Text(nonEmptyLanguage)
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
