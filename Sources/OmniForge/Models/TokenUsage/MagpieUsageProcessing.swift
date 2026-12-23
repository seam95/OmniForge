import Foundation

// MARK: - Magpie usage.jsonl 行（隐私红线：只声明时间、身份、模型与用量数值字段）

/// Magpie 本地转发账本单行（`~/.config/magpie/usage.jsonl` 及 `usage-archive/*.jsonl.gz`）。
///
/// 隐私红线：绝不声明 prompt / content / messages / body / apiKey / token / secret / email 等字段；
/// JSONDecoder 自动丢弃所有未声明键。
struct MagpieUsageRecord: Decodable, Equatable {
    let t: String?
    let agent: String?
    let provider: String?
    let req: String?
    let served: String?
    let model: String?
    let inTokens: Int?
    let outTokens: Int?
    let cacheRead: Int?
    let cacheWrite: Int?
    let reasoning: Int?
    let routeId: Int64?
    let responseId: String?
    let session: String?
    let nativeSession: String?
    let kind: String?

    enum CodingKeys: String, CodingKey {
        case t
        case agent
        case provider
        case req
        case served
        case model
        case inTokens = "in"
        case outTokens = "out"
        case cacheRead = "cache_read"
        case cacheWrite = "cache_write"
        case reasoning
        case routeId = "route_id"
        case responseId = "response_id"
        case session
        case nativeSession = "native_session"
        case kind
    }

    init(
        t: String? = nil,
        agent: String? = nil,
        provider: String? = nil,
        req: String? = nil,
        served: String? = nil,
        model: String? = nil,
        inTokens: Int? = nil,
        outTokens: Int? = nil,
        cacheRead: Int? = nil,
        cacheWrite: Int? = nil,
        reasoning: Int? = nil,
        routeId: Int64? = nil,
        responseId: String? = nil,
        session: String? = nil,
        nativeSession: String? = nil,
        kind: String? = nil
    ) {
        self.t = t
        self.agent = agent
        self.provider = provider
        self.req = req
        self.served = served
        self.model = model
        self.inTokens = inTokens
        self.outTokens = outTokens
        self.cacheRead = cacheRead
        self.cacheWrite = cacheWrite
        self.reasoning = reasoning
        self.routeId = routeId
        self.responseId = responseId
        self.session = session
        self.nativeSession = nativeSession
        self.kind = kind
    }
}

// MARK: - Magpie 行解析纯函数

/// Magpie 用量解析归一化 — 纯函数。
///
/// 口径：
/// - Magpie 自身 `in` 为纯非缓存输入、`out` 含 `reasoning` 子集（本机 18.58 万条实测 `out < reasoning` 为 0）；
/// - 拆分 `netOutput = max(0, rawOut - min(rawOut, reasoning))`；
/// - `total = input + cacheRead + cacheWrite + netOutput + reasoning`（全站统一含缓存口径）；
/// - 按 1A 归属策略把记录归入实际调用的前端应用 `TokenUsageProvider`。
enum MagpieUsageProcessing {
    static let defaultModel = "unknown"

    /// 1A 归属映射：Magpie `agent` → 对应的前端应用 `TokenUsageProvider`。
    static func attributedProvider(forAgent rawAgent: String?) -> TokenUsageProvider {
        guard let agent = trimmedLowercased(rawAgent) else { return .magpie }
        switch agent {
        case "pialo", "pi":
            return .pi
        case "opencode":
            return .opencode
        case "claude", "claude-desktop", "claude-code":
            return .claude
        case "zcode":
            return .zcode
        case "dsh", "dsh-test":
            return .dsh
        case "codex":
            return .codex
        case "qoder":
            return .qoder
        case "qoder-cn":
            return .qoderCN
        case "codebuddy":
            return .codebuddy
        case "workbuddy":
            return .workbuddy
        case "cursor":
            return .cursor
        case "kimi", "kimi-code":
            return .kimi
        case "grok":
            return .grok
        case "omp":
            return .omp
        case "copilot":
            return .copilot
        case "antigravity", "agy", "agy-cli":
            return .antigravity
        default:
            return .magpie
        }
    }

    /// 真实服务模型名优先级：`served` → `model` → `req` → `"unknown"`。
    static func modelName(from record: MagpieUsageRecord) -> String {
        for candidate in [record.served, record.model, record.req] {
            if let value = trimmedNonEmpty(candidate) {
                return value
            }
        }
        return defaultModel
    }

    /// 六列归一化（`out` 拆出 `reasoning`；`total` 含缓存读/写）；全零 → nil（自动过滤 probe/错误行）。
    static func tokenUsage(from record: MagpieUsageRecord) -> TokenUsage? {
        let input = max(0, record.inTokens ?? 0)
        let cached = max(0, record.cacheRead ?? 0)
        let cacheWrite = max(0, record.cacheWrite ?? 0)
        let reasoning = max(0, record.reasoning ?? 0)
        let rawOutput = max(0, record.outTokens ?? 0)
        let netOutput = max(0, rawOutput - min(rawOutput, reasoning))
        let total = TokenUsage.sumTotal(
            input: input,
            cached: cached,
            cacheCreation: cacheWrite,
            output: netOutput,
            reasoning: reasoning
        )
        guard total > 0 else { return nil }
        return TokenUsage(
            inputTokens: input,
            cachedInputTokens: cached,
            cacheCreationInputTokens: cacheWrite,
            outputTokens: netOutput,
            reasoningOutputTokens: reasoning,
            totalTokens: total
        )
    }

    /// ISO8601 时间戳（支持微秒与 `+08:00` 偏移）→ UTC 半小时桶起点。
    static func bucketStart(from timestamp: String?) -> Date? {
        guard let timestamp = trimmedNonEmpty(timestamp),
              let date = UsageTimestampSanitizer.isoDate(timestamp),
              let seconds = UsageTimestampSanitizer.epochSeconds(date.timeIntervalSince1970) else {
            return nil
        }
        return UsageTimestampSanitizer.halfHourBucket(fromSeconds: Double(seconds))
    }

    /// 会话 id 优先取 `native_session`，缺失回退 `session`。
    static func sessionID(from record: MagpieUsageRecord) -> String? {
        trimmedNonEmpty(record.nativeSession) ?? trimmedNonEmpty(record.session)
    }

    /// 主去重键：`route_id` → `response_id` → 时间戳 + 模型 + 用量签名。
    static func deduplicationKey(
        from record: MagpieUsageRecord,
        usage: TokenUsage,
        model: String,
        timestamp: String
    ) -> String {
        if let routeId = record.routeId, routeId > 0 {
            return "magpie:route:\(routeId)"
        }
        if let responseId = trimmedNonEmpty(record.responseId) {
            return "magpie:resp:\(responseId)"
        }
        return "magpie:ts:\(timestamp):\(model):\(usage.inputTokens):\(usage.cachedInputTokens):\(usage.cacheCreationInputTokens):\(usage.outputTokens):\(usage.reasoningOutputTokens)"
    }

    /// 跨源防双计标记键：写入 `message_seen`，供直连采集器跳过 Magpie 已入账记录。
    static func crossSourceKeys(
        from record: MagpieUsageRecord,
        attributedProvider: TokenUsageProvider
    ) -> [String] {
        var keys: [String] = []
        if let responseId = trimmedNonEmpty(record.responseId) {
            keys.append("xsrc:resp:\(responseId)")
        }
        if attributedProvider == .codex, let sessionID = sessionID(from: record) {
            keys.append("xsrc:codex-session:\(sessionID)")
        }
        return keys
    }

    private static func trimmedNonEmpty(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func trimmedLowercased(_ raw: String?) -> String? {
        trimmedNonEmpty(raw)?.lowercased()
    }
}
