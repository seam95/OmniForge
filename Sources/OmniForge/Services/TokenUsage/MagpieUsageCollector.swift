import Foundation

/// 探测本机是否存在活跃的 Magpie 用量日志（`usage.jsonl` 或 `usage-archive/*.jsonl.gz`）。
enum MagpiePresence {
    static func defaultConfigDirectory(
        homePath: String = FileManager.default.homeDirectoryForCurrentUser.path,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        if let override = environment["MAGPIE_CONFIG_DIR"], !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        return URL(fileURLWithPath: homePath, isDirectory: true)
            .appendingPathComponent(".config/magpie", isDirectory: true)
    }

    private static let activeCacheLock = NSLock()
    private static var activeCache: (timestamp: TimeInterval, value: Bool)?
    private static let activeCacheTTL: TimeInterval = 30

    static func isActiveCached(
        ttl: TimeInterval = activeCacheTTL,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> Bool {
        activeCacheLock.lock()
        if let cached = activeCache, now - cached.timestamp >= 0, now - cached.timestamp < ttl {
            let value = cached.value
            activeCacheLock.unlock()
            return value
        }
        activeCacheLock.unlock()
        let active = isActive()
        activeCacheLock.lock()
        activeCache = (now, active)
        activeCacheLock.unlock()
        return active
    }

    static func isActive(
        configDirectory: URL = defaultConfigDirectory(),
        fileManager: FileManager = .default
    ) -> Bool {
        let liveURL = configDirectory.appendingPathComponent("usage.jsonl")
        if fileManager.fileExists(atPath: liveURL.path) {
            return true
        }
        let archiveDir = configDirectory.appendingPathComponent("usage-archive", isDirectory: true)
        guard let entries = try? fileManager.contentsOfDirectory(
            at: archiveDir,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return false
        }
        return entries.contains { $0.lastPathComponent.hasSuffix(".jsonl.gz") }
    }
}

/// Magpie 网关用量采集器：权威读取实时 `usage.jsonl` 与历史归档 `usage-archive/usage-*.jsonl.gz`。
///
/// 策略：
/// - 归档 `.gz` 文件走 `GzipStreamDecoder` 流式解压，并用 `file_signatures(provider: .magpie)` 跳过未变文件；
/// - 实时 `usage.jsonl` 走 `JSONLStreamReader.forEachLine` 字节游标增量读取；
/// - 每条有效记录按 1A 规则归属到实际前端应用 `TokenUsageProvider`（经 `ScanCommit.bucketDeltas` 原子累加），
///   并同步登记 `xsrc:resp:`（及 Codex `xsrc:codex-session:`）防止直连采集器双计。
///
/// 隐私红线：只解析时间、身份、模型与 token 数值字段，绝不读正文/密钥。
final class MagpieUsageCollector: JSONLUsageCollectorBase {
    private let configDirectory: URL
    private var archiveSignatures: [String: UsageFileSignature] = [:]
    private var signaturesLoaded = false

    private var liveUsageURL: URL {
        configDirectory.appendingPathComponent("usage.jsonl").standardizedFileURL
    }

    private var archiveDirectoryURL: URL {
        configDirectory.appendingPathComponent("usage-archive", isDirectory: true).standardizedFileURL
    }

    init(
        store: UsageStoring,
        configDirectory: URL = MagpiePresence.defaultConfigDirectory(),
        fileManager: FileManager = .default,
        scheduler: RepeatingScheduling = TimerRepeatingScheduler(),
        watcher: DirectoryWatching = DispatchSourceDirectoryWatcher(),
        scanInterval: TimeInterval = JSONLUsageCollectorBase.defaultScanInterval
    ) {
        self.configDirectory = configDirectory.standardizedFileURL
        super.init(
            provider: .magpie,
            store: store,
            scanInterval: scanInterval,
            fileManager: fileManager,
            scheduler: scheduler,
            watcher: watcher
        )
    }

    override var usesRealDirectories: Bool {
        configDirectory == MagpiePresence.defaultConfigDirectory().standardizedFileURL
    }

    override var primaryWatchDirectory: URL? { configDirectory }

    override var seenKeyPrefixes: [String] { ["magpie:", "xsrc:"] }

    @discardableResult
    override func performScan() -> Bool {
        let archiveFiles = enumerateArchiveFiles()
        let liveFile = fileManager.fileExists(atPath: liveUsageURL.path) ? liveUsageURL : nil
        guard !archiveFiles.isEmpty || liveFile != nil else { return true }

        loadPersistedSignaturesIfNeeded()
        let cursors = store.loadCursors()

        let changedArchives: [(url: URL, signature: UsageFileSignature?)] = archiveFiles.compactMap { url in
            let sig = fileSignature(for: url)
            if let sig, archiveSignatures[url.path] == sig {
                return nil
            }
            return (url, sig)
        }

        var liveNeedsScan = false
        if let liveFile {
            if let cursor = cursors[liveFile.path],
               let attrs = try? fileManager.attributesOfItem(atPath: liveFile.path),
               let inode = (attrs[.systemFileNumber] as? NSNumber)?.uint64Value,
               let size = (attrs[.size] as? NSNumber)?.uint64Value {
                liveNeedsScan = (cursor.inode != inode || cursor.offset != size)
            } else {
                liveNeedsScan = true
            }
        }

        guard !changedArchives.isEmpty || liveNeedsScan else { return true }

        let scan = ScanContext(
            provider: .magpie,
            aggregator: UsageAggregator { [store] key in
                store.loadBucket(key)
            },
            seen: store.loadSeenKeys(prefixes: seenKeyPrefixes)
        )
        let decoder = JSONDecoder()
        var pendingSignatures: [String: UsageFileSignature] = [:]
        var commit = ScanCommit()

        // 1. 先处理历史归档 .jsonl.gz
        for (archiveURL, sig) in changedArchives {
            let ok = GzipStreamDecoder.forEachLine(fileURL: archiveURL) { line in
                processRecordLine(line, decoder: decoder, scan: scan)
            }
            if ok, let sig {
                pendingSignatures[archiveURL.path] = sig
            }
        }

        // 2. 再处理实时 usage.jsonl（字节游标增量）
        if let liveFile, liveNeedsScan {
            let previous = cursors[liveFile.path]
            if let newCursor = JSONLStreamReader.forEachLine(
                fileURL: liveFile,
                previous: previous,
                fileManager: fileManager,
                consume: { line in
                    processRecordLine(line, decoder: decoder, scan: scan)
                }
            ) {
                commit.cursors[liveFile.path] = newCursor
            }
        }

        commit.bucketDeltas = scan.aggregator.drainDeltas()
        commit.crossSourceGuardedDeltas = scan.drainCrossSourceGuardedDeltas()
        commit.newSeenKeys = scan.drainNewSeen()
        commit.seenAt = Date()
        if !pendingSignatures.isEmpty {
            commit.fileSignatureUpdates = [.magpie: pendingSignatures]
        }

        guard !commit.bucketDeltas.isEmpty
            || !commit.crossSourceGuardedDeltas.isEmpty
            || !commit.newSeenKeys.isEmpty
            || !commit.cursors.isEmpty
            || !pendingSignatures.isEmpty else {
            return true
        }

        do {
            try store.commitScan(commit)
            archiveSignatures.merge(pendingSignatures) { _, latest in latest }
            return true
        } catch {
            print("[MagpieUsageCollector] commitScan failed, will retry next scan: \(error)")
            return false
        }
    }

    private func processRecordLine(_ line: String, decoder: JSONDecoder, scan: ScanContext) {
        // 不再硬编码要求 "\"in\""：若日志对零值 inTokens 使用 omitempty 省略（纯缓存命中），仍须正常入账。
        guard line.first == "{", line.contains("\"t\"") else { return }
        guard let record = try? decoder.decode(MagpieUsageRecord.self, from: Data(line.utf8)) else {
            return
        }
        guard let usage = MagpieUsageProcessing.tokenUsage(from: record),
              let timestamp = record.t,
              let bucketStart = MagpieUsageProcessing.bucketStart(from: timestamp) else {
            return
        }
        let model = MagpieUsageProcessing.modelName(from: record)
        let dedupKey = MagpieUsageProcessing.deduplicationKey(
            from: record,
            usage: usage,
            model: model,
            timestamp: timestamp
        )
        guard scan.markSeen(dedupKey) else { return }

        let targetProvider = MagpieUsageProcessing.attributedProvider(forAgent: record.agent)
        let crossSourceKeys = MagpieUsageProcessing.crossSourceKeys(
            from: record,
            attributedProvider: targetProvider
        )
        let responseKey = crossSourceKeys.first { $0.hasPrefix("xsrc:resp:") }
        let extraKeys = crossSourceKeys.filter { $0 != responseKey }
        if let responseKey, scan.isSeen(responseKey) {
            return
        }

        let conversationDelta: Int
        if let sessionID = MagpieUsageProcessing.sessionID(from: record) {
            let sessionMarker = "magpie:session:\(targetProvider.rawValue):\(sessionID)"
            conversationDelta = scan.markSeen(sessionMarker) ? 1 : 0
        } else {
            conversationDelta = 0
        }

        if let responseKey {
            // 事务内原子判重 xsrc:resp: 后再累加，消除与直连采集器并发扫描时的 TOCTOU 双计。
            scan.ingestCrossSourceGuarded(
                guardKey: responseKey,
                additionalSeenKeys: extraKeys,
                usage: usage,
                conversationDelta: conversationDelta,
                model: model,
                bucketStart: bucketStart,
                overrideProvider: targetProvider
            )
            return
        }
        for key in extraKeys {
            _ = scan.markSeen(key)
        }

        scan.ingest(
            dedupKey: nil,
            usage: usage,
            conversationDelta: conversationDelta,
            model: model,
            bucketStart: bucketStart,
            overrideProvider: targetProvider
        )
    }

    private func enumerateArchiveFiles() -> [URL] {
        guard let entries = try? fileManager.contentsOfDirectory(
            at: archiveDirectoryURL,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        return entries
            .filter { url in
                let name = url.lastPathComponent
                return name.hasPrefix("usage-") && name.hasSuffix(".jsonl.gz")
            }
            .map(\.standardizedFileURL)
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    private func loadPersistedSignaturesIfNeeded() {
        guard !signaturesLoaded else { return }
        signaturesLoaded = true
        archiveSignatures.merge(store.loadFileSignatures(provider: .magpie)) { _, persisted in persisted }
    }

    private func fileSignature(for url: URL) -> UsageFileSignature? {
        guard let attrs = try? fileManager.attributesOfItem(atPath: url.path),
              let size = (attrs[.size] as? NSNumber)?.int64Value,
              let modifiedAt = attrs[.modificationDate] as? Date else {
            return nil
        }
        return UsageFileSignature(size: size, modifiedAt: modifiedAt)
    }
}
