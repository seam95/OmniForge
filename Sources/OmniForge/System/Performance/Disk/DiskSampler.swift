import Foundation
import IOKit

final class DiskSampler: DiskSampling {
    /// diskutil 执行器签名（与 BoundedProcessRunner.runBlocking 一致），可注入供测试
    typealias DiskutilRunner = (URL, [String], BoundedProcessRunner.Options) -> BoundedProcessOutput?
    /// 挂载卷提供器签名，默认读系统真实挂载卷，可注入供单测隔离宿主机卷数量
    typealias MountedVolumesProvider = () -> [DiskSupport.MountedVolume]

    private var previous: [String: (counters: DiskIOCounters, time: TimeInterval)] = [:]
    private var sessionTotals: [String: DiskIOCounters] = [:]
    /// mountPath → diskutil 元数据缓存；isFull 表示已成功跑过完整 diskutil。
    /// stale-while-revalidate：命中即返回（无论新旧），过期/缺失仅异步刷新，
    /// 下一轮采样生效——sample() 不在指标采样队列上同步跑 diskutil。
    private var metadataCache: [String: (metadata: DiskSupport.DiskutilMetadata, updatedAt: TimeInterval, isFull: Bool)] = [:]
    /// 在途异步刷新去重：diskutil 未返回前同一卷不重复发起
    private var inFlightMetadataRefreshes: Set<String> = []
    /// 元数据缓存跨队列访问（采样队列读、元数据队列写），锁保护；
    /// previous/sessionTotals/lastRates 仍只在采样队列串行访问，不入锁。
    private let metadataLock = NSLock()
    private let diskutilRunner: DiskutilRunner
    private let mountedVolumesProvider: MountedVolumesProvider
    /// diskID → 上次有效速率：短间隔样本作废时沿用，避免面板速率闪空
    private var lastRates: [String: (read: Double?, write: Double?)] = [:]
    private static let maxGap: TimeInterval = 15
    private static let metadataRefreshInterval: TimeInterval = 30
    /// 后台可复用 full 缓存上限（对齐 vorssaint / SPEC）
    private static let backgroundMetadataRefreshInterval: TimeInterval = 3600
    /// diskutil 元数据异步刷新队列：独立于共享指标采样队列，
    /// 子进程挂起（超时 8s 上限由有界执行器 SIGKILL 兜底）时不再阻塞
    /// 同轮 CPU/网络等指标的回写。
    private static let metadataRefreshQueue = DispatchQueue(label: "app.omniforge.monitor.disk.metadata", qos: .utility)

    init(
        diskutilRunner: @escaping DiskutilRunner = BoundedProcessRunner.runBlocking,
        mountedVolumesProvider: @escaping MountedVolumesProvider = DiskSupport.mountedVolumes
    ) {
        self.diskutilRunner = diskutilRunner
        self.mountedVolumesProvider = mountedVolumesProvider
    }

    /// Pure helper: compute rates and updated session totals for one disk.
    /// - Returns rates as nil when previous is missing, elapsed is invalid, gap exceeds maxGap,
    ///   or elapsed is shorter than the min delta interval (spike guard; session is kept as-is then).
    /// - Session totals accumulate deltas only when the sample is within maxGap; otherwise reset to zero.
    static func accumulate(
        previous: DiskIOCounters?,
        current: DiskIOCounters,
        session: DiskIOCounters,
        elapsed: TimeInterval?,
        maxGap: TimeInterval,
        minDeltaInterval: TimeInterval = 0.3
    ) -> (rates: (read: Double?, write: Double?), session: DiskIOCounters) {
        guard let previous, let elapsed, elapsed > 0, elapsed <= maxGap else {
            return (rates: (nil, nil), session: DiskIOCounters())
        }
        // 背靠背采样的间隔过短：速率作废防尖刺，会话累计原样保留（仍在有效窗口内）
        if elapsed < minDeltaInterval {
            return (rates: (nil, nil), session: session)
        }

        var nextSession = session
        var readRate: Double?
        var writeRate: Double?

        if current.read >= previous.read {
            let delta = current.read - previous.read
            nextSession.read += delta
            readRate = Double(delta) / elapsed
        }
        if current.written >= previous.written {
            let delta = current.written - previous.written
            nextSession.written += delta
            writeRate = Double(delta) / elapsed
        }

        return (rates: (readRate, writeRate), session: nextSession)
    }

    func sample(now: TimeInterval, refreshMetadata: Bool) throws -> DiskReading {
        let volumes = mountedVolumesProvider()
        let counters = Self.readDiskCounters()
        // Per unique whole-disk / service key: rates + session
        var uniqueRates: [String: (read: Double?, write: Double?)] = [:]
        var uniqueSessions: [String: DiskIOCounters] = [:]

        for (diskID, current) in counters {
            let prev = previous[diskID]
            let elapsed: TimeInterval? = {
                guard let prev, now > prev.time else { return nil }
                return now - prev.time
            }()
            let result = Self.accumulate(
                previous: prev?.counters,
                current: current,
                session: sessionTotals[diskID] ?? DiskIOCounters(),
                elapsed: elapsed,
                maxGap: Self.maxGap
            )
            sessionTotals[diskID] = result.session
            if result.rates.read != nil || result.rates.write != nil {
                lastRates[diskID] = result.rates
            }
            // 速率作废（如补采与 tick 背靠背）时沿用上次有效速率
            uniqueRates[diskID] = lastRates[diskID] ?? result.rates
            uniqueSessions[diskID] = result.session
            previous[diskID] = (current, now)
        }

        // Map volumes → devices；元数据来自 diskutil（带缓存）
        var usedCounterIDs = Set<String>()
        let devices: [DiskDeviceReading] = volumes
            .map { volume in
                let meta = metadata(for: volume, now: now, refresh: refreshMetadata)
                let bsdName = meta.bsdName ?? volume.bsdName
                let wholeDisk = meta.wholeDisk
                    ?? DiskSupport.wholeDiskBSDName(from: bsdName)
                let ioCandidates: [String] = {
                    if !meta.ioCounterIDs.isEmpty {
                        return meta.ioCounterIDs
                    }
                    return [wholeDisk, bsdName].compactMap { $0 }
                }()
                let ioID = Self.bestCounterID(candidates: ioCandidates, counters: counters)
                let rates = ioID.flatMap { uniqueRates[$0] }
                let session = ioID.flatMap { uniqueSessions[$0] }
                if let ioID { usedCounterIDs.insert(ioID) }

                let isInternal = meta.isInternal ?? volume.isInternal
                let isRemovable = meta.isRemovable ?? volume.isRemovable
                let isEjectable = (meta.isEjectable ?? volume.isEjectable)
                    || (!isInternal && isRemovable)
                let capacity = Self.bestCapacity(volume: volume, metadata: meta)
                let displayName: String = {
                    if let media = meta.mediaName, !media.isEmpty { return media }
                    return volume.name
                }()

                return DiskDeviceReading(
                    id: volume.mountPath,
                    name: displayName,
                    mountPath: volume.mountPath,
                    bsdName: bsdName,
                    wholeDisk: wholeDisk,
                    ioCounterID: ioID,
                    totalBytes: capacity.total,
                    freeBytes: capacity.free,
                    usedBytes: capacity.used,
                    isInternal: isInternal,
                    isRemovable: isRemovable,
                    isEjectable: isEjectable,
                    fileSystem: meta.fileSystem,
                    smart: meta.smart,
                    readBytesPerSec: rates?.read,
                    writeBytesPerSec: rates?.write,
                    totalReadBytes: session?.read,
                    totalWrittenBytes: session?.written
                )
            }
            .sorted(by: Self.sortVolumes)

        // Aggregate unique IO (avoid double-counting multi-volume same disk)
        var readRate: Double = 0
        var writeRate: Double = 0
        var sessionRead: UInt64 = 0
        var sessionWritten: UInt64 = 0
        var seenIO = Set<String>()
        for device in devices {
            let ioKey = device.ioCounterID
                ?? device.wholeDisk
                ?? device.bsdName
                ?? device.mountPath
            guard seenIO.insert(ioKey).inserted else { continue }
            if let r = device.readBytesPerSec { readRate += r }
            if let w = device.writeBytesPerSec { writeRate += w }
            if let tr = device.totalReadBytes { sessionRead += tr }
            if let tw = device.totalWrittenBytes { sessionWritten += tw }
        }

        // Include unmapped IO drivers (no volume match) so totals stay complete
        for (diskID, rates) in uniqueRates where !usedCounterIDs.contains(diskID) {
            if let r = rates.read { readRate += r }
            if let w = rates.write { writeRate += w }
            if let session = uniqueSessions[diskID] {
                sessionRead += session.read
                sessionWritten += session.written
            }
        }

        let primary = devices.first(where: { $0.mountPath == "/" })
            ?? devices.first(where: \.isInternal)
            ?? devices.first

        let physicalDisks = DiskSupport.aggregatePhysicalDisks(from: devices)

        return DiskReading(
            devices: devices,
            physicalDisks: physicalDisks,
            readBytesPerSec: readRate,
            writeBytesPerSec: writeRate,
            totalRead: sessionRead,
            totalWritten: sessionWritten,
            freeSpace: primary?.freeBytes ?? DiskSupport.freeSpace(),
            totalSpace: primary?.totalBytes ?? DiskSupport.totalSpace()
        )
    }

    /// 是否需要发起元数据刷新（纯函数，供测试）：
    /// - 前台：缓存超过 30s。
    /// - 后台：仅 isFull 成功缓存可复用至 3600s；isFull=false（上次 diskutil 失败）
    ///   不获后台长缓存。行为差异说明：旧实现前台对失败缓存每 tick 同步重试，
    ///   现统一为 30s 异步重试，避免失败风暴。
    static func needsMetadataRefresh(
        cachedAt: TimeInterval?,
        isFull: Bool,
        now: TimeInterval,
        isForeground: Bool
    ) -> Bool {
        guard let cachedAt else { return true }
        let threshold = isForeground
            ? metadataRefreshInterval
            : (isFull ? backgroundMetadataRefreshInterval : 0)
        return now - cachedAt >= threshold
    }

    /// 元数据读取：命中缓存立即返回；过期或缺失时仅异步刷新并返回现有值。
    /// 首次见到该卷（无缓存）返回 bsd 回退的空 metadata——容量走 FileManager 卷值，
    /// 介质名/SMART 由下一轮（刷新落缓存后）补齐。
    private func metadata(
        for volume: DiskSupport.MountedVolume,
        now: TimeInterval,
        refresh: Bool
    ) -> DiskSupport.DiskutilMetadata {
        let cached = metadataLock.withLock { metadataCache[volume.mountPath] }
        if let cached,
           !Self.needsMetadataRefresh(cachedAt: cached.updatedAt, isFull: cached.isFull, now: now, isForeground: refresh) {
            return cached.metadata
        }
        scheduleMetadataRefresh(for: volume, now: now)
        return cached?.metadata ?? Self.fallbackMetadata(fallbackBSD: volume.bsdName)
    }

    /// 异步刷新元数据缓存（在途去重）：结果写回缓存，供下一轮 sample 使用。
    private func scheduleMetadataRefresh(for volume: DiskSupport.MountedVolume, now: TimeInterval) {
        let mountPath = volume.mountPath
        let started = metadataLock.withLock {
            guard !inFlightMetadataRefreshes.contains(mountPath) else { return false }
            inFlightMetadataRefreshes.insert(mountPath)
            return true
        }
        guard started else { return }
        Self.metadataRefreshQueue.async { [weak self] in
            guard let self else { return }
            let result = Self.diskutilMetadata(
                for: mountPath,
                fallbackBSD: volume.bsdName,
                runner: self.diskutilRunner
            )
            // 仅成功完整解析才 isFull=true；失败写 isFull=false，允许后续重试
            self.metadataLock.withLock {
                self.metadataCache[mountPath] = (result.metadata, now, result.isFull)
                self.inFlightMetadataRefreshes.remove(mountPath)
            }
        }
    }

    /// 无 diskutil 结果时的回退元数据：bsd 链推导保证 IO 计数映射可用
    static func fallbackMetadata(fallbackBSD: String?) -> DiskSupport.DiskutilMetadata {
        var empty = DiskSupport.DiskutilMetadata()
        empty.bsdName = fallbackBSD
        empty.wholeDisk = DiskSupport.wholeDiskBSDName(from: fallbackBSD)
        empty.ioCounterIDs = [empty.wholeDisk, fallbackBSD].compactMap { $0 }
        return empty
    }

    /// 跑 diskutil；失败时返回带 bsd 回退的空 metadata（isFull=false），不中断采样
    private static func diskutilMetadata(
        for mountPath: String,
        fallbackBSD: String?,
        runner: (URL, [String], BoundedProcessRunner.Options) -> BoundedProcessOutput? = BoundedProcessRunner.runBlocking
    ) -> (metadata: DiskSupport.DiskutilMetadata, isFull: Bool) {
        guard let info = runDiskutilInfo(mountPath, runner: runner) else {
            return (fallbackMetadata(fallbackBSD: fallbackBSD), false)
        }
        var meta = DiskSupport.metadata(fromDiskutilInfo: info)
        if meta.bsdName == nil {
            meta.bsdName = fallbackBSD
        }
        if meta.wholeDisk == nil {
            meta.wholeDisk = DiskSupport.wholeDiskBSDName(from: meta.bsdName ?? fallbackBSD)
        }
        if meta.ioCounterIDs.isEmpty {
            meta.ioCounterIDs = [meta.wholeDisk, meta.bsdName ?? fallbackBSD].compactMap { $0 }
        }
        return (meta, true)
    }

    /// 测试可观察：指定挂载点是否已有指定完整度的元数据缓存
    func hasCachedMetadata(_ mountPath: String, isFull: Bool) -> Bool {
        metadataLock.withLock {
            guard let cached = metadataCache[mountPath] else { return false }
            return cached.isFull == isFull
        }
    }

    /// diskutil 经有界执行器（超时 8s）：并发排空两路管道防等待环死锁，
    /// 子进程挂起时到点 SIGKILL 回收。runner 可注入供测试。
    static func runDiskutilInfo(
        _ mountPath: String,
        runner: (URL, [String], BoundedProcessRunner.Options) -> BoundedProcessOutput? = BoundedProcessRunner.runBlocking
    ) -> [String: Any]? {
        guard let result = runner(
                URL(fileURLWithPath: "/usr/sbin/diskutil"),
                ["info", "-plist", mountPath],
                .init(timeout: 8)
        ), result.succeeded,
            let data = result.stdout.data(using: .utf8) else { return nil }
        var format = PropertyListSerialization.PropertyListFormat.xml
        guard let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: &format),
              let dict = plist as? [String: Any] else { return nil }
        return dict
    }

    /// 容量：优先 FileManager 卷值。freeBytes==0 是合法“已满”状态，不得用 APFSContainerFree 覆盖。
    /// 仅当卷 total 不可用（==0）时，才回退 diskutil 容器容量字段。
    static func bestCapacity(
        volume: DiskSupport.MountedVolume,
        metadata: DiskSupport.DiskutilMetadata
    ) -> (total: UInt64, free: UInt64, used: UInt64) {
        if volume.totalBytes > 0 {
            let total = volume.totalBytes
            let free = min(volume.freeBytes, total)
            return (total, free, total - free)
        }
        let total = metadata.totalBytes ?? 0
        let free = min(metadata.freeBytes ?? 0, total)
        if let metadataUsed = metadata.usedBytes {
            return (total, free, min(metadataUsed, total))
        }
        return (total, free, total >= free ? total - free : 0)
    }

    private static func bestCounterID(candidates: [String], counters: [String: DiskIOCounters]) -> String? {
        for id in candidates {
            if counters[id] != nil { return id }
        }
        return nil
    }

    private static func sortVolumes(_ lhs: DiskDeviceReading, _ rhs: DiskDeviceReading) -> Bool {
        if lhs.isInternal != rhs.isInternal { return lhs.isInternal && !rhs.isInternal }
        if lhs.mountPath == "/" { return true }
        if rhs.mountPath == "/" { return false }
        return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
    }

    /// IOBlockStorageDriver counters keyed by whole-disk BSD name when available.
    private static func readDiskCounters() -> [String: DiskIOCounters] {
        var iterator = io_iterator_t()
        guard IOServiceGetMatchingServices(
            kIOMainPortDefault,
            IOServiceMatching("IOBlockStorageDriver"),
            &iterator
        ) == kIOReturnSuccess else { return [:] }
        defer { IOObjectRelease(iterator) }

        var result: [String: DiskIOCounters] = [:]
        var service = IOIteratorNext(iterator)
        while service != 0 {
            if let stats = IORegistryEntryCreateCFProperty(
                service,
                "Statistics" as CFString,
                kCFAllocatorDefault,
                0
            )?.takeRetainedValue() as? [String: Any] {
                let read = DiskSupport.uint(stats["Bytes (Read)"]) ?? 0
                let written = DiskSupport.uint(stats["Bytes (Write)"]) ?? 0
                let key = wholeDiskBSDName(descendingFrom: service) ?? String(describing: service)
                // Prefer first whole-disk entry; avoid overwriting with zeros later
                if result[key] == nil {
                    result[key] = DiskIOCounters(read: read, written: written)
                }
            }
            IOObjectRelease(service)
            service = IOIteratorNext(iterator)
        }
        return result
    }

    private static func wholeDiskBSDName(descendingFrom entry: io_registry_entry_t) -> String? {
        if let whole = property("Whole", from: entry) as? Bool,
           whole,
           let name = property("BSD Name", from: entry) as? String {
            return DiskSupport.wholeDiskBSDName(from: name) ?? name
        }

        var childIterator = io_iterator_t()
        guard IORegistryEntryGetChildIterator(entry, kIOServicePlane, &childIterator) == kIOReturnSuccess else {
            return nil
        }
        defer { IOObjectRelease(childIterator) }

        var child = IOIteratorNext(childIterator)
        while child != 0 {
            if let name = wholeDiskBSDName(descendingFrom: child) {
                IOObjectRelease(child)
                return name
            }
            IOObjectRelease(child)
            child = IOIteratorNext(childIterator)
        }
        return nil
    }

    private static func property(_ key: String, from entry: io_registry_entry_t) -> Any? {
        IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue()
    }
}
