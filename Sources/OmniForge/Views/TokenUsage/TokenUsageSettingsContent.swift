import Foundation

// MARK: - 提供商设置行状态装配（#10）

/// 提供商设置行的状态装配 — 纯函数，无状态；登录态/套餐/未配置引导均由限额快照派生。
enum TokenUsageProviderStatusBuilder {
    /// 行尾状态文本；nil = 尚未拉取该 provider 快照（行内只剩品牌名）。
    ///
    /// - 已配置（正常）：`Pro · ✓ 已登录`（planLabel 可缺省，纯符号 ✓ 无需本地化）；
    /// - 已配置但凭证被服务端拒绝（登录态或订阅失效，401/403 不区分根因）：`登录或订阅失效`（`LimitError.reauthRequired`）；
    /// - 未配置：`未登录 · 如何配置`（走 `tokenSettingsProviderStatusFormat` 装配）。
    static func statusText(limits: ProviderUsageLimits?, strings: Strings) -> String? {
        guard let limits else { return nil }
        guard limits.configured else {
            return String(
                format: strings.tokenSettingsProviderStatusFormat,
                strings.tokenSettingsNotConfigured,
                strings.tokenSettingsHowToConfigure
            )
        }
        if limits.issue == .reauthRequired {
            return strings.tokenStatusReauth
        }
        let signedIn = "✓ " + strings.tokenSettingsLoggedIn
        guard let planLabel = limits.planLabel, !planLabel.isEmpty else { return signedIn }
        return String(
            format: strings.tokenSettingsProviderStatusFormat,
            planLabel,
            signedIn
        )
    }

    /// 凭证类提供商（方舟 Coding Plan / OpenCode / DeepSeek / Trae CN）行尾状态文本。
    static func credentialStatusText(
        provider: TokenUsageProvider,
        hasCredentials: Bool,
        limits: ProviderUsageLimits?,
        isReauth: Bool = false,
        strings: Strings
    ) -> String {
        guard hasCredentials else {
            return String(
                format: strings.tokenSettingsProviderStatusFormat,
                strings.tokenSettingsNotConfigured,
                strings.tokenSettingsHowToConfigure
            )
        }
        if isReauth || limits?.issue == .reauthRequired {
            return strings.tokenStatusReauth
        }
        if let limits, limits.configured {
            let signedIn = "✓ " + strings.tokenSettingsLoggedIn
            if let planLabel = limits.planLabel, !planLabel.isEmpty {
                return String(format: strings.tokenSettingsProviderStatusFormat, planLabel, signedIn)
            }
            return signedIn
        }
        switch provider {
        case .arkCodingPlan, .stepfun:
            return String(
                format: strings.tokenSettingsProviderStatusFormat,
                strings.tokenSettingsNoSubscription,
                strings.tokenSettingsHowToConfigure
            )
        case .opencode:
            return String(
                format: strings.tokenSettingsProviderStatusFormat,
                strings.tokenSettingsNoQuotaAvailable,
                strings.tokenSettingsHowToConfigure
            )
        default:
            return "✓ " + strings.tokenSettingsLoggedIn
        }
    }

    /// 是否显示「如何配置 ›」引导（仅未配置；尚未拉取快照时不打扰）。
    static func showsConfigureGuide(_ limits: ProviderUsageLimits?) -> Bool {
        guard let limits else { return false }
        return !limits.configured
    }

    /// 「如何配置」展开后的说明文案（Cursor 无 CLI 走应用内登录；Antigravity 需 IDE 运行中；DeepSeek 需配置 API Key）。
    static func configureHint(for provider: TokenUsageProvider, strings: Strings) -> String {
        if provider == .cursor {
            return strings.tokenSettingsConfigureHintCursor
        }
        if provider == .antigravity {
            return strings.tokenSettingsConfigureHintAntigravity
        }
        if provider == .deepSeek {
            return strings.deepSeekSettingsApiKeyCaption
        }
        if provider == .opencode {
            return strings.opencodeSettingsApiKeyCaption
        }
        if provider == .arkCodingPlan {
            return strings.arkSettingsCaption
        }
        if provider == .traeCN {
            return strings.tokenSettingsConfigureHintTraeCn
        }
        if provider == .stepfun {
            return strings.stepfunSettingsConfigureHint
        }
        if provider == .ollamaCloud {
            return strings.ollamaCloudSettingsApiKeyCaption
        }
        if provider == .dsh {
            return strings.tokenSettingsConfigureHintDsh
        }
        if provider == .magpie {
            return strings.tokenSettingsConfigureHintMagpie
        }
        return String(
            format: strings.tokenSettingsConfigureHintFormat,
            provider.setupCLICommand
        )
    }
}

// MARK: - Provider 设置引导

extension TokenUsageProvider {
    /// 「如何配置」引导涉及的 CLI 命令名（Cursor / Antigravity / DeepSeek / opencode / trae-cn / stepfun 无对应 CLI，返回空）。
    var setupCLICommand: String {
        switch self {
        case .claude: return "claude"
        case .codex: return "codex"
        case .antigravity: return ""
        case .kimi: return "kimi"
        case .cursor: return ""
        case .deepSeek: return ""
        case .opencode: return ""
        case .codebuddy: return "codebuddy"
        case .grok: return "grok"
        case .zcode: return "zcode"
        case .traeCN: return ""
        case .qoder: return "qoder"
        case .arkCodingPlan: return "arkcli"
        case .stepfun: return ""
        case .dsh: return "dsh"
        case .workbuddy: return "workbuddy"
        case .pi: return "pi"
        case .omp: return "omp"
        case .copilot: return "copilot"
        case .qoderCN: return "qoder"
        case .ollamaCloud: return ""
        case .magpie: return ""
        }
    }
}
