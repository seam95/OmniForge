import AppKit

/// 纯文本多行编辑框的 AppKit 统一基座配置与安全回写工具。
///
/// AppKit 的 `NSTextView` 默认按富文本文档编辑器初始化，会从系统偏好继承
/// 智能引号（英文 `"`/`'` 在中文系统下会变成全角弯引号 `“`/`”`）、智能破折号
/// （`--` → `—`）、自动文本替换、拼写/语法检查与智能删改空格。便签与翻译原文框
/// 都需要「所键即所得」的纯文本输入体验，在此统一收口关闭。
extension NSTextView {
    /// 配置为「所键即所得」的纯文本编辑模式：关闭全部自动文本改写、拼写/语法干预与富文本附属面板。
    func configureForPlainTextEditing() {
        isRichText = false
        importsGraphics = false
        allowsUndo = true
        usesFontPanel = false
        usesRuler = false
        isAutomaticQuoteSubstitutionEnabled = false
        isAutomaticDashSubstitutionEnabled = false
        isAutomaticTextReplacementEnabled = false
        isAutomaticSpellingCorrectionEnabled = false
        isContinuousSpellCheckingEnabled = false
        isGrammarCheckingEnabled = false
        isAutomaticTextCompletionEnabled = false
        isAutomaticLinkDetectionEnabled = false
        isAutomaticDataDetectionEnabled = false
        smartInsertDeleteEnabled = false
        enabledTextCheckingTypes = 0
    }

    /// 安全的外部文本回写：
    /// - 输入法组合态（marked text）期间绝不回写，避免清空未确认拼音、打断输入法会话；
    /// - 文本一致时跳过，避免破坏撤销栈与编辑会话；
    /// - 恢复选区前按新文本 UTF-16 长度钳制，杜绝外部文本缩短时的 `NSRangeException` 越界崩溃。
    @discardableResult
    func replaceTextPreservingClampedSelection(_ newText: String) -> Bool {
        guard !hasMarkedText(), string != newText else { return false }
        let previousRanges = selectedRanges
        string = newText
        let maxLength = (newText as NSString).length
        let clampedRanges: [NSValue] = previousRanges.map { value in
            let range = value.rangeValue
            let location = min(range.location, maxLength)
            let length = min(range.length, maxLength - location)
            return NSValue(range: NSRange(location: location, length: length))
        }
        if clampedRanges.isEmpty {
            setSelectedRange(NSRange(location: maxLength, length: 0))
        } else {
            selectedRanges = clampedRanges
        }
        return true
    }
}
