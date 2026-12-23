import SwiftUI

/// 说明提示图标：平时淡灰，悬停高亮并弹出说明气泡；点击图标可固定气泡，亦支持键盘访问。
/// 用于把设置项的说明文字收敛到行内图标后，避免整行平铺。
/// 气泡走 popover 而非系统 `.help`：系统 tooltip 有约 1 秒固定延迟，
/// 等待期间用户会误以为提示不显示；popover 由悬停/点击直接驱动，近乎立即出现。
struct InfoHintButton: View {
    let text: String

    @State private var isHovering = false
    @State private var showsBubble = false
    @State private var isPinned = false
    @State private var pendingWorkItem: DispatchWorkItem?

    var body: some View {
        Button {
            cancelPending()
            if isPinned {
                isPinned = false
                showsBubble = false
            } else {
                isPinned = true
                showsBubble = true
            }
        } label: {
            Image(systemName: "info.circle")
                .font(.system(size: 12))
                .foregroundStyle((isHovering || isPinned) ? Color.accentColor : Color.secondary.opacity(0.55))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            isHovering = hovering
            cancelPending()
            if hovering {
                // 180ms 防抖：鼠标扫过整列设置项时不逐个闪气泡。
                let item = DispatchWorkItem {
                    if isHovering { showsBubble = true }
                }
                pendingWorkItem = item
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.18, execute: item)
            } else if !isPinned {
                // 150ms 关闭缓冲，避免光标微抖导致气泡闪烁。
                let item = DispatchWorkItem {
                    if !isHovering && !isPinned { showsBubble = false }
                }
                pendingWorkItem = item
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: item)
            }
        }
        .popover(
            isPresented: Binding(
                get: { showsBubble },
                set: { presented in
                    showsBubble = presented
                    if !presented {
                        isPinned = false
                    }
                }
            ),
            arrowEdge: .top
        ) {
            Text(text)
                .font(.caption)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .frame(maxWidth: 280, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityLabel(text)
        .onDisappear {
            cancelPending()
        }
    }

    private func cancelPending() {
        pendingWorkItem?.cancel()
        pendingWorkItem = nil
    }
}

/// 设置项标题 + 说明图标的组合标签，供 Toggle / Picker / LabeledContent 的 label 闭包使用。
struct InfoHintLabel: View {
    let title: String
    let hint: String?

    init(_ title: String, hint: String? = nil) {
        self.title = title
        self.hint = hint
    }

    var body: some View {
        HStack(spacing: 5) {
            Text(title)
            if let hint, !hint.isEmpty {
                InfoHintButton(text: hint)
            }
        }
    }
}
