import AppKit
import SwiftUI

/// Onboarding 第一步：欢迎与场景预设选择（覆盖全部 18 项现存特性）。
struct WelcomeOnboardingPage: View {
    @ObservedObject var coordinator: OnboardingCoordinator
    let strings: Strings
    @Environment(\.colorScheme) private var colorScheme

    private let columns = [
        GridItem(.flexible(), spacing: 14),
        GridItem(.flexible(), spacing: 14),
    ]

    var body: some View {
        VStack(spacing: 18) {
            // 头部：品牌与定位
            VStack(spacing: 8) {
                Image(nsImage: NSApplication.shared.applicationIconImage)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 48, height: 48)

                Text(strings.onboardingWelcomeTitle)
                    .font(.system(size: 21, weight: .bold))

                Text(strings.onboardingPersonaSubtitle)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 40)
            }
            .padding(.top, 18)

            // 场景预设卡片矩阵 (2x2)
            LazyVGrid(columns: columns, spacing: 14) {
                ForEach(OnboardingPersona.allCases) { persona in
                    personaCard(persona)
                }
            }
            .padding(.horizontal, 28)

            // 底部柔和说明
            HStack(spacing: 6) {
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
                Text(strings.onboardingPersonaFooterHint)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private func personaCard(_ persona: OnboardingPersona) -> some View {
        let isSelected = coordinator.selectedPersona == persona
        let remainingCount = max(0, persona.features.count - persona.previewFeatures.count)

        Button {
            coordinator.selectedPersona = persona
        } label: {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 11) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(persona.accentColor.opacity(isSelected ? 0.18 : 0.10))
                            .frame(width: 36, height: 36)
                        Image(systemName: persona.icon)
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(persona.accentColor)
                    }

                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text(persona.title(in: strings))
                                .font(.system(size: 13.5, weight: .semibold))
                                .foregroundStyle(Color.primary)
                                .lineLimit(1)

                            Text(countLabel(for: persona))
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(
                                    Capsule()
                                        .fill(
                                            isSelected
                                                ? Color.accentColor.opacity(0.12)
                                                : Color.primary.opacity(0.06)
                                        )
                                )

                            Spacer(minLength: 0)

                            Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                .font(.system(size: 14))
                                .foregroundStyle(
                                    isSelected ? Color.accentColor : Color.secondary.opacity(0.28)
                                )
                        }

                        Text(persona.description(in: strings))
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                // 核心功能微标签
                HStack(spacing: 5) {
                    ForEach(persona.previewFeatures, id: \.rawValue) { feature in
                        Text(feature.hubName(in: strings))
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(colorScheme == .light ? Theme.Stats.text2 : Color.secondary)
                            .lineLimit(1)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2.5)
                            .background(
                                RoundedRectangle(cornerRadius: Theme.Radius.micro, style: .continuous)
                                    .fill(colorScheme == .light ? Theme.Stats.panelBackground : Color.white.opacity(0.08))
                            )
                    }

                    if remainingCount > 0 {
                        Text(String(format: strings.onboardingPersonaMoreFormat, remainingCount))
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.tertiary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2.5)
                    }

                    Spacer(minLength: 0)
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, minHeight: 116, alignment: .topLeading)
            .background(
                RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
                    .fill(cardFill(isSelected: isSelected))
            )
            .overlay(
                RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
                    .strokeBorder(cardBorder(isSelected: isSelected), lineWidth: isSelected ? 1.5 : 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private func countLabel(for persona: OnboardingPersona) -> String {
        if persona == .allInOne {
            return String(format: strings.onboardingPersonaAllCountFormat, persona.features.count)
        }
        return String(format: strings.onboardingPersonaCountFormat, persona.features.count)
    }

    private func cardFill(isSelected: Bool) -> Color {
        if colorScheme == .light {
            return isSelected ? Color.accentColor.opacity(0.05) : Color.white
        }
        return isSelected ? Color.accentColor.opacity(0.14) : Color.white.opacity(0.06)
    }

    private func cardBorder(isSelected: Bool) -> Color {
        if isSelected {
            return Color.accentColor
        }
        return colorScheme == .light ? Theme.Stats.separator : Color.white.opacity(0.10)
    }
}
