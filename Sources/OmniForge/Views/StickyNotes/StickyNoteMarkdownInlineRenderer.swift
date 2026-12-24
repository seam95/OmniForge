import AppKit
import SwiftUI

/// Markdown 行内渲染器（供预览视图与单元测试共用）。
enum StickyNoteMarkdownInlineRenderer {
    private static let linkDetector = try? NSDataDetector(
        types: NSTextCheckingResult.CheckingType.link.rawValue
    )
    /// 匹配需原样跳过的行内代码、Markdown 链接 `[...](...)` 或已有自动链接 `<...>`。
    private static let protectedSpanRegex = try? NSRegularExpression(
        pattern: #"`[^`]+`|\[[^\]]+\]\((?:[^()\s]|\([^()\s]*\))+\)|<https?://[^>\s]+>"#,
        options: [.caseInsensitive]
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

        let baseColor = palette.text(colorScheme: colorScheme)
        let resolvedOpacity = isCompletedTask ? min(textOpacity, 0.55) : textOpacity
        let effectiveTextColor = baseColor.opacity(resolvedOpacity)
        let codeBackgroundColor = palette.codeBackground(colorScheme: colorScheme)
        let linkColor = palette.linkColor(colorScheme: colorScheme)
            .opacity(isCompletedTask ? 0.65 : 1.0)

        // 先将裸 URL 包裹为 CommonMark `<url>` 自动链接，避免下划线被提前解析为斜体而损坏链接。
        let prepared = wrapBareURLsAsAutolinks(text)
        var attributed = parseInlineMarkdown(prepared)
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
            if !intent.isEmpty {
                container.inlinePresentationIntent = intent
            }
            if isCode {
                container.backgroundColor = codeBackgroundColor
            }
            if isStrike {
                container.strikethroughStyle = .single
            }
            if let link = run.link {
                container.link = link
                container.foregroundColor = linkColor
                container.underlineStyle = .single
            } else {
                container.foregroundColor = effectiveTextColor
            }

            piece.setAttributes(container)
            styled.append(piece)
        }
        return styled
    }

    private static func containsHTTPPrefix(_ text: String) -> Bool {
        text.range(of: "http://", options: .caseInsensitive) != nil
            || text.range(of: "https://", options: .caseInsensitive) != nil
    }

    private static func parseInlineMarkdown(_ text: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(
            allowsExtendedAttributes: false,
            interpretedSyntax: .inlineOnlyPreservingWhitespace,
            failurePolicy: .returnPartiallyParsedIfPossible
        )
        return (try? AttributedString(markdown: text, options: options)) ?? AttributedString(text)
    }

    /// 在 Markdown 解析前把裸 `http`/`https` URL 包裹为 `<url>` 自动链接，
    /// 跳过行内代码、Markdown 链接 `[文字](url)` 和已有 `<url>`。
    private static func wrapBareURLsAsAutolinks(_ text: String) -> String {
        guard containsHTTPPrefix(text), let detector = linkDetector else { return text }

        let nsText = text as NSString
        let fullRange = NSRange(location: 0, length: nsText.length)
        let protectedRanges = protectedSpanRegex?
            .matches(in: text, range: fullRange)
            .map(\.range) ?? []

        var result = ""
        var cursor = 0
        for protectedRange in protectedRanges {
            if protectedRange.location > cursor {
                let plain = nsText.substring(with: NSRange(location: cursor, length: protectedRange.location - cursor))
                result += wrappingURLs(inPlainSegment: plain, detector: detector)
            }
            result += nsText.substring(with: protectedRange)
            cursor = protectedRange.location + protectedRange.length
        }
        if cursor < nsText.length {
            let tail = nsText.substring(with: NSRange(location: cursor, length: nsText.length - cursor))
            result += wrappingURLs(inPlainSegment: tail, detector: detector)
        }
        return result
    }

    private static func wrappingURLs(inPlainSegment segment: String, detector: NSDataDetector) -> String {
        guard containsHTTPPrefix(segment) else { return segment }
        let nsSegment = segment as NSString
        let matches = detector.matches(in: segment, options: [], range: NSRange(location: 0, length: nsSegment.length))
        guard !matches.isEmpty else { return segment }

        var rebuilt = ""
        var cursor = 0
        for match in matches {
            guard let url = match.url,
                  let scheme = url.scheme?.lowercased(),
                  scheme == "http" || scheme == "https" else {
                continue
            }
            if match.range.location > cursor {
                rebuilt += nsSegment.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            }
            let rawURL = nsSegment.substring(with: match.range)
            rebuilt += "<\(rawURL)>"
            cursor = match.range.location + match.range.length
        }
        if cursor < nsSegment.length {
            rebuilt += nsSegment.substring(with: NSRange(location: cursor, length: nsSegment.length - cursor))
        }
        return rebuilt
    }

    /// 兜底：识别解析后仍未被自动链接化的 `http`/`https` 裸网址；跳过已有链接或行内代码区间。
    private static func applyBareURLs(to attributed: inout AttributedString) {
        guard let detector = linkDetector else { return }
        let fullText = String(attributed.characters)
        guard containsHTTPPrefix(fullText) else { return }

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

    static func derivedFont(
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
