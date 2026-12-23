import Foundation

/// 引导权限页中的单个权限展示条目。
struct OnboardingPermissionItem: Identifiable, Equatable {
    var id: AppPermission { permission }
    let permission: AppPermission
    let isRequired: Bool
    let features: [AppFeature]
}

/// 根据选定场景推导出的权限展示计划。
struct OnboardingPermissionPlan: Equatable {
    let readyFeatures: [AppFeature]
    let items: [OnboardingPermissionItem]
}

/// 基于 `FeatureCatalog` 单一事实源，为当前引导场景推导所需权限与免授权即用功能。
enum OnboardingPermissionPlanner {
    private static let displayOrder: [AppPermission] = [
        .accessibility,
        .screenRecording,
        .fullDiskAccess,
        .notifications,
        .inputMonitoring,
    ]

    static func plan(for persona: OnboardingPersona) -> OnboardingPermissionPlan {
        let selected = persona.features
        let readyFeatures = AppFeature.allCases.filter { feature in
            guard selected.contains(feature) else { return false }
            return !displayOrder.contains { permission in
                guard let usage = feature.permissionUsage(
                    for: permission,
                    mouseJiggleEnabled: false
                ) else {
                    return false
                }
                return usage != .inactive
            }
        }

        let unsortedItems: [(orderIndex: Int, item: OnboardingPermissionItem)] = displayOrder
            .enumerated()
            .compactMap { index, permission in
                var matchedFeatures: [AppFeature] = []
                var hasRequired = false

                for feature in AppFeature.allCases where selected.contains(feature) {
                    guard let usage = feature.permissionUsage(
                        for: permission,
                        mouseJiggleEnabled: false
                    ), usage != .inactive else {
                        continue
                    }
                    matchedFeatures.append(feature)
                    if usage == .required {
                        hasRequired = true
                    }
                }

                guard !matchedFeatures.isEmpty else { return nil }
                return (
                    orderIndex: index,
                    item: OnboardingPermissionItem(
                        permission: permission,
                        isRequired: hasRequired,
                        features: matchedFeatures
                    )
                )
            }

        let sortedItems = unsortedItems
            .sorted { lhs, rhs in
                if lhs.item.isRequired != rhs.item.isRequired {
                    return lhs.item.isRequired && !rhs.item.isRequired
                }
                return lhs.orderIndex < rhs.orderIndex
            }
            .map(\.item)

        return OnboardingPermissionPlan(
            readyFeatures: readyFeatures,
            items: sortedItems
        )
    }
}
