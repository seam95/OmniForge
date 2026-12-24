import AppKit
import SwiftUI

/// 正文 NSTextView 的内边距（占位文字已下沉到 NSTextView 内部按
/// `textContainerOrigin` 同源绘制，与首行文本及光标天然同位）。
private enum StickyNoteTextInset {
    static let horizontal: CGFloat = 6
    static let top: CGFloat = 8
}

/// 便签窗口内容：工具栏 → 正文编辑区 → 状态栏（SPEC 4.2）。
/// 正文用 NSTextView（点击激活应用 + 系统标准右键菜单），其余为 SwiftUI。
struct StickyNoteContentView: View {
    @ObservedObject var viewModel: StickyNoteViewModel
    let actions: () -> StickyNoteViewActions
    let stringsProvider: () -> Strings

    let onActivateForTyping: () -> Void
    let onActivateForPreview: () -> Void
    let onToolbarDragEvent: (NSEvent) -> Void
    let onResizeEvent: (NSEvent) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var toolbarWidth: CGFloat = 0
    @State private var showsReminderPanel = false
    @State private var showsFontPanel = false

    /// `debugShowsFontPanel` 仅供离屏渲染 / 预览直出档位面板打开态。
    init(
        viewModel: StickyNoteViewModel,
        actions: @escaping () -> StickyNoteViewActions,
        stringsProvider: @escaping () -> Strings,
        onActivateForTyping: @escaping () -> Void,
        onActivateForPreview: @escaping () -> Void = {},
        onToolbarDragEvent: @escaping (NSEvent) -> Void,
        onResizeEvent: @escaping (NSEvent) -> Void,
        debugShowsFontPanel: Bool = false
    ) {
        _viewModel = ObservedObject(wrappedValue: viewModel)
        self.actions = actions
        self.stringsProvider = stringsProvider
        self.onActivateForTyping = onActivateForTyping
        self.onActivateForPreview = onActivateForPreview
        self.onToolbarDragEvent = onToolbarDragEvent
        self.onResizeEvent = onResizeEvent
        _showsFontPanel = State(initialValue: debugShowsFontPanel)
    }

    private var note: StickyNote { viewModel.note }
    private var palette: StickyNotePalette { StickyNotePalette.palette(for: note.color) }
    private var strings: Strings { stringsProvider() }

    var body: some View {
        VStack(spacing: 0) {
            toolbar
                .padding(.horizontal, 8)
                .padding(.top, 6)
                .padding(.bottom, 4)
            // 折叠时收起高度并隐藏交互而非销毁正文控件，保留撤销栈（⌘Z）与滚动位置。
            VStack(spacing: 0) {
                contentBody
                statusBar
                    .padding(.leading, 10)
                    // 右侧避让右下角 16pt 缩放热区（+ 3pt 外边距），防模式按钮与缩放手势冲突。
                    .padding(.trailing, 22)
                    .padding(.vertical, 5)
            }
            .frame(maxHeight: note.collapsed ? 0 : .infinity, alignment: .top)
            .clipped()
            .opacity(note.collapsed ? 0 : 1)
            .allowsHitTesting(!note.collapsed)
            .accessibilityHidden(note.collapsed)
        }
        // 顶对齐：折叠后正文高度收为 0、只剩工具栏，默认居中会让按钮
        // 在窗口收缩动画期间先下沉再回弹；钉顶边与窗口层顶边对齐收缩一致。
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(palette.background(colorScheme: colorScheme))
        .overlay(alignment: .topTrailing) { reminderPanel }
        .overlay(alignment: .top) { fontPanel }
        .overlay(alignment: .bottomTrailing) { resizeHandle }
        .overlay(RoundedRectangle(cornerRadius: StickyNoteChrome.cornerRadius, style: .continuous)
            .strokeBorder(Color.black.opacity(colorScheme == .dark ? 0.35 : 0.12), lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: StickyNoteChrome.cornerRadius, style: .continuous))
        .contentShape(RoundedRectangle(cornerRadius: StickyNoteChrome.cornerRadius, style: .continuous))
        .omniNoFocusRing()
        .onChange(of: note.collapsed) { _, collapsed in
            if collapsed {
                showsReminderPanel = false
                showsFontPanel = false
            }
        }
        // 正文显隐与窗口收缩动画（AppKit 逐步 setFrame）时长衔接。
        .animation(.easeInOut(duration: 0.18), value: note.collapsed)
    }

    // MARK: - 工具栏

    /// 工具栏整条为拖动区（交互区铺底、控件叠上层），与常见窗口标题栏行为一致；
    /// 按住按钮以外的任意空白处即可拖动整窗。
    private var toolbar: some View {
        ZStack {
            StickyNoteInteractionRegion(onEvent: onToolbarDragEvent)
            HStack(spacing: 6) {
                // 纯装饰握把：暗示工具栏可拖，不拦截事件
                Image(systemName: "line.3.horizontal")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(palette.text(colorScheme: colorScheme).opacity(0.4))
                    .frame(width: 30, height: 22)
                    .allowsHitTesting(false)
                if toolbarWidth >= StickyNoteChrome.colorDotsCollapseWidth {
                    colorDots
                }
                Spacer(minLength: 4)
                toolbarButton(symbol: "plus", label: strings.stickyNoteNewNote) {
                    actions().onCreateNew()
                }
                pinButton
                toolbarButton(
                    symbol: note.reminderAt != nil ? "bell.fill" : "bell",
                    label: note.reminderAt != nil ? strings.stickyNoteEditReminder : strings.stickyNoteSetReminder
                ) {
                    showsFontPanel = false
                    showsReminderPanel.toggle()
                }
                fontSizeToolbarButton
                toolbarButton(
                    symbol: note.collapsed ? "chevron.down" : "chevron.up",
                    label: note.collapsed ? strings.stickyNoteExpand : strings.stickyNoteCollapse
                ) {
                    actions().onToggleCollapse(note.id)
                }
                toolbarButton(symbol: "checkmark.circle", label: strings.stickyNoteComplete) {
                    actions().onComplete(note.id)
                }
            }
        }
        .frame(height: 26)
        .background(
            GeometryReader { geo in
                Color.clear
                    .onAppear { toolbarWidth = geo.size.width }
                    .onChange(of: geo.size.width) { _, newValue in toolbarWidth = newValue }
            }
        )
    }

    private var colorDots: some View {
        HStack(spacing: 7) {
            ForEach(StickyNoteColor.allCases, id: \.self) { color in
                let dot = StickyNotePalette.palette(for: color)
                let isSelected = note.color == color
                Circle()
                    .fill(dot.swatch)
                    .frame(width: 11, height: 11)
                    .overlay(
                        Circle()
                            .strokeBorder(Color.black.opacity(0.18), lineWidth: 0.5)
                    )
                    .overlay(
                        Circle()
                            .strokeBorder(
                                palette.text(colorScheme: colorScheme).opacity(isSelected ? 0.85 : 0),
                                lineWidth: 1.5
                            )
                            .padding(-2.5)
                    )
                    .contentShape(Circle().inset(by: -4))
                    .onTapGesture { actions().onColorSelected(note.id, color) }
                    .help(colorLabel(for: color))
            }
        }
        .padding(.horizontal, 2)
    }

    private func colorLabel(for color: StickyNoteColor) -> String {
        switch color {
        case .yellow: return strings.stickyNoteColorYellow
        case .mint: return strings.stickyNoteColorMint
        case .blue: return strings.stickyNoteColorBlue
        case .pink: return strings.stickyNoteColorPink
        case .white: return strings.stickyNoteColorWhite
        }
    }

    private func toolbarButton(symbol: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(palette.text(colorScheme: colorScheme).opacity(0.8))
                .frame(width: StickyNoteChrome.toolbarButtonSize, height: StickyNoteChrome.toolbarButtonSize)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(label)
    }

    /// 字号按钮：文字「Aa」而非 SF Symbol——textformat.size 在中文系统
    /// 会渲染成汉字「大小」，与线框 symbol 族风格冲突（对齐 pinButton 专用视图先例）。
    private var fontSizeToolbarButton: some View {
        Button {
            showsReminderPanel = false
            showsFontPanel.toggle()
        } label: {
            Text("Aa")
                .font(.system(size: 12, weight: .medium, design: .rounded))
                .foregroundStyle(palette.text(colorScheme: colorScheme).opacity(0.8))
                .frame(width: StickyNoteChrome.toolbarButtonSize, height: StickyNoteChrome.toolbarButtonSize)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(strings.stickyNoteFontSize)
    }

    /// 置顶按钮：激活态为橙色圆角方块底 + 白色实心图钉（设计稿 01）。
    private var pinButton: some View {
        Button {
            actions().onTogglePin(note.id)
        } label: {
            Image(systemName: note.pinned ? "pin.fill" : "pin")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(
                    note.pinned ? Color.white : palette.text(colorScheme: colorScheme).opacity(0.8)
                )
                .frame(width: StickyNoteChrome.toolbarButtonSize, height: StickyNoteChrome.toolbarButtonSize)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(note.pinned ? StickyNoteChrome.pinActiveBackground : Color.clear)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(note.pinned ? strings.stickyNoteUnpin : strings.stickyNotePin)
    }

    // MARK: - 正文

    /// 正文区保活 `NSTextView`：切换 Markdown 预览态或折叠态时仅隐藏并禁交互，
    /// 绝不销毁编辑器实例，完整保留 ⌘Z 撤销历史与滚动位置。
    private var contentBody: some View {
        let isEditorInactive = note.collapsed || note.isMarkdownPreview
        return ZStack {
            editor(isInactive: isEditorInactive)
                .opacity(isEditorInactive ? 0 : 1)
                .allowsHitTesting(!isEditorInactive)
                .accessibilityHidden(isEditorInactive)

            if !note.collapsed && note.isMarkdownPreview {
                StickyNoteMarkdownPreviewView(
                    content: note.content,
                    emptyPlaceholder: strings.stickyNotePreviewEmpty,
                    fontSize: note.fontSize,
                    lineHeight: note.lineHeight,
                    palette: palette,
                    colorScheme: colorScheme,
                    onActivateWindow: onActivateForPreview,
                    onToggleTask: { lineIndex in
                        actions().onToggleTaskItem(note.id, lineIndex)
                    },
                    onDoubleTapToEdit: {
                        actions().onSetMarkdownPreview(note.id, false)
                    }
                )
            }
        }
    }

    private func editor(isInactive: Bool) -> some View {
        StickyNoteTextEditor(
            text: note.content,
            placeholder: strings.stickyNotePlaceholder,
            noteColor: note.color,
            fontSize: note.fontSize,
            lineHeight: note.lineHeight,
            palette: palette,
            colorScheme: colorScheme,
            isInactive: isInactive,
            onActivate: onActivateForTyping,
            onTextChange: { content in
                viewModel.markSaving()
                viewModel.updateContentLocally(content)
                actions().onContentChanged(note.id, content)
            }
        )
        .padding(.horizontal, 6)
    }

    // MARK: - 状态栏

    private var hasReminderStatus: Bool {
        note.isReminderFired || note.reminderAt != nil
    }

    private var statusBar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 4) {
                Circle()
                    .fill(viewModel.isSaving ? Color.secondary.opacity(0.5) : StickyNoteChrome.savedDotColor)
                    .frame(width: 6, height: 6)
                Text(viewModel.isSaving ? strings.stickyNoteSaving : strings.stickyNoteSaved)
                    .font(.system(size: 10))
                    .foregroundStyle(palette.text(colorScheme: colorScheme).opacity(0.6))
            }
            Spacer(minLength: 6)
            if note.isReminderFired {
                HStack(spacing: 3) {
                    Image(systemName: "bell.badge.fill")
                        .font(.system(size: 8))
                    Text(strings.stickyNoteReminderFired)
                        .font(.system(size: 10, weight: .semibold))
                        .lineLimit(1)
                }
                .foregroundStyle(palette.accent)
            } else if let reminderAt = note.reminderAt {
                HStack(spacing: 3) {
                    Image(systemName: "bell.fill")
                        .font(.system(size: 8))
                    Text(reminderStatusText(for: reminderAt))
                        .font(.system(size: 10))
                        .lineLimit(1)
                }
                .foregroundStyle(palette.accent)
            }
            markdownModeButton
        }
        .overlay(alignment: .top) {
            Rectangle()
                .fill(Color.black.opacity(colorScheme == .dark ? 0.25 : 0.08))
                .frame(height: 0.5)
        }
    }

    /// 状态栏右侧 Markdown 模式开关：窄窗口且同时存在提醒文案时收简为纯图标。
    private var markdownModeButton: some View {
        let isPreview = note.isMarkdownPreview
        let showLabel = !(toolbarWidth < StickyNoteChrome.statusBarModeLabelCollapseWidth && hasReminderStatus)
        return Button {
            actions().onToggleMarkdownPreview(note.id)
        } label: {
            HStack(spacing: 3) {
                Image(systemName: isPreview ? "pencil" : "eye")
                    .font(.system(size: 9.5, weight: .medium))
                if showLabel {
                    Text(isPreview ? strings.stickyNoteEdit : strings.stickyNotePreview)
                        .font(.system(size: 10, weight: isPreview ? .semibold : .regular))
                        .lineLimit(1)
                }
            }
            .foregroundStyle(
                isPreview
                    ? palette.accent
                    : palette.text(colorScheme: colorScheme).opacity(0.68)
            )
            .padding(.horizontal, showLabel ? 6 : 4)
            .padding(.vertical, 2)
            .background(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(isPreview ? palette.accent.opacity(0.14) : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize(horizontal: true, vertical: false)
        .layoutPriority(1)
        .help(isPreview ? strings.stickyNoteEditTooltip : strings.stickyNotePreviewTooltip)
    }

    private func reminderStatusText(for date: Date) -> String {
        let formatted = StickyNoteReminderText.displayString(for: date, now: Date(), strings: strings)
        return String(format: strings.stickyNoteReminderAtFormat, formatted)
    }

    // MARK: - 提醒面板

    @ViewBuilder
    private var reminderPanel: some View {
        if showsReminderPanel {
            StickyNoteReminderPanel(
                note: note,
                strings: strings,
                onSetReminder: { date in
                    let result = actions().onSetReminder(note.id, date)
                    if case .failure(.pastTime) = result {
                        return false
                    }
                    return true
                },
                onClearReminder: {
                    actions().onClearReminder(note.id)
                },
                onClose: { showsReminderPanel = false }
            )
            .padding(10)
            .zIndex(10)
            .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .topTrailing)))
        }
    }

    // MARK: - 字号档位面板

    /// 字号 / 行高档位面板：两行档位条（上行字号、下行行高倍数），
    /// 档位值即按钮文字（字号行以档位字号渲染为所见预览），当前档 accent 高亮，
    /// 点选即关。水平居中 + 顶部留白 34 落在工具栏下方（下拉式展开）：
    /// 面板宽恒小于最小窗宽 240，任何便签宽度下完整可点，Aa 按钮保持可见可再点关闭。
    @ViewBuilder
    private var fontPanel: some View {
        if showsFontPanel {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 4) {
                    panelRowLabel(strings.stickyNoteFontSizeLabel)
                    ForEach(StickyNote.fontSizeSteps, id: \.self) { size in
                        panelStepButton(
                            title: "\(Int(size))",
                            previewFontSize: size,
                            isCurrent: note.fontSize == size
                        ) {
                            actions().onSetFontSize(note.id, size)
                        }
                    }
                }
                HStack(spacing: 4) {
                    panelRowLabel(strings.stickyNoteLineHeight)
                    ForEach(StickyNote.lineHeightSteps, id: \.self) { multiple in
                        panelStepButton(
                            title: "\(multiple)",
                            previewFontSize: nil,
                            isCurrent: note.lineHeight == multiple
                        ) {
                            actions().onSetLineHeight(note.id, multiple)
                        }
                    }
                }
            }
            .padding(8)
            .background(.background)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .shadow(color: .black.opacity(0.25), radius: 12, y: 4)
            .padding(.top, 34)
            .zIndex(10)
            .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .top)))
        }
    }

    /// 档位条左端的小标签（「字号」/「行高」），右对齐贴近档位序列。
    private func panelRowLabel(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 10))
            .foregroundStyle(palette.text(colorScheme: colorScheme).opacity(0.55))
            .frame(width: 22, alignment: .trailing)
    }

    /// 档位按钮：`previewFontSize` 非空时以该字号渲染（字号档所见预览），
    /// 否则用固定小字号（行高倍数档）。
    private func panelStepButton(
        title: String,
        previewFontSize: CGFloat?,
        isCurrent: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button {
            action()
            showsFontPanel = false
        } label: {
            Text(title)
                .font(.system(size: previewFontSize ?? 12, weight: isCurrent ? .semibold : .regular))
                .minimumScaleFactor(0.6)
                .foregroundStyle(isCurrent ? palette.accent : palette.text(colorScheme: colorScheme).opacity(0.75))
                .frame(width: 28, height: 30)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(isCurrent ? palette.accent.opacity(0.12) : Color.clear)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: - 缩放热区

    /// 折叠条不可缩放：仅展开态显示。
    @ViewBuilder
    private var resizeHandle: some View {
        if !note.collapsed {
            StickyNoteInteractionRegion(onEvent: onResizeEvent)
                .frame(width: StickyNoteChrome.resizeHandleLength, height: StickyNoteChrome.resizeHandleLength)
                .overlay(
                    Image(systemName: "arrow.down.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(palette.text(colorScheme: colorScheme).opacity(0.5))
                        .allowsHitTesting(false)
                )
                .padding(3)
        }
    }
}

// MARK: - 提醒状态时间文本

enum StickyNoteReminderText {
    /// 「今天 10:48」（同日）或「8月29日 09:00」（跨日，按系统本地化模板）。
    static func displayString(for date: Date, now: Date, strings: Strings) -> String {
        let calendar = Calendar.current
        let formatter = DateFormatter()
        formatter.locale = .current
        if calendar.isDate(date, inSameDayAs: now) {
            formatter.timeStyle = .short
            formatter.dateStyle = .none
            return String(format: strings.stickyNoteReminderTodayFormat, formatter.string(from: date))
        }
        formatter.setLocalizedDateFormatFromTemplate("MMMdjmm")
        return formatter.string(from: date)
    }

    /// 「明早」= 次日 09:00。
    static func tomorrowMorning(from now: Date) -> Date {
        var components = Calendar.current.dateComponents([.year, .month, .day], from: now)
        components.day = (components.day ?? 0) + 1
        components.hour = 9
        components.minute = 0
        return Calendar.current.date(from: components) ?? now.addingTimeInterval(24 * 3600)
    }
}

// MARK: - 拖动 / 缩放交互区（AppKit 事件路径）

/// 透传鼠标事件的透明交互区：controller 依事件类型处理按下 / 拖动 / 松手。
/// 拖动必须走 AppKit 屏幕坐标而非 SwiftUI DragGesture（后者随窗口移动重映射，
/// 会产生反馈抖动）。
@MainActor
final class StickyNoteInteractionRegionView: NSView {
    var onEvent: ((NSEvent) -> Void)?

    override func mouseDown(with event: NSEvent) {
        onEvent?(event)
    }

    override func mouseDragged(with event: NSEvent) {
        onEvent?(event)
    }

    override func mouseUp(with event: NSEvent) {
        onEvent?(event)
    }
}

struct StickyNoteInteractionRegion: NSViewRepresentable {
    let onEvent: (NSEvent) -> Void

    func makeNSView(context: Context) -> StickyNoteInteractionRegionView {
        let view = StickyNoteInteractionRegionView()
        view.onEvent = onEvent
        return view
    }

    func updateNSView(_ view: StickyNoteInteractionRegionView, context: Context) {
        view.onEvent = onEvent
    }
}

// MARK: - 正文 NSTextView（纯文本基座 + 内建占位符 + 幂等激活）

/// 便签正文滚动容器：在布局变化（首次挂载、窗口缩放、折叠展开）时同步
/// 文档视图宽度与最小高度，杜绝初始折叠或 `.zero` 创建导致容器宽度塌缩为 0。
@MainActor
final class StickyNoteTextScrollView: NSScrollView {
    override func layout() {
        super.layout()
        syncDocumentViewGeometry()
    }

    func syncDocumentViewGeometry() {
        guard !isHidden,
              let textView = documentView as? NSTextView else { return }
        let targetWidth = contentSize.width
        let targetHeight = contentSize.height
        guard targetWidth > 0 else { return }
        if abs(textView.frame.width - targetWidth) > 0.5 {
            textView.frame.size.width = targetWidth
        }
        if abs(textView.minSize.height - targetHeight) > 0.5 {
            textView.minSize = NSSize(width: 0, height: targetHeight)
        }
        if textView.frame.height < targetHeight {
            textView.frame.size.height = targetHeight
        }
    }
}

/// 便签正文样式指纹：用于 `updateNSView` 脏检查，避免打字/保存状态切换时无条件覆写全文属性。
private struct StickyNoteEditorStyleKey: Equatable {
    let fontSize: CGFloat
    let lineHeight: Double
    let noteColor: StickyNoteColor
    let colorScheme: ColorScheme
    let placeholderText: String
}

/// 便签正文 `NSTextView`：
/// - 占位提示直接按 `textContainerOrigin` 自绘，天然与首行文字及光标同位、且随 `hasMarkedText()` 自动让位；
/// - 接受非激活窗口首次点击（`acceptsFirstMouse`），并仅在应用/窗口/第一响应者未就绪时触发激活；
/// - 排版样式一次性同步 `defaultParagraphStyle`、`typingAttributes` 与已有 `textStorage`。
@MainActor
final class StickyNoteActivatableTextView: NSTextView {
    var onActivate: (() -> Void)?
    /// 测试钩子：生产为 nil，回落 `NSApp.isActive`。
    var isAppActiveProvider: (() -> Bool)?

    var placeholderText: String = "" {
        didSet {
            if oldValue != placeholderText {
                needsDisplay = true
            }
        }
    }

    var placeholderColor: NSColor = .placeholderTextColor {
        didSet {
            if oldValue != placeholderColor {
                needsDisplay = true
            }
        }
    }

    private var currentParagraphStyle: NSParagraphStyle?

    /// 当前是否应绘制占位提示：仅在内容为空且非输入法组合态时显示。
    var shouldDrawPlaceholder: Bool {
        string.isEmpty && !hasMarkedText() && !placeholderText.isEmpty
    }

    /// 是否需要激活应用 / 便签窗口 / 聚焦本编辑框：已在编辑态时无需重复干扰。
    var needsActivationForTyping: Bool {
        let appActive = isAppActiveProvider?() ?? NSApp.isActive
        guard appActive, let window else { return true }
        return !window.isKeyWindow || window.firstResponder !== self
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func mouseDown(with event: NSEvent) {
        activateForTypingIfNeeded()
        super.mouseDown(with: event)
    }

    override func rightMouseDown(with event: NSEvent) {
        activateForTypingIfNeeded()
        super.rightMouseDown(with: event)
    }

    private func activateForTypingIfNeeded() {
        guard isEditable, needsActivationForTyping else { return }
        onActivate?()
    }

    // 组合态进入/更新/退出与正文变化均请求重绘，确保内建占位符与输入法组合串永不重叠。
    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
        needsDisplay = true
    }

    override func unmarkText() {
        super.unmarkText()
        needsDisplay = true
    }

    override func insertText(_ string: Any, replacementRange: NSRange) {
        super.insertText(string, replacementRange: replacementRange)
        needsDisplay = true
    }

    override func didChangeText() {
        super.didChangeText()
        if string.isEmpty,
           let paragraphStyle = currentParagraphStyle,
           typingAttributes[.paragraphStyle] == nil {
            typingAttributes[.paragraphStyle] = paragraphStyle
        }
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard shouldDrawPlaceholder else { return }
        let drawFont = font ?? .systemFont(ofSize: NSFont.systemFontSize)
        let attributes: [NSAttributedString.Key: Any] = [
            .font: drawFont,
            .foregroundColor: placeholderColor,
        ]
        let rect = placeholderDrawRect()
        guard rect.width > 0, rect.height > 0 else { return }
        NSAttributedString(string: placeholderText, attributes: attributes).draw(
            with: rect,
            options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine]
        )
    }

    /// 占位文字绘制区域：与文本容器原点（`textContainerOrigin` + `lineFragmentPadding`）完全一致。
    func placeholderDrawRect() -> NSRect {
        let origin = textContainerOrigin
        let padding = textContainer?.lineFragmentPadding ?? 0
        return NSRect(
            x: origin.x + padding,
            y: origin.y,
            width: max(bounds.width - (origin.x + padding) * 2, 0),
            height: max(bounds.height - origin.y * 2, 0)
        )
    }

    /// 统一应用字号、行高倍数、文字颜色与占位样式：
    /// 同时更新 `defaultParagraphStyle`、`typingAttributes` 和已有 `textStorage`，
    /// 确保空便签现打、已有内容切换行高和字号/行高联动均即时生效。
    func applyTypography(
        fontSize: CGFloat,
        lineHeight: Double,
        textColor: NSColor,
        placeholderText: String,
        placeholderColor: NSColor
    ) {
        let targetFont = NSFont.systemFont(ofSize: fontSize)
        let paragraphStyle = NSMutableParagraphStyle()
        // lineSpacing 只加在行与行之间，首行基线不动，单行占位与光标自然同位。
        paragraphStyle.lineSpacing = CGFloat((lineHeight - 1) * fontSize)
        currentParagraphStyle = paragraphStyle

        self.font = targetFont
        self.textColor = textColor
        self.insertionPointColor = textColor
        self.defaultParagraphStyle = paragraphStyle
        self.placeholderText = placeholderText
        self.placeholderColor = placeholderColor

        var updatedTyping = typingAttributes
        updatedTyping[.font] = targetFont
        updatedTyping[.foregroundColor] = textColor
        updatedTyping[.paragraphStyle] = paragraphStyle
        typingAttributes = updatedTyping

        reapplyParagraphStyleToStorage()
        needsDisplay = true
    }

    /// 将当前段落样式写回已有正文（不经过 `shouldChangeText`，不污染撤销栈）。
    func reapplyParagraphStyleToStorage() {
        guard let paragraphStyle = currentParagraphStyle,
              let storage = textStorage,
              storage.length > 0 else { return }
        let fullRange = NSRange(location: 0, length: storage.length)
        storage.beginEditing()
        storage.addAttribute(.paragraphStyle, value: paragraphStyle, range: fullRange)
        storage.endEditing()
    }

    /// 外部同步文本并保留既有 ⌘Z 撤销栈（如预览态勾选待办后的单字符变更）：
    /// 计算 UTF-16 最小差异区间并通过 AppKit 标准可撤销替换写入，而非直接覆写 `string`。
    @discardableResult
    func applyExternalTextPreservingUndo(_ newText: String) -> Bool {
        guard !hasMarkedText(), string != newText else { return false }
        let oldNS = string as NSString
        let newNS = newText as NSString
        let oldLen = oldNS.length
        let newLen = newNS.length

        var prefixLen = 0
        let minLen = min(oldLen, newLen)
        while prefixLen < minLen, oldNS.character(at: prefixLen) == newNS.character(at: prefixLen) {
            prefixLen += 1
        }

        var suffixLen = 0
        while suffixLen < (minLen - prefixLen),
              oldNS.character(at: oldLen - 1 - suffixLen) == newNS.character(at: newLen - 1 - suffixLen) {
            suffixLen += 1
        }

        let changeRange = NSRange(location: prefixLen, length: oldLen - prefixLen - suffixLen)
        let replacement = newNS.substring(with: NSRange(location: prefixLen, length: newLen - prefixLen - suffixLen))
        let previousRanges = selectedRanges
        let wasEditable = isEditable
        if !wasEditable {
            isEditable = true
        }
        defer {
            if isEditable != wasEditable {
                isEditable = wasEditable
            }
        }

        if shouldChangeText(in: changeRange, replacementString: replacement) {
            textStorage?.replaceCharacters(in: changeRange, with: replacement)
            didChangeText()
        } else {
            string = newText
        }

        let clampedRanges: [NSValue] = previousRanges.map { value in
            let range = value.rangeValue
            let location = min(range.location, newLen)
            let length = min(range.length, newLen - location)
            return NSValue(range: NSRange(location: location, length: length))
        }
        if clampedRanges.isEmpty {
            setSelectedRange(NSRange(location: newLen, length: 0))
        } else {
            selectedRanges = clampedRanges
        }
        return true
    }
}

struct StickyNoteTextEditor: NSViewRepresentable {
    let text: String
    let placeholder: String
    let noteColor: StickyNoteColor
    let fontSize: CGFloat
    let lineHeight: Double
    let palette: StickyNotePalette
    let colorScheme: ColorScheme
    let isInactive: Bool
    let onActivate: () -> Void
    let onTextChange: (String) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onTextChange: onTextChange)
    }

    func makeNSView(context: Context) -> StickyNoteTextScrollView {
        let textView = StickyNoteActivatableTextView(frame: .zero)
        textView.configureForPlainTextEditing()
        textView.onActivate = onActivate
        textView.delegate = context.coordinator
        textView.drawsBackground = false
        textView.minSize = NSSize(width: 0, height: 0)
        textView.maxSize = NSSize(
            width: CGFloat.greatestFiniteMagnitude,
            height: CGFloat.greatestFiniteMagnitude
        )
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        textView.textContainerInset = NSSize(
            width: StickyNoteTextInset.horizontal,
            height: StickyNoteTextInset.top
        )
        textView.textContainer?.lineFragmentPadding = 0
        textView.autoresizingMask = [.width]

        let scrollView = StickyNoteTextScrollView()
        scrollView.documentView = textView
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = false
        scrollView.autoresizingMask = [.width, .height]
        StickyNoteScroller.install(on: scrollView).knobColor = scrollerKnobColor

        // 首次挂载直接应用样式并写入初始正文，避免依赖二次 updateNSView 补写。
        applyStyle(to: textView, scrollView: scrollView)
        context.coordinator.lastAppliedStyleKey = currentStyleKey
        if !text.isEmpty {
            textView.string = text
            textView.reapplyParagraphStyleToStorage()
        }
        applyInactiveState(to: textView, scrollView: scrollView)
        return scrollView
    }

    func updateNSView(_ scrollView: StickyNoteTextScrollView, context: Context) {
        guard let textView = scrollView.documentView as? StickyNoteActivatableTextView else { return }
        textView.onActivate = onActivate
        context.coordinator.onTextChange = onTextChange

        let styleKey = currentStyleKey
        if context.coordinator.lastAppliedStyleKey != styleKey {
            applyStyle(to: textView, scrollView: scrollView)
            context.coordinator.lastAppliedStyleKey = styleKey
        }

        applyInactiveState(to: textView, scrollView: scrollView)

        context.coordinator.isApplyingExternalUpdate = true
        let changed = textView.applyExternalTextPreservingUndo(text)
        context.coordinator.isApplyingExternalUpdate = false
        if changed {
            textView.reapplyParagraphStyleToStorage()
            textView.needsDisplay = true
        }
    }

    private var currentStyleKey: StickyNoteEditorStyleKey {
        StickyNoteEditorStyleKey(
            fontSize: fontSize,
            lineHeight: lineHeight,
            noteColor: noteColor,
            colorScheme: colorScheme,
            placeholderText: placeholder
        )
    }

    private func applyStyle(
        to textView: StickyNoteActivatableTextView,
        scrollView: StickyNoteTextScrollView
    ) {
        let nsText = textNSColor
        textView.applyTypography(
            fontSize: fontSize,
            lineHeight: lineHeight,
            textColor: nsText,
            placeholderText: placeholder,
            placeholderColor: nsText.withAlphaComponent(0.45)
        )
        (scrollView.verticalScroller as? StickyNoteScroller)?.knobColor = scrollerKnobColor
    }

    private func applyInactiveState(
        to textView: StickyNoteActivatableTextView,
        scrollView: StickyNoteTextScrollView
    ) {
        let editable = !isInactive
        if textView.isEditable != editable {
            textView.isEditable = editable
        }
        if scrollView.isHidden != isInactive {
            scrollView.isHidden = isInactive
        }
        if !isInactive {
            scrollView.syncDocumentViewGeometry()
        }
    }

    private var textNSColor: NSColor {
        let swiftColor = palette.text(colorScheme: colorScheme)
        return NSColor(swiftColor)
    }

    /// 滚动条 knob 取便签文字色的低透明度版本，与纸质底色协调。
    private var scrollerKnobColor: NSColor {
        textNSColor.withAlphaComponent(0.32)
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var onTextChange: (String) -> Void
        var isApplyingExternalUpdate = false
        fileprivate var lastAppliedStyleKey: StickyNoteEditorStyleKey?

        init(onTextChange: @escaping (String) -> Void) {
            self.onTextChange = onTextChange
        }

        func textDidChange(_ notification: Notification) {
            guard !isApplyingExternalUpdate,
                  let textView = notification.object as? NSTextView else { return }
            onTextChange(textView.string)
        }
    }
}

// MARK: - 提醒设置面板

/// 便签内嵌提醒面板：标题栏 + 蓝色胶囊快捷项 + 精确时间 + 设置/清除（设计稿 02）。
struct StickyNoteReminderPanel: View {
    let note: StickyNote
    let strings: Strings
    /// 返回 false 表示被拒绝（过去时间），面板保持展开以提示。
    let onSetReminder: (Date) -> Bool
    let onClearReminder: () -> Void
    let onClose: () -> Void

    @State private var draftDate = Date().addingTimeInterval(15 * 60)
    @State private var showsPastTimeError = false

    /// 清除按钮红色（与管理页删除色一致）。
    private let destructiveRed = Color(red: 0.95, green: 0.35, blue: 0.32)

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 5) {
                Image(systemName: "bell.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.accentColor)
                Text(strings.stickyNoteSetReminder)
                    .font(.system(size: 12, weight: .semibold))
                Spacer()
                Button {
                    onClose()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(.secondary)
                        .frame(width: 18, height: 18)
                        .background(Circle().fill(Color.primary.opacity(0.07)))
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help(strings.stickyNoteReminderClose)
            }

            HStack(spacing: 6) {
                quickCapsule(strings.stickyNoteReminderQuick15) { applyQuick(15 * 60) }
                quickCapsule(strings.stickyNoteReminderQuick1h) { applyQuick(3600) }
                quickCapsule(strings.stickyNoteReminderQuickTomorrow) {
                    commit(StickyNoteReminderText.tomorrowMorning(from: Date()))
                }
            }

            Text(strings.stickyNoteReminderExactTime)
                .font(.system(size: 10))
                .foregroundStyle(.secondary)

            DatePicker("", selection: $draftDate)
                .datePickerStyle(.compact)
                .labelsHidden()
                .environment(\.locale, .current)

            if showsPastTimeError {
                Text(strings.stickyNoteReminderPast)
                    .font(.system(size: 11))
                    .foregroundStyle(.red)
            }

            HStack(spacing: 8) {
                Button {
                    commit(draftDate)
                } label: {
                    Text(strings.stickyNoteReminderSet)
                        .font(.system(size: 12, weight: .semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 3)
                }
                .buttonStyle(.borderedProminent)
                if note.reminderAt != nil {
                    Button {
                        onClearReminder()
                        onClose()
                    } label: {
                        Text(strings.stickyNoteReminderClear)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(destructiveRed)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 5)
                            .background(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .fill(destructiveRed.opacity(0.07))
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .strokeBorder(destructiveRed.opacity(0.35), lineWidth: 1)
                            )
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(12)
        .frame(width: 244, alignment: .leading)
        .background(.background)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .shadow(color: .black.opacity(0.25), radius: 12, y: 4)
    }

    /// 快捷项胶囊：蓝字 + 浅蓝底 + 细描边。
    private func quickCapsule(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Theme.accentColor)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(Theme.accentColor.opacity(0.08))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(Theme.accentColor.opacity(0.22), lineWidth: 1)
                )
        }
        .buttonStyle(.plain)
    }

    private func applyQuick(_ interval: TimeInterval) {
        commit(Date().addingTimeInterval(interval))
    }

    private func commit(_ date: Date) {
        let accepted = onSetReminder(date)
        if accepted {
            onClose()
        } else {
            showsPastTimeError = true
        }
    }
}
