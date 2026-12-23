import SwiftUI

/// 控制中心顶部温和更新提示横幅模型。
struct UpdateAvailableBannerModel: Equatable {
    var isVisible: Bool
    var title: String
    var actionLabel: String

    static let hidden = UpdateAvailableBannerModel(
        isVisible: false,
        title: "",
        actionLabel: ""
    )

    static func from(
        version: String?,
        strings: Strings = .en
    ) -> UpdateAvailableBannerModel {
        guard let trimmed = version?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return .hidden
        }
        return UpdateAvailableBannerModel(
            isVisible: true,
            title: String(format: strings.updateAvailableBannerTitleFormat, trimmed),
            actionLabel: strings.updateAvailableBannerAction
        )
    }
}

struct UpdateAvailableBanner: View {
    let model: UpdateAvailableBannerModel
    var onAction: () -> Void = {}
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        if model.isVisible {
            HStack(spacing: 8) {
                Image(systemName: "arrow.down.circle.fill")
                    .foregroundStyle(MonitorOverviewPalette.primary(colorScheme))
                Text(model.title)
                    .font(Theme.Stats.font12Medium)
                    .foregroundStyle(colorScheme == .light ? Theme.Stats.text1 : Color.primary)
                    .lineLimit(1)
                Spacer(minLength: 0)
                Button(model.actionLabel, action: onAction)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(bannerBackground)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .padding(.horizontal, 12)
            .padding(.top, 8)
        }
    }

    private var bannerBackground: Color {
        if colorScheme == .light {
            return Color(red: 0xEB / 255.0, green: 0xF3 / 255.0, blue: 0xFE / 255.0)
        } else {
            return Color(red: 0x0D / 255.0, green: 0x7F / 255.0, blue: 0xFD / 255.0).opacity(0.18)
        }
    }
}
