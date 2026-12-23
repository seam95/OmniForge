import SwiftUI

/// Onboarding 主容器 — 三步启航向导（场景预设 → 按需权限 → 启航定锚）。
/// 顶部提供单一可点击步骤导览条，底部提供上一步 / 跳过引导 / 下一步（完成）操作栏。
struct OnboardingView: View {
    @ObservedObject var coordinator: OnboardingCoordinator
    @ObservedObject var l10n: L10n
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 0) {
            topStepBar

            Divider()

            ZStack {
                switch coordinator.currentStep {
                case 0:
                    WelcomeOnboardingPage(coordinator: coordinator, strings: l10n.s)
                case 1:
                    PermissionOnboardingPage(coordinator: coordinator, strings: l10n.s)
                case 2:
                    MenubarAnchoringOnboardingPage(coordinator: coordinator, strings: l10n.s)
                default:
                    EmptyView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(canvasBackground)
            .clipped()
            .animation(
                PageSwitchMotionToken.peerContent(reduceMotion: reduceMotion),
                value: coordinator.currentStep
            )

            Divider()

            navigationBar
        }
        .frame(width: 680, height: 540)
        .background(chromeBackground)
        .omniNoFocusRing()
    }

    private var canvasBackground: Color {
        colorScheme == .light ? Theme.Stats.panelBackground : Color(nsColor: .windowBackgroundColor)
    }

    private var chromeBackground: Color {
        colorScheme == .light ? Color.white : Color(nsColor: .controlBackgroundColor).opacity(0.45)
    }

    /// 顶部单一进度导览条：支持点击直达对应步骤，避让左上角窗口红绿灯。
    private var topStepBar: some View {
        HStack(spacing: 6) {
            ForEach(0..<OnboardingCoordinator.totalSteps, id: \.self) { step in
                stepBadge(for: step)
                if step < OnboardingCoordinator.totalSteps - 1 {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 8, weight: .semibold))
                        .foregroundStyle(Color.secondary.opacity(0.4))
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(
            Capsule()
                .fill(colorScheme == .light ? Theme.Stats.panelBackground : Color.white.opacity(0.06))
        )
        .padding(.top, 12)
        .padding(.bottom, 10)
        .frame(maxWidth: .infinity)
        .frame(height: 54)
        .background(chromeBackground)
    }

    @ViewBuilder
    private func stepBadge(for step: Int) -> some View {
        let isCurrent = step == coordinator.currentStep
        let isCompleted = step < coordinator.currentStep

        Button {
            coordinator.selectStep(step)
        } label: {
            HStack(spacing: 6) {
                ZStack {
                    Circle()
                        .fill(
                            isCurrent
                                ? Color.accentColor
                                : (isCompleted ? Color.green : Color.secondary.opacity(0.24))
                        )
                        .frame(width: 16, height: 16)

                    if isCompleted {
                        Image(systemName: "checkmark")
                            .font(.system(size: 8.5, weight: .bold))
                            .foregroundStyle(.white)
                    } else {
                        Text("\(step + 1)")
                            .font(.system(size: 9.5, weight: .bold))
                            .foregroundStyle(isCurrent ? .white : .secondary)
                    }
                }

                Text(stepTitle(for: step))
                    .font(.system(size: 11.5, weight: isCurrent ? .semibold : .regular))
                    .foregroundStyle(isCurrent ? Color.primary : Color.secondary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(
                Capsule()
                    .fill(isCurrent ? Color.accentColor.opacity(colorScheme == .light ? 0.10 : 0.18) : Color.clear)
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    private func stepTitle(for step: Int) -> String {
        switch step {
        case 0: return l10n.s.onboardingStepPersona
        case 1: return l10n.s.onboardingStepPermissions
        case 2: return l10n.s.onboardingStepLaunch
        default: return ""
        }
    }

    /// 底部导航栏：去除冗余进度圆点；左侧锁定上一步，右侧提供跳过引导与主操作按钮。
    private var navigationBar: some View {
        HStack(spacing: 12) {
            Button(l10n.s.onboardingBack) {
                coordinator.goBack()
            }
            .controlSize(.large)
            .opacity(coordinator.currentStep > 0 ? 1 : 0)
            .disabled(coordinator.currentStep == 0)

            Spacer()

            if !coordinator.isLastStep {
                Button(l10n.s.onboardingSkipTour) {
                    var transaction = Transaction()
                    transaction.disablesAnimations = true
                    withTransaction(transaction) {
                        coordinator.skip()
                    }
                }
                .buttonStyle(.plain)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
            }

            Button(coordinator.isLastStep ? l10n.s.onboardingStartTourButton : l10n.s.onboardingNext) {
                if coordinator.isLastStep {
                    var transaction = Transaction()
                    transaction.disablesAnimations = true
                    withTransaction(transaction) {
                        coordinator.complete()
                    }
                } else {
                    coordinator.advanceStep()
                }
            }
            .keyboardShortcut(.defaultAction)
            .controlSize(.large)
            .buttonStyle(.borderedProminent)
        }
        .padding(.horizontal, 24)
        .frame(height: 60)
        .background(chromeBackground)
    }
}
