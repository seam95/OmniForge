import AppKit
import Carbon
import NaturalLanguage
import SwiftUI

struct ClipboardHistoryView: View {
    @ObservedObject var history: ClipboardHistoryManager
    @ObservedObject var l10n: L10n
    @ObservedObject var uiState: ClipboardOverlayState
    let onRequestClose: () -> Void
    /// 双击粘贴：回调给 ClipboardWindowController 走统一的粘贴链路（含焦点恢复）。
    let onPasteEntry: (ClipboardEntry) -> Void

    @State private var loadedEntryCount: Int = 15
    @State private var containerHeight: CGFloat = 0
    @State private var contentHeight: CGFloat = 0
    @State private var scrollOffsetY: CGFloat = 0
    @State private var isListHovered: Bool = false

    private struct SelectedTextDetail {
        let entryID: UUID
        let contentHash: Data?
        let text: String?
        let characterCount: Int
        /// `nil` 表示长文本词数正在后台统计。
        let wordCount: Int?
    }

    // 派生数据缓存：避免每次 body 重算都重新过滤/分组（hover、选中变化等都会触发 body 重算）
    @State private var filteredCache: [ClipboardEntry]?
    @State private var groupedCache: [ClipboardHistoryGroup]?
    /// 选中文本详情缓存：避免同一帧详情正文与字数统计重复同步查库和重复分词。
    @State private var selectedTextDetailCache: SelectedTextDetail?
    @State private var wordCountTask: Task<Void, Never>?
    @State private var rowTapDetector = RowTapClickDetector()
    @FocusState private var isSearchFocused: Bool
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.displayScale) private var displayScale

    private static let detailTimeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter
    }()

    private static let byteFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useKB, .useMB]
        formatter.countStyle = .file
        return formatter
    }()

    private static let initialLoadCount = 15
    private static let loadMoreBatchCount = 15
    private static let loadMoreTriggerDistance = 5
    private static let syncWordCountLimit = 4_000

    private var filteredEntries: [ClipboardEntry] {
        if let filteredCache { return filteredCache }
        let matchingIDs = history.matchingEntryIDs(for: uiState.searchText)
        return uiState.filteredEntries(from: history.entries, matchingIDs: matchingIDs)
    }

    private var visibleEntries: [ClipboardEntry] {
        return Array(filteredEntries.prefix(loadedEntryCount))
    }

    private var groupedEntries: [ClipboardHistoryGroup] {
        if let groupedCache { return groupedCache }
        return ClipboardHistoryGrouper.groups(entries: visibleEntries)
    }

    private var selectedEntry: ClipboardEntry? {
        guard let selectedEntryID = uiState.selectedEntryID else { return nil }
        return history.entries.first { $0.id == selectedEntryID }
    }

    private var pasteTargetAppName: String {
        if let name = uiState.pasteTargetAppName, !name.isEmpty {
            return name
        }
        return l10n.s.clipboardPasteUnknown
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
                .padding(.horizontal, 16)
                .padding(.vertical, 10)

            Rectangle()
                .fill(Color.primary.opacity(colorScheme == .dark ? 0.08 : 0.05))
                .frame(height: 1)

            contentArea

            Rectangle()
                .fill(Color.primary.opacity(colorScheme == .dark ? 0.08 : 0.05))
                .frame(height: 1)

            footer
        }
        .onAppear {
            rowTapDetector.reset()
            rebuildDerivedState()
            refreshSelectedTextDetail()
            focusSearchField()
        }
        .onDisappear {
            wordCountTask?.cancel()
            wordCountTask = nil
        }
        .onChange(of: history.entries) { _, _ in
            rebuildDerivedState()
            refreshSelectedTextDetail()
        }
        .onChange(of: uiState.searchText) { _, _ in
            rebuildDerivedState()
            refreshSelectedTextDetail()
        }
        .onChange(of: uiState.filter) { _, _ in
            rebuildDerivedState()
            refreshSelectedTextDetail()
        }
        .onChange(of: uiState.selectedEntryID) { _, _ in
            refreshSelectedTextDetail()
        }
        .onChange(of: loadedEntryCount) { _, _ in
            rebuildVisibleAndGroupedOnly()
        }
        .onChange(of: uiState.searchFocusToken) { _, _ in
            focusSearchField()
        }
    }

    private var footer: some View {
        HStack {
            Text(l10n.s.clipboardTitle)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary)

            Spacer()

            pasteHint
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
    }

    private var headerBar: some View {
        HStack(spacing: 12) {
            searchField
            filterMenu
        }
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(.secondary)

            TextField(l10n.s.clipboardSearch, text: $uiState.searchText)
                .textFieldStyle(.plain)
                .font(.system(size: 14))
                .focused($isSearchFocused)

            if !uiState.searchText.isEmpty {
                Button(action: { uiState.searchText = "" }) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 14))
                        .foregroundStyle(.secondary.opacity(0.6))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.primary.opacity(0.06))
        )
    }

    private var filterMenu: some View {
        Menu {
            ForEach(ClipboardFilter.allCases) { item in
                Button {
                    uiState.filter = item
                } label: {
                    if uiState.filter == item {
                        Text("✓  \(item.label(in: l10n.s))")
                    } else {
                        Text("    \(item.label(in: l10n.s))")
                    }
                }
            }
        } label: {
            HStack(spacing: 5) {
                Text(uiState.filter.label(in: l10n.s))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.primary)

                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7.5)
            .background(
                RoundedRectangle(cornerRadius: Theme.Radius.row, style: .continuous)
                    .fill(Color.primary.opacity(colorScheme == .dark ? 0.08 : 0.05))
            )
            .overlay(
                RoundedRectangle(cornerRadius: Theme.Radius.row, style: .continuous)
                    .strokeBorder(Color.primary.opacity(colorScheme == .dark ? 0.08 : 0.05), lineWidth: 1)
            )
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
    }

    private var contentArea: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                if history.storageError != nil {
                    // 存储错误态（审查 R19）：不再伪装空历史，提示 + 重试；
                    // 技术细节经 accessibility 携带，不直接展示原始错误串。
                    HStack(spacing: 8) {
                        Image(systemName: "externaldrive.badge.exclamationmark")
                            .foregroundStyle(.orange)
                        Text(l10n.s.clipboardStorageError)
                            .font(Theme.Stats.font11Regular)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                        Spacer(minLength: 0)
                        Button(l10n.s.clipboardStorageRetry) {
                            history.retryLoading()
                        }
                        .font(Theme.Stats.font12Medium)
                        .buttonStyle(.link)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .accessibilityLabel(Text(l10n.s.clipboardStorageError))
                    Rectangle()
                        .fill(Color.primary.opacity(colorScheme == .dark ? 0.08 : 0.05))
                        .frame(height: 1)
                }
                historyList
                    .frame(width: 270)
            }
            .frame(width: 270)

            Rectangle()
                .fill(Color.primary.opacity(colorScheme == .dark ? 0.08 : 0.05))
                .frame(width: 1)

            detailPane
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var detailPane: some View {
        Group {
            if let entry = selectedEntry {
                VStack(spacing: 0) {
                    detailPreview(entry)
                        .frame(maxHeight: .infinity)

                    Rectangle()
                        .fill(Color.primary.opacity(colorScheme == .dark ? 0.08 : 0.05))
                        .frame(height: 1)

                    detailInfo(entry)
                        .frame(height: 170)
                }
            } else {
                VStack(spacing: 12) {
                    Image(systemName: "clipboard")
                        .font(.system(size: 44))
                        .foregroundStyle(.tertiary)
                    Text(l10n.s.clipboardEmpty)
                        .font(.system(size: 15))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private var pasteHint: some View {
        HStack(spacing: 10) {
            Text(l10n.s.clipboardPasteHint)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.secondary)

            Text(pasteTargetAppName)
                .font(.system(size: 12, weight: .regular))
                .foregroundStyle(.primary)
                .lineLimit(1)

            Image(systemName: "return")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(.thinMaterial)
        )
    }

    private var historyList: some View {
        ScrollViewReader { proxy in
            GeometryReader { containerGeo in
                ZStack(alignment: .trailing) {
                    ScrollView(showsIndicators: false) {
                        GeometryReader { contentGeo in
                            Color.clear.preference(
                                key: ScrollOffsetPreferenceKey.self,
                                value: contentGeo.frame(in: .named("historyScrollSpace")).minY
                            )
                        }
                        .frame(height: 0)

                        LazyVStack(alignment: .leading, spacing: 3) {
                            if groupedEntries.isEmpty {
                                Text(l10n.s.clipboardEmpty)
                                    .font(.system(size: 14))
                                    .foregroundStyle(.secondary)
                                    .padding(.top, 28)
                                    .frame(maxWidth: .infinity, alignment: .center)
                            } else {
                                ForEach(groupedEntries, id: \.section) { group in
                                    sectionHeader(title: group.section.title(in: l10n.s))
                                        .padding(.horizontal, 10)
                                        .padding(.top, 8)
                                        .padding(.bottom, 2)

                                    ForEach(group.entries) { entry in
                                        ClipboardHistoryRow(
                                            entry: entry,
                                            isSelected: uiState.selectedEntryID == entry.id,
                                            pasteActionTitle: l10n.s.clipboardActionPaste,
                                            onTap: {
                                                handleRowTap(for: entry)
                                            },
                                            onPaste: {
                                                uiState.selectedEntryID = entry.id
                                                pasteEntry(entry)
                                            },
                                            onAppear: {
                                                loadMoreIfNeeded(currentEntry: entry)
                                            }
                                        )
                                        .id(entry.id)
                                    }
                                }
                            }
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 6)
                        .background(
                            GeometryReader { contentGeo in
                                Color.clear.preference(
                                    key: ContentHeightPreferenceKey.self,
                                    value: contentGeo.size.height
                                )
                            }
                        )
                    }
                    .coordinateSpace(name: "historyScrollSpace")
                    .onPreferenceChange(ScrollOffsetPreferenceKey.self) { value in
                        scrollOffsetY = value
                    }
                    .onPreferenceChange(ContentHeightPreferenceKey.self) { value in
                        contentHeight = value
                    }

                    // 纯悬浮胶囊滑块：无白色槽底色、无直角、细腻半透明
                    if contentHeight > containerHeight && containerHeight > 0 {
                        floatingScrollbar(containerHeight: containerHeight)
                    }
                }
                .onAppear {
                    containerHeight = containerGeo.size.height
                }
                .onChange(of: containerGeo.size.height) { _, newHeight in
                    containerHeight = newHeight
                }
            }
            .onHover { hovering in
                withAnimation(Theme.Animation.hover) {
                    isListHovered = hovering
                }
            }
            .onAppear {
                resetLoadedEntriesForNewSession()
                updateSelectionIfNeeded()
                scrollToTop(proxy: proxy, animated: false)
            }
            .onChange(of: uiState.sessionResetToken) { _, _ in
                rowTapDetector.reset()
                resetLoadedEntriesForNewSession()
                updateSelectionIfNeeded()
                scrollToTop(proxy: proxy, animated: false)
            }
            // 键盘导航由 ClipboardWindowController 更新 selectedEntryID + keyboardSelectionToken；
            // View 只负责扩容懒加载窗口并滚动到选中项。
            .onChange(of: uiState.keyboardSelectionToken) { _, _ in
                ensureSelectedEntryLoaded()
                guard let selectedEntryID = uiState.selectedEntryID else { return }
                withAnimation(.easeInOut(duration: 0.12)) {
                    proxy.scrollTo(selectedEntryID)
                }
            }
        }
    }

    private func floatingScrollbar(containerHeight: CGFloat) -> some View {
        let rawThumbHeight = (containerHeight / max(contentHeight, 1)) * containerHeight
        let thumbHeight = min(max(rawThumbHeight, 28), containerHeight - 16)
        let maxScroll = max(contentHeight - containerHeight, 1)
        let progress = min(max(-scrollOffsetY / maxScroll, 0), 1)
        let travelDistance = containerHeight - thumbHeight - 8
        let offsetY = 4 + progress * travelDistance

        return Capsule()
            .fill(Color.primary.opacity(isListHovered ? 0.32 : 0.18))
            .frame(width: 3.5, height: thumbHeight)
            .offset(y: offsetY - containerHeight / 2 + thumbHeight / 2)
            .padding(.trailing, 2.5)
            .allowsHitTesting(false)
            .animation(Theme.Animation.snappy, value: offsetY)
    }

    private func sectionHeader(title: String) -> some View {
        Text(title)
            .font(.system(size: 11.5, weight: .semibold))
            .foregroundStyle(.secondary)
            .textCase(nil)
    }

    private func detailPreview(_ entry: ClipboardEntry) -> some View {
        detailContent(entry)
            .padding(14)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func detailInfo(_ entry: ClipboardEntry) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            detailGroupHeader
                .padding(.bottom, 2)

            VStack(spacing: 6) {
                metadataRow(
                    title: l10n.s.clipboardDetailSource,
                    value: entry.sourceAppName ?? "-"
                )
                metadataRow(
                    title: l10n.s.clipboardDetailType,
                    value: entry.type.label(in: l10n.s)
                )
                if let dimensionLabel = dimensionDescription(for: entry) {
                    metadataRow(
                        title: l10n.s.clipboardDetailDimensions,
                        value: dimensionLabel
                    )
                }
                if let sizeLabel = sizeDescription(for: entry) {
                    metadataRow(
                        title: l10n.s.clipboardDetailSize,
                        value: sizeLabel
                    )
                }
                metadataRow(
                    title: l10n.s.clipboardDetailCharacters,
                    value: metadataDescription(for: entry)
                )
                metadataRow(
                    title: l10n.s.clipboardDetailTime,
                    value: formattedTime(entry.createdAt)
                )
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func metadataRow(title: String, value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 14) {
            Text(title)
                .font(.system(size: 11.5, weight: .regular))
                .foregroundStyle(.secondary)
                .frame(width: 70, alignment: .leading)

            Text(value)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func detailContent(_ entry: ClipboardEntry) -> some View {
        Group {
            switch entry.content {
            case .text:
                if let text = fullText(for: entry) {
                    SelectableTextView(text: text, font: .systemFont(ofSize: 16))
                } else {
                    Text(l10n.s.clipboardDetailUnavailable)
                        .font(.system(size: 15))
                        .foregroundStyle(.secondary)
                }
            case .url(let url):
                SelectableTextView(text: url.absoluteString, font: .systemFont(ofSize: 16))
            case .files(let files):
                SelectableTextView(
                    text: files.map(\.lastPathComponent).joined(separator: "\n"),
                    font: .systemFont(ofSize: 16)
                )
            case .image:
                // 异步图片详情（SPEC §9.3）：先显示固定尺寸 placeholder，再后台
                // 读取 blob 并降采样解码；旧请求经 generation 校验不会覆盖新选择。
                // 视图只持有按 entry ID 的只读加载闭包，不接触存储对象。
                AsyncClipboardImageDetail(
                    entryID: entry.id,
                    displayScale: displayScale,
                    loadPayload: history.imagePayloadLoader(),
                    unavailableText: l10n.s.clipboardDetailUnavailable
                )
            case .rtf:
                Text(l10n.s.clipboardDetailRtf)
                    .font(.system(size: 15))
            case .unknown:
                Text(l10n.s.clipboardDetailUnavailable)
                    .font(.system(size: 15))
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var detailGroupHeader: some View {
        Text(l10n.s.clipboardDetailInformation)
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(.secondary)
            .textCase(.uppercase)
    }

    private func metadataDescription(for entry: ClipboardEntry) -> String {
        switch entry.content {
        case .text:
            let characters: Int
            let words: Int?
            if let cached = cachedTextDetail(for: entry) {
                guard cached.text != nil else { return "-" }
                characters = cached.characterCount
                words = cached.wordCount
            } else {
                guard let text = fullText(for: entry) else { return "-" }
                characters = text.count
                words = text.count <= Self.syncWordCountLimit ? Self.countWords(in: text) : nil
            }
            let characterLabel = l10n.s.clipboardDetailCharactersCount
            let wordLabel = l10n.s.clipboardDetailWordsCount
            if let words, words > 0 {
                return "\(characters) \(characterLabel) · \(words) \(wordLabel)"
            } else {
                return "\(characters) \(characterLabel)"
            }
        default:
            return "-"
        }
    }

    private func cachedTextDetail(for entry: ClipboardEntry) -> SelectedTextDetail? {
        guard let cached = selectedTextDetailCache,
              cached.entryID == entry.id,
              cached.contentHash == entry.contentHash else {
            return nil
        }
        return cached
    }

    private func refreshSelectedTextDetail() {
        guard let entry = selectedEntry, case .text = entry.content else {
            wordCountTask?.cancel()
            wordCountTask = nil
            selectedTextDetailCache = nil
            return
        }
        if cachedTextDetail(for: entry) != nil {
            return
        }
        wordCountTask?.cancel()
        wordCountTask = nil
        let text = loadFullText(for: entry)
        guard let text else {
            selectedTextDetailCache = SelectedTextDetail(
                entryID: entry.id,
                contentHash: entry.contentHash,
                text: nil,
                characterCount: 0,
                wordCount: 0
            )
            return
        }
        let characterCount = text.count
        if characterCount <= Self.syncWordCountLimit {
            selectedTextDetailCache = SelectedTextDetail(
                entryID: entry.id,
                contentHash: entry.contentHash,
                text: text,
                characterCount: characterCount,
                wordCount: Self.countWords(in: text)
            )
            return
        }

        // 长文本先展示正文和字符数，词数移至后台统计，避免双击的第一下单击卡主线程。
        let entryID = entry.id
        let contentHash = entry.contentHash
        selectedTextDetailCache = SelectedTextDetail(
            entryID: entryID,
            contentHash: contentHash,
            text: text,
            characterCount: characterCount,
            wordCount: nil
        )
        wordCountTask = Task.detached(priority: .userInitiated) {
            let computedWords = Self.countWords(in: text)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let current = selectedTextDetailCache,
                      current.entryID == entryID,
                      current.contentHash == contentHash else {
                    return
                }
                selectedTextDetailCache = SelectedTextDetail(
                    entryID: entryID,
                    contentHash: contentHash,
                    text: current.text,
                    characterCount: current.characterCount,
                    wordCount: computedWords
                )
            }
        }
    }

    private func fullText(for entry: ClipboardEntry) -> String? {
        if let cached = cachedTextDetail(for: entry) {
            return cached.text
        }
        return loadFullText(for: entry)
    }

    private func loadFullText(for entry: ClipboardEntry) -> String? {
        if case .text(let text?) = entry.content {
            return text
        }
        guard let content = history.fullContent(for: entry.id),
              case .text(let text?) = content else {
            return nil
        }
        return text
    }

    private func dimensionDescription(for entry: ClipboardEntry) -> String? {
        guard entry.type == .image else { return nil }
        if let w = entry.imageWidth, let h = entry.imageHeight {
            return "\(w) × \(h) px"
        }
        return l10n.s.clipboardDetailImageUnknown
    }

    private func sizeDescription(for entry: ClipboardEntry) -> String? {
        switch entry.type {
        case .image:
            guard entry.blobSize > 0 else { return nil }
            return Self.byteFormatter.string(fromByteCount: entry.blobSize)
        case .text:
            guard entry.blobSize > 0 else { return nil }
            return Self.byteFormatter.string(fromByteCount: entry.blobSize)
        default:
            return nil
        }
    }

    private static func countWords(in text: String) -> Int {
        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.string = text
        var count = 0
        tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { range, _ in
            if !text[range].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                count += 1
            }
            return true
        }
        return count
    }

    private func formattedTime(_ date: Date) -> String {
        Self.detailTimeFormatter.string(from: date)
    }

    private func updateSelectionIfNeeded() {
        uiState.updateSelectionIfNeeded(in: filteredEntries)
    }

    /// 重新计算派生数据（filtered → loadedEntryCount → grouped）
    /// 在 entries / searchText / filter 变化，或首次出现时调用
    private func rebuildDerivedState() {
        let matchingIDs = history.matchingEntryIDs(for: uiState.searchText)
        let filtered = uiState.filteredEntries(from: history.entries, matchingIDs: matchingIDs)
        filteredCache = filtered

        // clamp loadedEntryCount 到 [initialLoadCount, filtered.count]，并确保选中项在 loaded 范围内
        var newLoadedCount = min(max(loadedEntryCount, Self.initialLoadCount), filtered.count)
        if let selectedEntryID = uiState.selectedEntryID,
           let selectedIndex = filtered.firstIndex(where: { $0.id == selectedEntryID }) {
            newLoadedCount = min(filtered.count, max(newLoadedCount, selectedIndex + 1))
        }
        loadedEntryCount = newLoadedCount

        rebuildVisibleAndGroupedOnly()

        updateSelectionIfNeeded()
    }

    /// 仅重建 grouped（filtered 不变，loadedEntryCount 变化时调用）
    private func rebuildVisibleAndGroupedOnly() {
        guard let filtered = filteredCache else { return }
        let visible = Array(filtered.prefix(loadedEntryCount))
        groupedCache = ClipboardHistoryGrouper.groups(entries: visible)
    }

    private func loadMoreIfNeeded(currentEntry: ClipboardEntry) {
        let visible = visibleEntries
        guard let currentIndex = visible.firstIndex(where: { $0.id == currentEntry.id }) else { return }
        let thresholdIndex = max(0, visible.count - Self.loadMoreTriggerDistance)
        guard currentIndex >= thresholdIndex else { return }

        let filteredCount = filteredEntries.count
        guard loadedEntryCount < filteredCount else { return }

        loadedEntryCount = min(loadedEntryCount + Self.loadMoreBatchCount, filteredCount)
    }

    private func scrollToTop(proxy: ScrollViewProxy, animated: Bool) {
        guard let firstEntryID = visibleEntries.first?.id else { return }

        let action = {
            proxy.scrollTo(firstEntryID, anchor: .top)
        }

        if animated {
            withAnimation(.easeInOut(duration: 0.12)) {
                action()
            }
        } else {
            action()
        }
    }

    private func resetLoadedEntriesForNewSession() {
        loadedEntryCount = min(Self.initialLoadCount, filteredEntries.count)
    }

    private func focusSearchField() {
        DispatchQueue.main.async {
            isSearchFocused = true
        }
    }

    /// 键盘选中可能越过懒加载窗口，扩展 loadedEntryCount 保证选中项可渲染/可滚动。
    private func ensureSelectedEntryLoaded() {
        guard let selectedEntryID = uiState.selectedEntryID else { return }
        let entries = filteredEntries
        guard let index = entries.firstIndex(where: { $0.id == selectedEntryID }) else { return }
        let needed = index + 1
        if loadedEntryCount < needed {
            loadedEntryCount = min(entries.count, needed)
        }
    }

    private func handleRowTap(for entry: ClipboardEntry) {
        let action = rowTapDetector.registerTap(
            entryID: entry.id,
            clickCount: NSApp.currentEvent?.clickCount ?? 1,
            timestamp: ProcessInfo.processInfo.systemUptime,
            doubleClickInterval: NSEvent.doubleClickInterval
        )
        switch action {
        case .select:
            uiState.selectedEntryID = entry.id
        case .paste:
            uiState.selectedEntryID = entry.id
            pasteEntry(entry)
        case .ignore:
            break
        }
    }

    private func pasteEntry(_ entry: ClipboardEntry) {
        // blob 类型的条目可能 Data 为 nil（轻量模式），需要先从 DB 加载完整内容
        var entryToPaste = entry
        switch entry.content {
        case .text(nil), .image(nil), .rtf(nil), .unknown(nil):
            if let fullContent = history.fullContent(for: entry.id) {
                entryToPaste = entry.withContent(fullContent)
            }
        default:
            break
        }
        onPasteEntry(entryToPaste)
    }

}

/// 剪贴板历史列表行视图
///
/// hover 状态局部化为本 View 的 @State，避免鼠标经过行时修改父 View 状态、
/// 进而打断整个 ClipboardHistoryView 的 body（这是滚动卡顿的主要元凶）。
private struct ClipboardHistoryRow: View {
    let entry: ClipboardEntry
    let isSelected: Bool
    let pasteActionTitle: String
    let onTap: () -> Void
    let onPaste: () -> Void
    let onAppear: () -> Void

    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 12) {
            leadingIcon

            VStack(alignment: .leading, spacing: 2) {
                Text(entry.preview)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(isSelected ? .white : .primary)
                    .lineLimit(1)

                if let appName = entry.sourceAppName {
                    Text(appName)
                        .font(.system(size: 11))
                        .foregroundStyle(isSelected ? .white.opacity(0.85) : .secondary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 8)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(rowBackground)
        .contentShape(Rectangle())
        .contextMenu {
            Button(pasteActionTitle) {
                onPaste()
            }
        }
        .onTapGesture {
            onTap()
        }
        .onHover { hovering in
            withAnimation(Theme.Animation.hover) {
                isHovered = hovering
            }
        }
        .onAppear {
            onAppear()
        }
    }

    private var leadingIcon: some View {
        ZStack {
            if entry.type == .image,
               let thumbnail = ClipboardImageCache.shared.thumbnailImage(for: entry.id, data: entry.thumbnailData) {
                Image(nsImage: thumbnail)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 32, height: 32)
                    .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.micro, style: .continuous))
            } else {
                RoundedRectangle(cornerRadius: Theme.Radius.row, style: .continuous)
                    .fill(isSelected ? Color.white.opacity(0.22) : Color.primary.opacity(0.05))
                    .frame(width: 32, height: 32)

                Image(systemName: entry.iconName)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(isSelected ? .white : .secondary)
            }
        }
        .frame(width: 32, height: 32)
    }

    private var rowBackground: some View {
        RoundedRectangle(cornerRadius: Theme.Radius.row, style: .continuous)
            .fill(isSelected ? Color.accentColor : (isHovered ? Color.primary.opacity(0.06) : Color.clear))
    }
}

private struct ContentHeightPreferenceKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

private struct ScrollOffsetPreferenceKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

private extension ClipboardContentType {
    /// 返回该内容类型的本地化标签
    func label(in strings: Strings) -> String {
        switch self {
        case .text: return strings.clipboardFilterText
        case .image: return strings.clipboardFilterImage
        case .file: return strings.clipboardFilterFile
        case .url: return strings.clipboardFilterUrl
        case .rtf: return strings.clipboardFilterRtf
        case .unknown: return strings.clipboardFilterUnknown
        }
    }
}

// MARK: - 可选中文本视图

/// 包裹 NSTextView 的只读可选文本视图，支持鼠标拖选和 ⌘C 复制
private struct SelectableTextView: NSViewRepresentable {
    let text: String
    let font: NSFont

    func makeNSView(context: Context) -> NSScrollView {
        // 使用标准的 scrollableTextView 工厂方法创建,确保 textView 的 maxSize / autoresizingMask /
        // widthTracksTextView 配置正确。若用 NSTextView() 默认初始化,textView 初始 frame 为 .zero 且
        // 缺少 autoresizingMask,会导致 textContainer 宽度为 0,文本无法布局和绘制(右侧详情预览区空白)。
        let scrollView = NSTextView.scrollableTextView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.drawsBackground = false
        scrollView.scrollerStyle = .overlay
        scrollView.autohidesScrollers = true

        guard let textView = scrollView.documentView as? NSTextView else { return scrollView }
        textView.isEditable = false
        textView.isSelectable = true
        textView.drawsBackground = false
        textView.font = font
        textView.textColor = .labelColor
        textView.textContainerInset = .zero
        textView.textContainer?.lineFragmentPadding = 0
        textView.isAutomaticLinkDetectionEnabled = false
        textView.string = text
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let textView = scrollView.documentView as? NSTextView else { return }
        if textView.string != text {
            textView.string = text
            textView.font = font
            textView.textColor = .labelColor
        }
    }
}

private extension ClipboardEntry {
    var iconName: String {
        switch type {
        case .text:
            return "doc.text"
        case .image:
            return "photo"
        case .file:
            return "doc"
        case .url:
            return "link"
        case .rtf:
            return "doc.richtext"
        case .unknown:
            return "questionmark"
        }
    }
}


/// 异步剪贴板图片详情（SPEC §9.3）：渲染路径只读缓存命中与 placeholder；
/// blob 读取与降采样解码经 `ClipboardDetailImageLoader` 在后台执行。
private struct AsyncClipboardImageDetail: View {
    let entryID: UUID
    let displayScale: CGFloat
    /// 按 entry ID 的只读负载加载闭包（manager 提供，视图不持存储对象）。
    let loadPayload: (UUID) -> ClipboardContent?
    let unavailableText: String

    @StateObject private var loader = ClipboardDetailImageLoader()
    @Environment(\.displayScale) private var environmentScale

    private var effectiveScale: CGFloat {
        displayScale > 0 ? displayScale : environmentScale
    }

    var body: some View {
        GeometryReader { proxy in
            if let image = loader.image {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if loader.failed {
                Text(unavailableText)
                    .font(.system(size: 15))
                    .foregroundStyle(.secondary)
            } else {
                // 占位：与最终图片区同尺寸的透明底，加载完成不引起布局跳动（SPEC §9.3.4）。
                Color.clear
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .overlay(ProgressView().controlSize(.small))
            }
        }
        .frame(maxHeight: 320)
        .task(id: entryID) {
            loader.request(
                entryID: entryID,
                maxPixelSize: Int(ceil(320 * effectiveScale)),
                loadPayload: { loadPayload(entryID) }
            )
        }
    }
}
