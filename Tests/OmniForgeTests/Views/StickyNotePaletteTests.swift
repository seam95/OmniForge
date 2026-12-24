import XCTest
import SwiftUI
@testable import OmniForge

final class StickyNotePaletteTests: XCTestCase {
    private func components(of color: Color) -> (r: CGFloat, g: CGFloat, b: CGFloat) {
        let ns = NSColor(color).usingColorSpace(.sRGB)!
        return (ns.redComponent, ns.greenComponent, ns.blueComponent)
    }

    private func luminance(of color: Color) -> CGFloat {
        let c = components(of: color)
        return 0.2126 * c.r + 0.7152 * c.g + 0.0722 * c.b
    }

    /// WCAG 相对亮度（线性化后加权），用于计算前景/背景对比度。
    private func relativeLuminance(of color: Color) -> CGFloat {
        let c = components(of: color)
        func linearized(_ channel: CGFloat) -> CGFloat {
            channel <= 0.03928 ? channel / 12.92 : pow((channel + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linearized(c.r) + 0.7152 * linearized(c.g) + 0.0722 * linearized(c.b)
    }

    private func contrastRatio(_ a: Color, _ b: Color) -> CGFloat {
        let la = relativeLuminance(of: a)
        let lb = relativeLuminance(of: b)
        return (max(la, lb) + 0.05) / (min(la, lb) + 0.05)
    }

    private func assertEqual(_ a: Color, _ b: Color, accuracy: CGFloat = 0.01, file: StaticString = #filePath, line: UInt = #line) {
        let ca = components(of: a)
        let cb = components(of: b)
        XCTAssertEqual(ca.r, cb.r, accuracy: accuracy, file: file, line: line)
        XCTAssertEqual(ca.g, cb.g, accuracy: accuracy, file: file, line: line)
        XCTAssertEqual(ca.b, cb.b, accuracy: accuracy, file: file, line: line)
    }

    func test_allCases_includesWhiteLast() {
        XCTAssertEqual(StickyNoteColor.allCases, [.yellow, .mint, .blue, .pink, .white])
        XCTAssertEqual(StickyNoteColor.white.rawValue, "white")
    }

    func test_whiteRawValue_decodesFromPersistedValue() throws {
        let decoded = try JSONDecoder().decode(StickyNoteColor.self, from: Data("\"white\"".utf8))
        XCTAssertEqual(decoded, .white)
        let encoded = try JSONEncoder().encode(StickyNoteColor.white)
        XCTAssertEqual(String(data: encoded, encoding: .utf8), "\"white\"")
    }

    func test_whitePalette_lightModeIsPureWhiteWithReadableTextAndAccent() {
        let palette = StickyNotePalette.palette(for: .white)

        assertEqual(palette.backgroundLight, Color(red: 1, green: 1, blue: 1))
        XCTAssertGreaterThanOrEqual(
            contrastRatio(palette.textLight, palette.backgroundLight), 7.0,
            "亮色白便签正文需满足高对比可读"
        )
        XCTAssertGreaterThanOrEqual(
            contrastRatio(palette.accent, palette.backgroundLight), 3.5,
            "白底上的强调色需具备可读对比度"
        )
        assertEqual(palette.swatch, Color(red: 1, green: 1, blue: 1))
        XCTAssertGreaterThan(luminance(of: palette.swatch), 0.95, "白色主题色点应为白色")
    }

    func test_whitePalette_darkModeUsesDarkBackgroundWithLightText() {
        let palette = StickyNotePalette.palette(for: .white)

        XCTAssertLessThan(luminance(of: palette.backgroundDark), 0.25, "暗色白便签沿用暗纸背")
        XCTAssertGreaterThan(luminance(of: palette.textDark), 0.80, "暗色白便签正文需为浅色")
        XCTAssertGreaterThanOrEqual(
            contrastRatio(palette.textDark, palette.backgroundDark), 7.0,
            "暗色白便签正文需满足高对比可读"
        )
    }

    func test_existingPalettes_keepAccentAsSwatch() {
        for color in StickyNoteColor.allCases where color != .white {
            let palette = StickyNotePalette.palette(for: color)
            assertEqual(palette.swatch, palette.accent, file: #filePath, line: #line)
        }
    }

    func test_whiteColorTooltip_isLocalizedInChineseAndEnglish() {
        XCTAssertEqual(Strings.zhHans.stickyNoteColorWhite, "设为纯白便签")
        XCTAssertEqual(Strings.en.stickyNoteColorWhite, "Set white note")
    }

    func test_markdownDerivedColors_existForAllPalettesInLightAndDarkModes() {
        for color in StickyNoteColor.allCases {
            let palette = StickyNotePalette.palette(for: color)
            for scheme in [ColorScheme.light, ColorScheme.dark] {
                XCTAssertNotNil(NSColor(palette.codeBackground(colorScheme: scheme)).usingColorSpace(.sRGB))
                XCTAssertNotNil(NSColor(palette.codeBorder(colorScheme: scheme)).usingColorSpace(.sRGB))
                XCTAssertNotNil(NSColor(palette.quoteBar(colorScheme: scheme)).usingColorSpace(.sRGB))
                XCTAssertNotNil(NSColor(palette.dividerColor(colorScheme: scheme)).usingColorSpace(.sRGB))
                XCTAssertNotNil(NSColor(palette.linkColor(colorScheme: scheme)).usingColorSpace(.sRGB))
                XCTAssertNotNil(NSColor(palette.checkboxUncheckedColor(colorScheme: scheme)).usingColorSpace(.sRGB))
            }
        }
    }

    func test_markdownPreviewStrings_areNonEmptyInChineseAndEnglish() {
        for strings in [Strings.zhHans, Strings.en] {
            XCTAssertFalse(strings.stickyNotePreview.isEmpty)
            XCTAssertFalse(strings.stickyNoteEdit.isEmpty)
            XCTAssertFalse(strings.stickyNotePreviewTooltip.isEmpty)
            XCTAssertFalse(strings.stickyNoteEditTooltip.isEmpty)
            XCTAssertFalse(strings.stickyNotePreviewEmpty.isEmpty)
        }
    }
}
