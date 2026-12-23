import SwiftUI

/// Onboarding 第二步：按所选场景动态呈现系统权限与免授权即用清单。
struct PermissionOnboardingPage: View {
    @ObservedObject var coordinator: OnboardingCoordinator
    let strings: Strings
    @ObservedObject private var permissions = Permissions.shared
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let plan = OnboardingPermissionPlanner.plan(for: coordinator.selectedPersona)
        let allGranted = !plan.items.isEmpty && plan.items.allSatisfy {
            PermissionsPortalState.isPermissionGranted($0.permission, permissions: permissions)
        }

        VStack(spacing: 14) {
            // 头部标题与本地优先隐私承诺
            VStack(spacing: 7) {
                ZStack {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color.accentColor.opacity(0.12))
                        .frame(width: 44, height: 44)
                    Image(systemName: "lock.shield.fill")
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                }

                Text(strings.onboardingPermissionsTitle)
                    .font(.system(size: 19, weight: .bold))

                HStack(spacing: 5) {
                    Image(systemName: "checkmark.shield")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    Text(strings.onboardingPrivacyBanner)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding(.horizontal, 28)
            }
            .padding(.top, 14)

            // 动态免权限即用摘要条
            if !plan.readyFeatures.isEmpty {
                HStack(alignment: .center, spacing: 10) {
                    Image(systemName: "checkmark.seal.fill")
                        .font(.system(size: 15))
                        .foregroundStyle(Theme.Stats.statusNormal)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(strings.onboardingZeroPermissionTitle)
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(Theme.Stats.statusNormal)

                        Text(readySummaryText(for: plan.readyFeatures))
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(
                    RoundedRectangle(cornerRadius: Theme.Radius.row, style: .continuous)
                        .fill(Theme.Stats.statusNormal.opacity(colorScheme == .light ? 0.08 : 0.14))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: Theme.Radius.row, style: .continuous)
                        .strokeBorder(Theme.Stats.statusNormal.opacity(0.22), lineWidth: 1)
                )
                .padding(.horizontal, 28)
            }

            if allGranted {
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                        .font(.system(size: 12))
                    Text(strings.onboardingPermissionAllReadyTitle)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.green)
                }
            }

            // 按场景过滤后的权限清单（支持滚动避免 4 项时裁切）
            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: 0) {
                    ForEach(Array(plan.items.enumerated()), id: \.element.id) { index, item in
                        permissionRow(item)
                        if index < plan.items.count - 1 {
                            Divider()
                                .padding(.leading, 34)
                                .padding(.vertical, 8)
                        }
                    }
                }
                .padding(14)
                .background(
                    RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
                        .fill(colorScheme == .light ? Color.white : Color.white.opacity(0.06))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
                        .strokeBorder(
                            colorScheme == .light ? Theme.Stats.separator : Color.white.opacity(0.10),
                            lineWidth: 1
                        )
                )
                .padding(.horizontal, 28)
            }
            .frame(maxHeight: 248)

            // 底部刷新与跳过说明
            VStack(spacing: 4) {
                HStack(spacing: 10) {
                    Button {
                        permissions.refresh()
                    } label: {
                        Label(strings.onboardingRecheck, systemImage: "arrow.clockwise")
                    }
                    .controlSize(.small)

                    Text(strings.onboardingPermissionSkipHint)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }

                Text(strings.onboardingPermissionHint)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }

            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear {
            permissions.refresh()
        }
    }

    @ViewBuilder
    private func permissionRow(_ item: OnboardingPermissionItem) -> some View {
        let granted = PermissionsPortalState.isPermissionGranted(item.permission, permissions: permissions)
        let relatedNames = item.features.map { $0.hubName(in: strings) }.joined(separator: " · ")

        HStack(alignment: .top, spacing: 11) {
            Image(systemName: item.permission.symbolName)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(granted ? Theme.Stats.statusNormal : Color.accentColor)
                .frame(width: 22, height: 22)
                .padding(.top, 1)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(permissionTitle(for: item.permission))
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(.primary)

                    Text(item.isRequired ? strings.onboardingPermissionRequiredBadge : strings.onboardingPermissionOptionalBadge)
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(item.isRequired ? Color.orange : Color.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(
                            Capsule()
                                .fill(item.isRequired ? Color.orange.opacity(0.12) : Color.primary.opacity(0.06))
                        )
                }

                Text(permissionDescription(for: item.permission))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if !relatedNames.isEmpty {
                    Text(relatedNames)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 8)

            if granted {
                Label(strings.onboardingPermissionGranted, systemImage: "checkmark.circle.fill")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(Theme.Stats.statusNormal)
                    .labelStyle(.titleAndIcon)
                    .padding(.top, 2)
            } else {
                Button(strings.onboardingGrantPermission) {
                    permissions.requestAccess(for: item.permission)
                }
                .controlSize(.small)
                .buttonStyle(.borderedProminent)
                .padding(.top, 1)
            }
        }
    }

    private func readySummaryText(for features: [AppFeature]) -> String {
        let names = features.map { $0.hubName(in: strings) }
        let separator = strings.onboardingMenubarFileMenu == "文件" ? "、" : ", "
        if names.count > 4 {
            let preview = names.prefix(3).joined(separator: separator)
            return String(format: strings.onboardingZeroPermissionDynamicFormat, preview, names.count - 3)
        }
        return String(format: strings.onboardingZeroPermissionListFormat, names.joined(separator: separator))
    }

    private func permissionTitle(for permission: AppPermission) -> String {
        switch permission {
        case .accessibility: return strings.onboardingPermissionAccessibility
        case .screenRecording: return strings.onboardingPermissionScreenRecording
        case .fullDiskAccess: return strings.onboardingPermissionFullDiskAccess
        case .notifications: return strings.onboardingPermissionNotifications
        case .inputMonitoring: return strings.featureHubPermNameInputMonitoring
        }
    }

    private func permissionDescription(for permission: AppPermission) -> String {
        switch permission {
        case .accessibility: return strings.onboardingPermissionAccessibilityDescription
        case .screenRecording: return strings.onboardingPermissionScreenRecordingDescription
        case .fullDiskAccess: return strings.onboardingPermissionFullDiskAccessDescription
        case .notifications: return strings.onboardingPermissionNotificationsDescription
        case .inputMonitoring: return strings.featureHubPermDescInputMonitoring
        }
    }
}
