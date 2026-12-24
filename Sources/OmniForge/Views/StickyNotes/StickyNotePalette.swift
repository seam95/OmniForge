import SwiftUI

/// 五色便签语义色板（燕麦黄/灰绿/石灰蓝/陶粉低饱和纸质色系 + 纯白）。
/// 亮色为设计稿给定 hex；暗色为同色相低明度纸背 + 底色压暗文字；
/// accent 用于选中高亮环、状态栏提醒文字与字号面板选中项（陶粉 accent 为按其余三色明度规律推得的补值）；
/// swatch 用于色点与列表色条，默认等同 accent，白色主题单独使用纯白。
struct StickyNotePalette {
    let backgroundLight: Color
    let backgroundDark: Color
    let accent: Color
    let textLight: Color
    let textDark: Color
    let swatch: Color

    init(
        backgroundLight: Color,
        backgroundDark: Color,
        accent: Color,
        textLight: Color,
        textDark: Color,
        swatch: Color? = nil
    ) {
        self.backgroundLight = backgroundLight
        self.backgroundDark = backgroundDark
        self.accent = accent
        self.textLight = textLight
        self.textDark = textDark
        self.swatch = swatch ?? accent
    }

    func background(colorScheme: ColorScheme) -> Color {
        colorScheme == .dark ? backgroundDark : backgroundLight
    }

    func text(colorScheme: ColorScheme) -> Color {
        colorScheme == .dark ? textDark : textLight
    }

    // MARK: - Markdown 预览派生色

    func codeBackground(colorScheme: ColorScheme) -> Color {
        text(colorScheme: colorScheme).opacity(colorScheme == .dark ? 0.11 : 0.07)
    }

    func codeBorder(colorScheme: ColorScheme) -> Color {
        text(colorScheme: colorScheme).opacity(colorScheme == .dark ? 0.16 : 0.10)
    }

    func quoteBar(colorScheme: ColorScheme) -> Color {
        accent.opacity(colorScheme == .dark ? 0.85 : 0.75)
    }

    func dividerColor(colorScheme: ColorScheme) -> Color {
        text(colorScheme: colorScheme).opacity(colorScheme == .dark ? 0.22 : 0.15)
    }

    /// 链接色：在五套纸质色板亮暗 10 态下均保持清晰可辨。
    func linkColor(colorScheme: ColorScheme) -> Color {
        colorScheme == .dark
            ? Color(red: 0.46, green: 0.72, blue: 0.98)
            : Color(red: 0.14, green: 0.44, blue: 0.78)
    }

    func checkboxUncheckedColor(colorScheme: ColorScheme) -> Color {
        text(colorScheme: colorScheme).opacity(0.45)
    }

    static func palette(for color: StickyNoteColor) -> StickyNotePalette {
        switch color {
        case .yellow:
            // 燕麦黄：底 #F0E7D2 / 正文 #6B5B38 / accent #AE9159
            return StickyNotePalette(
                backgroundLight: Color(red: 0.941, green: 0.906, blue: 0.824),
                backgroundDark: Color(red: 0.29, green: 0.25, blue: 0.15),
                accent: Color(red: 0.682, green: 0.569, blue: 0.349),
                textLight: Color(red: 0.420, green: 0.357, blue: 0.220),
                textDark: Color(red: 0.89, green: 0.86, blue: 0.79)
            )
        case .mint:
            // 灰绿：底 #DCE5D5 / 正文 #4A5F43 / accent #7A9A70
            return StickyNotePalette(
                backgroundLight: Color(red: 0.863, green: 0.898, blue: 0.835),
                backgroundDark: Color(red: 0.14, green: 0.24, blue: 0.18),
                accent: Color(red: 0.478, green: 0.604, blue: 0.439),
                textLight: Color(red: 0.290, green: 0.373, blue: 0.263),
                textDark: Color(red: 0.83, green: 0.87, blue: 0.80)
            )
        case .blue:
            // 石灰蓝：底 #D9DFE6 / 正文 #42536B / accent #7285A0
            return StickyNotePalette(
                backgroundLight: Color(red: 0.851, green: 0.875, blue: 0.902),
                backgroundDark: Color(red: 0.15, green: 0.21, blue: 0.31),
                accent: Color(red: 0.447, green: 0.522, blue: 0.627),
                textLight: Color(red: 0.259, green: 0.325, blue: 0.420),
                textDark: Color(red: 0.83, green: 0.86, blue: 0.89)
            )
        case .pink:
            // 陶粉：底 #EBDDD8 / 正文 #7A4E44 / accent #A87467（推定值）
            return StickyNotePalette(
                backgroundLight: Color(red: 0.922, green: 0.867, blue: 0.847),
                backgroundDark: Color(red: 0.29, green: 0.18, blue: 0.16),
                accent: Color(red: 0.659, green: 0.455, blue: 0.404),
                textLight: Color(red: 0.478, green: 0.306, blue: 0.267),
                textDark: Color(red: 0.88, green: 0.84, blue: 0.83)
            )
        case .white:
            // 纯白：底 #FFFFFF / 正文 #37363A / accent #7C7C82（中性灰，白底可读）/ 色点 #FFFFFF
            return StickyNotePalette(
                backgroundLight: Color(red: 1.0, green: 1.0, blue: 1.0),
                backgroundDark: Color(red: 0.173, green: 0.173, blue: 0.180),
                accent: Color(red: 0.486, green: 0.486, blue: 0.510),
                textLight: Color(red: 0.216, green: 0.212, blue: 0.227),
                textDark: Color(red: 0.925, green: 0.925, blue: 0.941),
                swatch: Color(red: 1.0, green: 1.0, blue: 1.0)
            )
        }
    }
}

/// 便签窗口的视觉常量。
enum StickyNoteChrome {
    /// 窗口圆角半径（Big Sur 连续曲线卡片，与系统窗口阴影配合）。
    static let cornerRadius: CGFloat = 14
    /// 右下角缩放热区边长。
    static let resizeHandleLength: CGFloat = 16
    /// 工具栏按钮通用尺寸。
    static let toolbarButtonSize: CGFloat = 22
    /// 窄窗口时色点组收起的宽度阈值；五色点组（约 87pt）+ 握把 + 六个工具按钮所需宽度。
    static let colorDotsCollapseWidth: CGFloat = 304
    /// 窄窗口且同时显示提醒状态时，状态栏「预览 / 编辑」开关收简为纯图标的宽度阈值。
    static let statusBarModeLabelCollapseWidth: CGFloat = 270
    /// 置顶激活态按钮的橙色底（白图标压其上）。
    static let pinActiveBackground = Color(red: 0.96, green: 0.62, blue: 0.04)
    /// 状态栏「已保存」指示绿点。
    static let savedDotColor = Color(red: 0.20, green: 0.78, blue: 0.35)
}
