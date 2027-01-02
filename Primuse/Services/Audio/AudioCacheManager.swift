import Darwin
import CryptoKit
import Foundation
import Observation
import PrimuseKit

struct AutomaticOfflinePinRequest: Sendable {
    let path: String
    let playlistIDs: Set<String>
    let expectedByteCount: Int64
}

struct AudioCachePathLease: Hashable, Sendable {
    fileprivate let id: UUID
}

/// 只读播放不进入缓存 actor 的整库清点队列;淘汰和源隔离使用同一把锁检查保护。
private final class PlaybackCacheReadLeases: @unchecked Sendable {
    private let lock = NSLock()
    private var paths: [UUID: String] = [:]
    private var counts: [String: Int] = [:]
    private var purgeGenerations: [String: Int] = [:]
    private var completedPurgeGenerations: [String: Int] = [:]
    private var purgesInProgress: Set<String> = []

    func acquire(path: String) -> AudioCachePathLease? {
        lock.withLock {
            guard !purgeGenerations.keys.contains(where: { path.hasPrefix($0) }) else { return nil }
            let lease = AudioCachePathLease(id: UUID())
            paths[lease.id] = path
            for member in AudioCachePathFamily.relativePaths(for: path) { counts[member, default: 0] += 1 }
            return lease
        }
    }

    @discardableResult
    func release(_ lease: AudioCachePathLease) -> Bool {
        lock.withLock {
            guard let path = paths.removeValue(forKey: lease.id) else { return false }
            for member in AudioCachePathFamily.relativePaths(for: path) {
                let count = (counts[member] ?? 1) - 1
                counts[member] = count > 0 ? count : nil
            }
            return true
        }
    }

    func protects(_ path: String) -> Bool { lock.withLock { (counts[path] ?? 0) > 0 } }
    func hasSource(_ prefix: String) -> Bool { lock.withLock { paths.values.contains { $0.hasPrefix(prefix) } } }
    func blocks(_ path: String) -> Bool {
        lock.withLock { purgeGenerations.keys.contains { path.hasPrefix($0) } }
    }
    func isPurging(_ prefix: String, generation: Int) -> Bool {
        lock.withLock { purgeGenerations[prefix] == generation }
    }
    func beginPurge(_ prefix: String, generation: Int) -> Bool {
        lock.withLock {
            guard generation > (completedPurgeGenerations[prefix] ?? .min),
                  generation >= (purgeGenerations[prefix] ?? .min) else { return false }
            purgeGenerations[prefix] = generation
            return true
        }
    }
    func endPurge(_ prefix: String, generation: Int) {
        lock.withLock {
            completedPurgeGenerations[prefix] = max(completedPurgeGenerations[prefix] ?? .min, generation)
            finishPurgeIfCompleted(prefix)
        }
    }

    func beginPurgeOperation(_ prefix: String, generation: Int) -> Bool {
        lock.withLock {
            guard purgeGenerations[prefix] == generation,
                  !paths.values.contains(where: { $0.hasPrefix(prefix) }),
                  purgesInProgress.insert(prefix).inserted else { return false }
            return true
        }
    }

    func finishPurgeOperation(_ prefix: String) {
        lock.withLock {
            purgesInProgress.remove(prefix)
            finishPurgeIfCompleted(prefix)
        }
    }

    private func finishPurgeIfCompleted(_ prefix: String) {
        guard !purgesInProgress.contains(prefix),
              let active = purgeGenerations[prefix],
              active <= (completedPurgeGenerations[prefix] ?? .min) else { return }
        purgeGenerations[prefix] = nil
    }

    @discardableResult
    func performIfUnused(_ path: String, operation: () throws -> Void) rethrows -> Bool {
        try lock.withLock {
            guard (counts[path] ?? 0) == 0 else { return false }
            try operation()
            return true
        }
    }
}

/// 精简副本装好之后原文件的去留。
enum OfflineCompactionFinish: Sendable, Equatable {
    /// 原文件已删, 只留副本。
    case replacedOriginal
    /// 原文件此刻正被播放或写入, 两份都先留着, 没人用之后再删。
    case keptOriginal
    /// 转换期间这首歌不再离线或原文件被换掉了, 副本已删。
    case abandoned
}

enum SupersededOfflineOriginalRemoval: Sendable, Equatable {
    case removed
    case inUse
    case notApplicable
}

enum AudioCacheTransferReservationApproval: Sendable, Equatable {
    case approved(Int64)
    case invalidLease
    case insufficientCapacity(available: Int64)
}

enum AudioCachePathFamily {
    static func relativePaths(for path: String) -> Set<String> {
        let partial = path + ".partial"
        let refresh = path + ".refresh"
        return [
            path,
            path + ".installing",
            partial,
            partial + CloudPlaybackSource.prewarmMarkerSuffix,
            path + ".offline",
            refresh,
            refresh + ".installing",
            refresh + ".offline",
            OfflineDownloadQualityPolicy.compactRelativePath(forCanonical: path),
        ]
    }

    /// 传输中途的临时文件, 从来不代表一份能播的下载。
    static func isTransferArtifact(_ path: String) -> Bool {
        [".partial", ".offline", ".refresh", ".installing",
         CloudPlaybackSource.prewarmMarkerSuffix].contains(where: path.hasSuffix)
    }
}

enum AudioCacheTransferCapacityPolicy {
    static func isSatisfied(
        currentSize: Int64,
        limitBytes: Int64,
        reservedBytes: Int64
    ) -> Bool {
        guard let target = AudioCacheLimitPolicy.evictionTarget(
            limitBytes: limitBytes,
            reserveBytes: reservedBytes
        ) else { return true }
        return currentSize <= target
    }
}

enum AutomaticOfflineArtifactPolicy {
    static func signature(
        sourceID: String,
        filePath: String,
        fileFormat: String,
        fileSize: Int64,
        revision: String?,
        lastModified: Date?,
        sourceIdentitySignature: String
    ) -> String {
        let components = [
            sourceID,
            filePath,
            fileFormat,
            String(fileSize),
            revision ?? "",
            lastModified.map { String($0.timeIntervalSince1970) } ?? "",
            sourceIdentitySignature,
        ]
        let digest = SHA256.hash(data: Data(components.joined(separator: "\0").utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    static func provenanceIsTrusted(
        recordedArtifactSignature: String?,
        desiredArtifactSignature: String
    ) -> Bool {
        recordedArtifactSignature == desiredArtifactSignature
    }

    static func refreshDisposition(
        fileExists: Bool,
        recordedArtifactSignature: String?,
        desiredArtifactSignature: String,
        recordedSourceIdentitySignature: String?,
        desiredSourceIdentitySignature: String,
        knownContentIsCurrent: Bool = true,
        sourceScopeIsVerified: Bool = false
    ) -> AutomaticOfflineRefreshDisposition {
        guard fileExists else { return .none }
        if isUntracked(
            recordedArtifactSignature: recordedArtifactSignature,
            recordedSourceIdentitySignature: recordedSourceIdentitySignature
        ) {
            // 这条队列从没经手过的文件：播放缓存、手动离线、设备间同步来的。
            // 源的账号或内容根一变，SourceManager 会先把整个源的缓存目录隔离掉，
            // 还留在目录里的就属于当前账号，打开「始终保持离线」时直接接手。
            // 只有队列记得这首歌换过内容时才重下，而且下完前旧文件照常能播。
            return knownContentIsCurrent ? .none : .preserveExisting
        }
        if provenanceIsTrusted(
            recordedArtifactSignature: recordedArtifactSignature,
            desiredArtifactSignature: desiredArtifactSignature
        ) {
            return .none
        }
        if recordedSourceIdentitySignature == desiredSourceIdentitySignature {
            return .preserveExisting
        }
        // 记录的账号作用域对不上，但源的缓存目录刚校验过：换账号的源在校验时已
        // 整目录隔离，还在的文件就是当前账号的（多半是旧版按线路记的来历）。
        // 内容是否一致无从判断，所以照样刷新，只是下完前旧文件照常能播。
        if sourceScopeIsVerified {
            return .preserveExisting
        }
        return .discardUntrusted
    }

    static func isUntracked(
        recordedArtifactSignature: String?,
        recordedSourceIdentitySignature: String?
    ) -> Bool {
        recordedArtifactSignature == nil && recordedSourceIdentitySignature == nil
    }
}

/// 旧版的完成记录与下载来历按含线路的源指纹计算，只增改外网地址就全部
/// 对不上。现在按账号作用域计算；记录恰好等于旧算法对当前这首歌的结果时
/// 原样换算成新值，升级后已离线的歌不必再下一遍。其他记录保持原样，交给
/// 正常的来历判定。
enum AutomaticOfflineLegacySignaturePolicy {
    static func translated(
        _ recorded: String?,
        legacy: String,
        current: String
    ) -> String? {
        guard let recorded, recorded == legacy else { return recorded }
        return current
    }
}

enum AutomaticOfflineSourceCooldownPolicy {
    static func adjustedAttemptDate(
        current: Date,
        jobSourceID: String,
        failedSourceID: String,
        cooldownUntil: Date,
        failureKind: AutomaticOfflineFailureKind
    ) -> Date {
        guard failureKind.requiresSourceCooldown,
              jobSourceID == failedSourceID else { return current }
        return max(current, cooldownUntil)
    }
}

enum AutomaticOfflineDiskAdmissionPolicy {
    static func adjustedAvailableBytes(
        physicalAvailableBytes: Int64,
        refreshDisposition: AutomaticOfflineRefreshDisposition,
        recoverableArtifactBytes: Int64
    ) -> Int64 {
        guard refreshDisposition == .discardUntrusted else {
            return physicalAvailableBytes
        }
        let result = physicalAvailableBytes.addingReportingOverflow(
            max(0, recoverableArtifactBytes)
        )
        return result.overflow ? .max : result.partialValue
    }
}

enum AutomaticOfflineSongPolicy {
    static func supports(_ song: Song) -> Bool {
        song.isStreamDescriptor || song.fileSize > 0
    }
}

struct AutomaticOfflineJobSongSnapshot: Codable, Equatable, Sendable {
    let id: String
    let title: String
    let fileFormat: AudioFormat
    let filePath: String
    let sourceID: String
    let fileSize: Int64

    init(_ song: Song) {
        id = song.id
        title = song.title
        fileFormat = song.fileFormat
        filePath = song.filePath
        sourceID = song.sourceID
        fileSize = song.fileSize
    }

    var materializedSong: Song {
        Song(
            id: id,
            title: title,
            fileFormat: fileFormat,
            filePath: filePath,
            sourceID: sourceID,
            fileSize: fileSize
        )
    }
}

struct AutomaticOfflineCompletionDeltaPayload: Codable, Sendable {
    let completedSignatures: [String: String]
    let artifactPath: String
    let artifactSignature: String
    let sourceIdentitySignature: String
    let sourceID: String
}

enum AutomaticOfflineArtifactIndex {
    static func key(path: String, signature: String) -> String {
        path + "\0" + signature
    }

    static func make(
        from desiredSongs: some Sequence<AlwaysDownloadDesiredSong>
    ) -> [String: [String]] {
        var songIDsByArtifact: [String: [String]] = [:]
        for desired in desiredSongs {
            songIDsByArtifact[
                key(path: desired.artifactPath, signature: desired.artifactSignature),
                default: []
            ].append(desired.song.id)
        }
        return songIDsByArtifact
    }
}

enum OfflineAudioCacheState: String, Codable, Sendable, Equatable {
    case notCached
    case cached
    case pinned
    case downloading
    case failed
}

struct OfflineAudioCacheSnapshot: Sendable, Equatable {
    var state: OfflineAudioCacheState
    var progress: Double?
    var byteCount: Int64?
    var errorMessage: String?

    static let notCached = OfflineAudioCacheSnapshot(
        state: .notCached,
        progress: nil,
        byteCount: nil,
        errorMessage: nil
    )

    var isPinned: Bool { state == .pinned }
    var isDownloading: Bool { state == .downloading }
    var isDownloaded: Bool { state == .pinned }
    var isAvailableLocally: Bool { state == .cached || state == .pinned }
}

extension Notification.Name {
    static let primuseAudioCacheFilesDidChange = Notification.Name("primuse.audioCacheFilesDidChange")
    static let primuseOfflineDownloadsDidChange = Notification.Name("primuse.offlineDownloadsDidChange")
}

/// LRU cache manager for audio files. Enforces the configured disk size limit
/// by evicting least-recently-accessed files when the cache grows too large.
actor AudioCacheManager {
    static let shared = AudioCacheManager()

    static let defaultMaxCacheSize = AudioCacheLimitPolicy.defaultBytes

    private var accessLog: [String: Date] = [:]
    private var offlineManifest: [String: OfflineManifestEntry] = [:]
    private var automaticPlaylistProtectedPaths: Set<String> = []
    var automaticPlaylistReconciliationGeneration = 0 // 已经对过账的最大一代,比它小的是过时的一轮
    private var trackedFileSizes: [String: Int64] = [:]
    private var trackedFileModificationDates: [String: Date] = [:]
    private var trackedTotalSize: Int64 = 0
    private nonisolated let playbackReadLeases = PlaybackCacheReadLeases()
    private var leasedPathCounts: [String: Int] = [:]
    private var leasedPathsByID: [UUID: Set<String>] = [:]
    /// 主动离线模式开启期间暂停自动 LRU 清理，避免把唯一可离线播放的缓存淘汰掉。
    private var suspendsAutomaticEviction = false

    func setAutomaticEvictionSuspended(_ suspended: Bool) {
        suspendsAutomaticEviction = suspended
    }
    private var leasedCanonicalPathByID: [UUID: String] = [:]
    private var reservedBytesByLeaseID: [UUID: Int64] = [:]
    private var reservationUsesConfiguredCacheByLeaseID: [UUID: Bool] = [:]
    private var activeReservedBytes: Int64 = 0
    private var activeConfiguredCacheReservedBytes: Int64 = 0
    private let logURL: URL
    private let manifestURL: URL
    /// 旧版本把离线清单放在缓存目录里, 读到就搬进离线目录。
    private let legacyManifestURL: URL
    private let basePath: URL
    /// 旧版离线文件与私有清单。新下载文件由 downloadStore 管理。
    private let offlineBasePath: URL
    nonisolated let downloadStore: OfflineDownloadFileStore
    private var downloadDisplayNames: [String: String] = [:]
    private var downloadReconciliationTask: Task<Void, Never>?
    /// 缓存目录完好的标记。系统清缓存时它跟着没了, 下次启动就知道要从离线目录
    /// 把离线下载的入口链回来。
    private let cacheIntactMarkerURL: URL
    private let quarantineBasePath: URL
    /// 隔离区没有读回逻辑，只在存储管理里显示占用、由用户清除；超过保留期或同源产生新隔离记录时自动淘汰。
    nonisolated static var quarantineDirectoryURL: URL {
        FileManager.default.primuseDirectoryURL(for: .cachesDirectory)
            .appendingPathComponent("primuse_audio_cache_quarantine")
    }
    private var persistTask: Task<Void, Never>?
    private var manifestPersistTask: Task<Void, Never>?
    private var lastCapacitySkipLogAt: TimeInterval = -.infinity
    private var changedCompletePaths: Set<String> = []
    private var cacheChangeNotificationTask: Task<Void, Never>?

    private struct OfflineManifestEntry: Codable, Sendable {
        var isManuallyPinned: Bool
        var playlistIDs: Set<String>
        var byteCount: Int64?
        var pinnedAt: Date?
        var downloadedAt: Date?

        var isPinned: Bool {
            isManuallyPinned || !playlistIDs.isEmpty
        }

        private enum CodingKeys: String, CodingKey {
            case isPinned
            case isManuallyPinned
            case playlistIDs
            case byteCount
            case pinnedAt
            case downloadedAt
        }

        init(isManuallyPinned: Bool, playlistIDs: Set<String> = [], byteCount: Int64?, pinnedAt: Date?, downloadedAt: Date?) {
            self.isManuallyPinned = isManuallyPinned
            self.playlistIDs = playlistIDs
            self.byteCount = byteCount
            self.pinnedAt = pinnedAt
            self.downloadedAt = downloadedAt
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            let legacyPinned = try container.decodeIfPresent(Bool.self, forKey: .isPinned) ?? false
            isManuallyPinned = try container.decodeIfPresent(Bool.self, forKey: .isManuallyPinned) ?? legacyPinned
            playlistIDs = try container.decodeIfPresent(Set<String>.self, forKey: .playlistIDs) ?? []
            byteCount = try container.decodeIfPresent(Int64.self, forKey: .byteCount)
            pinnedAt = try container.decodeIfPresent(Date.self, forKey: .pinnedAt)
            downloadedAt = try container.decodeIfPresent(Date.self, forKey: .downloadedAt)
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(isPinned, forKey: .isPinned)
            try container.encode(isManuallyPinned, forKey: .isManuallyPinned)
            try container.encode(playlistIDs, forKey: .playlistIDs)
            try container.encodeIfPresent(byteCount, forKey: .byteCount)
            try container.encodeIfPresent(pinnedAt, forKey: .pinnedAt)
            try container.encodeIfPresent(downloadedAt, forKey: .downloadedAt)
        }
    }

    private struct QuarantinedSourceCacheMetadata: Codable {
        var version = 1
        var sourceID: String
        var recordedSignature: String?
        var replacementSignature: String
        var quarantinedAt: Date
        var fileCount: Int
        var allocatedByteCount: Int64
        var accessLog: [String: Date]
        var offlineManifest: [String: OfflineManifestEntry]
    }

    private init() {
        let caches = FileManager.default.primuseDirectoryURL(for: .cachesDirectory)
        let appSupport = FileManager.default.primuseDirectoryURL(for: .applicationSupportDirectory)
        basePath = caches.appendingPathComponent("primuse_audio_cache")
        offlineBasePath = appSupport.appendingPathComponent("primuse_offline_audio")
        downloadStore = OfflineDownloadFileStore(
            directory: Self.defaultDownloadsDirectory(applicationSupport: appSupport),
            indexURL: offlineBasePath.appendingPathComponent("downloads-index.json")
        )
        quarantineBasePath = Self.quarantineDirectoryURL
        logURL = basePath.appendingPathComponent(".access_log.json")
        manifestURL = offlineBasePath.appendingPathComponent(".offline_manifest.json")
        legacyManifestURL = basePath.appendingPathComponent(".offline_manifest.json")
        cacheIntactMarkerURL = basePath.appendingPathComponent(".offline_mirror_intact")
        // Actor init is nonisolated; defer loading to first access
    }

    private nonisolated static func defaultDownloadsDirectory(applicationSupport: URL) -> URL {
        #if os(macOS)
        if ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] == nil {
            return applicationSupport.appendingPathComponent("Primuse/Downloads", isDirectory: true)
        }
        #endif
        return FileManager.default.primuseDirectoryURL(for: .documentDirectory)
            .appendingPathComponent("Downloads", isDirectory: true)
    }

    init(cacheDirectory: URL, offlineDirectory: URL, downloadsDirectory: URL) {
        basePath = cacheDirectory
        offlineBasePath = offlineDirectory
        downloadStore = OfflineDownloadFileStore(
            directory: downloadsDirectory,
            indexURL: offlineDirectory.appendingPathComponent("downloads-index.json")
        )
        quarantineBasePath = cacheDirectory.appendingPathComponent("quarantine")
        logURL = cacheDirectory.appendingPathComponent(".access_log.json")
        manifestURL = offlineDirectory.appendingPathComponent(".offline_manifest.json")
        legacyManifestURL = cacheDirectory.appendingPathComponent(".offline_manifest.json")
        cacheIntactMarkerURL = cacheDirectory.appendingPathComponent(".offline_mirror_intact")
    }

    private var initialized = false
    /// 开机后第一次解锁前被后台拉起时, 数据保护让访问记录与离线清单读不出来。
    /// 读不出来不等于没有: 这期间不写盘(空表会盖掉盘上的记录)、不淘汰(认不出
    /// 哪些文件是固定的), 每次进来重读, 读到了再和这段时间的新记录合并。
    private var accessLogAwaitingRead = false
    private var manifestAwaitingRead = false

    private func ensureInitialized() {
        guard initialized else {
            initialized = true
            loadAccessLog()
            loadOfflineManifest()
            // 先把系统清掉的入口找回来再清点缓存目录, 不然这些歌看起来没有文件,
            // 离线记录会被当成旧键修剪掉。
            syncAllOfflineMirrors()
            migrateExistingFiles()
            return
        }
        if accessLogAwaitingRead { loadAccessLog() }
        if manifestAwaitingRead {
            loadOfflineManifest()
            if !manifestAwaitingRead { syncAllOfflineMirrors() }
        }
    }

    /// 启动后在后台先读访问记录、清点缓存目录。远端歌第一次起播要拿缓存租约,
    /// 不预热的话那一下要等整个目录走完(#170)。
    func warmUp() {
        try? downloadStore.prepareDirectory()
        downloadStore.startObserving { [weak self] in
            Task { await self?.scheduleDownloadReconciliation() }
        }
        guard !initialized else { return }
        let startedAt = ProcessInfo.processInfo.systemUptime
        ensureInitialized()
        let elapsed = Int(((ProcessInfo.processInfo.systemUptime - startedAt) * 1_000).rounded())
        plog("🗄️ audio cache warmed up files=\(trackedFileSizes.count) elapsed=\(elapsed)ms")
    }

    // MARK: - Public API

    /// Record that a cached file was accessed (played or just created).
    func recordAccess(path: String) {
        ensureInitialized()
        refreshTrackedPathFamily(path)
        accessLog[path] = Date()
        schedulePersist()
    }

    func migrateEntry(from oldPath: String, to newPath: String, byteCount: Int64?) {
        ensureInitialized()
        defer { for path in [oldPath, newPath] { syncOfflineMirror(for: path) } }
        // 下载好的文件原地换个登记。不这样做，收尾时会先删掉旧登记的文件、再指望缓存目录里还有同一份可以重新登记。
        do { try downloadStore.reassign(oldPath, to: newPath) } catch { plog("⚠️ Offline download reassignment failed: \(error)") }
        for path in [oldPath, newPath] { refreshTrackedPathFamily(path) }
        if let date = accessLog.removeValue(forKey: oldPath) {
            accessLog[newPath] = max(accessLog[newPath] ?? .distantPast, date)
        } else {
            accessLog[newPath] = Date()
        }
        if var entry = offlineManifest.removeValue(forKey: oldPath) {
            entry.byteCount = byteCount ?? entry.byteCount
            offlineManifest[newPath] = entry
        }
        schedulePersist()
        scheduleManifestPersist()
    }

    func cacheLimitBytes() -> Int64 {
        PlaybackSettings.load().audioCacheLimitBytes
    }

    /// 成批的 `snapshot(path:fileExists:byteCount:)`: 几千首一次过来, 不必逐首跨一次 actor。
    func snapshots(
        for requests: [(path: String, fileExists: Bool, byteCount: Int64?)]
    ) -> [OfflineAudioCacheSnapshot] {
        requests.map { snapshot(path: $0.path, fileExists: $0.fileExists, byteCount: $0.byteCount) }
    }

    func snapshot(path: String, fileExists: Bool, byteCount: Int64?) -> OfflineAudioCacheSnapshot {
        ensureInitialized()
        let downloadBytes = downloadStore.byteCount(for: path)
        if let entry = offlineManifest[path], entry.isPinned, downloadBytes > 0 {
            return OfflineAudioCacheSnapshot(
                state: .pinned,
                progress: nil,
                byteCount: downloadBytes,
                errorMessage: nil
            )
        }
        if fileExists, !downloadStore.manages(path) {
            return OfflineAudioCacheSnapshot(
                state: .cached,
                progress: nil,
                byteCount: byteCount,
                errorMessage: nil
            )
        }
        return .notCached
    }

    @discardableResult
    func markDownloaded(path: String, byteCount: Int64?, pinned: Bool) -> Bool {
        ensureInitialized()
        reconcileMissingDownload(beforeUsingCacheAt: path)
        refreshTrackedPathFamily(path)
        accessLog[path] = Date()
        var entry = offlineManifest[path] ?? OfflineManifestEntry(
            isManuallyPinned: false,
            byteCount: byteCount,
            pinnedAt: nil,
            downloadedAt: Date()
        )
        entry.isManuallyPinned = entry.isManuallyPinned || pinned
        entry.byteCount = byteCount ?? entry.byteCount
        entry.pinnedAt = entry.isPinned ? (entry.pinnedAt ?? Date()) : nil
        entry.downloadedAt = Date()
        offlineManifest[path] = entry
        schedulePersist()
        scheduleManifestPersist()
        if entry.isPinned, !downloadStore.wasExternallyRemoved(path) || pinned {
            do {
                try downloadStore.publish(basePath.appendingPathComponent(path), for: path,
                                          kind: .original, displayName: downloadDisplayNames[path])
            } catch {
                plog("⚠️ Offline download publication failed: \(error.localizedDescription)")
                return false
            }
            // The replacement must be durable before retiring the old AAC copy.
            try? downloadStore.remove(path, kind: .compact)
            let compact = OfflineDownloadQualityPolicy.compactRelativePath(forCanonical: path)
            try? FileManager.default.removeItem(at: basePath.appendingPathComponent(compact))
            for relative in [path, compact] {
                try? FileManager.default.removeItem(at: offlineBasePath.appendingPathComponent(relative))
            }
            refreshTrackedPathFamily(path)
            scheduleCacheFileChange(path)
        } else {
            syncOfflineMirror(for: path)
        }
        return true
    }

    @discardableResult
    func pin(path: String, byteCount: Int64?) -> Bool {
        ensureInitialized()
        reconcileMissingDownload(beforeUsingCacheAt: path)
        refreshTrackedPathFamily(path)
        var entry = offlineManifest[path] ?? OfflineManifestEntry(
            isManuallyPinned: true,
            byteCount: byteCount,
            pinnedAt: Date(),
            downloadedAt: Date()
        )
        entry.isManuallyPinned = true
        entry.byteCount = byteCount ?? entry.byteCount
        entry.pinnedAt = entry.pinnedAt ?? Date()
        entry.downloadedAt = entry.downloadedAt ?? Date()
        offlineManifest[path] = entry
        accessLog[path] = Date()
        schedulePersist()
        scheduleManifestPersist()
        syncOfflineMirror(for: path, publishesCache: downloadStore.wasExternallyRemoved(path))
        return downloadStore.byteCount(for: path) > 0
    }

    @discardableResult
    func pin(path: String, byteCount: Int64?, forPlaylistIDs playlistIDs: Set<String>) -> Bool {
        ensureInitialized()
        reconcileMissingDownload(beforeUsingCacheAt: path)
        guard !playlistIDs.isEmpty, !downloadStore.wasExternallyRemoved(path) else { return false }
        refreshTrackedPathFamily(path)
        var entry = offlineManifest[path] ?? OfflineManifestEntry(
            isManuallyPinned: false,
            playlistIDs: playlistIDs,
            byteCount: byteCount,
            pinnedAt: Date(),
            downloadedAt: Date()
        )
        entry.playlistIDs.formUnion(playlistIDs)
        entry.byteCount = byteCount ?? entry.byteCount
        entry.pinnedAt = entry.pinnedAt ?? Date()
        entry.downloadedAt = entry.downloadedAt ?? Date()
        offlineManifest[path] = entry
        accessLog[path] = Date()
        schedulePersist()
        scheduleManifestPersist()
        syncOfflineMirror(for: path, publishesCache: downloadStore.wasExternallyRemoved(path))
        return downloadStore.byteCount(for: path) > 0
    }

    /// Replaces only automatic playlist ownership. Manual pins survive, while
    /// files that lose their final automatic owner remain as ordinary LRU
    /// cache entries instead of being deleted immediately.
    /// `preservedPaths` 是内容已更新、正在「保留旧文件、下完再替换」的路径：
    /// 旧文件对应的是上一个版本，按新版本的大小校验必然不够，只要文件还在就
    /// 算可用，免得刷新期间被当成缺失、显示成未缓存。
    func reconcileAutomaticPlaylistPins(
        _ requests: [AutomaticOfflinePinRequest],
        generation: Int,
        excludedPaths: Set<String> = [],
        preservedPaths: Set<String> = []
    ) -> Set<String>? {
        // 排队轮到时这一轮可能已经被新一轮顶掉了。整库检查要在这里连续占好几秒，
        // 期间起播、下载拿缓存租约都得等，被取消的就直接让出来。
        guard !Task.isCancelled else { return nil }
        ensureInitialized()
        guard generation >= automaticPlaylistReconciliationGeneration else { return nil }
        automaticPlaylistReconciliationGeneration = generation
        var desiredByPath: [String: AutomaticOfflinePinRequest] = [:]
        for request in requests {
            if downloadStore.manages(request.path), downloadStore.byteCount(for: request.path) == 0 {
                syncAllOfflineMirrors()
            }
            guard !downloadStore.wasExternallyRemoved(request.path) else { continue }
            if let existing = desiredByPath[request.path] {
                desiredByPath[request.path] = AutomaticOfflinePinRequest(
                    path: request.path,
                    playlistIDs: existing.playlistIDs.union(request.playlistIDs),
                    expectedByteCount: max(
                        existing.expectedByteCount,
                        request.expectedByteCount
                    )
                )
            } else {
                desiredByPath[request.path] = request
            }
        }
        automaticPlaylistProtectedPaths = Set(
            desiredByPath.keys.flatMap { AudioCachePathFamily.relativePaths(for: $0) }
        )
        var manifestChanged = false
        var missingPaths = Set<String>()
        var changedPaths = Set<String>()

        for path in Array(offlineManifest.keys) {
            guard var entry = offlineManifest[path] else { continue }
            let desiredOwners = excludedPaths.contains(path)
                ? []
                : (desiredByPath[path]?.playlistIDs ?? [])
            if entry.playlistIDs != desiredOwners {
                entry.playlistIDs = desiredOwners
                entry.pinnedAt = entry.isPinned ? (entry.pinnedAt ?? Date()) : nil
                offlineManifest[path] = entry
                manifestChanged = true
                changedPaths.insert(path)
            }
        }

        for request in desiredByPath.values {
            guard !excludedPaths.contains(request.path) else {
                missingPaths.insert(request.path)
                continue
            }
            let storedOriginal = downloadStore.fileURL(for: request.path, kind: .original)
            let fileURL = storedOriginal ?? basePath.appendingPathComponent(request.path)
            var byteCount = logicalFileSize(at: fileURL)
            var isUsable = byteCount.map { size in
                if preservedPaths.contains(request.path) { return size > 0 }
                return request.expectedByteCount <= 0
                    || size >= Int64(Double(request.expectedByteCount) * 0.95)
            } ?? false
            // 能用的那份已经在下载目录里时，记录没变就不用每轮重新对齐入口：
            // 缓存入口的修复在回到前台、下载目录变化和发布新文件时都会做。
            var usableFileIsStored = isUsable && storedOriginal != nil
            if !isUsable {
                // 按离线缓存音质转过的歌只剩精简副本。
                let storedCompact = downloadStore.fileURL(for: request.path, kind: .compact)
                let compactURL = storedCompact
                    ?? OfflineCompactArtifact.url(forCanonical: basePath.appendingPathComponent(request.path))
                if OfflineCompactArtifact.isUsable(
                    at: compactURL,
                    expectedOriginalByteCount: request.expectedByteCount,
                    preservesExisting: preservedPaths.contains(request.path)
                ) {
                    isUsable = true
                    byteCount = logicalFileSize(at: compactURL)
                    usableFileIsStored = storedCompact != nil
                }
            }
            guard isUsable else {
                missingPaths.insert(request.path)
                continue
            }

            let entryExisted = offlineManifest[request.path] != nil
            var entry = offlineManifest[request.path] ?? OfflineManifestEntry(
                isManuallyPinned: false,
                playlistIDs: request.playlistIDs,
                byteCount: byteCount,
                pinnedAt: Date(),
                downloadedAt: Date()
            )
            let previous = entry
            entry.playlistIDs = request.playlistIDs
            entry.byteCount = byteCount ?? entry.byteCount
            entry.pinnedAt = entry.isPinned ? (entry.pinnedAt ?? Date()) : nil
            entry.downloadedAt = entry.downloadedAt ?? Date()
            offlineManifest[request.path] = entry
            if !usableFileIsStored { changedPaths.insert(request.path) }
            if !entryExisted
                || previous.isManuallyPinned != entry.isManuallyPinned
                || previous.playlistIDs != entry.playlistIDs
                || previous.byteCount != entry.byteCount
                || previous.pinnedAt != entry.pinnedAt
                || previous.downloadedAt != entry.downloadedAt {
                manifestChanged = true
                changedPaths.insert(request.path)
            }
        }

        if manifestChanged { scheduleManifestPersist() }
        for path in changedPaths {
            syncOfflineMirror(for: path)
            if desiredByPath[path] != nil, downloadStore.byteCount(for: path) == 0 {
                missingPaths.insert(path)
            }
        }
        return missingPaths
    }

    func unpin(path: String) {
        ensureInitialized()
        guard var entry = offlineManifest[path] else { return }
        entry.isManuallyPinned = false
        entry.pinnedAt = entry.isPinned ? entry.pinnedAt : nil
        offlineManifest[path] = entry
        scheduleManifestPersist()
        syncOfflineMirror(for: path)
    }

    func pinnedBytes() -> Int64 {
        ensureInitialized()
        return offlineManifest.values.reduce(Int64(0)) { total, entry in
            total + (entry.isPinned ? (entry.byteCount ?? 0) : 0)
        }
    }

    func pinnedRelativePaths() -> Set<String> {
        ensureInitialized()
        return Set(offlineManifest.compactMap { path, entry in
            entry.isPinned ? path : nil
        })
    }

    func isPinned(path: String) -> Bool {
        ensureInitialized()
        return offlineManifest[path]?.isPinned == true
    }

    /// 用户自己点了离线下载(不只是被开着「始终保持离线」的歌单带着)。
    func isManuallyPinned(path: String) -> Bool {
        ensureInitialized()
        return offlineManifest[path]?.isManuallyPinned == true
    }

    /// 精简副本装好之后调用。这组文件仍被离线固定、原文件也没在转换期间被换掉
    /// 时删掉原文件、按副本记账; 删除与播放读取保护在同一锁内核对。
    /// 原文件此刻正被别处读写时先留着。
    func finishOfflineCompaction(
        path: String,
        lease: AudioCachePathLease,
        originalByteCount: Int64,
        originalModifiedAt: Date?
    ) -> OfflineCompactionFinish {
        ensureInitialized()
        reconcileMissingDownload(beforeUsingCacheAt: path)
        let originalURL = basePath.appendingPathComponent(path)
        let compactPath = OfflineDownloadQualityPolicy.compactRelativePath(forCanonical: path)
        guard var entry = offlineManifest[path],
              entry.isPinned,
              Self.file(
                at: originalURL,
                matchesByteCount: originalByteCount,
                modifiedAt: originalModifiedAt
              ) else {
            playbackReadLeases.performIfUnused(compactPath) {
                try? FileManager.default.removeItem(at: basePath.appendingPathComponent(compactPath))
            }
            refreshTrackedPathFamily(path)
            return .abandoned
        }
        do {
            try downloadStore.publish(basePath.appendingPathComponent(compactPath), for: path,
                                      kind: .compact, displayName: downloadDisplayNames[path])
        } catch {
            return .keptOriginal
        }
        guard !pathFamilyHasOtherLeases(path: path, excluding: lease) else {
            refreshTrackedPathFamily(path)
            return .keptOriginal
        }
        do {
            guard try playbackReadLeases.performIfUnused(path, operation: {
                try downloadStore.remove(path, kind: .original)
                try? FileManager.default.removeItem(at: originalURL)
                try? FileManager.default.removeItem(at: offlineBasePath.appendingPathComponent(path))
            }) else { return .keptOriginal }
        } catch { return .keptOriginal }
        refreshTrackedPathFamily(path)
        if let compactBytes = trackedFileSizes[compactPath] {
            entry.byteCount = compactBytes
            offlineManifest[path] = entry
            scheduleManifestPersist()
        }
        return .replacedOriginal
    }

    /// 副本装好时原文件正被读写而留下的, 在这组文件没人用之后补删。
    func removeSupersededOfflineOriginal(
        path: String,
        originalByteCount: Int64
    ) -> SupersededOfflineOriginalRemoval {
        ensureInitialized()
        reconcileMissingDownload(beforeUsingCacheAt: path)
        let originalURL = basePath.appendingPathComponent(path)
        let compactPath = OfflineDownloadQualityPolicy.compactRelativePath(forCanonical: path)
        guard var entry = offlineManifest[path],
              entry.isPinned,
              logicalFileSize(at: originalURL) == originalByteCount,
              OfflineCompactArtifact.readRecord(
                at: basePath.appendingPathComponent(compactPath)
              )?.originalByteCount == originalByteCount else {
            return .notApplicable
        }
        guard !isPathFamilyLeased(path: path) else { return .inUse }
        guard downloadStore.fileURL(for: path, kind: .compact) != nil else { return .notApplicable }
        do {
            guard try playbackReadLeases.performIfUnused(path, operation: {
                try downloadStore.remove(path, kind: .original)
                try? FileManager.default.removeItem(at: originalURL)
                try? FileManager.default.removeItem(at: offlineBasePath.appendingPathComponent(path))
            }) else { return .inUse }
        } catch { return .inUse }
        refreshTrackedPathFamily(path)
        if let compactBytes = trackedFileSizes[compactPath] {
            entry.byteCount = compactBytes
            offlineManifest[path] = entry
            scheduleManifestPersist()
        }
        return .removed
    }

    private static func file(
        at url: URL,
        matchesByteCount byteCount: Int64,
        modifiedAt: Date?
    ) -> Bool {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              (attributes[.size] as? NSNumber)?.int64Value == byteCount else { return false }
        guard let modifiedAt else { return true }
        return (attributes[.modificationDate] as? Date) == modifiedAt
    }

    /// Returns only paths owned by at least one Always Download playlist.
    /// Manual pins are deliberately excluded: content-change invalidation may
    /// replace those normally, while a playlist-owned artifact must remain
    /// playable until its verified refresh is atomically installed.
    func automaticPlaylistPinnedRelativePaths(
        matching candidatePaths: Set<String>
    ) -> Set<String> {
        ensureInitialized()
        return Set(candidatePaths.filter { path in
            offlineManifest[path]?.playlistIDs.isEmpty == false
        })
    }

    func clearUnpinnedAccessEntries() {
        ensureInitialized()
        syncAllOfflineMirrors()
        accessLog = accessLog.filter { path, _ in
            offlineManifest[path]?.isPinned == true
        }
        rebuildTrackedInventory(migrateAccessDates: false)
        schedulePersist()
    }

    /// 只清一个源的播放缓存之后,把这个源没固定的记账一起去掉;别的源原样留着。
    func clearUnpinnedAccessEntries(sourceID: String) {
        ensureInitialized()
        syncAllOfflineMirrors()
        let prefix = sourceID + "/"
        accessLog = accessLog.filter { path, _ in
            !path.hasPrefix(prefix) || offlineManifest[path]?.isPinned == true
        }
        rebuildTrackedInventory(migrateAccessDates: false)
        schedulePersist()
    }

    nonisolated func acquirePlaybackReadLease(path: String) -> AudioCachePathLease? {
        playbackReadLeases.acquire(path: path)
    }

    @discardableResult
    nonisolated func releasePlaybackReadLease(_ lease: AudioCachePathLease) -> Bool {
        playbackReadLeases.release(lease)
    }

    func acquirePathFamilyLease(
        path: String,
        reserveBytes: Int64 = 0
    ) -> AudioCachePathLease? {
        ensureInitialized()
        guard !playbackReadLeases.blocks(path) else {
            return nil
        }
        let lease = AudioCachePathLease(id: UUID())
        let paths = AudioCachePathFamily.relativePaths(for: path)
        leasedPathsByID[lease.id] = paths
        leasedCanonicalPathByID[lease.id] = path
        for path in paths {
            leasedPathCounts[path, default: 0] += 1
        }
        let reservation = max(0, reserveBytes)
        reservedBytesByLeaseID[lease.id] = reservation
        reservationUsesConfiguredCacheByLeaseID[lease.id] = true
        let reservationResult = activeReservedBytes.addingReportingOverflow(reservation)
        activeReservedBytes = reservationResult.overflow ? .max : reservationResult.partialValue
        let configuredResult = activeConfiguredCacheReservedBytes
            .addingReportingOverflow(reservation)
        activeConfiguredCacheReservedBytes = configuredResult.overflow
            ? .max
            : configuredResult.partialValue
        return lease
    }

    func releasePathFamilyLease(_ lease: AudioCachePathLease) {
        if releasePlaybackReadLease(lease) { return }
        ensureInitialized()
        guard let paths = leasedPathsByID.removeValue(forKey: lease.id) else { return }
        let canonicalPath = leasedCanonicalPathByID.removeValue(forKey: lease.id)
        if let canonicalPath {
            refreshTrackedPathFamily(canonicalPath)
        }
        for path in paths {
            let count = max(0, (leasedPathCounts[path] ?? 1) - 1)
            leasedPathCounts[path] = count == 0 ? nil : count
        }
        // 传输装好新文件后放开的租约: 离线下载的入口跟着换成新文件。
        if let canonicalPath { syncOfflineMirror(for: canonicalPath) }
        let reservation = reservedBytesByLeaseID.removeValue(forKey: lease.id) ?? 0
        activeReservedBytes = max(0, activeReservedBytes - reservation)
        if reservationUsesConfiguredCacheByLeaseID.removeValue(forKey: lease.id) == true {
            activeConfiguredCacheReservedBytes = max(
                0,
                activeConfiguredCacheReservedBytes - reservation
            )
        }
    }

    /// Atomically upgrades a provisional path lease into a physical-disk
    /// transfer reservation. Every admission subtracts all other active
    /// reservations before preserving the safety headroom, so two concurrent
    /// downloads cannot both spend the same free bytes.
    func approveTransferReservation(
        _ lease: AudioCachePathLease,
        expectedSize: Int64,
        physicalAvailableBytes: Int64,
        minimumRequiredBytes: Int64,
        respectsConfiguredCacheLimit: Bool = true
    ) -> AudioCacheTransferReservationApproval {
        ensureInitialized()
        guard leasedPathsByID[lease.id] != nil,
              let previousReservation = reservedBytesByLeaseID[lease.id],
              let previousUsesConfiguredCache =
                  reservationUsesConfiguredCacheByLeaseID[lease.id] else {
            return .invalidLease
        }
        let otherReservedBytes = max(0, activeReservedBytes - previousReservation)
        let previousConfiguredReservation = previousUsesConfiguredCache
            ? previousReservation
            : 0
        let otherConfiguredCacheReservedBytes = max(
            0,
            activeConfiguredCacheReservedBytes - previousConfiguredReservation
        )
        let maximum = OfflineTransferSizePolicy.maximumAllowedBytes(
            expectedSize: expectedSize,
            cacheLimitBytes: respectsConfiguredCacheLimit
                ? cacheLimitBytes()
                : AudioCacheLimitPolicy.unlimitedBytes,
            availableDiskBytes: max(0, physicalAvailableBytes),
            otherReservedBytes: otherReservedBytes,
            otherConfiguredCacheReservedBytes: otherConfiguredCacheReservedBytes
        )
        guard previousReservation == 0
                || previousUsesConfiguredCache == respectsConfiguredCacheLimit else {
            return .invalidLease
        }
        // Re-admission of an already-live playback lease must be monotonic.
        // A failed larger request cannot shrink the reservation protecting the
        // current sparse writer, and bytes already written may have reduced the
        // subsequently reported free-space value without invalidating the
        // reservation granted before those writes began.
        let approvedReservation = max(previousReservation, maximum)
        let requiredBytes = max(1, minimumRequiredBytes)
        guard approvedReservation > 0, approvedReservation >= requiredBytes else {
            let now = ProcessInfo.processInfo.systemUptime
            if now - lastCapacitySkipLogAt >= 30 {
                lastCapacitySkipLogAt = now
                plog("⚠️ Audio cache transfer skipped: reason=insufficient_capacity availableMB=\(approvedReservation / 1_048_576) requiredMB=\(requiredBytes / 1_048_576) physicalFreeMB=\(max(0, physicalAvailableBytes) / 1_048_576)")
            }
            return .insufficientCapacity(available: approvedReservation)
        }

        activeReservedBytes = otherReservedBytes
        reservedBytesByLeaseID[lease.id] = approvedReservation
        reservationUsesConfiguredCacheByLeaseID[lease.id] = respectsConfiguredCacheLimit
        let updated = activeReservedBytes.addingReportingOverflow(approvedReservation)
        activeReservedBytes = updated.overflow ? .max : updated.partialValue
        activeConfiguredCacheReservedBytes = otherConfiguredCacheReservedBytes
        if respectsConfiguredCacheLimit {
            let configured = activeConfiguredCacheReservedBytes
                .addingReportingOverflow(approvedReservation)
            activeConfiguredCacheReservedBytes = configured.overflow
                ? .max
                : configured.partialValue
        }
        return .approved(approvedReservation)
    }

    /// Stops charging an existing playback reservation against the configured
    /// cache budget while preserving its full physical-disk reservation. This
    /// is used when automatic caching is disabled during an active sparse
    /// stream: playback may continue in temporary storage, but the file must
    /// no longer be eligible for persistent-cache promotion.
    func downgradeTransferReservationToPhysicalOnly(
        _ lease: AudioCachePathLease
    ) -> Bool {
        ensureInitialized()
        guard leasedPathsByID[lease.id] != nil,
              let reservation = reservedBytesByLeaseID[lease.id],
              let usesConfiguredCache =
                  reservationUsesConfiguredCacheByLeaseID[lease.id] else {
            return false
        }
        guard usesConfiguredCache else { return true }
        activeConfiguredCacheReservedBytes = max(
            0,
            activeConfiguredCacheReservedBytes - reservation
        )
        reservationUsesConfiguredCacheByLeaseID[lease.id] = false
        return true
    }

    func isPathFamilyLeased(path: String) -> Bool {
        ensureInitialized()
        return AudioCachePathFamily.relativePaths(for: path).contains {
            (leasedPathCounts[$0] ?? 0) > 0 || playbackReadLeases.protects($0)
        }
    }

    func hasLeasedPath(forSourcePrefix prefix: String) -> Bool {
        ensureInitialized()
        return playbackReadLeases.hasSource(prefix)
            || leasedCanonicalPathByID.values.contains { $0.hasPrefix(prefix) }
    }

    func beginSourcePurge(prefix: String, generation: Int) -> Bool {
        ensureInitialized()
        guard playbackReadLeases.beginPurge(prefix, generation: generation) else { return false }
        return !playbackReadLeases.hasSource(prefix)
            && !leasedCanonicalPathByID.values.contains { $0.hasPrefix(prefix) }
    }

    func sourcePurgeCanProceed(prefix: String, generation: Int) -> Bool {
        ensureInitialized()
        guard playbackReadLeases.isPurging(prefix, generation: generation) else { return false }
        return !playbackReadLeases.hasSource(prefix)
            && !leasedCanonicalPathByID.values.contains { $0.hasPrefix(prefix) }
    }

    func purgeSourceCacheDirectoryIfReady(
        prefix: String,
        generation: Int
    ) -> Bool {
        ensureInitialized()
        guard !leasedCanonicalPathByID.values.contains(where: { $0.hasPrefix(prefix) }),
              playbackReadLeases.beginPurgeOperation(prefix, generation: generation) else {
            return false
        }
        defer { playbackReadLeases.finishPurgeOperation(prefix) }
        let sourceRelativePath = prefix.hasSuffix("/")
            ? String(prefix.dropLast())
            : prefix
        let directory = basePath.appendingPathComponent(sourceRelativePath).standardizedFileURL
        let basePrefix = basePath.standardizedFileURL.path + "/"
        guard directory.path.hasPrefix(basePrefix) else { return false }
        do {
            if FileManager.default.fileExists(atPath: directory.path) {
                try FileManager.default.removeItem(at: directory)
            }
        } catch {
            return false
        }
        removeOfflineMirrorDirectory(forSourcePrefix: prefix)

        let accessKeys = accessLog.keys.filter { $0.hasPrefix(prefix) }
        for key in accessKeys { accessLog[key] = nil }
        let manifestKeys = offlineManifest.keys.filter { $0.hasPrefix(prefix) }
        for key in manifestKeys { offlineManifest[key] = nil }
        let trackedKeys = trackedFileSizes.keys.filter { $0.hasPrefix(prefix) }
        for key in trackedKeys { removeTrackedPath(key) }
        automaticPlaylistProtectedPaths = automaticPlaylistProtectedPaths.filter {
            !$0.hasPrefix(prefix)
        }
        if !accessKeys.isEmpty { schedulePersist() }
        if !manifestKeys.isEmpty { scheduleManifestPersist() }
        return true
    }

    /// Moves bytes that belong to a previous source security scope out of the
    /// active cache namespace. The move stays on the same volume and preserves
    /// the old access/pin metadata, so an account or endpoint change cannot
    /// silently destroy a large offline library.
    func quarantineSourceCacheDirectoryIfReady(
        prefix: String,
        generation: Int,
        recordedSignature: String?,
        replacementSignature: String
    ) -> Bool {
        ensureInitialized()
        guard !leasedCanonicalPathByID.values.contains(where: { $0.hasPrefix(prefix) }),
              playbackReadLeases.beginPurgeOperation(prefix, generation: generation) else {
            return false
        }
        defer { playbackReadLeases.finishPurgeOperation(prefix) }

        let sourceID = prefix.hasSuffix("/") ? String(prefix.dropLast()) : prefix
        guard !sourceID.isEmpty,
              sourceID != ".",
              sourceID != "..",
              !sourceID.contains("/") else {
            return false
        }
        let sourceDirectory = basePath.appendingPathComponent(sourceID).standardizedFileURL
        let basePrefix = basePath.standardizedFileURL.path + "/"
        guard sourceDirectory.path.hasPrefix(basePrefix) else { return false }

        for (path, entry) in offlineManifest where entry.isPinned && path.hasPrefix(prefix) {
            restoreDownloadAliases(for: path, replacesExisting: true)
            for kind in [OfflineDownloadFileStore.Kind.original, .compact] {
                guard let download = downloadStore.fileURL(for: path, kind: kind) else { continue }
                let relative = kind == .original ? path
                    : OfflineDownloadQualityPolicy.compactRelativePath(forCanonical: path)
                guard Self.fileIdentity(at: download) == Self.fileIdentity(at: basePath.appendingPathComponent(relative)) else {
                    return false
                }
            }
        }
        let accessEntries = accessLog.filter { $0.key.hasPrefix(prefix) }
        let manifestEntries = offlineManifest.filter { $0.key.hasPrefix(prefix) }
        let trackedEntries = trackedFileSizes.filter { $0.key.hasPrefix(prefix) }
        let sourceDirectoryExists = FileManager.default.fileExists(
            atPath: sourceDirectory.path
        )

        if sourceDirectoryExists || !accessEntries.isEmpty || !manifestEntries.isEmpty {
            let recordDirectory = quarantineBasePath
                .appendingPathComponent(sourceID, isDirectory: true)
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
            let payloadDirectory = recordDirectory.appendingPathComponent(
                "payload",
                isDirectory: true
            )
            let metadata = QuarantinedSourceCacheMetadata(
                sourceID: sourceID,
                recordedSignature: recordedSignature,
                replacementSignature: replacementSignature,
                quarantinedAt: Date(),
                fileCount: trackedEntries.count,
                allocatedByteCount: trackedEntries.values.reduce(0) { partial, size in
                    let result = partial.addingReportingOverflow(max(0, size))
                    return result.overflow ? .max : result.partialValue
                },
                accessLog: accessEntries,
                offlineManifest: manifestEntries
            )
            do {
                try FileManager.default.createDirectory(
                    at: recordDirectory,
                    withIntermediateDirectories: true
                )
                let encoder = JSONEncoder()
                encoder.dateEncodingStrategy = .iso8601
                let metadataData = try encoder.encode(metadata)
                try metadataData.write(
                    to: recordDirectory.appendingPathComponent("metadata.json"),
                    options: .atomic
                )
                if sourceDirectoryExists {
                    try FileManager.default.moveItem(
                        at: sourceDirectory,
                        to: payloadDirectory
                    )
                }
            } catch {
                // The canonical source directory is moved last. A failure before
                // that point leaves active bytes untouched; a failure after a
                // successful move still leaves them in the recorded quarantine.
                if FileManager.default.fileExists(atPath: sourceDirectory.path) {
                    try? FileManager.default.removeItem(at: recordDirectory)
                }
                plog("⚠️ Audio cache quarantine failed source=\(sourceID.prefix(8)): \(error.localizedDescription)")
                return false
            }
        }

        for key in accessEntries.keys { accessLog[key] = nil }
        for key in manifestEntries.keys { offlineManifest[key] = nil }
        for key in trackedEntries.keys { removeTrackedPath(key) }
        automaticPlaylistProtectedPaths = automaticPlaylistProtectedPaths.filter {
            !$0.hasPrefix(prefix)
        }
        if !accessEntries.isEmpty { persistNow() }
        if !manifestEntries.isEmpty { persistManifestNow() }
        // 数据已经随缓存目录的入口一起进了隔离区, 离线目录里那份入口不能留给新账号。
        removeOfflineMirrorDirectory(forSourcePrefix: prefix)
        plog(
            "🛡️ Audio cache quarantined source=\(sourceID.prefix(8)) "
                + "files=\(trackedEntries.count)"
        )
        return true
    }

    nonisolated func endSourcePurge(prefix: String, generation: Int) {
        playbackReadLeases.endPurge(prefix, generation: generation)
    }

    func pathFamilyHasOtherLeases(
        path: String,
        excluding lease: AudioCachePathLease
    ) -> Bool {
        ensureInitialized()
        guard leasedCanonicalPathByID[lease.id] == path,
              let ownedPaths = leasedPathsByID[lease.id] else { return true }
        return ownedPaths.contains { (leasedPathCounts[$0] ?? 0) > 1 || playbackReadLeases.protects($0) }
    }

    func refreshPathFamily(path: String) {
        ensureInitialized()
        refreshTrackedPathFamily(path)
        syncOfflineMirror(for: path)
    }

    /// Evict oldest files until there is room for `reserveBytes` additional data.
    ///
    /// 之前的版本只看 `accessLog` 的文件 — 但 `.partial` 半成品 (Range
    /// streaming 中途没下完, 或者只 prewarm 的 head+tail) 永远不进
    /// accessLog (因为 recordAccess 只在完整 rename 后调)。结果 LRU
    /// 看不见 .partial, 完整文件被压在 2GB 但 .partial 无限堆 —— 用户
    /// 实际见到 5GB+ 缓存。
    ///
    /// Startup builds one inventory. Normal transfers then update only their
    /// path family, keeping the common under-limit check O(1) even for a large
    /// always-download queue.
    @discardableResult
    func evictIfNeeded(reserveBytes: Int64) -> Bool {
        ensureInitialized()
        guard !suspendsAutomaticEviction else { return true }
        let combinedReservation: Int64
        let reservationResult = activeConfiguredCacheReservedBytes
            .addingReportingOverflow(max(0, reserveBytes))
        combinedReservation = reservationResult.overflow ? .max : reservationResult.partialValue
        guard let target = AudioCacheLimitPolicy.evictionTarget(
            limitBytes: cacheLimitBytes(),
            reserveBytes: combinedReservation
        ) else { return true }

        // 先拿总量粗判(总量里含离线下载, 不超就一定不超), 超了再扣掉离线下载细算。
        guard trackedTotalSize > target else { return true }
        // 离线清单还读不出来时认不出哪些文件是固定的, 宁可这次腾不出地方也不能删错。
        guard !manifestAwaitingRead else { return false }
        let currentSize = unpinnedTrackedSize()
        guard currentSize > target else { return true }

        let protectedPaths = protectedRelativePaths()
        let activeStreamingPaths = activeStreamingRelativePaths()
        var excludedPaths = protectedPaths
        excludedPaths.formUnion(activeStreamingPaths)
        for (path, count) in leasedPathCounts where count > 0 {
            excludedPaths.insert(path)
        }

        var candidates: [AudioCacheEvictionPlanPolicy.Candidate] = []
        candidates.reserveCapacity(trackedFileSizes.count)
        for (relative, size) in trackedFileSizes {
            let isIncomplete = AudioCachePathFamily.isTransferArtifact(relative)
            // 半成品闲置多久看最后一次写入; 完整文件看最后一次使用。
            let lastUsed = isIncomplete
                ? trackedFileModificationDates[relative] ?? accessLog[relative]
                : accessLog[relative] ?? trackedFileModificationDates[relative]
            candidates.append(AudioCacheEvictionPlanPolicy.Candidate(
                relativePath: relative,
                size: size,
                lastUsed: lastUsed ?? .distantPast,
                isIncomplete: isIncomplete
            ))
        }

        // 中断的半成品先删, 再删最久没用的, 攒够 needed 就停。
        let needed = currentSize - target
        let plan = AudioCacheEvictionPlanPolicy.plan(
            candidates: candidates,
            excludedPaths: excludedPaths,
            neededBytes: needed
        )
        var freed: Int64 = 0
        var removedFiles = 0
        var removedIncomplete = 0
        for cand in plan {
            if freed >= needed { break }
            // 本方法从快照到删除之间没有挂起点, 活跃流路径不可能变化, 所以
            // 复用循环外那份快照, 不再逐个候选重算(每次都要对所有活跃会话
            // 做 fileExists + resolvingSymlinksInPath)。播放注册与传输租约
            // 的检查照旧保留。
            guard !protectedPaths.contains(cand.relativePath),
                  !activeStreamingPaths.contains(cand.relativePath),
                  (leasedPathCounts[cand.relativePath] ?? 0) == 0 else { continue }
            do {
                guard try playbackReadLeases.performIfUnused(cand.relativePath, operation: {
                    try FileManager.default.removeItem(at: basePath.appendingPathComponent(cand.relativePath))
                }) else { continue }
                let removedSize = trackedFileSizes[cand.relativePath] ?? cand.size
                removeTrackedPath(cand.relativePath)
                freed += removedSize
                removedFiles += 1
                if cand.isIncomplete { removedIncomplete += 1 }
                accessLog[cand.relativePath] = nil
            } catch {
                plog("⚠️ evictIfNeeded: failed to remove \(cand.relativePath): \(error.localizedDescription)")
            }
        }
        plog(
            "🧹 evictIfNeeded: freed \(freed / 1024 / 1024)MB / needed \(needed / 1024 / 1024)MB"
                + " files=\(removedFiles) incomplete=\(removedIncomplete)"
        )

        schedulePersist()
        return AudioCacheTransferCapacityPolicy.isSatisfied(
            currentSize: unpinnedTrackedSize(),
            limitBytes: cacheLimitBytes(),
            reservedBytes: combinedReservation
        )
    }

    /// 与缓存上限比较的那部分占用, 不含离线下载。
    func totalCacheSize() -> Int64 {
        ensureInitialized()
        return unpinnedTrackedSize()
    }

    /// Remove a single cache entry by its relative path.
    func removeEntry(path: String) {
        ensureInitialized()
        for familyPath in AudioCachePathFamily.relativePaths(for: path) {
            try? FileManager.default.removeItem(at: basePath.appendingPathComponent(familyPath))
            removeTrackedPath(familyPath)
        }
        accessLog[path] = nil
        offlineManifest[path] = nil
        schedulePersist()
        scheduleManifestPersist()
        syncOfflineMirror(for: path)
    }

    /// 删 LRU 里以 `prefix` 开头的所有记录。配合 SourceManager.purgeAudioCache
    /// 用 —— 删源时一次清掉所有属于这个 sourceID 的访问时间戳, 不然
    /// accessLog 里残留的 dead key 越堆越多。
    func removeAllEntries(forSourcePrefix prefix: String) {
        removeAllEntries(forSourcePrefixes: [prefix])
    }

    func removeAllEntries(forSourcePrefixes prefixes: [String]) {
        guard !prefixes.isEmpty else { return }
        ensureInitialized()
        let keys = accessLog.keys.filter { key in prefixes.contains { key.hasPrefix($0) } }
        for key in keys { accessLog[key] = nil }
        let manifestKeys = offlineManifest.keys.filter { key in prefixes.contains { key.hasPrefix($0) } }
        for key in manifestKeys { offlineManifest[key] = nil }
        let trackedKeys = trackedFileSizes.keys.filter { key in
            prefixes.contains { key.hasPrefix($0) }
        }
        for key in trackedKeys { removeTrackedPath(key) }
        for prefix in prefixes { removeOfflineMirrorDirectory(forSourcePrefix: prefix) }
        if !keys.isEmpty { schedulePersist() }
        if !manifestKeys.isEmpty { scheduleManifestPersist() }
    }

    func removeEntries(paths: [String]) {
        guard !paths.isEmpty else { return }
        ensureInitialized()
        var accessChanged = false
        var manifestChanged = false
        for path in paths {
            autoreleasepool {
                accessChanged = accessLog.removeValue(forKey: path) != nil || accessChanged
                manifestChanged = offlineManifest.removeValue(forKey: path) != nil || manifestChanged
                for familyPath in AudioCachePathFamily.relativePaths(for: path) {
                    removeTrackedPath(familyPath)
                }
                syncOfflineMirror(for: path)
            }
        }
        if accessChanged { schedulePersist() }
        if manifestChanged { scheduleManifestPersist() }
    }

    func clearAll() {
        for path in (try? downloadStore.paths()) ?? [] { try? downloadStore.remove(path) }
        accessLog.removeAll()
        offlineManifest.removeAll()
        try? FileManager.default.removeItem(at: logURL)
        try? FileManager.default.removeItem(at: manifestURL)
        try? FileManager.default.removeItem(at: legacyManifestURL)
        persistNow()
        persistManifestNow()
        syncAllOfflineMirrors()
    }

    // MARK: - Internal

    private func fileSize(at url: URL) -> Int64? {
        guard let values = try? url.resourceValues(forKeys: [.totalFileAllocatedSizeKey]),
              let size = values.totalFileAllocatedSize else { return nil }
        return Int64(size)
    }

    private func logicalFileSize(at url: URL) -> Int64? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attributes[.size] as? NSNumber else { return nil }
        return size.int64Value
    }

    /// For files already in cache with no access log entry, use modification date.
    private func migrateExistingFiles() {
        rebuildTrackedInventory(migrateAccessDates: true)
        pruneRecordsWithoutFiles()
    }

    /// 两份记录以前每次启动都读丢、按现存文件重建, 等于顺手清掉了已删文件的
    /// 旧键。现在能读回来了, 启动清点后把整组文件都不在的键删掉。
    private func pruneRecordsWithoutFiles() {
        func hasFiles(_ path: String) -> Bool {
            AudioCachePathFamily.relativePaths(for: path).contains { trackedFileSizes[$0] != nil }
        }
        if !accessLogAwaitingRead {
            let staleKeys = accessLog.keys.filter { !hasFiles($0) }
            if !staleKeys.isEmpty {
                for key in staleKeys { accessLog[key] = nil }
                persistNow()
            }
        }
        if !manifestAwaitingRead {
            let staleKeys = offlineManifest.keys.filter { !hasFiles($0) && !hasOfflineMirror($0) }
            if !staleKeys.isEmpty {
                for key in staleKeys { offlineManifest[key] = nil }
                persistManifestNow()
            }
        }
    }

    private func rebuildTrackedInventory(migrateAccessDates: Bool) {
        trackedFileSizes.removeAll(keepingCapacity: true)
        trackedFileModificationDates.removeAll(keepingCapacity: true)
        trackedTotalSize = 0
        guard let enumerator = FileManager.default.enumerator(
            at: basePath,
            includingPropertiesForKeys: [
                .contentModificationDateKey,
                .totalFileAllocatedSizeKey,
                .isRegularFileKey,
            ],
            options: [.skipsHiddenFiles]
        ) else { return }
        var changed = false
        let pathResolver = AudioCachePathResolver(root: basePath)
        for case let fileURL as URL in enumerator {
            guard let values = try? fileURL.resourceValues(forKeys: [
                .contentModificationDateKey,
                .totalFileAllocatedSizeKey,
                .isRegularFileKey,
            ]), values.isRegularFile == true else { continue }
            guard let relative = pathResolver.relativePath(for: fileURL) else { continue }
            let allocatedSize = Int64(values.totalFileAllocatedSize ?? 0)
            let previousSize = trackedFileSizes.updateValue(allocatedSize, forKey: relative) ?? 0
            trackedFileModificationDates[relative] = values.contentModificationDate ?? Date()
            trackedTotalSize += allocatedSize - previousSize
            if migrateAccessDates, accessLog[relative] == nil {
                let modified = values.contentModificationDate ?? Date()
                accessLog[relative] = modified
                changed = true
            }
        }
        if changed { persistNow() }
    }

    private func refreshTrackedPathFamily(_ path: String) {
        for relativePath in AudioCachePathFamily.relativePaths(for: path) {
            refreshTrackedPath(relativePath)
        }
    }

    private func refreshTrackedPath(_ relativePath: String) {
        let url = basePath.appendingPathComponent(relativePath)
        guard let values = try? url.resourceValues(forKeys: [
            .contentModificationDateKey,
            .totalFileAllocatedSizeKey,
            .isRegularFileKey,
        ]), values.isRegularFile == true else {
            removeTrackedPath(relativePath)
            return
        }
        let newSize = Int64(values.totalFileAllocatedSize ?? 0)
        let modifiedAt = values.contentModificationDate ?? Date()
        let changed = trackedFileSizes[relativePath] != newSize
            || trackedFileModificationDates[relativePath] != modifiedAt
        let oldSize = trackedFileSizes[relativePath] ?? 0
        trackedFileSizes[relativePath] = newSize
        trackedFileModificationDates[relativePath] = modifiedAt
        trackedTotalSize = max(0, trackedTotalSize - oldSize + newSize)
        if changed { scheduleCacheFileChange(relativePath) }
    }

    private func removeTrackedPath(_ relativePath: String) {
        let existed = trackedFileSizes[relativePath] != nil
        trackedTotalSize = max(
            0,
            trackedTotalSize - (trackedFileSizes.removeValue(forKey: relativePath) ?? 0)
        )
        trackedFileModificationDates.removeValue(forKey: relativePath)
        if existed { scheduleCacheFileChange(relativePath) }
    }

    private func scheduleCacheFileChange(_ path: String) {
        guard !AudioCachePathFamily.isTransferArtifact(path) else { return }
        // 精简副本代表它所属的那首歌: 按原文件缓存的路径通知, 歌曲行才认得出自己。
        changedCompletePaths.insert(
            OfflineDownloadQualityPolicy.canonicalRelativePath(forCompact: path) ?? path
        )
        guard cacheChangeNotificationTask == nil else { return }
        cacheChangeNotificationTask = Task {
            try? await Task.sleep(for: .milliseconds(50))
            publishCacheFileChanges()
        }
    }

    private func publishCacheFileChanges() {
        let paths = Array(changedCompletePaths)
        changedCompletePaths.removeAll(keepingCapacity: true)
        cacheChangeNotificationTask = nil
        NotificationCenter.default.post(
            name: .primuseAudioCacheFilesDidChange,
            object: nil,
            userInfo: ["paths": paths]
        )
    }

    private func protectedRelativePaths() -> Set<String> {
        var paths = automaticPlaylistProtectedPaths
        for (path, entry) in offlineManifest where entry.isPinned {
            paths.formUnion(AudioCachePathFamily.relativePaths(for: path))
        }
        return paths
    }

    private func activeStreamingRelativePaths() -> Set<String> {
        let pathResolver = AudioCachePathResolver(root: basePath)
        var relativePaths = Set<String>()
        for path in CloudPlaybackSource.activeSessionPaths() {
            guard var relative = pathResolver.relativePath(
                for: URL(fileURLWithPath: path)
            ) else { continue }
            if relative.hasSuffix(".partial") {
                relative.removeLast(".partial".count)
            }
            relativePaths.formUnion(AudioCachePathFamily.relativePaths(for: relative))
        }
        return relativePaths
    }

    // MARK: - Offline store

    private static let offlineMirrorStagingSuffix = ".mirror-linking"
    private var offlineDirectoryPrepared = false
    private var offlineMirrorFailureLogCount = 0

    private func isOfflinePinned(_ path: String) -> Bool {
        offlineManifest[path]?.isPinned == true
    }

    private func hasOfflineMirror(_ path: String) -> Bool {
        downloadStore.byteCount(for: path) > 0
            || [path, OfflineDownloadQualityPolicy.compactRelativePath(forCanonical: path)].contains {
                FileManager.default.fileExists(atPath: offlineBasePath.appendingPathComponent($0).path)
            }
    }

    /// 建离线目录并排除出 iCloud 备份: 歌都能从音乐源重新下载, 不该占用户的备份空间。
    private func prepareOfflineDirectory() {
        guard !offlineDirectoryPrepared else { return }
        var directory = offlineBasePath
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try directory.setResourceValues(values)
            offlineDirectoryPrepared = true
        } catch {
            plog("⚠️ Offline audio directory unavailable: \(error.localizedDescription)")
        }
    }

    private struct OfflineFileIdentity: Equatable {
        let device: UInt64
        let inode: UInt64
    }

    private static func fileIdentity(at url: URL) -> OfflineFileIdentity? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              (attributes[.type] as? FileAttributeType) == .typeRegular,
              let inode = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value,
              let device = (attributes[.systemNumber] as? NSNumber)?.uint64Value else {
            return nil
        }
        return OfflineFileIdentity(device: device, inode: inode)
    }

    /// 在 `destination` 放一个和 `source` 同一份数据的硬链接, 那里原来有文件就原子地换掉。
    @discardableResult
    private func linkReplacing(_ source: URL, at destination: URL) -> Bool {
        let fileManager = FileManager.default
        do {
            let directory = destination.deletingLastPathComponent()
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            guard fileManager.fileExists(atPath: destination.path) else {
                try fileManager.linkItem(at: source, to: destination)
                return true
            }
            // 先链到临时名再换过去: 中途失败不会先把旧入口删掉。
            let staging = directory.appendingPathComponent(
                ".\(UUID().uuidString)\(Self.offlineMirrorStagingSuffix)"
            )
            try fileManager.linkItem(at: source, to: staging)
            guard Darwin.rename(staging.path, destination.path) == 0 else {
                let code = errno
                try? fileManager.removeItem(at: staging)
                throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
            }
            return true
        } catch {
            if offlineMirrorFailureLogCount < 5 {
                offlineMirrorFailureLogCount += 1
                plog("⚠️ Offline mirror link failed \(destination.lastPathComponent): \(error.localizedDescription)")
            }
            return false
        }
    }

    @discardableResult
    private func syncOfflineMirror(for path: String, publishesCache: Bool = false) -> Int {
        guard !manifestAwaitingRead else { return 0 }
        let pinned = isOfflinePinned(path)
        let wasManaged = downloadStore.manages(path)
        if !pinned {
            // Turning off automatic downloads releases their ownership, while
            // explicit removal also removes the manifest entry and cache files.
            if offlineManifest[path] != nil {
                restoreDownloadAliases(for: path)
            }
            if !downloadStore.wasExternallyRemoved(path) { try? downloadStore.remove(path) }
            for relative in [path, OfflineDownloadQualityPolicy.compactRelativePath(forCanonical: path)] {
                try? FileManager.default.removeItem(at: offlineBasePath.appendingPathComponent(relative))
            }
            return 0
        }
        if downloadStore.wasExternallyRemoved(path), !publishesCache { return 0 }
        for kind in [OfflineDownloadFileStore.Kind.original, .compact] {
            let relative = kind == .original ? path
                : OfflineDownloadQualityPolicy.compactRelativePath(forCanonical: path)
            let cache = basePath.appendingPathComponent(relative)
            let legacy = offlineBasePath.appendingPathComponent(relative)
            let hasLegacyFile = Self.fileIdentity(at: legacy) != nil
            let input = publishesCache ? cache : (hasLegacyFile ? legacy : cache)
            if (publishesCache || !wasManaged || hasLegacyFile), Self.fileIdentity(at: input) != nil {
                do {
                    try downloadStore.publish(
                        input, for: path, kind: kind,
                        displayName: downloadDisplayNames[path]
                    )
                    try? FileManager.default.removeItem(at: legacy)
                    scheduleCacheFileChange(path)
                } catch {
                    plog("⚠️ Offline download publication failed: \(error.localizedDescription)")
                }
            }
        }
        return restoreDownloadAliases(for: path)
    }

    @discardableResult
    private func restoreDownloadAliases(for path: String, replacesExisting: Bool = false) -> Int {
        var restored = 0
        for kind in [OfflineDownloadFileStore.Kind.original, .compact] {
            let relative = kind == .original ? path
                : OfflineDownloadQualityPolicy.compactRelativePath(forCanonical: path)
            let cache = basePath.appendingPathComponent(relative)
            guard (leasedPathCounts[relative] ?? 0) == 0,
                  !playbackReadLeases.protects(relative),
                  let download = downloadStore.fileURL(for: path, kind: kind),
                  replacesExisting || Self.fileIdentity(at: download) != Self.fileIdentity(at: cache) else { continue }
            playbackReadLeases.performIfUnused(relative, operation: {
                if linkReplacing(download, at: cache) {
                    refreshTrackedPath(relative)
                    restored += 1
                }
            })
        }
        return restored
    }

    private func reconcileMissingDownload(beforeUsingCacheAt path: String) {
        if downloadStore.manages(path), downloadStore.byteCount(for: path) == 0 {
            // A transfer can finish before the Files notification is delivered.
            // Reconcile deletion first, retaining the just-completed cache file.
            syncAllOfflineMirrors(preservingNewCachePaths: [path])
        }
    }

    private func syncAllOfflineMirrors(preservingNewCachePaths: Set<String> = []) {
        guard !manifestAwaitingRead else { return }
        do {
            let changed = try downloadStore.reconcile()
            for path in changed {
                // Files/Finder owns deletion of the visible file. Discard stale
                // cache links so playback or the next launch cannot resurrect it.
                for kind in [OfflineDownloadFileStore.Kind.original, .compact] {
                    if !preservingNewCachePaths.contains(path),
                       downloadStore.fileURL(for: path, kind: kind) == nil {
                        let relative = kind == .original ? path
                            : OfflineDownloadQualityPolicy.compactRelativePath(forCanonical: path)
                        try? FileManager.default.removeItem(at: basePath.appendingPathComponent(relative))
                        removeTrackedPath(relative)
                    }
                }
                if downloadStore.wasExternallyRemoved(path) {
                    offlineManifest[path] = nil
                    automaticPlaylistProtectedPaths.subtract(AudioCachePathFamily.relativePaths(for: path))
                }
                scheduleCacheFileChange(path)
            }
            // The file index is committed before the ownership manifest. Recover
            // that small crash window without ever discarding a valid download.
            var recoveredManifest = false
            for path in try downloadStore.paths() where offlineManifest[path] == nil {
                offlineManifest[path] = OfflineManifestEntry(
                    isManuallyPinned: true, byteCount: downloadStore.byteCount(for: path),
                    pinnedAt: Date(), downloadedAt: Date()
                )
                recoveredManifest = true
            }
            for (path, entry) in offlineManifest where entry.isPinned {
                syncOfflineMirror(for: path)
            }
            if recoveredManifest || !changed.isEmpty {
                plog("📂 Offline store changed paths=\(changed.count) recoveredManifest=\(recoveredManifest)")
                persistManifestNow()
                NotificationCenter.default.post(name: .primuseOfflineDownloadsDidChange, object: nil)
            }
        } catch {
            plog("⚠️ Offline download reconciliation deferred: \(error.localizedDescription)")
        }
    }

    func restoreOfflineEntriesIfCacheCleared() {
        ensureInitialized()
        syncAllOfflineMirrors()
        if !FileManager.default.fileExists(atPath: cacheIntactMarkerURL.path) {
            rebuildTrackedInventory(migrateAccessDates: false)
            try? FileManager.default.createDirectory(at: basePath, withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: cacheIntactMarkerURL.path, contents: Data())
        }
    }

    private func scheduleDownloadReconciliation() {
        downloadReconciliationTask?.cancel()
        downloadReconciliationTask = Task {
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            restoreOfflineEntriesIfCacheCleared()
        }
    }

    func setDownloadDisplayNames(_ names: [String: String]) {
        ensureInitialized()
        for (path, name) in names where downloadDisplayNames[path] != name {
            downloadDisplayNames[path] = name
            try? downloadStore.setDisplayName(name, for: path)
        }
    }

    #if DEBUG
    func resyncOfflineStoreForTesting() {
        restoreOfflineEntriesIfCacheCleared()
    }

    func finishOfflineStoreTesting() {
        persistTask?.cancel()
        manifestPersistTask?.cancel()
        downloadReconciliationTask?.cancel()
        cacheChangeNotificationTask?.cancel()
    }
    #endif

    private func removeOfflineMirrorDirectory(forSourcePrefix prefix: String) {
        let sourceID = prefix.hasSuffix("/") ? String(prefix.dropLast()) : prefix
        guard !sourceID.isEmpty, sourceID != ".", sourceID != "..", !sourceID.contains("/") else { return }
        for path in (try? downloadStore.paths()) ?? [] where path.hasPrefix(sourceID + "/") {
            try? downloadStore.remove(path)
        }
        try? FileManager.default.removeItem(at: offlineBasePath.appendingPathComponent(sourceID))
    }

    /// 普通缓存实际占用: 离线下载的文件虽然在缓存目录里也有入口, 不计入缓存上限。
    private func unpinnedTrackedSize() -> Int64 {
        var pinnedMembers = automaticPlaylistProtectedPaths
        for (path, entry) in offlineManifest where entry.isPinned {
            pinnedMembers.formUnion(AudioCachePathFamily.relativePaths(for: path))
        }
        let pinnedBytes = pinnedMembers.reduce(Int64(0)) { total, member in
            total + (trackedFileSizes[member] ?? 0)
        }
        return max(0, trackedTotalSize - pinnedBytes)
    }

    struct OfflineDownloadEntry: Sendable {
        let path: String
        let playlistIDs: Set<String>
        let isManuallyPinned: Bool
        let byteCount: Int64
        let downloadedAt: Date?
    }

    /// 存储管理里「离线下载」列出的条目: 固定着、并且原文件或精简副本还在的。
    func offlineDownloadEntries() -> [OfflineDownloadEntry] {
        ensureInitialized()
        return offlineManifest.compactMap { path, entry in
            guard entry.isPinned else { return nil }
            let byteCount = downloadStore.byteCount(for: path)
            guard byteCount > 0 else { return nil }
            return OfflineDownloadEntry(
                path: path,
                playlistIDs: entry.playlistIDs,
                isManuallyPinned: entry.isManuallyPinned,
                byteCount: byteCount,
                downloadedAt: entry.downloadedAt ?? entry.pinnedAt
            )
        }
    }

    // MARK: - Persistence

    private func loadAccessLog() {
        let wasAwaitingRead = accessLogAwaitingRead
        guard let data = Self.readPersistedState(at: logURL, awaitingRead: &accessLogAwaitingRead),
              let log = try? Self.persistedStateDecoder().decode([String: Date].self, from: data)
        else { return }
        // 读不出来那段时间记下的访问, 和盘上的取较新的一次。
        accessLog.merge(log) { current, persisted in max(current, persisted) }
        if wasAwaitingRead { schedulePersist() }
    }

    private func loadOfflineManifest() {
        let wasAwaitingRead = manifestAwaitingRead
        let readsLegacyLocation = !FileManager.default.fileExists(atPath: manifestURL.path)
            && FileManager.default.fileExists(atPath: legacyManifestURL.path)
        guard let data = Self.readPersistedState(
                  at: readsLegacyLocation ? legacyManifestURL : manifestURL,
                  awaitingRead: &manifestAwaitingRead
              )
        else { return }
        guard let manifest = try? Self.persistedStateDecoder()
            .decode([String: OfflineManifestEntry].self, from: data) else {
            manifestAwaitingRead = true
            return
        }
        // 读不出来那段时间新固定、新下载的条目比盘上的新。
        offlineManifest.merge(manifest) { current, _ in current }
        // 清单跟离线下载一起放进离线目录: 系统清缓存目录时固定记录不能跟着丢。
        if readsLegacyLocation { scheduleManifestPersist() }
        if wasAwaitingRead {
            scheduleManifestPersist()
            plog("🗄️ audio cache offline manifest readable again entries=\(manifest.count)")
        }
    }

    /// 文件在却读不出字节时记为等待重读; 不存在或读到了都算读完。
    private static func readPersistedState(at url: URL, awaitingRead: inout Bool) -> Data? {
        do {
            let data = try Data(contentsOf: url)
            awaitingRead = false
            return data
        } catch {
            awaitingRead = FileManager.default.fileExists(atPath: url.path)
            return nil
        }
    }

    /// 两份记录一直按 ISO8601 写日期, 读时必须用同一种。曾经用默认解码器
    /// (只认数字时间戳), 只要有一个日期整份就解不出来, 每次启动访问时间与
    /// 离线固定全丢, 固定过的歌退成普通缓存, 缓存满了就被淘汰。
    private static func persistedStateDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    private func schedulePersist() {
        persistTask?.cancel()
        persistTask = Task {
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled else { return }
            persistNow()
        }
    }

    private func scheduleManifestPersist() {
        manifestPersistTask?.cancel()
        manifestPersistTask = Task {
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            persistManifestNow()
        }
    }

    private func persistNow() {
        guard !accessLogAwaitingRead else { return }
        try? FileManager.default.createDirectory(at: basePath, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(accessLog) else { return }
        try? data.write(to: logURL, options: .atomic)
    }

    private func persistManifestNow() {
        guard !manifestAwaitingRead else { return }
        prepareOfflineDirectory()
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(offlineManifest),
              (try? data.write(to: manifestURL, options: .atomic)) != nil else { return }
        if FileManager.default.fileExists(atPath: legacyManifestURL.path) {
            try? FileManager.default.removeItem(at: legacyManifestURL)
        }
    }
}

struct AutomaticOfflineJournal: Codable, Equatable, Sendable {
    struct Job: Codable, Equatable, Sendable {
        var song: AutomaticOfflineJobSongSnapshot
        var playlistIDs: Set<String>
        var contentSignature: String
        var forceRedownload: Bool
        var attemptCount: Int
        var nextAttemptAt: Date
        var enqueuedAt: Date
        var artifactPath: String? = nil
        var artifactSignature: String? = nil
        var refreshDisposition: AutomaticOfflineRefreshDisposition? = nil
        var refreshPrepared: Bool? = nil
    }

    var jobs: [String: Job] = [:]
    var completedSignatures: [String: String] = [:]
    /// Optional for legacy queues. Retain provenance even while a playlist is disabled.
    var lastKnownSignatures: [String: String]?
    /// An endpoint change clears cooldown. Only the artifact maps authorize adoption.
    var sourceIdentitySignatures: [String: String]?
    /// Provenance requires a successful transfer of this exact physical artifact.
    var artifactProvenanceSignatures: [String: String]?
    /// A revision from the same trusted account can keep its playable bytes
    /// while an account/endpoint switch must discard them before transfer.
    var artifactSourceIdentitySignatures: [String: String]?
    /// New jobs inherit a source-wide cooldown after terminal login failure.
    var sourceRetryAfter: [String: Date]?
    /// Skip these deltas on replay if truncation was interrupted.
    var lastAppliedDeltaSequence: UInt64?

    func needsSnapshot(after previous: Self, alreadyDirty: Bool) -> Bool {
        alreadyDirty || self != previous
    }
}

private actor AlwaysDownloadWorker {
    private typealias Job = AutomaticOfflineJournal.Job
    private struct JournalDelta: Codable, Sendable {
        enum Kind: String, Codable, Sendable {
            case jobUpdate
            case completion
        }

        let sequence: UInt64
        let kind: Kind
        let expectedContentSignature: String?
        let job: Job?
        let sourceCooldownID: String?
        let sourceCooldownUntil: Date?
        let completion: AutomaticOfflineCompletionDeltaPayload?
    }

    private struct ResourceSnapshot: Sendable {
        let hasDeterminedNetwork: Bool
        let isReachable: Bool
        let isExpensive: Bool
        let isConstrained: Bool
        let isPlaybackActive: Bool
        let isPlaybackBuffering: Bool
        /// What is playing is still being read from its source over the
        /// network, so a chapter download would share that bandwidth.
        let isPlaybackStreamingFromNetwork: Bool
        let isLowPowerModeEnabled: Bool
        let hasSeriousThermalPressure: Bool
    }

    private struct JobQueueEntry: Sendable {
        let songID: String
        let nextAttemptAt: Date
        let enqueuedAt: Date
    }

    private let sourceManager: SourceManager
    private let player: AudioPlayerService
    private let journalURL: URL
    private var journal = AutomaticOfflineJournal()
    private var desiredBySongID: [String: AlwaysDownloadDesiredSong] = [:]
    // crash-pattern: allow song-id-collection-property offline download artifact to song IDs for explicitly pinned offline collections
    private var desiredSongIDsByArtifact: [String: [String]] = [:]
    private var applicationIsActive = false
    private var playbackIsActive = false
    private var playbackIsBuffering = false
    private var resourceConditionsAllowTransfers = false
    /// 正在下的那一首：重新核对时用它判断要不要停（身份没变就让它下完）。
    private struct RunningJob {
        let songID: String
        let title: String
        let identity: AutomaticOfflineRunningJobPolicy.Identity
        let refreshDisposition: AutomaticOfflineRefreshDisposition
        let downloadsDuringPlayback: Bool
    }
    private var runningJob: RunningJob?
    /// 核对进行中下完的歌。核对开头查到「文件缺失」的，下完后不该再被排回去。
    private var songsCompletedDuringReplacement: Set<String> = []
    /// Transfers stop at once when conditions turn against them; restart waits on the gate.
    private var transferSettleGate = TransferConditionSettleGate(allowed: false)
    private var settleRetryTask: Task<Void, Never>?
    /// Last reason logged for not starting a job, so a waiting queue says why
    /// once instead of every 30 seconds.
    private var lastLoggedWaitReason: String?
    private var didLoadJournal = false
    private static let journalPersistMinInterval: TimeInterval = 3.0
    private var runner: Task<Void, Never>?
    private var runnerGeneration = UUID()
    private var jobHeap: [JobQueueEntry] = []
    private var hasUnpersistedJournalChanges = false
    private var uncompactedDeltaCount = 0
    private var lastPersistedJournalData: Data?
    private var lastJournalPersistUptime: TimeInterval = -.infinity
    private var pendingJournalPersistTask: Task<Void, Never>?
    private var desiredReplacementGeneration = 0
    private var nextJournalDeltaSequence: UInt64 = 1
    private var lastReconciliationSummary: String?

    private var journalDeltaURL: URL {
        journalURL.appendingPathExtension("delta")
    }

    init(
        sourceManager: SourceManager,
        player: AudioPlayerService,
        journalURL: URL
    ) {
        self.sourceManager = sourceManager
        self.player = player
        self.journalURL = journalURL
    }

    func start(
        applicationIsActive: Bool,
        playbackIsActive: Bool,
        playbackIsBuffering: Bool,
        resourceConditionsAllowTransfers: Bool
    ) {
        loadJournalIfNeeded()
        self.applicationIsActive = applicationIsActive
        self.playbackIsActive = playbackIsActive
        self.playbackIsBuffering = playbackIsBuffering
        self.resourceConditionsAllowTransfers = resourceConditionsAllowTransfers
        transferSettleGate = TransferConditionSettleGate(
            allowed: resourceConditionsAllowTransfers && !playbackIsBuffering
        )
    }

    func setApplicationActive(_ active: Bool) async {
        applicationIsActive = active
        if active {
            scheduleRunner()
        } else {
            await cancelRunner(reason: "app-inactive")
        }
    }

    func resourceConditionsDidChange(
        playbackIsActive: Bool,
        playbackIsBuffering: Bool,
        allowTransfers: Bool
    ) async {
        let playbackStarted = playbackIsActive && !self.playbackIsActive
        self.playbackIsActive = playbackIsActive
        self.playbackIsBuffering = playbackIsBuffering
        resourceConditionsAllowTransfers = allowTransfers
        // A path that flips between metered and unmetered every few seconds, or
        // a start that buffers, used to cancel the chapter download before its
        // first chunk landed and start it again moments later, hundreds of
        // times. Stop at once; come back only once conditions have held.
        transferSettleGate.observe(
            allowed: allowTransfers && !playbackIsBuffering,
            now: ProcessInfo.processInfo.systemUptime
        )
        if playbackIsBuffering || !allowTransfers {
            await cancelRunner(reason: playbackIsBuffering ? "playback-buffering" : "conditions-disallow")
        } else if playbackStarted, let runningJob, !runningJob.downloadsDuringPlayback {
            // 开始播放时正在下歌单里的歌:照旧停下;有开着保持离线的书,换成接着下书的章节。
            // 只在播放刚开始的这一下判断:播放中每次状态变化都停一次会把下载切成碎片。
            await cancelRunner(reason: "playback-started")
            scheduleRunner()
        } else {
            scheduleRunner()
        }
    }

    func replaceDesiredSongs(_ desiredSongs: [AlwaysDownloadDesiredSong]) async -> (queuedCount: Int, nextExpectedBytes: Int64) {
        let desiredSongs = desiredSongs.filter {
            !AudioCacheManager.shared.downloadStore.wasExternallyRemoved($0.artifactPath)
        }
        loadJournalIfNeeded()
        desiredReplacementGeneration += 1
        let replacementGeneration = desiredReplacementGeneration
        songsCompletedDuringReplacement.removeAll()
        func currentQueueStats() -> (queuedCount: Int, nextExpectedBytes: Int64) {
            let bytes = nextJob()?.song.fileSize ?? journal.jobs.values.map(\.song.fileSize).max() ?? 0
            return (journal.jobs.count, bytes)
        }

        var nextDesired: [String: AlwaysDownloadDesiredSong] = [:]
        nextDesired.reserveCapacity(desiredSongs.count)
        for desired in desiredSongs {
            if let existing = nextDesired[desired.song.id] {
                nextDesired[desired.song.id] = desired.addingPlaylistIDs(existing.playlistIDs)
            } else {
                nextDesired[desired.song.id] = desired
            }
        }
        if let running = runningJob,
           case .cancel(let reason) = AutomaticOfflineRunningJobPolicy.decide(
               running: running.identity,
               desired: nextDesired[running.songID].map(Self.runningIdentity)
           ) {
            await cancelRunner(reason: "reconcile:\(reason)")
        }
        guard !Task.isCancelled, desiredReplacementGeneration == replacementGeneration else {
            return currentQueueStats()
        }
        let desiredValues = Array(nextDesired.values)
        let nextDesiredSongIDsByArtifact = AutomaticOfflineArtifactIndex.make(from: desiredValues)
        let migratedSongCount = migrateLegacySignatures(desiredValues)
        if migratedSongCount > 0 { hasUnpersistedJournalChanges = true }
        let knownSourceIdentities = journal.sourceIdentitySignatures ?? [:]
        let knownArtifactProvenance = journal.artifactProvenanceSignatures ?? [:]
        let knownArtifactSourceIdentities = journal.artifactSourceIdentitySignatures ?? [:]
        let untrackedArtifactPaths = Set(desiredValues.compactMap { desired -> String? in
            AutomaticOfflineArtifactPolicy.isUntracked(
                recordedArtifactSignature: knownArtifactProvenance[desired.artifactPath],
                recordedSourceIdentitySignature: knownArtifactSourceIdentities[desired.artifactPath]
            ) ? desired.artifactPath : nil
        })
        let verifiedSourceIDs = await sourceManager.automaticOfflineVerifiedSourceIDs(
            Set(desiredValues.map(\.song.sourceID))
        )
        guard !Task.isCancelled, desiredReplacementGeneration == replacementGeneration else {
            return currentQueueStats()
        }
        func knownContentIsCurrent(_ desired: AlwaysDownloadDesiredSong) -> Bool {
            guard let known = journal.completedSignatures[desired.song.id]
                ?? journal.lastKnownSignatures?[desired.song.id] else { return true }
            return known == desired.contentSignature
        }
        var preflightDispositions: [String: AutomaticOfflineRefreshDisposition] = [:]
        preflightDispositions.reserveCapacity(desiredValues.count)
        for desired in desiredValues {
            let disposition = AutomaticOfflineArtifactPolicy.refreshDisposition(
                fileExists: true,
                recordedArtifactSignature: knownArtifactProvenance[desired.artifactPath],
                desiredArtifactSignature: desired.artifactSignature,
                recordedSourceIdentitySignature: knownArtifactSourceIdentities[desired.artifactPath],
                desiredSourceIdentitySignature: desired.sourceIdentitySignature,
                knownContentIsCurrent: knownContentIsCurrent(desired),
                sourceScopeIsVerified: verifiedSourceIDs.contains(desired.song.sourceID)
            )
            preflightDispositions[desired.artifactPath] = AutomaticOfflineRefreshDisposition.strongest(
                preflightDispositions[desired.artifactPath] ?? .none, disposition
            )
        }
        guard let excludedArtifactPaths = await sourceManager.reconcileAutomaticOfflineProvenance(
            preflightDispositions, generation: replacementGeneration
        ), !Task.isCancelled, desiredReplacementGeneration == replacementGeneration else {
            return currentQueueStats()
        }
        guard let missingSongIDs = await sourceManager.reconcileAutomaticPlaylistPins(
            desiredValues, generation: replacementGeneration, excludedArtifactPaths: excludedArtifactPaths
        ), !Task.isCancelled, desiredReplacementGeneration == replacementGeneration else {
            return currentQueueStats()
        }
        let stillMissingSongIDs = missingSongIDs.subtracting(songsCompletedDuringReplacement)
        desiredBySongID = nextDesired
        desiredSongIDsByArtifact = nextDesiredSongIDsByArtifact
        // Compare only the synchronous reconciliation. Transfers may have
        // persisted deltas during the awaits above, and JSON order can vary.
        let previousJournal = journal
        var knownSignatures = journal.lastKnownSignatures ?? [:]
        for (songID, job) in journal.jobs
        where (job.refreshDisposition ?? (job.forceRedownload ? .discardUntrusted : .none)) == .none {
            knownSignatures[songID] = job.contentSignature
        }
        let desiredSignatures = nextDesired.mapValues(\.contentSignature)

        var sourceRetryAfter = journal.sourceRetryAfter ?? [:]
        for desired in desiredValues
        where knownSourceIdentities[desired.song.sourceID] != nil
            && knownSourceIdentities[desired.song.sourceID] != desired.sourceEndpointSignature {
            sourceRetryAfter.removeValue(forKey: desired.song.sourceID)
        }
        var artifactProvenance = knownArtifactProvenance
        var artifactSourceIdentities = knownArtifactSourceIdentities
        var adoptedSongCount = 0
        for desired in desiredValues {
            let existingJob = journal.jobs[desired.song.id]
            let adoptsUntrackedFile = untrackedArtifactPaths.contains(desired.artifactPath)
                && verifiedSourceIDs.contains(desired.song.sourceID)
                && existingJob?.refreshPrepared != true
            guard !stillMissingSongIDs.contains(desired.song.id),
                  journal.completedSignatures[desired.song.id] == nil,
                  adoptsUntrackedFile
                    || (existingJob.map {
                        $0.refreshDisposition ?? ($0.forceRedownload ? .discardUntrusted : .none)
                    } ?? .none) == .none,
                  AutomaticOfflineDownloadPolicy.canAdoptExistingFile(
                    desiredSignature: desired.contentSignature,
                    completedSignature: nil,
                    lastKnownSignature: knownSignatures[desired.song.id],
                    provenanceIsTrusted: adoptsUntrackedFile
                        || AutomaticOfflineArtifactPolicy.provenanceIsTrusted(
                            recordedArtifactSignature: knownArtifactProvenance[desired.artifactPath],
                            desiredArtifactSignature: desired.artifactSignature
                        )
                  ) else { continue }
            journal.completedSignatures[desired.song.id] = desired.contentSignature
            knownSignatures[desired.song.id] = desired.contentSignature
            adoptedSongCount += 1
            if adoptsUntrackedFile {
                artifactProvenance[desired.artifactPath] = desired.artifactSignature
                artifactSourceIdentities[desired.artifactPath] = desired.sourceIdentitySignature
            }
        }
        journal.artifactProvenanceSignatures = artifactProvenance
        journal.artifactSourceIdentitySignatures = artifactSourceIdentities

        let requiredSongIDs = AutomaticOfflineDownloadPolicy.requiredSongIDs(
            desiredSignatures: desiredSignatures,
            completedSignatures: journal.completedSignatures,
            missingSongIDs: stillMissingSongIDs
        )
        journal.jobs = journal.jobs.filter { requiredSongIDs.contains($0.key) }
        let now = Date()
        for songID in requiredSongIDs {
            guard let desired = nextDesired[songID] else { continue }
            let requestedDisposition = preflightDispositions[desired.artifactPath] == .discardUntrusted
                ? .discardUntrusted
                : AutomaticOfflineArtifactPolicy.refreshDisposition(
                    fileExists: !stillMissingSongIDs.contains(songID),
                    recordedArtifactSignature: knownArtifactProvenance[desired.artifactPath],
                    desiredArtifactSignature: desired.artifactSignature,
                    recordedSourceIdentitySignature: knownArtifactSourceIdentities[desired.artifactPath],
                    desiredSourceIdentitySignature: desired.sourceIdentitySignature,
                    knownContentIsCurrent: knownContentIsCurrent(desired),
                    sourceScopeIsVerified: verifiedSourceIDs.contains(desired.song.sourceID)
                )
            if var existing = journal.jobs[songID], existing.contentSignature == desired.contentSignature {
                existing.song = AutomaticOfflineJobSongSnapshot(desired.song)
                existing.playlistIDs = desired.playlistIDs
                existing.artifactPath = desired.artifactPath
                existing.artifactSignature = desired.artifactSignature
                let existingDisposition = existing.refreshDisposition
                    ?? (existing.forceRedownload ? .discardUntrusted : .none)
                let reconsidersDiscard = existing.refreshDisposition == .discardUntrusted
                    && requestedDisposition != .discardUntrusted
                let disposition = reconsidersDiscard
                    ? requestedDisposition
                    : AutomaticOfflineRefreshDisposition.strongest(existingDisposition, requestedDisposition)
                if disposition != existingDisposition { existing.refreshPrepared = false }
                existing.refreshDisposition = disposition
                existing.forceRedownload = disposition != .none && existing.refreshPrepared != true
                if let retryAfter = sourceRetryAfter[desired.song.sourceID] {
                    existing.nextAttemptAt = max(existing.nextAttemptAt, retryAfter)
                }
                journal.jobs[songID] = existing
            } else {
                journal.jobs[songID] = Job(
                    song: AutomaticOfflineJobSongSnapshot(desired.song),
                    playlistIDs: desired.playlistIDs,
                    contentSignature: desired.contentSignature,
                    forceRedownload: requestedDisposition != .none,
                    attemptCount: 0,
                    nextAttemptAt: max(now, sourceRetryAfter[desired.song.sourceID] ?? .distantPast),
                    enqueuedAt: now,
                    artifactPath: desired.artifactPath,
                    artifactSignature: desired.artifactSignature,
                    refreshDisposition: requestedDisposition,
                    refreshPrepared: false
                )
            }
        }
        journal.lastKnownSignatures = knownSignatures
        var sourceIdentities = journal.sourceIdentitySignatures ?? [:]
        for desired in desiredValues {
            sourceIdentities[desired.song.sourceID] = desired.sourceEndpointSignature
        }
        journal.sourceIdentitySignatures = sourceIdentities
        journal.sourceRetryAfter = sourceRetryAfter
        hasUnpersistedJournalChanges = journal.needsSnapshot(
            after: previousJournal, alreadyDirty: hasUnpersistedJournalChanges
        )
        let preservingArtifactPaths = Set(journal.jobs.compactMap { songID, job -> String? in
            let disposition = job.refreshDisposition ?? (job.forceRedownload ? .discardUntrusted : .none)
            guard disposition == .preserveExisting else { return nil }
            return job.artifactPath ?? nextDesired[songID]?.artifactPath
        })
        guard await sourceManager.reconcileAutomaticRefreshProtections(
            preservingArtifactPaths, generation: replacementGeneration
        ), !Task.isCancelled, desiredReplacementGeneration == replacementGeneration else {
            persistJournal()
            return currentQueueStats()
        }
        if let running = runningJob {
            let current = journal.jobs[running.songID].map { job -> String in
                let disposition: AutomaticOfflineRefreshDisposition = job.refreshDisposition
                    ?? (job.forceRedownload ? .discardUntrusted : AutomaticOfflineRefreshDisposition.none)
                return disposition.rawValue
            }
            if case .cancel(let reason) = AutomaticOfflineRunningJobPolicy.decide(
                runningDisposition: running.refreshDisposition.rawValue,
                currentDisposition: current
            ) {
                await cancelRunner(reason: "reconcile:\(reason)")
            } else {
                rebuildJobHeap()
            }
        }
        persistJournal()
        logReconciliationSummary(
            desiredCount: desiredValues.count,
            completeCount: desiredValues.count - requiredSongIDs.count,
            adoptedCount: adoptedSongCount,
            migratedCount: migratedSongCount
        )
        scheduleRunner()
        return currentQueueStats()
    }

    private static func runningIdentity(
        _ desired: AlwaysDownloadDesiredSong
    ) -> AutomaticOfflineRunningJobPolicy.Identity {
        AutomaticOfflineRunningJobPolicy.Identity(
            contentSignature: desired.contentSignature,
            artifactPath: desired.artifactPath,
            artifactSignature: desired.artifactSignature,
            sourceIdentitySignature: desired.sourceIdentitySignature,
            sourceEndpointSignature: desired.sourceEndpointSignature
        )
    }

    /// 测试「始终保持离线」时看这一行：接手了多少已有文件、换算了多少旧记录、
    /// 还要下载多少首，其中多少首下载前要先删（应当只在换账号时出现）。
    /// 内容和上次一样就不重复打印，扫描期间对账很频繁。
    private func logReconciliationSummary(
        desiredCount: Int,
        completeCount: Int,
        adoptedCount: Int,
        migratedCount: Int
    ) {
        guard desiredCount > 0 else {
            lastReconciliationSummary = nil
            return
        }
        var refreshKeepingOld = 0
        var discardFirst = 0
        for job in journal.jobs.values {
            switch job.refreshDisposition ?? (job.forceRedownload ? .discardUntrusted : .none) {
            case .none: break
            case .preserveExisting: refreshKeepingOld += 1
            case .discardUntrusted: discardFirst += 1
            }
        }
        let summary = "desired=\(desiredCount) complete=\(completeCount)"
            + " adoptedExisting=\(adoptedCount) migratedLegacy=\(migratedCount)"
            + " queued=\(journal.jobs.count) refreshKeepingOld=\(refreshKeepingOld)"
            + " discardFirst=\(discardFirst)"
        guard summary != lastReconciliationSummary else { return }
        lastReconciliationSummary = summary
        plog("📌 AlwaysDownload reconcile \(summary)")
    }

    /// 返回有记录被换算的歌曲数，只用于日志。
    private func migrateLegacySignatures(_ desiredValues: [AlwaysDownloadDesiredSong]) -> Int {
        var lastKnownSignatures = journal.lastKnownSignatures ?? [:]
        var artifactProvenance = journal.artifactProvenanceSignatures ?? [:]
        var artifactSourceIdentities = journal.artifactSourceIdentitySignatures ?? [:]
        var migratedSongCount = 0
        for desired in desiredValues
        where desired.legacyContentSignature != desired.contentSignature
            || desired.legacyArtifactSignature != desired.artifactSignature
            || desired.sourceEndpointSignature != desired.sourceIdentitySignature {
            let songID = desired.song.id
            let path = desired.artifactPath
            var songChanged = false
            func translate(_ recorded: String?, legacy: String, current: String) -> String? {
                let translated = AutomaticOfflineLegacySignaturePolicy.translated(
                    recorded,
                    legacy: legacy,
                    current: current
                )
                if translated != recorded { songChanged = true }
                return translated
            }
            if let completed = journal.completedSignatures[songID] {
                journal.completedSignatures[songID] = translate(
                    completed,
                    legacy: desired.legacyContentSignature,
                    current: desired.contentSignature
                )
            }
            if let known = lastKnownSignatures[songID] {
                lastKnownSignatures[songID] = translate(
                    known,
                    legacy: desired.legacyContentSignature,
                    current: desired.contentSignature
                )
            }
            if var job = journal.jobs[songID],
               job.contentSignature == desired.legacyContentSignature {
                job.contentSignature = desired.contentSignature
                job.artifactSignature = translate(
                    job.artifactSignature,
                    legacy: desired.legacyArtifactSignature,
                    current: desired.artifactSignature
                )
                journal.jobs[songID] = job
                songChanged = true
            }
            if let provenance = artifactProvenance[path] {
                artifactProvenance[path] = translate(
                    provenance,
                    legacy: desired.legacyArtifactSignature,
                    current: desired.artifactSignature
                )
            }
            if let identity = artifactSourceIdentities[path] {
                artifactSourceIdentities[path] = translate(
                    identity,
                    legacy: desired.sourceEndpointSignature,
                    current: desired.sourceIdentitySignature
                )
            }
            if songChanged { migratedSongCount += 1 }
        }
        guard migratedSongCount > 0 else { return 0 }
        journal.lastKnownSignatures = lastKnownSignatures
        journal.artifactProvenanceSignatures = artifactProvenance
        journal.artifactSourceIdentitySignatures = artifactSourceIdentities
        return migratedSongCount
    }

    func invalidateCompletedSongs(_ ids: [String]) async {
        loadJournalIfNeeded()
        let now = Date()
        var restart = false
        for songID in ids {
            journal.completedSignatures.removeValue(forKey: songID)
            guard let desired = desiredBySongID[songID] else {
                journal.jobs.removeValue(forKey: songID)
                continue
            }
            restart = true
            journal.jobs[songID] = Job(
                song: AutomaticOfflineJobSongSnapshot(desired.song),
                playlistIDs: desired.playlistIDs,
                contentSignature: desired.contentSignature,
                forceRedownload: false, attemptCount: 0,
                nextAttemptAt: now, enqueuedAt: now,
                artifactPath: desired.artifactPath, artifactSignature: desired.artifactSignature,
                refreshDisposition: AutomaticOfflineRefreshDisposition.none,
                refreshPrepared: false
            )
        }
        hasUnpersistedJournalChanges = true
        persistJournal()
        if restart { await restartRunner(reason: "completed-file-removed") }
    }

    private func cancelRunner(reason: String) async {
        if runner != nil {
            let job = runningJob.map { "'\($0.title)'" } ?? "none"
            plog("⏹ Always-download runner stopped reason=\(reason) job=\(job) playbackActive=\(playbackIsActive) buffering=\(playbackIsBuffering) allowTransfers=\(resourceConditionsAllowTransfers)")
        }
        runningJob = nil
        runnerGeneration = UUID()
        let previousRunner = runner
        runner = nil
        previousRunner?.cancel()
        if reason == "app-inactive" {
            if hasUnpersistedJournalChanges || pendingJournalPersistTask != nil {
                persistJournal(force: true)
            }
        } else if hasUnpersistedJournalChanges {
            persistJournal()
        }
    }

    private func restartRunner(reason: String) async {
        await cancelRunner(reason: reason)
        scheduleRunner()
    }

    private func scheduleRunner() {
        guard runner == nil, !journal.jobs.isEmpty else { return }
        guard applicationIsActive else { logWaitReason("app not active"); return }
        guard !playbackIsBuffering else { logWaitReason("playback buffering"); return }
        guard resourceConditionsAllowTransfers else {
            logWaitReason("conditions disallow transfers (cellular/expensive, constrained, offline, power or thermal)")
            return
        }
        let freeBytes = Self.availableDiskBytes()
        if freeBytes < AutomaticOfflineDownloadPolicy.minimumFreeDiskBytes {
            logWaitReason("insufficient disk space (freeMB=\(freeBytes / 1_048_576), minMB=\(AutomaticOfflineDownloadPolicy.minimumFreeDiskBytes / 1_048_576))")
            return
        }
        guard !playbackIsActive || hasJobsDownloadingDuringPlayback else {
            logWaitReason("playback active, queued items wait for playback to stop")
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        guard transferSettleGate.allowsStart(now: now) else {
            scheduleRunnerAfterSettle(now: now)
            return
        }
        settleRetryTask?.cancel()
        settleRetryTask = nil
        let generation = UUID()
        runnerGeneration = generation
        runner = Task { [weak self] in
            guard let self else { return }
            await self.runLoop(generation: generation)
        }
    }

    private func scheduleRunnerAfterSettle(now: TimeInterval) {
        guard let remaining = transferSettleGate.remainingSettle(now: now) else { return }
        logWaitReason("conditions settling \(Int(remaining.rounded(.up)))s")
        settleRetryTask?.cancel()
        settleRetryTask = Task { [weak self] in
            guard (try? await Task.sleep(for: .seconds(remaining + 0.1))) != nil else { return }
            await self?.settleWindowElapsed()
        }
    }

    private func logWaitReason(_ reason: String) {
        guard reason != lastLoggedWaitReason else { return }
        lastLoggedWaitReason = reason
        plog("⏳ Always-download queue waiting: \(reason)")
    }

    private func settleWindowElapsed() {
        settleRetryTask = nil
        scheduleRunner()
    }

    private func runLoop(generation: UUID) async {
        defer {
            persistJournal()
            if runnerGeneration == generation { runner = nil }
        }
        rebuildJobHeap()
        while !Task.isCancelled, runnerGeneration == generation,
              applicationIsActive, !playbackIsBuffering, resourceConditionsAllowTransfers {
            guard let next = nextJob(duringPlayback: playbackIsActive) else {
                if playbackIsActive { logWaitReason("playback active, no chapter job to fetch alongside it") }
                return
            }
            let (job, isHeapRoot) = next
            let downloadsDuringPlayback = AudiobookOfflinePolicy.downloadsDuringPlayback(ownerIDs: job.playlistIDs)
            let now = Date()
            if job.nextAttemptAt > now {
                let seconds = max(1, min(30, Int(job.nextAttemptAt.timeIntervalSince(now).rounded(.up))))
                logWaitReason("next job retries in \(Int(job.nextAttemptAt.timeIntervalSince(now).rounded(.up)))s")
                try? await Task.sleep(for: .seconds(seconds))
                continue
            }

            let resources = await resourceSnapshot()
            let refreshDisposition = job.refreshDisposition ?? (job.forceRedownload ? .discardUntrusted : .none)
            let recoverableArtifactBytes = await sourceManager.automaticOfflineRecoverableBytes(
                song: job.song.materializedSong, refreshDisposition: refreshDisposition
            )
            guard !Task.isCancelled, runnerGeneration == generation else { return }
            let eligibility = AutomaticOfflineDownloadPolicy.eligibility(
                applicationIsActive: applicationIsActive,
                hasDeterminedNetwork: resources.hasDeterminedNetwork,
                isReachable: resources.isReachable,
                isExpensive: resources.isExpensive,
                isConstrained: resources.isConstrained,
                isLowPowerModeEnabled: resources.isLowPowerModeEnabled,
                hasSeriousThermalPressure: resources.hasSeriousThermalPressure,
                availableDiskBytes: AutomaticOfflineDiskAdmissionPolicy.adjustedAvailableBytes(
                    physicalAvailableBytes: Self.availableDiskBytes(),
                    refreshDisposition: refreshDisposition,
                    recoverableArtifactBytes: recoverableArtifactBytes
                ),
                expectedDownloadBytes: job.song.fileSize,
                isPlaybackActive: downloadsDuringPlayback ? resources.isPlaybackStreamingFromNetwork : resources.isPlaybackActive,
                isPlaybackBuffering: resources.isPlaybackBuffering
            )
            guard eligibility == .allowed else {
                logWaitReason("\(eligibility) streamingFromNetwork=\(resources.isPlaybackStreamingFromNetwork) chapterDuringPlayback=\(downloadsDuringPlayback)")
                try? await Task.sleep(for: .seconds(30))
                continue
            }

            if isHeapRoot { removeJobHeapRoot() }
            lastLoggedWaitReason = nil

            let needsRefreshPreparation = refreshDisposition != .none && job.refreshPrepared != true
            let prepared = await sourceManager.prepareAutomaticOfflineDownload(
                song: job.song.materializedSong, forceRedownload: needsRefreshPreparation, refreshDisposition: refreshDisposition
            )
            guard !Task.isCancelled, runnerGeneration == generation,
                  let currentDesired = desiredBySongID[job.song.id],
                  currentDesired.contentSignature == job.contentSignature else { return }
            guard prepared else {
                var deferred = journal.jobs[job.song.id] ?? job
                deferred.nextAttemptAt = Date().addingTimeInterval(5)
                journal.jobs[job.song.id] = deferred
                insertIntoJobHeap(deferred)
                persistJobDelta(deferred)
                continue
            }
            if needsRefreshPreparation {
                var preparedJob = journal.jobs[job.song.id] ?? job
                preparedJob.forceRedownload = false
                preparedJob.refreshDisposition = refreshDisposition
                preparedJob.refreshPrepared = true
                journal.jobs[job.song.id] = preparedJob
                journal.completedSignatures.removeValue(forKey: job.song.id)
                persistJobDelta(preparedJob)
            }

            runningJob = RunningJob(
                songID: job.song.id, title: job.song.materializedSong.title,
                identity: Self.runningIdentity(currentDesired),
                refreshDisposition: refreshDisposition, downloadsDuringPlayback: downloadsDuringPlayback
            )
            let result = await sourceManager.downloadAutomaticallyForOffline(
                song: job.song.materializedSong, playlistIDs: job.playlistIDs,
                refreshDisposition: refreshDisposition,
                artifactSignature: job.artifactSignature ?? currentDesired.artifactSignature
            )
            if runnerGeneration == generation { runningJob = nil }
            guard !Task.isCancelled, runnerGeneration == generation,
                  let currentDesired = desiredBySongID[job.song.id],
                  currentDesired.contentSignature == job.contentSignature else { return }

            switch result {
            case .completed:
                journal.sourceRetryAfter?.removeValue(forKey: job.song.sourceID)
                var knownSignatures = journal.lastKnownSignatures ?? [:]
                let artifactPath = job.artifactPath ?? currentDesired.artifactPath
                let artifactSignature = job.artifactSignature ?? currentDesired.artifactSignature
                let siblingIDs = desiredSongIDsByArtifact[
                    AutomaticOfflineArtifactIndex.key(path: artifactPath, signature: artifactSignature)
                ] ?? [job.song.id]
                var completedSignatures: [String: String] = [:]
                completedSignatures.reserveCapacity(siblingIDs.count)
                for songID in siblingIDs {
                    guard let sibling = desiredBySongID[songID] else { continue }
                    journal.completedSignatures[songID] = sibling.contentSignature
                    knownSignatures[songID] = sibling.contentSignature
                    journal.jobs.removeValue(forKey: songID)
                    completedSignatures[songID] = sibling.contentSignature
                    songsCompletedDuringReplacement.insert(songID)
                }
                journal.lastKnownSignatures = knownSignatures
                var artifactProvenance = journal.artifactProvenanceSignatures ?? [:]
                artifactProvenance[artifactPath] = artifactSignature
                journal.artifactProvenanceSignatures = artifactProvenance
                var artifactSourceIdentities = journal.artifactSourceIdentitySignatures ?? [:]
                artifactSourceIdentities[artifactPath] = currentDesired.sourceIdentitySignature
                journal.artifactSourceIdentitySignatures = artifactSourceIdentities
                persistCompletionDelta(AutomaticOfflineCompletionDeltaPayload(
                    completedSignatures: completedSignatures, artifactPath: artifactPath,
                    artifactSignature: artifactSignature,
                    sourceIdentitySignature: currentDesired.sourceIdentitySignature,
                    sourceID: job.song.sourceID
                ))
            case .cancelled:
                return
            case .failed(let failureKind, _):
                var retry = journal.jobs[job.song.id] ?? job
                retry.attemptCount = min(retry.attemptCount + 1, 16)
                let authenticationLike = failureKind == .authentication || failureKind == .sourceAccessDenied
                var retryDelay = AutomaticOfflineDownloadPolicy.retryDelay(
                    attemptCount: retry.attemptCount, authenticationRequired: authenticationLike
                )
                if failureKind == .rateLimited { retryDelay = max(retryDelay, 300) }
                retry.nextAttemptAt = Date().addingTimeInterval(retryDelay)
                journal.jobs[job.song.id] = retry
                if failureKind.requiresSourceCooldown {
                    var sourceRetryAfter = journal.sourceRetryAfter ?? [:]
                    sourceRetryAfter[job.song.sourceID] = retry.nextAttemptAt
                    journal.sourceRetryAfter = sourceRetryAfter
                    for (songID, var queuedJob) in journal.jobs where queuedJob.song.sourceID == job.song.sourceID {
                        queuedJob.nextAttemptAt = AutomaticOfflineSourceCooldownPolicy.adjustedAttemptDate(
                            current: queuedJob.nextAttemptAt, jobSourceID: queuedJob.song.sourceID,
                            failedSourceID: job.song.sourceID, cooldownUntil: retry.nextAttemptAt,
                            failureKind: failureKind
                        )
                        journal.jobs[songID] = queuedJob
                        insertIntoJobHeap(queuedJob)
                    }
                } else {
                    insertIntoJobHeap(retry)
                }
                persistJobDelta(
                    retry,
                    sourceCooldownID: failureKind.requiresSourceCooldown ? job.song.sourceID : nil,
                    sourceCooldownUntil: failureKind.requiresSourceCooldown ? retry.nextAttemptAt : nil
                )
            }
        }
    }

    private var hasJobsDownloadingDuringPlayback: Bool {
        journal.jobs.values.contains {
            AudiobookOfflinePolicy.downloadsDuringPlayback(ownerIDs: $0.playlistIDs)
        }
    }

    /// 下一首该下的,和它是不是堆顶。不在播放时就是堆顶;播放中只看有声书的章节,按队列同样的先后
    /// 挑最早的一条(堆顶正好是书的章节时直接用它)。
    private func nextJob(duringPlayback: Bool) -> (Job, Bool)? {
        let root = nextJob()
        guard duringPlayback else { return root.map { ($0, true) } }
        if let root, AudiobookOfflinePolicy.downloadsDuringPlayback(ownerIDs: root.playlistIDs) {
            return (root, true)
        }
        var earliest: Job?
        for job in journal.jobs.values
        where AudiobookOfflinePolicy.downloadsDuringPlayback(ownerIDs: job.playlistIDs) {
            guard let current = earliest else {
                earliest = job
                continue
            }
            if Self.jobQueueEntry(Self.queueEntry(for: job), precedes: Self.queueEntry(for: current)) {
                earliest = job
            }
        }
        return earliest.map { ($0, false) }
    }

    private static func queueEntry(for job: Job) -> JobQueueEntry {
        JobQueueEntry(songID: job.song.id, nextAttemptAt: job.nextAttemptAt, enqueuedAt: job.enqueuedAt)
    }

    private func nextJob() -> Job? {
        while let entry = jobHeap.first {
            guard let job = journal.jobs[entry.songID],
                  job.nextAttemptAt == entry.nextAttemptAt,
                  job.enqueuedAt == entry.enqueuedAt else {
                removeJobHeapRoot()
                continue
            }
            return job
        }
        return nil
    }

    private func rebuildJobHeap() {
        jobHeap.removeAll(keepingCapacity: true)
        jobHeap.reserveCapacity(journal.jobs.count)
        for job in journal.jobs.values {
            insertIntoJobHeap(job)
        }
    }

    private func insertIntoJobHeap(_ job: Job) {
        jobHeap.append(JobQueueEntry(
            songID: job.song.id,
            nextAttemptAt: job.nextAttemptAt,
            enqueuedAt: job.enqueuedAt
        ))
        var index = jobHeap.count - 1
        while index > 0 {
            let parent = (index - 1) / 2
            guard Self.jobQueueEntry(jobHeap[index], precedes: jobHeap[parent]) else {
                break
            }
            jobHeap.swapAt(index, parent)
            index = parent
        }
    }

    private func removeJobHeapRoot() {
        guard !jobHeap.isEmpty else { return }
        if jobHeap.count == 1 {
            jobHeap.removeLast()
            return
        }
        jobHeap[0] = jobHeap.removeLast()
        var index = 0
        while true {
            let left = index * 2 + 1
            guard left < jobHeap.count else { return }
            let right = left + 1
            let candidate = right < jobHeap.count
                && Self.jobQueueEntry(jobHeap[right], precedes: jobHeap[left])
                ? right
                : left
            guard Self.jobQueueEntry(jobHeap[candidate], precedes: jobHeap[index]) else {
                return
            }
            jobHeap.swapAt(index, candidate)
            index = candidate
        }
    }

    private static func jobQueueEntry(
        _ lhs: JobQueueEntry,
        precedes rhs: JobQueueEntry
    ) -> Bool {
        if lhs.nextAttemptAt != rhs.nextAttemptAt {
            return lhs.nextAttemptAt < rhs.nextAttemptAt
        }
        if lhs.enqueuedAt != rhs.enqueuedAt {
            return lhs.enqueuedAt < rhs.enqueuedAt
        }
        return lhs.songID < rhs.songID
    }

    private func resourceSnapshot() async -> ResourceSnapshot {
        let player = self.player
        return await MainActor.run {
            let network = NetworkMonitor.shared
            let thermal = ProcessInfo.processInfo.thermalState
            return ResourceSnapshot(
                hasDeterminedNetwork: network.hasDeterminedPath,
                isReachable: network.isReachable,
                isExpensive: network.isExpensive,
                isConstrained: network.isConstrained,
                isPlaybackActive: player.isPlaybackActive,
                isPlaybackBuffering: player.isLoading,
                isPlaybackStreamingFromNetwork: player.isPlaybackActive
                    && player.currentItemStreamsFromNetwork,
                isLowPowerModeEnabled: ProcessInfo.processInfo.isLowPowerModeEnabled,
                hasSeriousThermalPressure: thermal == .serious || thermal == .critical
            )
        }
    }

    private func loadJournalIfNeeded() {
        guard !didLoadJournal else { return }
        didLoadJournal = true
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let loadedData = try? Data(contentsOf: journalURL)
        if let loadedData, let decoded = try? decoder.decode(AutomaticOfflineJournal.self, from: loadedData) {
            journal = decoded
            lastPersistedJournalData = loadedData
        }

        let snapshotSequence = journal.lastAppliedDeltaSequence ?? 0
        var highestSequence = snapshotSequence
        var deltaLogNeedsCompaction = false
        var appliedDeltas = 0
        if let deltaData = try? Data(contentsOf: journalDeltaURL), !deltaData.isEmpty {
            lastPersistedJournalData = nil
            deltaLogNeedsCompaction = deltaData.last != 0x0A
            for line in deltaData.split(separator: 0x0A) {
                guard let delta = try? decoder.decode(JournalDelta.self, from: Data(line)) else {
                    deltaLogNeedsCompaction = true
                    continue
                }
                highestSequence = max(highestSequence, delta.sequence)
                guard delta.sequence > snapshotSequence else { continue }
                applyJournalDelta(delta)
                journal.lastAppliedDeltaSequence = delta.sequence
                appliedDeltas += 1
            }
        }
        uncompactedDeltaCount = appliedDeltas
        nextJournalDeltaSequence = highestSequence == .max ? .max : highestSequence + 1
        if deltaLogNeedsCompaction {
            hasUnpersistedJournalChanges = true
            persistJournal(force: true)
        }
    }

    private func persistJournal(force: Bool = false) {
        let batchSize = max(128, journal.jobs.count / 100)
        guard force || hasUnpersistedJournalChanges || uncompactedDeltaCount >= batchSize else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if !force {
            let elapsed = now - lastJournalPersistUptime
            if elapsed < Self.journalPersistMinInterval {
                guard pendingJournalPersistTask == nil else { return }
                let delay = Self.journalPersistMinInterval - max(0, elapsed)
                pendingJournalPersistTask = Task { [weak self] in
                    guard (try? await Task.sleep(for: .seconds(delay))) != nil else { return }
                    await self?.flushScheduledJournalPersist()
                }
                return
            }
        }
        pendingJournalPersistTask?.cancel()
        pendingJournalPersistTask = nil
        writeJournalSnapshotNow(uptime: now)
    }

    private func flushScheduledJournalPersist() {
        pendingJournalPersistTask = nil
        let batchSize = max(128, journal.jobs.count / 100)
        guard hasUnpersistedJournalChanges || uncompactedDeltaCount >= batchSize else { return }
        writeJournalSnapshotNow(uptime: ProcessInfo.processInfo.systemUptime)
    }

    private func writeJournalSnapshotNow(uptime: TimeInterval) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        var snapshot = journal
        snapshot.lastAppliedDeltaSequence = nextJournalDeltaSequence > 0 ? nextJournalDeltaSequence - 1 : 0
        guard let data = try? encoder.encode(snapshot) else { return }
        if uncompactedDeltaCount == 0, data == lastPersistedJournalData {
            journal = snapshot
            hasUnpersistedJournalChanges = false
            return
        }
        do {
            try FileManager.default.createDirectory(
                at: journalURL.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            try data.write(to: journalURL, options: .atomic)
            journal = snapshot
            lastPersistedJournalData = data
            hasUnpersistedJournalChanges = false
            lastJournalPersistUptime = uptime
            let deltaSize = (try? FileManager.default.attributesOfItem(atPath: journalDeltaURL.path)[.size] as? Int64) ?? 0
            if uncompactedDeltaCount > 0 || deltaSize > 0 {
                try Data().write(to: journalDeltaURL, options: .atomic)
            }
            uncompactedDeltaCount = 0
        } catch {
            // The append log remains authoritative until both snapshot and truncation succeed.
        }
    }

    private func persistJobDelta(
        _ job: Job,
        sourceCooldownID: String? = nil,
        sourceCooldownUntil: Date? = nil
    ) {
        appendJournalDelta(JournalDelta(
            sequence: takeNextJournalDeltaSequence(),
            kind: .jobUpdate,
            expectedContentSignature: job.contentSignature,
            job: job,
            sourceCooldownID: sourceCooldownID,
            sourceCooldownUntil: sourceCooldownUntil,
            completion: nil
        ))
    }

    private func persistCompletionDelta(_ completion: AutomaticOfflineCompletionDeltaPayload) {
        appendJournalDelta(JournalDelta(
            sequence: takeNextJournalDeltaSequence(),
            kind: .completion,
            expectedContentSignature: nil,
            job: nil,
            sourceCooldownID: nil,
            sourceCooldownUntil: nil,
            completion: completion
        ))
    }

    private func takeNextJournalDeltaSequence() -> UInt64 {
        let sequence = nextJournalDeltaSequence
        if nextJournalDeltaSequence < .max {
            nextJournalDeltaSequence += 1
        }
        return sequence
    }

    private func appendJournalDelta(_ delta: JournalDelta) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard var data = try? encoder.encode(delta) else {
            hasUnpersistedJournalChanges = true
            persistJournal(force: true)
            return
        }
        data.append(0x0A)
        do {
            try FileManager.default.createDirectory(
                at: journalDeltaURL.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            if !FileManager.default.fileExists(atPath: journalDeltaURL.path),
               !FileManager.default.createFile(atPath: journalDeltaURL.path, contents: nil) {
                throw CocoaError(.fileWriteUnknown)
            }
            let handle = try FileHandle(forWritingTo: journalDeltaURL)
            defer { try? handle.close() }
            _ = try handle.seekToEnd()
            try handle.write(contentsOf: data)
            try handle.synchronize()
            uncompactedDeltaCount += 1
            persistJournal()
        } catch {
            hasUnpersistedJournalChanges = true
            persistJournal(force: true)
        }
    }

    private func applyJournalDelta(_ delta: JournalDelta) {
        switch delta.kind {
        case .jobUpdate:
            guard let job = delta.job,
                  let expected = delta.expectedContentSignature,
                  journal.jobs[job.song.id]?.contentSignature == expected else { return }
            journal.jobs[job.song.id] = job
            if let sourceID = delta.sourceCooldownID,
               let retryAfter = delta.sourceCooldownUntil {
                var sourceRetryAfter = journal.sourceRetryAfter ?? [:]
                sourceRetryAfter[sourceID] = max(
                    sourceRetryAfter[sourceID] ?? .distantPast,
                    retryAfter
                )
                journal.sourceRetryAfter = sourceRetryAfter
                for (songID, var queuedJob) in journal.jobs
                where queuedJob.song.sourceID == sourceID {
                    queuedJob.nextAttemptAt = max(queuedJob.nextAttemptAt, retryAfter)
                    journal.jobs[songID] = queuedJob
                }
            }
        case .completion:
            guard let completion = delta.completion else { return }
            var appliedAny = false
            var knownSignatures = journal.lastKnownSignatures ?? [:]
            for (songID, signature) in completion.completedSignatures {
                if let queued = journal.jobs[songID],
                   queued.contentSignature != signature {
                    continue
                }
                journal.completedSignatures[songID] = signature
                knownSignatures[songID] = signature
                if journal.jobs[songID]?.contentSignature == signature {
                    journal.jobs.removeValue(forKey: songID)
                }
                appliedAny = true
            }
            guard appliedAny else { return }
            journal.lastKnownSignatures = knownSignatures
            journal.sourceRetryAfter?.removeValue(forKey: completion.sourceID)
            var artifactProvenance = journal.artifactProvenanceSignatures ?? [:]
            artifactProvenance[completion.artifactPath] = completion.artifactSignature
            journal.artifactProvenanceSignatures = artifactProvenance
            var artifactSources = journal.artifactSourceIdentitySignatures ?? [:]
            artifactSources[completion.artifactPath] = completion.sourceIdentitySignature
            journal.artifactSourceIdentitySignatures = artifactSources
        }
    }

    fileprivate static func availableDiskBytes() -> Int64 {
        let base = FileManager.default.primuseDirectoryURL(for: .cachesDirectory)
        guard let attributes = try? FileManager.default.attributesOfFileSystem(
            forPath: base.path
        ), let value = attributes[.systemFreeSize] as? NSNumber else { return 0 }
        return value.int64Value
    }
}

@MainActor
@Observable
final class AlwaysDownloadCoordinator {

    private let library: MusicLibrary
    private let sourcesStore: SourcesStore
    private let sourceManager: SourceManager
    private let player: AudioPlayerService
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let worker: AlwaysDownloadWorker
    @ObservationIgnored private var reconciliationTask: Task<Void, Never>?
    @ObservationIgnored private var resourceObserverTokens: [NSObjectProtocol] = []
    @ObservationIgnored private var didStart = false
    /// 一轮对账因为曲库没装好被推后了,已经登记了「装好再来」。
    @ObservationIgnored private var isWaitingForLibrary = false
    @ObservationIgnored private var applicationIsActive = false
    private(set) var enabledPlaylistIDs: Set<String>
    /// 开着「保持离线」的书,键是书架给的 book id。
    private(set) var enabledBooks: [String: AudiobookOfflinePolicy.Record]
    /// 每轮对账把保持集合交给下载队列后加一。已有缓存被直接接手时离线状态变了,
    /// 「已下载几章」这类显示靠它重算。
    private(set) var pinRevision = 0

    init(
        library: MusicLibrary,
        sourcesStore: SourcesStore,
        sourceManager: SourceManager,
        player: AudioPlayerService,
        defaults: UserDefaults = .standard
    ) {
        self.library = library
        self.sourcesStore = sourcesStore
        self.sourceManager = sourceManager
        self.player = player
        self.defaults = defaults
        enabledPlaylistIDs = Set(defaults.stringArray(forKey: Self.defaultsKey) ?? [])
        enabledBooks = AudiobookOfflinePolicy.decode(defaults.data(forKey: Self.booksDefaultsKey))
        #if os(tvOS)
        let base = FileManager.default.primuseDirectoryURL(for: .cachesDirectory)
        #else
        let base = FileManager.default.primuseDirectoryURL(for: .applicationSupportDirectory)
        #endif
        worker = AlwaysDownloadWorker(
            sourceManager: sourceManager,
            player: player,
            journalURL: base
                .appendingPathComponent("Primuse", isDirectory: true)
                .appendingPathComponent("always-download-queue-v1.json")
        )
    }

    /// 去抖期间攒下的触发原因，下一轮核对一起记进日志。
    private var pendingReconciliationReasons: Set<String> = []
}

extension AlwaysDownloadCoordinator {
    private static let defaultsKey = "primuse.playlist-always-download.v1"
    /// 开着「保持离线」的有声书(#283):book id → 书名与上次分组时的章节。和歌单一样只存本机。
    private static let booksDefaultsKey = "primuse.book-always-download.v1"

    func isEnabled(for playlistID: String) -> Bool {
        if let bookID = AudiobookOfflinePolicy.bookID(fromOwnerID: playlistID) {
            return isEnabled(forBook: bookID)
        }
        return enabledPlaylistIDs.contains(playlistID)
    }

    /// 歌单 id,或书的 `AudiobookOfflinePolicy.ownerID(forBook:)`(离线下载清单里记的保持者)。
    /// 关掉书只能走这里或 `setEnabled(_:forBook:)`;打开书要书名和章节,走后者。
    func setEnabled(_ enabled: Bool, for playlistID: String) {
        if let bookID = AudiobookOfflinePolicy.bookID(fromOwnerID: playlistID) {
            if !enabled { setEnabled(false, forBook: bookID, title: "", songIDs: []) }
            return
        }
        if enabled {
            enabledPlaylistIDs.insert(playlistID)
            allowAutomaticDownloadsAgain(library.storedSongs(forPlaylist: playlistID))
        } else {
            enabledPlaylistIDs.remove(playlistID)
        }
        persistPreferences()
        scheduleReconciliation(delay: .zero, reason: "playlist-toggled")
    }

    func isEnabled(forBook bookID: String) -> Bool {
        enabledBooks[bookID] != nil
    }

    /// 常驻下载此刻为什么停着(#313):和下载那边逐首判断用同一套条件,书详情页拿它说明「已下载 0/N 章」
    /// 在等什么。页面看得见时 App 一定在前台,前台这一条不算;没有要停的理由时为 nil。
    func waitingReason(expectedDownloadBytes: Int64) -> AutomaticOfflineDownloadDeferralReason? {
        // 书的章节在前台播放时也下(`AudiobookOfflinePolicy.downloadsDuringPlayback`),只有缓冲时停。
        let network = NetworkMonitor.shared
        let thermal = ProcessInfo.processInfo.thermalState
        let eligibility = AutomaticOfflineDownloadPolicy.eligibility(
            applicationIsActive: true,
            hasDeterminedNetwork: network.hasDeterminedPath,
            isReachable: network.isReachable,
            isExpensive: network.isExpensive,
            isConstrained: network.isConstrained,
            isLowPowerModeEnabled: ProcessInfo.processInfo.isLowPowerModeEnabled,
            hasSeriousThermalPressure: thermal == .serious || thermal == .critical,
            availableDiskBytes: AlwaysDownloadWorker.availableDiskBytes(),
            expectedDownloadBytes: expectedDownloadBytes,
            isPlaybackActive: false,
            isPlaybackBuffering: player.isLoading
        )
        guard case .deferred(let reason) = eligibility else { return nil }
        return reason
    }

    /// 整本书保持离线:下载全部章节,之后新加的章节也下;关掉后已下好的转回普通缓存。
    func setEnabled(_ enabled: Bool, forBook bookID: String, title: String, songIDs: [String]) {
        guard !bookID.isEmpty else { return }
        if enabled {
            enabledBooks[bookID] = AudiobookOfflinePolicy.Record(title: title, songIDs: songIDs)
            // 按 id 取(歌曲模型不在内存里时由曲库目录作答):放掉之后读整库数组是空的,先前挡下的章节会一直挡着。
            allowAutomaticDownloadsAgain(Array(Set(songIDs)).compactMap { library.storedSong(id: $0) })
        } else {
            guard enabledBooks.removeValue(forKey: bookID) != nil else { return }
        }
        persistBookPreferences()
        scheduleReconciliation(delay: .zero, reason: "book-toggled")
    }

    /// 书架给书换了 id(old → new):开着的「保持离线」跟到新 id 上。只存本机,旧 id 不留。
    func carryBooks(renames: [String: String]) {
        let next = AudiobookOfflinePolicy.carrying(enabledBooks, renames: renames)
        guard next != enabledBooks else { return }
        enabledBooks = next
        persistBookPreferences()
        scheduleReconciliation(delay: .zero, reason: "books-renamed")
    }

    /// 离线下载清单里记的全部保持者:开着的歌单,和开着的书(`book:<id>`)。
    var enabledOwnerIDs: Set<String> {
        enabledPlaylistIDs.union(enabledBooks.keys.map(AudiobookOfflinePolicy.ownerID(forBook:)))
    }

    /// 保持者写给人看的名字:歌单名,或开的时候的书名。
    func ownerName(_ ownerID: String, library: MusicLibrary) -> String? {
        if let bookID = AudiobookOfflinePolicy.bookID(fromOwnerID: ownerID) {
            guard let title = enabledBooks[bookID]?.title, !title.isEmpty else { return nil }
            return title
        }
        return library.playlist(id: ownerID)?.name
    }

    /// 每一章能不能下,规则和对账挑歌时一样(`makeDesiredSongs`)。
    func chapterKinds(for songs: [Song]) -> [AudiobookOfflinePolicy.ChapterKind] {
        let sourcesByID = Dictionary(
            sourcesStore.sources.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let cloudLocalIDs = CloudBackedLocalSourceRegistry.shared.sourceIDs
        return songs.map { song in
            let source = sourcesByID[song.sourceID]
            if let source, source.type == .local, !song.isStreamDescriptor,
               !LocalCloudStoragePathPolicy.isCloudBackedLocalSource(
                source,
                registeredCloudLocalSourceIDs: cloudLocalIDs
               ) {
                return .alreadyOnDevice
            }
            guard AutomaticOfflineSongPolicy.supports(song),
                  let source,
                  AutomaticOfflineDownloadPolicy.supportsSourceType(source.type),
                  OfflineDownloadActionPolicy.allowsDownload(
                    for: song,
                    source: source,
                    cloudBackedLocalSourceIDs: cloudLocalIDs
                  ) else {
                return .unsupported
            }
            return .downloadable
        }
    }

    func start() {
        guard !didStart else { return }
        didStart = true
        observeLibraryAndSources()
        observeTransferConditions()
        observePowerAndThermalConditions()
        resourceObserverTokens.append(NotificationCenter.default.addObserver(
            forName: .primuseOfflineDownloadsDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.scheduleReconciliation(reason: "offline-store-changed") }
        })
        resourceObserverTokens.append(NotificationCenter.default.addObserver(
            forName: CloudBackedLocalSourceRegistry.didChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.scheduleReconciliation(reason: "cloud-local-sources-changed") }
        })
        Task { [weak self] in
            guard let self else { return }
            await self.worker.start(
                applicationIsActive: self.applicationIsActive,
                playbackIsActive: self.player.isPlaybackActive,
                playbackIsBuffering: self.player.isLoading,
                resourceConditionsAllowTransfers: self.resourceConditionsAllowTransfers()
            )
            // 和其他触发走同一条线，后面的轮次会等它结束，不会叠在一起跑。
            self.scheduleReconciliation(delay: .zero, reason: "start")
        }
    }

    func setApplicationActive(_ active: Bool) {
        applicationIsActive = active
        Task { [weak self] in
            await self?.worker.setApplicationActive(active)
            if active { self?.scheduleReconciliation(reason: "app-active") }
        }
    }

    private func allowAutomaticDownloadsAgain(_ songs: [Song]) {
        let paths = songs.map {
            "\($0.sourceID)/" + CacheFileNamePolicy.make(path: $0.filePath, preferredExtension: $0.fileFormat.rawValue)
        }
        try? AudioCacheManager.shared.downloadStore.allowDownloadAgain(paths)
    }

    func sourceScanDidComplete() {
        scheduleReconciliation(reason: "scan-completed")
    }

    func downloadedFilesWereRemoved(songIDs: [String]) {
        Task { [weak self] in
            await self?.worker.invalidateCompletedSongs(songIDs)
        }
    }

    private func observeLibraryAndSources() {
        withObservationTracking {
            _ = library.playlistCollectionRevision
            _ = library.visibleSongCollectionRevision
            _ = library.songReplacementToken
            // 书的章节按书架分组走,有声内容重新分类(新加了章节、改了归类)也要重算。
            _ = library.spokenWordClassificationRevision
            _ = sourcesStore.sources
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.observeLibraryAndSources()
                if !self.library.isRemovingInBulk { self.scheduleReconciliation(reason: "library-or-sources-changed") }
            }
        }
    }

    private func observeTransferConditions() {
        withObservationTracking {
            _ = player.isPlaying
            _ = player.isLoading
            _ = NetworkMonitor.shared.pathGeneration
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.observeTransferConditions()
                await self.worker.resourceConditionsDidChange(
                    playbackIsActive: self.player.isPlaybackActive,
                    playbackIsBuffering: self.player.isLoading,
                    allowTransfers: self.resourceConditionsAllowTransfers()
                )
            }
        }
    }

    private func observePowerAndThermalConditions() {
        let center = NotificationCenter.default
        for name in [
            Notification.Name("NSProcessInfoPowerStateDidChangeNotification"),
            Notification.Name("NSProcessInfoThermalStateDidChangeNotification"),
        ] {
            resourceObserverTokens.append(
                center.addObserver(forName: name, object: nil, queue: .main) {
                    [weak self] _ in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        await self.worker.resourceConditionsDidChange(
                            playbackIsActive: self.player.isPlaybackActive,
                            playbackIsBuffering: self.player.isLoading,
                            allowTransfers: self.resourceConditionsAllowTransfers()
                        )
                    }
                }
            )
        }
    }

    private func resourceConditionsAllowTransfers() -> Bool {
        let network = NetworkMonitor.shared
        guard network.hasDeterminedPath,
              network.isReachable,
              !network.isExpensive,
              !network.isConstrained,
              !ProcessInfo.processInfo.isLowPowerModeEnabled else { return false }
        switch ProcessInfo.processInfo.thermalState {
        case .nominal, .fair:
            return true
        case .serious, .critical:
            return false
        @unknown default:
            return false
        }
    }

    private func scheduleReconciliation(delay: Duration = .milliseconds(500), reason: String) {
        guard didStart else { return }
        pendingReconciliationReasons.insert(reason)
        // 在后台一首也不会下(见 `runLoop`),放着歌时曲库每变一次都重算没有用:先记着,回到前台那一趟一起算。
        guard applicationIsActive || !AppBackgroundFlag.flag.isSet else { return }
        // 取消只能让上一轮在下一个检查点退出，它可能正在做整库检查。新一轮等它真正结束再开工，不然几轮排成一串，起播、下载要拿缓存租约都得等。
        let superseded = reconciliationTask
        superseded?.cancel()
        reconciliationTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: delay)
            await superseded?.value
            guard !Task.isCancelled, let self else { return }
            let reasons = self.pendingReconciliationReasons.sorted().joined(separator: ",")
            self.pendingReconciliationReasons.removeAll()
            await self.reconcileNow(reasons: reasons)
        }
    }

    /// 每一轮都记下触发原因、耗时以及蜂窝网络或低剩余空间等跳过原因。
    private func reconcileNow(reasons: String) async {
        let startedAt = ProcessInfo.processInfo.systemUptime
        var queuedCount = 0
        var nextExpectedBytes: Int64 = 0
        var libraryReady = library.isReady
        defer {
            let skip = reconcileSkipSummary(
                queuedCount: queuedCount,
                nextExpectedBytes: nextExpectedBytes,
                libraryReady: libraryReady
            )
            let freeMB = AlwaysDownloadWorker.availableDiskBytes() / 1_048_576
            let took = String(format: "%.0fms", (ProcessInfo.processInfo.systemUptime - startedAt) * 1000)
            plog("📌 AlwaysDownload reconcile pass trigger=\(reasons) queued=\(queuedCount) freeMB=\(freeMB)\(skip) took=\(took)")
        }
        guard libraryReady else { return reconcileWhenLibraryIsReady() }
        let keptPlaylistIDs = Set(library.playlists.map(\.id)).union(library.playlistIDsHiddenByDisabledSources()) // 只是藏着的,设置留着
        let cleanedIDs = enabledPlaylistIDs.intersection(keptPlaylistIDs)
        if cleanedIDs != enabledPlaylistIDs {
            enabledPlaylistIDs = cleanedIDs
            persistPreferences()
        }

        var selectedPlaylists: [(String, [Song])] = []
        for playlist in library.playlists where cleanedIDs.contains(playlist.id) {
            // 按批读成员;有一批读不出来这一轮就不动下载清单(缺了一截的成员会让已下载的歌失去「保持离线」)。
            guard let songs = await library.storedSongs(forPlaylist: playlist.id, batchSize: 500) else { return }
            selectedPlaylists.append((playlist.id, songs.filteredPlayable()))
        }
        let selectedBooks = selectedBookOwners()
        let sources = sourcesStore.sources
        let desired = await Task.detached(priority: .utility) {
            Self.makeDesiredSongs(selectedPlaylists: selectedPlaylists + selectedBooks, sources: sources)
        }.value
        guard !Task.isCancelled else { return }
        libraryReady = library.isReady
        guard libraryReady else { return reconcileWhenLibraryIsReady() }
        let stats = await worker.replaceDesiredSongs(desired)
        queuedCount = stats.queuedCount
        nextExpectedBytes = stats.nextExpectedBytes
        pinRevision &+= 1
    }

    private func reconcileSkipSummary(
        queuedCount: Int,
        nextExpectedBytes: Int64,
        libraryReady: Bool
    ) -> String {
        guard libraryReady else { return " skip=library_not_ready" }
        let network = NetworkMonitor.shared
        let freeBytes = AlwaysDownloadWorker.availableDiskBytes()
        let requiredBytes = max(
            AutomaticOfflineDownloadPolicy.minimumFreeDiskBytes,
            max(nextExpectedBytes, 0) + AutomaticOfflineDownloadPolicy.diskHeadroomBytes
        )
        var reasons: [String] = []
        if !network.hasDeterminedPath {
            reasons.append("network_undetermined")
        } else if !network.isReachable {
            reasons.append("offline")
        }
        if network.isExpensive { reasons.append("cellular_expensive") }
        if network.isConstrained { reasons.append("constrained_network") }
        if freeBytes < requiredBytes {
            reasons.append("low_disk_space(freeMB=\(freeBytes / 1_048_576),minMB=\(requiredBytes / 1_048_576))")
        }
        let thermal = ProcessInfo.processInfo.thermalState
        if ProcessInfo.processInfo.isLowPowerModeEnabled { reasons.append("low_power") }
        if thermal == .serious || thermal == .critical { reasons.append("thermal") }
        if queuedCount > 0 {
            if !applicationIsActive { reasons.append("app_inactive") }
            if player.isLoading { reasons.append("playback_buffering") }
            else if player.isPlaybackActive { reasons.append("playback_active") }
        }
        return reasons.isEmpty ? "" : " skip=" + reasons.joined(separator: ",")
    }

    private func reconcileWhenLibraryIsReady() {
        guard !isWaitingForLibrary else { return }
        isWaitingForLibrary = true
        library.onReady { [weak self] in
            self?.isWaitingForLibrary = false
            self?.scheduleReconciliation(reason: "library-ready")
        }
    }

    /// 开着的书各自要保持的章节,保持者记成 `book:<id>`。章节按书架当前的分组取(新加的
    /// 章节跟着进来)并记下来;书架还没分好组时用记下的那份,别让整本书在这段空当里掉出
    /// 保持集合。行一律读存储里的那一份,同歌单。
    private func selectedBookOwners() -> [(String, [Song])] {
        guard !enabledBooks.isEmpty else { return [] }
        var currentMembers: [String: [String]] = [:]
        for (songID, bookID) in library.spokenWordBookIDs where enabledBooks[bookID] != nil {
            currentMembers[bookID, default: []].append(songID)
        }
        var records = enabledBooks
        var result: [(String, [Song])] = []
        for (bookID, record) in enabledBooks {
            let current = (currentMembers[bookID] ?? []).sorted()
            let members = AudiobookOfflinePolicy.members(current: current, remembered: record.songIDs)
            if !current.isEmpty, current != record.songIDs {
                records[bookID]?.songIDs = current
            }
            let songs = members.compactMap { library.unobservedVisibleSong(id: $0) }.filteredPlayable()
            result.append((AudiobookOfflinePolicy.ownerID(forBook: bookID), songs))
        }
        if records != enabledBooks {
            enabledBooks = records
            persistBookPreferences()
        }
        return result
    }

    nonisolated static func makeDesiredSongs(
        selectedPlaylists: [(String, [Song])],
        sources: [MusicSource]
    ) -> [AlwaysDownloadDesiredSong] {
        let sourcesByID = Dictionary(sources.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var identitiesBySourceID: [String: (identity: String, endpoint: String)] = [:]
        var desiredBySongID: [String: AlwaysDownloadDesiredSong] = [:]
        let cloudLocalIDs = CloudBackedLocalSourceRegistry.shared.sourceIDs
        for (playlistID, songs) in selectedPlaylists {
            for song in songs {
                guard let source = sourcesByID[song.sourceID],
                      source.isEnabled, !source.isDeleted,
                      AutomaticOfflineSongPolicy.supports(song),
                      AutomaticOfflineDownloadPolicy.supportsSourceType(source.type),
                      OfflineDownloadActionPolicy.allowsDownload(
                        for: song, source: source, cloudBackedLocalSourceIDs: cloudLocalIDs
                      ) else { continue }
                if let existing = desiredBySongID[song.id] {
                    desiredBySongID[song.id] = existing.addingPlaylistIDs([playlistID])
                    continue
                }
                let identities = identitiesBySourceID[source.id] ?? {
                    let pair = (identity: sourceIdentitySignature(source), endpoint: sourceEndpointSignature(source))
                    identitiesBySourceID[source.id] = pair
                    return pair
                }()
                let artifactFileName = CacheFileNamePolicy.make(
                    path: song.filePath, preferredExtension: song.fileFormat.rawValue
                )
                desiredBySongID[song.id] = AlwaysDownloadDesiredSong(
                    song: song, playlistIDs: [playlistID],
                    contentSignature: contentSignature(song: song, sourceIdentitySignature: identities.identity),
                    sourceIdentitySignature: identities.identity,
                    sourceEndpointSignature: identities.endpoint,
                    artifactPath: "\(song.sourceID)/\(artifactFileName)",
                    artifactSignature: artifactSignature(song: song, sourceIdentitySignature: identities.identity),
                    legacyContentSignature: contentSignature(song: song, sourceIdentitySignature: identities.endpoint),
                    legacyArtifactSignature: artifactSignature(song: song, sourceIdentitySignature: identities.endpoint)
                )
            }
        }
        return desiredBySongID.values.sorted { $0.song.id < $1.song.id }
    }

    private nonisolated static func contentSignature(song: Song, sourceIdentitySignature: String) -> String {
        let components = [
            song.id, song.sourceID, song.filePath, song.fileFormat.rawValue,
            String(song.fileSize), song.revision ?? "",
            song.lastModified.map { String($0.timeIntervalSince1970) } ?? "",
            sourceIdentitySignature,
        ]
        return SHA256.hash(data: Data(components.joined(separator: "\0").utf8))
            .map { String(format: "%02x", $0) }.joined()
    }

    /// 账号作用域，与源级缓存守卫认「同一个账号」用的是同一个值：只增改内外网
    /// 地址时不变，换账号、共享目录、内容根或密码时才变。
    private nonisolated static func sourceIdentitySignature(_ source: MusicSource) -> String {
        MusicSourceSecurityRevision.credentialScopedFingerprint(for: source)
    }

    private nonisolated static func sourceEndpointSignature(_ source: MusicSource) -> String {
        MusicSourceSecurityRevision.scopedFingerprint(for: source)
    }

    private nonisolated static func artifactSignature(
        song: Song,
        sourceIdentitySignature: String
    ) -> String {
        AutomaticOfflineArtifactPolicy.signature(
            sourceID: song.sourceID,
            filePath: song.filePath,
            fileFormat: song.fileFormat.rawValue,
            fileSize: song.fileSize,
            revision: song.revision,
            lastModified: song.lastModified,
            sourceIdentitySignature: sourceIdentitySignature
        )
    }

    private func persistPreferences() {
        defaults.set(enabledPlaylistIDs.sorted(), forKey: Self.defaultsKey)
    }

    private func persistBookPreferences() {
        if enabledBooks.isEmpty {
            defaults.removeObject(forKey: Self.booksDefaultsKey)
        } else {
            defaults.set(AudiobookOfflinePolicy.encode(enabledBooks), forKey: Self.booksDefaultsKey)
        }
    }
}
