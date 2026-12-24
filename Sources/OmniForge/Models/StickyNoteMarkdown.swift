import Foundation

/// 桌面便签精简 Markdown 块级节点模型（纯 Swift + Foundation，零视图耦合）。
struct StickyNoteMarkdownBlock: Equatable, Identifiable {
    enum Kind: Equatable {
        /// 标题（level 钳制在 1...3；4～6 级归入 3 级样式）。
        case heading(level: Int, text: String)
        /// 待办清单项；`lineIndex` 为原文 0-based 行号，用于精准回写勾选状态。
        case taskItem(lineIndex: Int, indentLevel: Int, isChecked: Bool, text: String)
        /// 无序列表项。
        case bulletItem(indentLevel: Int, text: String)
        /// 有序列表项（保留原始数字标签）。
        case orderedItem(indentLevel: Int, number: String, text: String)
        /// 引用块（连续 `>` 行以 `\n` 合并）。
        case blockquote(text: String)
        /// 围栏代码块（``` 或 ~~~；未闭合也安全按代码块渲染）。
        case codeBlock(language: String?, code: String)
        /// 分割线（`---` / `***` / `___`）。
        case thematicBreak
        /// 普通段落（保留单换行 `\n`）。
        case paragraph(text: String)
    }

    let id: Int
    let kind: Kind
}

/// 桌面便签精简 Markdown 解析器：
/// - `parseBlocks`: 块级拆分，保持待办项 0-based 行号与原文一一对应；
/// - `togglingTask`: 精准翻转指定行待办状态，保留原缩进、列表符号与换行风格；
/// - `plainSummary`: 清洗管理页与通知正文摘要中的常见 Markdown 标记。
enum StickyNoteMarkdownParser {
    private static let maxIndentLevel = 3
    private static let inlineLinkRegex = try? NSRegularExpression(
        pattern: #"\[([^\]]+)\]\((?:[^()\s]|\([^()\s]*\))+\)"#
    )
    private static let inlineCodeRegex = try? NSRegularExpression(pattern: #"`([^`]+)`"#)
    private static let boldStarRegex = try? NSRegularExpression(pattern: #"\*\*(.+?)\*\*"#)
    private static let strikethroughRegex = try? NSRegularExpression(pattern: #"~~(.+?)~~"#)
    private static let boldUnderscoreRegex = try? NSRegularExpression(
        pattern: #"(?<![A-Za-z0-9])__(.+?)__(?![A-Za-z0-9])"#
    )
    private static let italicStarRegex = try? NSRegularExpression(
        pattern: #"(?<!\*)\*([^*]+?)\*(?!\*)"#
    )
    private static let italicUnderscoreRegex = try? NSRegularExpression(
        pattern: #"(?<![A-Za-z0-9_])_([^_]+?)_(?![A-Za-z0-9_])"#
    )

    // MARK: - 块级解析

    static func parseBlocks(_ markdown: String) -> [StickyNoteMarkdownBlock] {
        let lines = splitLinesPreservingIndex(markdown)
        var blocks: [StickyNoteMarkdownBlock] = []
        var paragraphBuffer: [String] = []
        var quoteBuffer: [String] = []

        func flushParagraph() {
            guard !paragraphBuffer.isEmpty else { return }
            blocks.append(StickyNoteMarkdownBlock(id: blocks.count, kind: .paragraph(text: paragraphBuffer.joined(separator: "\n"))))
            paragraphBuffer.removeAll(keepingCapacity: true)
        }

        func flushQuote() {
            guard !quoteBuffer.isEmpty else { return }
            blocks.append(StickyNoteMarkdownBlock(id: blocks.count, kind: .blockquote(text: quoteBuffer.joined(separator: "\n"))))
            quoteBuffer.removeAll(keepingCapacity: true)
        }

        var index = 0
        while index < lines.count {
            let line = lines[index]

            // 1. 围栏代码块起始
            if let fence = parseFenceOpen(line) {
                flushParagraph()
                flushQuote()
                var codeLines: [String] = []
                index += 1
                while index < lines.count {
                    if isFenceClose(lines[index], marker: fence.marker, minLength: fence.length) {
                        index += 1
                        break
                    }
                    codeLines.append(lines[index])
                    index += 1
                }
                blocks.append(
                    StickyNoteMarkdownBlock(
                        id: blocks.count,
                        kind: .codeBlock(language: fence.language, code: codeLines.joined(separator: "\n"))
                    )
                )
                continue
            }

            // 2. 空行：结束当前段落或引用块
            if line.trimmingCharacters(in: .whitespaces).isEmpty {
                flushParagraph()
                flushQuote()
                index += 1
                continue
            }

            // 3. 分割线
            if isThematicBreak(line) {
                flushParagraph()
                flushQuote()
                blocks.append(StickyNoteMarkdownBlock(id: blocks.count, kind: .thematicBreak))
                index += 1
                continue
            }

            // 4. 标题
            if let heading = parseHeading(line) {
                flushParagraph()
                flushQuote()
                blocks.append(
                    StickyNoteMarkdownBlock(
                        id: blocks.count,
                        kind: .heading(level: heading.level, text: heading.text)
                    )
                )
                index += 1
                continue
            }

            // 5. 引用块
            if let quoteText = parseBlockquoteLine(line) {
                flushParagraph()
                quoteBuffer.append(quoteText)
                index += 1
                continue
            }

            flushQuote()

            // 6. 待办清单（须先于无序列表判定）
            if let task = parseTaskLine(line) {
                flushParagraph()
                blocks.append(
                    StickyNoteMarkdownBlock(
                        id: blocks.count,
                        kind: .taskItem(
                            lineIndex: index,
                            indentLevel: task.indentLevel,
                            isChecked: task.isChecked,
                            text: task.text
                        )
                    )
                )
                index += 1
                continue
            }

            // 7. 无序列表
            if let bullet = parseBulletLine(line) {
                flushParagraph()
                blocks.append(
                    StickyNoteMarkdownBlock(
                        id: blocks.count,
                        kind: .bulletItem(indentLevel: bullet.indentLevel, text: bullet.text)
                    )
                )
                index += 1
                continue
            }

            // 8. 有序列表
            if let ordered = parseOrderedLine(line) {
                flushParagraph()
                blocks.append(
                    StickyNoteMarkdownBlock(
                        id: blocks.count,
                        kind: .orderedItem(
                            indentLevel: ordered.indentLevel,
                            number: ordered.number,
                            text: ordered.text
                        )
                    )
                )
                index += 1
                continue
            }

            // 9. 普通段落（连续行保留单换行）
            paragraphBuffer.append(line)
            index += 1
        }

        flushParagraph()
        flushQuote()
        return blocks
    }

    // MARK: - 待办勾选精准回写

    static func togglingTask(in markdown: String, atLine lineIndex: Int) -> String {
        guard lineIndex >= 0 else { return markdown }
        var segments = splitLineSegments(markdown)
        guard lineIndex < segments.count else { return markdown }

        // 跳过围栏代码块内部：不得误改代码字面量里的 `- [ ]`。
        var activeFence: (marker: Character, length: Int)?
        for idx in 0...lineIndex {
            let content = segments[idx].content
            if let fence = activeFence {
                if isFenceClose(content, marker: fence.marker, minLength: fence.length) {
                    activeFence = nil
                }
            } else if let open = parseFenceOpen(content) {
                activeFence = (open.marker, open.length)
                if idx == lineIndex {
                    return markdown
                }
            }
        }
        guard activeFence == nil else { return markdown }

        let target = segments[lineIndex].content
        guard let replaced = toggleTaskMarker(in: target) else {
            return markdown
        }
        segments[lineIndex].content = replaced
        return segments.map { $0.content + $0.ending }.joined()
    }

    // MARK: - 管理页与通知摘要清洗

    static func plainSummary(from markdown: String) -> String {
        let lines = splitLinesPreservingIndex(markdown)
        var firstNonEmptyRaw: String?
        var firstCodeLine: String?
        var activeFence: (marker: Character, length: Int)?

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { continue }
            if firstNonEmptyRaw == nil {
                firstNonEmptyRaw = trimmed
            }

            if let fence = activeFence {
                if isFenceClose(line, marker: fence.marker, minLength: fence.length) {
                    activeFence = nil
                } else if firstCodeLine == nil {
                    firstCodeLine = trimmed
                }
                continue
            }

            if let open = parseFenceOpen(line) {
                activeFence = (open.marker, open.length)
                continue
            }

            if isThematicBreak(line) { continue }

            let withoutBlock = stripBlockPrefix(from: line)
            let cleaned = stripInlineMarkers(from: withoutBlock)
                .trimmingCharacters(in: .whitespaces)
            if !cleaned.isEmpty {
                return cleaned
            }
        }

        // 纯代码块便签优先取代码正文首行，避免退化为 ```swift；全篇仅符号时回退首个非空行。
        return firstCodeLine ?? firstNonEmptyRaw ?? ""
    }

    // MARK: - 行切分

    private struct LineSegment {
        var content: String
        let ending: String
    }

    /// 切分为仅内容行（去掉行尾 `\r` 兼容 CRLF），索引与原文 0-based 行号一一对应。
    private static func splitLinesPreservingIndex(_ text: String) -> [String] {
        guard !text.isEmpty else { return [] }
        return splitLineSegments(text).map(\.content)
    }

    /// 切分行并保留每一行原始换行符（`\r\n`、`\n` 或 `""`），用于无损回写。
    private static func splitLineSegments(_ text: String) -> [LineSegment] {
        guard !text.isEmpty else { return [] }
        var segments: [LineSegment] = []
        var lineStart = text.startIndex
        var cursor = text.startIndex

        while cursor < text.endIndex {
            let ch = text[cursor]
            // Swift 中 "\r\n" 是单一 Character（grapheme cluster），必须直接与 "\r\n" 比较。
            if ch == "\r\n" {
                let next = text.index(after: cursor)
                segments.append(LineSegment(content: String(text[lineStart..<cursor]), ending: "\r\n"))
                lineStart = next
                cursor = next
                continue
            } else if ch == "\n" {
                let next = text.index(after: cursor)
                segments.append(LineSegment(content: String(text[lineStart..<cursor]), ending: "\n"))
                lineStart = next
                cursor = next
                continue
            }
            cursor = text.index(after: cursor)
        }

        if lineStart < text.endIndex {
            segments.append(LineSegment(content: String(text[lineStart..<text.endIndex]), ending: ""))
        }
        return segments
    }

    // MARK: - 块级语法识别辅助

    private static func leadingSpacesInfo(_ line: String) -> (spaceCount: Int, tabCount: Int, afterIndent: Substring) {
        var idx = line.startIndex
        var spaces = 0
        var tabs = 0
        while idx < line.endIndex {
            let ch = line[idx]
            if ch == " " {
                spaces += 1
            } else if ch == "\t" {
                tabs += 1
            } else {
                break
            }
            idx = line.index(after: idx)
        }
        return (spaces, tabs, line[idx...])
    }

    private static func computedIndentLevel(spaces: Int, tabs: Int) -> Int {
        min(tabs + spaces / 2, maxIndentLevel)
    }

    private static func parseFenceOpen(_ line: String) -> (marker: Character, length: Int, language: String?)? {
        let info = leadingSpacesInfo(line)
        guard info.tabCount == 0, info.spaceCount <= 3 else { return nil }
        let rest = info.afterIndent
        guard let marker = rest.first, marker == "`" || marker == "~" else { return nil }
        var count = 0
        var cursor = rest.startIndex
        while cursor < rest.endIndex, rest[cursor] == marker {
            count += 1
            cursor = rest.index(after: cursor)
        }
        guard count >= 3 else { return nil }
        let infoString = rest[cursor...].trimmingCharacters(in: .whitespaces)
        // 反引号围栏的 info string 不能再包含反引号（避免把行内代码 ```foo``` 误判为代码块）。
        if marker == "`", infoString.contains("`") { return nil }
        let lang = infoString.isEmpty ? nil : infoString
        return (marker, count, lang)
    }

    private static func isFenceClose(_ line: String, marker: Character, minLength: Int) -> Bool {
        let info = leadingSpacesInfo(line)
        guard info.tabCount == 0, info.spaceCount <= 3 else { return false }
        let rest = info.afterIndent
        var count = 0
        var cursor = rest.startIndex
        while cursor < rest.endIndex, rest[cursor] == marker {
            count += 1
            cursor = rest.index(after: cursor)
        }
        guard count >= minLength else { return false }
        return rest[cursor...].trimmingCharacters(in: .whitespaces).isEmpty
    }

    private static func isThematicBreak(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard let marker = trimmed.first, marker == "-" || marker == "*" || marker == "_" else {
            return false
        }
        var markerCount = 0
        for ch in trimmed {
            if ch == marker {
                markerCount += 1
            } else if ch != " " && ch != "\t" {
                return false
            }
        }
        return markerCount >= 3
    }

    private static func parseHeading(_ line: String) -> (level: Int, text: String)? {
        let info = leadingSpacesInfo(line)
        guard info.tabCount == 0, info.spaceCount <= 3 else { return nil }
        let rest = info.afterIndent
        var level = 0
        var cursor = rest.startIndex
        while cursor < rest.endIndex, rest[cursor] == "#", level < 6 {
            level += 1
            cursor = rest.index(after: cursor)
        }
        guard level >= 1 else { return nil }
        // `#` 后必须跟至少 1 个空格/Tab 或直接到行尾
        if cursor < rest.endIndex {
            let nextChar = rest[cursor]
            guard nextChar == " " || nextChar == "\t" else { return nil }
        }
        var content = rest[cursor...].trimmingCharacters(in: .whitespaces)
        // 移除行尾可选闭合 `#`（须以空格分隔，或整段均为 `#`）
        if content.hasSuffix("#") {
            let strippedHashes = content.reversed().drop(while: { $0 == "#" })
            if strippedHashes.isEmpty {
                content = ""
            } else if let beforeHashes = strippedHashes.first, beforeHashes == " " || beforeHashes == "\t" {
                content = String(strippedHashes.reversed()).trimmingCharacters(in: .whitespaces)
            }
        }
        return (min(level, 3), content)
    }

    private static func parseBlockquoteLine(_ line: String) -> String? {
        let info = leadingSpacesInfo(line)
        guard info.tabCount == 0, info.spaceCount <= 3 else { return nil }
        let rest = info.afterIndent
        guard rest.first == ">" else { return nil }
        var cursor = rest.index(after: rest.startIndex)
        if cursor < rest.endIndex, rest[cursor] == " " {
            cursor = rest.index(after: cursor)
        }
        return String(rest[cursor...])
    }

    private struct TaskMatch {
        let indentLevel: Int
        let isChecked: Bool
        let stateIndex: String.Index
        let text: String
    }

    /// 共享待办行匹配：支持列表符后一个或多个空格/Tab（如 `-  [ ]`），返回状态位索引供精确回写。
    private static func matchTaskLine(_ line: String) -> TaskMatch? {
        let info = leadingSpacesInfo(line)
        let rest = info.afterIndent
        guard let marker = rest.first, marker == "-" || marker == "*" || marker == "+" else {
            return nil
        }
        var afterMarker = rest.index(after: rest.startIndex)
        guard afterMarker < rest.endIndex, rest[afterMarker] == " " || rest[afterMarker] == "\t" else {
            return nil
        }
        while afterMarker < rest.endIndex, rest[afterMarker] == " " || rest[afterMarker] == "\t" {
            afterMarker = rest.index(after: afterMarker)
        }
        let body = rest[afterMarker...]
        guard body.count >= 3 else { return nil }
        let openBracketIndex = body.startIndex
        let stateIndex = body.index(after: openBracketIndex)
        let closeBracketIndex = body.index(after: stateIndex)
        guard body[openBracketIndex] == "[", body[closeBracketIndex] == "]" else { return nil }
        let stateChar = body[stateIndex]
        guard stateChar == " " || stateChar == "x" || stateChar == "X" else { return nil }

        let afterBracket = body.index(after: closeBracketIndex)
        let indent = computedIndentLevel(spaces: info.spaceCount, tabs: info.tabCount)
        if afterBracket < body.endIndex {
            guard body[afterBracket] == " " || body[afterBracket] == "\t" else { return nil }
            let text = String(body[body.index(after: afterBracket)...])
            return TaskMatch(indentLevel: indent, isChecked: stateChar != " ", stateIndex: stateIndex, text: text)
        }
        return TaskMatch(indentLevel: indent, isChecked: stateChar != " ", stateIndex: stateIndex, text: "")
    }

    private static func parseTaskLine(_ line: String) -> (indentLevel: Int, isChecked: Bool, text: String)? {
        guard let match = matchTaskLine(line) else { return nil }
        return (match.indentLevel, match.isChecked, match.text)
    }

    /// 若 `line` 符合待办格式，精准将 `[ ]` ↔ `[x]`（`[X]` 转为 `[ ]`），保留其余字符原样。
    private static func toggleTaskMarker(in line: String) -> String? {
        guard let match = matchTaskLine(line) else { return nil }
        let replacement = match.isChecked ? " " : "x"
        var result = line
        result.replaceSubrange(match.stateIndex...match.stateIndex, with: replacement)
        return result
    }

    private static func parseBulletLine(_ line: String) -> (indentLevel: Int, text: String)? {
        let info = leadingSpacesInfo(line)
        let rest = info.afterIndent
        guard let marker = rest.first, marker == "-" || marker == "*" || marker == "+" else {
            return nil
        }
        let afterMarker = rest.index(after: rest.startIndex)
        guard afterMarker < rest.endIndex, rest[afterMarker] == " " || rest[afterMarker] == "\t" else {
            return nil
        }
        let text = String(rest[rest.index(after: afterMarker)...])
        return (computedIndentLevel(spaces: info.spaceCount, tabs: info.tabCount), text)
    }

    private static func parseOrderedLine(_ line: String) -> (indentLevel: Int, number: String, text: String)? {
        let info = leadingSpacesInfo(line)
        let rest = info.afterIndent
        var cursor = rest.startIndex
        while cursor < rest.endIndex, rest[cursor].isASCII, rest[cursor].isNumber {
            cursor = rest.index(after: cursor)
        }
        guard cursor > rest.startIndex, cursor < rest.endIndex else { return nil }
        let delimiter = rest[cursor]
        guard delimiter == "." || delimiter == ")" else { return nil }
        let afterDelimiter = rest.index(after: cursor)
        guard afterDelimiter < rest.endIndex, rest[afterDelimiter] == " " || rest[afterDelimiter] == "\t" else {
            return nil
        }
        let number = String(rest[rest.startIndex..<cursor])
        let text = String(rest[rest.index(after: afterDelimiter)...])
        return (computedIndentLevel(spaces: info.spaceCount, tabs: info.tabCount), number, text)
    }

    // MARK: - 摘要清洗辅助

    private static func stripBlockPrefix(from line: String) -> String {
        if let heading = parseHeading(line) {
            return heading.text
        }
        if let quote = parseBlockquoteLine(line) {
            // 支持嵌套 `> > `
            return stripBlockPrefix(from: quote)
        }
        if let task = parseTaskLine(line) {
            return task.text
        }
        if let bullet = parseBulletLine(line) {
            return bullet.text
        }
        if let ordered = parseOrderedLine(line) {
            return ordered.text
        }
        return line.trimmingCharacters(in: .whitespaces)
    }

    /// 剥除常见行内标记：先占位保护行内代码字面量（避免误剥 `` `a * b * c` `` 内星号），
    /// 并保留词内下划线（如 `foo_bar_baz`）。
    private static func stripInlineMarkers(from text: String) -> String {
        var result = text
        var codePlaceholders: [(token: String, value: String)] = []

        // 1. 先保护行内代码 `code`
        if let regex = inlineCodeRegex {
            let nsString = result as NSString
            let matches = regex.matches(in: result, range: NSRange(location: 0, length: nsString.length))
            if !matches.isEmpty {
                var rebuilt = ""
                var cursor = 0
                for match in matches {
                    if match.range.location > cursor {
                        rebuilt += nsString.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
                    }
                    let token = "\u{E000}CODE\(codePlaceholders.count)\u{E001}"
                    codePlaceholders.append((token, nsString.substring(with: match.range(at: 1))))
                    rebuilt += token
                    cursor = match.range.location + match.range.length
                }
                if cursor < nsString.length {
                    rebuilt += nsString.substring(with: NSRange(location: cursor, length: nsString.length - cursor))
                }
                result = rebuilt
            }
        }

        // 2. 链接 [文字](url) -> 文字
        if let regex = inlineLinkRegex {
            let range = NSRange(result.startIndex..<result.endIndex, in: result)
            result = regex.stringByReplacingMatches(in: result, range: range, withTemplate: "$1")
        }

        // 3. 粗体 / 删除线 / 斜体
        for regex in [boldStarRegex, strikethroughRegex, boldUnderscoreRegex, italicStarRegex, italicUnderscoreRegex].compactMap({ $0 }) {
            let range = NSRange(result.startIndex..<result.endIndex, in: result)
            result = regex.stringByReplacingMatches(in: result, range: range, withTemplate: "$1")
        }

        // 4. 还原行内代码原始文本
        for placeholder in codePlaceholders {
            result = result.replacingOccurrences(of: placeholder.token, with: placeholder.value)
        }
        return result
    }
}
