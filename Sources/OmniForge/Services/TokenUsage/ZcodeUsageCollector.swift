import Combine
import Foundation
import GRDB

/// zcode 用量采集器（B 类 SQLite，opencode-fork schema）。
///
/// 数据源：`~/.zcode/cli/db/db.sqlite`（`$ZCODE_HOME` 覆盖）。复用 opencode 的
/// `message` 表读取与差分，并关联 `model_usage` 表补齐 `provider_id`；
/// ZCode 原始 `input` 含 `cache.read`、`output` 含 `reasoning`，须先减法拆净再计含缓存总量。
/// 按 `providerID` **黑名单**过滤 anthropic/openai/google 子代理；启用 Magpie 优先时
/// 额外跳过 `provider_id` 含 `magpie` 的记录。
///
/// 隐私红线（SPEC 2.6）：DB 只读打开，只读身份/模型/时间/用量字段。
final class ZcodeUsageCollector: OpencodeSchemaCollectorBase {
    static func defaultDatabaseURL(
        homePath: String = FileManager.default.homeDirectoryForCurrentUser.path,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        if let override = environment["ZCODE_HOME"], !override.isEmpty {
            return URL(fileURLWithPath: override).appendingPathComponent("cli/db/db.sqlite")
        }
        return URL(fileURLWithPath: homePath + "/.zcode/cli/db/db.sqlite")
    }

    private let configuredDatabaseURL: URL
    private let skipMagpieProxiedProvider: @Sendable () -> Bool

    init(
        store: UsageStoring,
        databaseURL: URL = ZcodeUsageCollector.defaultDatabaseURL(),
        skipMagpieProxied: Bool = false,
        skipMagpieProxiedProvider: (@Sendable () -> Bool)? = nil,
        fileManager: FileManager = .default,
        scheduler: RepeatingScheduling = TimerRepeatingScheduler(),
        watcher: DirectoryWatching = DispatchSourceDirectoryWatcher(),
        scanInterval: TimeInterval = JSONLUsageCollectorBase.defaultScanInterval
    ) {
        self.configuredDatabaseURL = databaseURL
        self.skipMagpieProxiedProvider = skipMagpieProxiedProvider ?? { skipMagpieProxied }
        super.init(
            provider: .zcode,
            store: store,
            scanInterval: scanInterval,
            fileManager: fileManager,
            scheduler: scheduler,
            watcher: watcher
        )
    }

    override var schemaDatabaseURL: URL? { configuredDatabaseURL }

    override var inputIncludesCacheRead: Bool { true }

    override var outputIncludesReasoning: Bool { true }

    override var skipMagpieProxied: Bool { skipMagpieProxiedProvider() }

    override var usesRealDirectories: Bool {
        configuredDatabaseURL == ZcodeUsageCollector.defaultDatabaseURL()
    }

    override func resolveSupplementalProviderIDs(in db: Database) -> [String: String] {
        guard (try? db.tableExists("model_usage")) == true else { return [:] }
        guard let rows = try? Row.fetchAll(
            db,
            sql: """
            SELECT assistant_message_id, provider_id FROM model_usage
            WHERE assistant_message_id IS NOT NULL AND provider_id IS NOT NULL
            """
        ) else {
            return [:]
        }
        var map: [String: String] = [:]
        for row in rows {
            if let messageID = row["assistant_message_id"] as String?,
               let providerID = row["provider_id"] as String?,
               !messageID.isEmpty, !providerID.isEmpty {
                map[messageID] = providerID
            }
        }
        return map
    }

    override func isNativeMessage(_ data: OpencodeMessageData) -> Bool {
        // 兼容 v2 嵌套 model.providerID 以及 model_usage.provider_id。
        let provider = (data.effectiveProviderID ?? "").lowercased()
        if skipMagpieProxiedProvider() && provider.contains("magpie") {
            return false
        }
        if provider.isEmpty {
            // 2026-09 起 fork 新 schema 不再落 providerID：改按模型 id 前缀拦
            // 子代理（claude / gpt / gemini / o 系，由 Claude/Codex/Gemini 独立
            // 采集），其余放行——原生消息不得因 provider 字段缺失被静默丢弃。
            let model = (data.effectiveModelID ?? "").lowercased()
            guard !model.isEmpty else { return false }
            let subagentModelPrefixes = ["claude", "gpt", "gemini", "o1", "o3", "o4"]
            return !subagentModelPrefixes.contains(where: model.hasPrefix)
        }
        return !(provider.contains("anthropic")
            || provider.contains("openai")
            || provider.contains("google"))
    }
}