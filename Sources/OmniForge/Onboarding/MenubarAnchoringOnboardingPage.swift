import AppKit
import SwiftUI

/// Onboarding 第三步：真实菜单栏定锚、按场景生成的快捷键速览与启动偏好。
struct MenubarAnchoringOnboardingPage: View {
    @ObservedObject var coordinator: OnboardingCoordinator
    let strings: Strings
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let shortcuts = coordinator.selectedPersona.quickShortcuts(in: strings)

        VStack(spacing: 16) {
            // 顶部真实菜单栏示意图 + 定位指示
            VStack(spacing: 10) {
                menubarMockup

                VStack(spacing: 5) {
                    Text(strings.onboardingMenubarTitle)
                        .font(.system(size: 20, weight: .bold))

                    Text(strings.onboardingMenubarSubtitle)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 40)
                }
            }
            .padding(.top, 16)

            // 中部并排双卡片：左为常用快捷键速览，右为启动偏好
            HStack(alignment: .top, spacing: 14) {
                shortcutsCard(shortcuts)
                preferencesCard
            }
            .padding(.horizontal, 28)

            // 握手定锚提示
            HStack(spacing: 7) {
                Image(systemName: "sparkles")
                    .foregroundStyle(Color.accentColor)
                    .font(.system(size: 12))
                Text(strings.onboardingMenubarCompletionHint)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            .padding(.top, 2)

            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// 模拟 macOS 菜单栏，使用真实 OmniForge 菜单栏模板图标与本地化菜单文本。
    private var menubarMockup: some View {
        VStack(alignment: .trailing, spacing: 4) {
            HStack(spacing: 12) {
                Image(systemName: "apple.logo")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                Text("OmniForge")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.primary)
                Text(strings.onboardingMenubarFileMenu)
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
                Text(strings.onboardingMenubarEditMenu)
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)

                Spacer()

                Image(systemName: "wifi")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                Image(systemName: "battery.100")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)

                // 高亮展示真实的 OmniForge 菜单栏图标
                HStack {
                    realMenuBarIconView
                        .foregroundStyle(.white)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(
                    Capsule()
                        .fill(Color.accentColor)
                        .shadow(color: Color.accentColor.opacity(0.35), radius: 4, x: 0, y: 1)
                )

                Text("9:41")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background(
                RoundedRectangle(cornerRadius: Theme.Radius.row, style: .continuous)
                    .fill(colorScheme == .light ? Color.white : Color.white.opacity(0.08))
                    .shadow(color: .black.opacity(colorScheme == .light ? 0.06 : 0.2), radius: 3, x: 0, y: 1)
            )
            .overlay(
                RoundedRectangle(cornerRadius: Theme.Radius.row, style: .continuous)
                    .strokeBorder(
                        colorScheme == .light ? Theme.Stats.separator : Color.white.opacity(0.12),
                        lineWidth: 1
                    )
            )

            // 右上角定位提示小标签
            HStack(spacing: 4) {
                Image(systemName: "arrow.up")
                    .font(.system(size: 9, weight: .bold))
                Text(strings.onboardingMenubarIconCallout)
                    .font(.system(size: 10, weight: .semibold))
            }
            .foregroundStyle(Color.accentColor)
            .padding(.trailing, 42)
        }
        .padding(.horizontal, 28)
    }

    @ViewBuilder
    private var realMenuBarIconView: some View {
        if let nsImage = StatusBarController.menuBarIcon() {
            Image(nsImage: nsImage)
                .renderingMode(.template)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: 13, height: 13)
        } else {
            Image(systemName: "pin.fill")
                .font(.system(size: 11, weight: .bold))
        }
    }

    private func shortcutsCard(_ shortcuts: [OnboardingShortcutHint]) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 6) {
                Image(systemName: "command")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                Text(strings.onboardingShortcutsSectionTitle)
                    .font(.system(size: 12.5, weight: .semibold))
            }

            VStack(spacing: 9) {
                ForEach(shortcuts) { hint in
                    HStack {
                        Text(hint.title)
                            .font(.system(size: 11.5))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Spacer(minLength: 8)
                        HStack(spacing: 3) {
                            ForEach(Array(hint.keys.enumerated()), id: \.offset) { _, key in
                                Text(key)
                                    .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                                    .foregroundStyle(.primary)
                                    .frame(minWidth: 19, minHeight: 19)
                                    .padding(.horizontal, key.count > 1 ? 4 : 0)
                                    .background(
                                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                                            .fill(
                                                colorScheme == .light
                                                    ? Theme.Stats.panelBackground
                                                    : Color.white.opacity(0.10)
                                            )
                                    )
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                                            .strokeBorder(
                                                colorScheme == .light
                                                    ? Theme.Stats.separator
                                                    : Color.white.opacity(0.12),
                                                lineWidth: 0.75
                                            )
                                    )
                            }
                        }
                    }
                }
            }

            Divider()

            Text(strings.onboardingShortcutsMenuBarHint)
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 0)
        }
        .padding(14)
        .frame(maxWidth: .infinity, minHeight: 168, alignment: .topLeading)
        .background(cardBackground)
        .overlay(cardBorder)
    }

    private var preferencesCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 6) {
                Image(systemName: "gearshape.fill")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                Text(strings.settingsGeneralSection)
                    .font(.system(size: 12.5, weight: .semibold))
            }

            VStack(alignment: .leading, spacing: 12) {
                Toggle(isOn: $coordinator.launchAtLogin) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(strings.onboardingOptionLaunchAtLogin)
                            .font(.system(size: 12, weight: .medium))
                            .fixedSize(horizontal: false, vertical: true)
                        Text(strings.onboardingFeatureLaunchAtLoginDescription)
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .toggleStyle(.checkbox)

                Divider()

                Toggle(isOn: $coordinator.retainDockIcon) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(strings.onboardingOptionRetainDock)
                            .font(.system(size: 12, weight: .medium))
                            .fixedSize(horizontal: false, vertical: true)
                        Text(strings.onboardingOptionRetainDockDesc)
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .toggleStyle(.checkbox)
            }

            Spacer(minLength: 0)
        }
        .padding(14)
        .frame(maxWidth: .infinity, minHeight: 168, alignment: .topLeading)
        .background(cardBackground)
        .overlay(cardBorder)
    }

    private var cardBackground: some View {
        RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
            .fill(colorScheme == .light ? Color.white : Color.white.opacity(0.06))
    }

    private var cardBorder: some View {
        RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
            .strokeBorder(
                colorScheme == .light ? Theme.Stats.separator : Color.white.opacity(0.10),
                lineWidth: 1
            )
    }
}
