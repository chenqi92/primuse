import CryptoKit
import Foundation
import PrimuseKit

actor ConnectorScanner {
    private static let progressYieldStride = 20
    private struct DirectoryListingResult: Sendable {
        let directory: String
        let listing: Result<[RemoteFileItem], Error>
    }

    /// A re-scan that finds nothing new never advances `addedCount`, so a
    /// stride-only rule would leave the card frozen on its opening update for
    /// the whole walk. Time-based ticks keep a slow remote scan visibly alive.
    private static let progressHeartbeatInterval: TimeInterval = 1

    let connector: any MusicSourceConnector
    let sourceID: String
    private let metadataService = MetadataService()
    private var completedSyncIndex = SourceSyncIndex()
    private var completedReconciliation: SourceSyncReconciliation?
    private var completedMissingStableKeys: [String: Int] = [:]
    /// 这一轮跳过的、读不了的子文件夹数（见 `ScanUnreadableDirectoryPolicy`）。
    private(set) var skippedUnreadableDirectoryCount = 0
    /// IDs returned by server-catalog scanners whose API already supplied the
    /// title and other useful metadata. ScanService drains this alongside scan
    /// snapshots so MetadataBackfillService does not repeat the same inspection
    /// with one Range request per song.
    // crash-pattern: allow song-id-collection-property drained per scan batch via takeMetadataInspectedSongIDs()
    private var pendingMetadataInspectedSongIDs: Set<String> = []
    /// Rows this scan added or refreshed since the last drain. ScanService
    /// publishes these on every intermediate flush instead of resubmitting the
    /// accumulated catalogue, which is what made a large library's scan spend
    /// its time re-merging rows it had already committed.
    // crash-pattern: allow library-array-property drained per intermediate scan flush via takePendingChangedSongs()
    private var pendingChangedSongs: [Song] = []
    /// Subsonic rows are keyed by the server id in their path; a server that
    /// re-encodes its ids (Navidrome 0.64) must not turn them into new songs.
    private let carriesServerSongIdentities: Bool
    /// 没变过的 .cue 和整轨 WAV 的 DTS 判定不再每轮重扫都下载。
    private let cueSheetCache: CueSheetScanCache
    /// 同账号别的设备读好标签的行(见 `PeerScanSeedStore`)。新文件、还没读过的行文件
    /// 没变时直接用它,不再生成要补读的裸行。
    private let peerSeeds: PeerScanSeedLookup?
    /// 本机已存着同一份封面内容时,让这首歌的封面指过去,返回封面引用名。
    private let peerCoverLinker: (@Sendable (_ songID: String, _ contentKey: String) -> String?)?
    /// 这次扫描用上的别的设备的行,ScanService 随扫描快照一起交给补读服务。
    private var pendingPeerSeedAdoptions: [PeerScanSeedAdoption] = []
    /// 文件夹封面图的版本账本,这次扫描第一次用到时才从盘上读。
    private var coverRevisions: SidecarCoverRevisionTracker?
    /// 封面图换过、这次扫描丢掉了缓存封面的歌,扫完一起让在屏封面重读。
    // crash-pattern: allow library-array-property bounded by songs whose folder sidecar cover changed during this scan
    private var coverRefreshedSongs: [Song] = []
    private static let pendingQuotaCueFingerprint = "quota-pending-cue"
    /// 分碟子文件夹 → 上一层专辑文件夹的封面图(没有封面也记下,不再重复列目录)。
    private var discFolderParentCovers: [String: RemoteFileItem?] = [:]
    /// 本轮扫描一旦确认云盘下载流量不足,后续未缓存的 CUE/ISO/STRM 不再逐个请求下载直链。
    private var downloadQuotaExhausted = false

    init(
        connector: any MusicSourceConnector,
        sourceID: String,
        carriesServerSongIdentities: Bool = false,
        peerSeeds: PeerScanSeedLookup? = nil,
        peerCoverLinker: (@Sendable (_ songID: String, _ contentKey: String) -> String?)? = nil
    ) {
        self.connector = connector
        self.sourceID = sourceID
        self.carriesServerSongIdentities = carriesServerSongIdentities
        self.cueSheetCache = CueSheetScanCache(directory: CueSheetScanCache.directory(sourceID: sourceID))
        self.peerSeeds = peerSeeds
        self.peerCoverLinker = peerCoverLinker
    }

    func syncIndexSnapshot() -> SourceSyncIndex {
        completedSyncIndex
    }

    func syncReconciliationSnapshot() -> (
        reconciliation: SourceSyncReconciliation?,
        missingStableKeys: [String: Int]
    ) {
        (completedReconciliation, completedMissingStableKeys)
    }

    func takeMetadataInspectedSongIDs() -> Set<String> {
        let ids = pendingMetadataInspectedSongIDs
        pendingMetadataInspectedSongIDs.removeAll(keepingCapacity: true)
        return ids
    }

    func takePeerSeedAdoptions() -> [PeerScanSeedAdoption] {
        let adoptions = pendingPeerSeedAdoptions
        pendingPeerSeedAdoptions.removeAll(keepingCapacity: true)
        return adoptions
    }

    /// 别的设备读好的这一行能用就并到 `base` 上:文件和那台设备读的是同一份字节,
    /// 那一行也真是读文件得来的。`base` 是本机这次按列表生成的行,文件位置、大小、
    /// 修改时间和旁边的封面/歌词以它为准。用上了就记一笔交给补读服务。
    private func adoptingPeerSeed(onto base: Song) -> Song? {
        guard let peerSeeds,
              let seed = peerSeeds.seed(for: base.id),
              PeerScanSeedPolicy.fingerprintMatches(
                  size: base.fileSize,
                  modifiedDate: base.lastModified,
                  revision: base.revision,
                  seed: seed.song
              ) else { return nil }
        var adopted = PeerScanSeedPolicy.adopting(seed.song, onto: base)
        let cover: PeerScanSeedAdoption.Cover
        switch PeerScanSeedPolicy.coverDisposition(seed: seed, base: base) {
        case .sidecar:
            cover = .resolved
        case .content(let key):
            if let name = peerCoverLinker?(base.id, key) {
                adopted.coverArtFileName = name
                cover = .resolved
            } else {
                cover = .pending(key)
            }
        case .unknown:
            cover = .unknown
        }
        // 补读只为这些格式单独读封面。别的格式的封面原本是读时长时顺带存下的,
        // 拿别人的行省掉那次读取就没人再去读封面了,所以只在本机已经能指到封面时才用。
        if cover != .resolved,
           !MetadataBackfillEligibilityPolicy.embeddedArtworkFormats.contains(base.fileFormat) {
            return nil
        }
        pendingPeerSeedAdoptions.append(PeerScanSeedAdoption(
            songID: base.id,
            cover: cover,
            cachedLyrics: PeerScanSeedPolicy.hasCachedLyrics(seed.song)
        ))
        return adopted
    }

    /// 本机已有、但还没读过文件的行(扫描先生成的裸行)。
    private func adoptingPeerSeed(intoUnreadRow row: Song) -> Song? {
        guard row.duration <= 0, row.cueSheetPath == nil,
              let adopted = adoptingPeerSeed(onto: row) else { return nil }
        return SongUserMetadataPolicy.preservingUserEdits(from: row, in: adopted)
    }

    /// Drains the rows discovered since the previous call. Accumulating inside
    /// the actor keeps the delta complete even though the update stream only
    /// buffers the newest element and may drop the ones in between.
    func takePendingChangedSongs() -> [Song] {
        let rows = pendingChangedSongs
        pendingChangedSongs.removeAll(keepingCapacity: true)
        return rows
    }

    struct ScanUpdate: Sendable {
        /// Total songs known for this source after this scan run — existing
        /// (from prior runs) plus anything newly discovered. Drives the
        /// source-card "X songs" badge.
        var scannedCount: Int
        /// Songs the scan walk added this run. Stays 0 when re-scanning a
        /// source that hasn't gained any files. Drives the in-progress
        /// "新增 N 首" label so users can tell a no-op scan from a real one.
        var addedCount: Int
        /// New or refreshed rows observed during this run. Unlike addedCount,
        /// this advances when a server updates metadata for an existing song
        /// and lets ScanService publish that change before the full walk ends.
        var mutationCount: Int = 0
        var totalCount: Int
        var currentFile: String
        /// Every song known for this source after this update. Empty on
        /// progress-only updates; `carriesFullSnapshot` says which kind of
        /// update this is.
        // crash-pattern: allow library-array-property empty on all live catalog-backed scans; populated only in direct unit-test snapshot checks
        var songs: [Song]
        /// False while the walk is only reporting progress. The accumulated
        /// snapshot then arrives with a later update — at the next directory
        /// boundary for a file walk, or with the terminal update for a
        /// catalogue — and the rows discovered in between are drained through
        /// `takePendingChangedSongs()`.
        var carriesFullSnapshot: Bool = true
        /// Present for generic file/NAS walks. ScanService persists it in the
        /// same checkpoint as `songs`, so an interrupted scan resumes at the
        /// next unfinished directory without making partial results authoritative.
        var resumeState: SourceScanResumeState? = nil
        /// 文件走查(按目录列文件的连接器)的最后一条才有。走查的终态不靠整份源快照:
        /// 这一轮遇到的歌的 id 在 `resumeState` 的走查进度里(`walkLog.songIDSet()`),改过的行由
        /// `takePendingChangedSongs()` 取,这里说走完了没有。服务器目录的扫描没有这一项。
        var fileWalkOutcome: FileWalkOutcome? = nil
    }

    enum FileWalkOutcome: Sendable, Equatable {
        /// 每个目录都列到了:没遇到的歌就是远端没有了。
        case complete
        /// 有目录列不出来或被限流打断:没遇到不说明什么,一首都不删。
        case incomplete
    }

    struct IncrementalResult: Sendable {
        // crash-pattern: allow library-array-property empty when existingCatalog is supplied; populated only for array-based unit tests
        var songs: [Song]
        // crash-pattern: allow library-array-property only rows added or mutated inside reconciled directories
        var upserts: [Song] = []
        // crash-pattern: allow song-id-collection-property only song IDs deleted inside reconciled directories
        var removedSongIDs: Set<String> = []
        var index: SourceSyncIndex
        var changedCount: Int
    }

    /// Reconciles only provider directories named by a native change feed or folder rescan.
    func reconcileChangedDirectories(
        _ directories: Set<String>,
        deletedStableKeys: Set<String>,
        retainedMissingKeys: Set<String> = [],
        existingSongs: [Song] = [],
        existingCatalog: ScanExistingSongsFromCatalog? = nil,
        previouslyRemovedSongIDs: Set<String> = [],
        existingIndex: SourceSyncIndex,
        scanEpoch: Int64,
        requiresCompleteListings: Bool = false,
        allowedArtworkParents: Set<String>? = nil,
        progress: (@Sendable (_ completedCount: Int, _ totalCount: Int, _ currentDirectory: String) async -> Void)? = nil
    ) async throws -> IncrementalResult {
        downloadQuotaExhausted = false
        defer { finishCoverRevisions() }
        try await connector.connect()
        let existing = existingCatalog.map(ScanExistingSongs.init(catalog:))
            ?? ScanExistingSongs(existingSongs, sourceID: sourceID, matchesOriginalPaths: true)
        var updatedByID: [String: Song] = [:]
        var removedIDs = previouslyRemovedSongIDs
        func baselineSong(_ id: String) -> Song? { existing[id] }
        func putSong(_ song: Song) {
            removedIDs.remove(song.id)
            if existing[song.id] != song {
                updatedByID[song.id] = song
                existing.update(song)
                existingCatalog?.overrideStartState(song)
            }
        }
        func removeSong(_ id: String) {
            updatedByID[id] = nil
            if existing.contains(id) { removedIDs.insert(id) }
        }
        var index = existingIndex
        var changedCount = 0
        let reconciliationBaseline = existingIndex
        let entriesByParent = reconciliationBaseline.entries(withParentIn: directories)
        let confirmedDeletedDirectoryPaths = SourceSyncDirectoryPruningPolicy.confirmedDeletedDirectoryPaths(
            index: reconciliationBaseline, deletedKeys: deletedStableKeys
        )
        var observedStablePaths: [String: String] = [:]

        for key in deletedStableKeys {
            if let entry = index.removeValue(forKey: key) {
                for id in entry.songIDs { removeSong(id) }
                changedCount += 1
            }
        }

        let orderedDirectories = directories.sorted()
        var completedDirectoryCount = 0
        for directory in orderedDirectories {
            try Task.checkCancellation()
            if requiresCompleteListings,
               let budgeted = connector as? any SnapshotReconciliationBudgetConnector {
                try await budgeted.reserveSnapshotReconciliationDirectory()
            }
            let oldEntries = entriesByParent[directory] ?? [:]
            let siblings: [RemoteFileItem]
            do {
                siblings = try await connector.listFiles(at: directory)
            } catch {
                if !requiresCompleteListings,
                   Self.isMissingPathError(error),
                   confirmedDeletedDirectoryPaths.contains(directory) {
                    completedDirectoryCount += 1
                    await progress?(completedDirectoryCount, orderedDirectories.count, directory)
                    continue
                }
                let unconfirmedMissing = BaiduSnapshotDirectoryReconciliationPolicy.unconfirmedMissingKeys(
                    expectedKeys: Set(oldEntries.keys), listedKeys: [],
                    confirmedDeletedKeys: deletedStableKeys, retainedMissingKeys: retainedMissingKeys
                )
                guard requiresCompleteListings, Self.isMissingPathError(error) else { throw error }
                guard unconfirmedMissing.isEmpty else {
                    throw ConnectorSnapshotReconciliationError.incompleteDirectory(directory, unconfirmedMissing.sorted())
                }
                completedDirectoryCount += 1
                await progress?(completedDirectoryCount, orderedDirectories.count, directory)
                continue
            }
            if requiresCompleteListings,
               let budgeted = connector as? any SnapshotReconciliationBudgetConnector {
                try await budgeted.checkSnapshotReconciliationBudget()
            }
            try existing.prepareDirectory(directory)
            let sidecarIndex = await directoryIndex(siblings, of: directory, allowedParents: allowedArtworkParents)
            var rebuiltStableKeys: Set<String> = []
            for (key, entry) in oldEntries {
                guard index[key]?.parentPath == entry.parentPath, !retainedMissingKeys.contains(key) else { continue }
                index[key] = nil
                for id in entry.songIDs { removeSong(id) }
            }

            let cueListing = try await loadCueTracks(from: siblings)
            let cueTracks = cueListing.tracks
            for directoryItem in siblings where directoryItem.isDirectory {
                try validateStableIdentity(for: directoryItem, observedPaths: &observedStablePaths)
                let stableKey = directoryItem.providerID ?? "path:\(directoryItem.path.lowercased())"
                rebuiltStableKeys.insert(stableKey)
                recordSyncItem(directoryItem, songIDs: [], seenEpoch: scanEpoch, in: &index)
            }
            for rawItem in siblings where !rawItem.isDirectory {
                try Task.checkCancellation()
                if Self.isArtistArtworkCandidate(rawItem.name) {
                    try validateStableIdentity(for: rawItem, observedPaths: &observedStablePaths)
                    let stableKey = rawItem.providerID ?? "path:\(rawItem.path.lowercased())"
                    rebuiltStableKeys.insert(stableKey)
                    recordSyncItem(rawItem, songIDs: [], seenEpoch: scanEpoch, in: &index)
                    continue
                }
                guard let item = Self.scannableItem(rawItem, index: sidecarIndex) else { continue }
                try validateStableIdentity(for: item, observedPaths: &observedStablePaths)
                let stableKey = item.providerID ?? "path:\(item.path.lowercased())"
                rebuiltStableKeys.insert(stableKey)
                let oldEntry = reconciliationBaseline[stableKey]
                let ext = Self.lowercasedExtension(item.name)

                if cueListing.invalidDiscPaths.contains(item.path) {
                    let tracks = retainedDiscTracks(item, priorEntry: oldEntry) { existing.discTracks(atPath: $0) }
                    for song in tracks { putSong(song) }
                    recordSyncItem(item, songIDs: tracks.map(\.id), seenEpoch: scanEpoch, pendingCueRead: cueListing.skippedQuotaCueSheet, in: &index)
                    continue
                }
                if ext == "iso", cueTracks[item.path]?.isEmpty != false { continue }
                if PrimuseConstants.supportedStreamDescriptorExtensions.contains(ext) {
                    let preferredID = oldEntry?.songIDs.count == 1 ? oldEntry?.songIDs.first : nil
                    let songID = preferredID ?? generatedSongID(for: item, existingPath: { existing.originalFilePath(forID: $0) })
                    if let oldEntry,
                       let old = preferredID.flatMap(baselineSong),
                       Self.wrapperFingerprintMatches(oldEntry, item),
                       STRMRevision.wrapperMatches(
                           songRevision: old.revision, wrapperRevision: item.revision,
                           wrapperSize: item.size, wrapperModifiedDate: item.modifiedDate
                       ) {
                        var refreshed = old
                        refreshed.filePath = item.path
                        refreshed.lastModified = old.lastModified ?? item.modifiedDate
                        applySidecarHints(from: item, to: &refreshed)
                        refreshSuspiciousSourceTitle(in: &refreshed, from: item)
                        putSong(refreshed)
                        recordSyncItem(item, songIDs: [old.id], seenEpoch: scanEpoch, in: &index)
                        continue
                    }
                    if let song = await buildSTRMSong(from: item, songID: songID) {
                        var replacement = song
                        if let old = preferredID.flatMap(baselineSong) { replacement.dateAdded = old.dateAdded }
                        putSong(replacement)
                        recordSyncItem(item, songIDs: [replacement.id], seenEpoch: scanEpoch, in: &index)
                        changedCount += 1
                    } else if var oldEntry {
                        if downloadQuotaExhausted { oldEntry.sidecarFingerprint = Self.pendingQuotaCueFingerprint }
                        index[stableKey] = oldEntry
                        for id in oldEntry.songIDs {
                            if let old = baselineSong(id) { putSong(old) }
                        }
                    } else if downloadQuotaExhausted {
                        recordSyncItem(item, songIDs: [], seenEpoch: scanEpoch, pendingCueRead: true, in: &index)
                    }
                    continue
                }

                if let descriptors = cueTracks[item.path], !descriptors.isEmpty {
                    let cueImage = SidecarHintResolver.cueImageItem(item, index: sidecarIndex)
                    var cueSongs = buildCueSongs(
                        from: cueImage, descriptors: descriptors, sidecarIndex: sidecarIndex, cueImageCount: cueTracks.count
                    )
                    if let oldEntry {
                        reuseCueSongIdentities(in: &cueSongs, priorSongIDs: oldEntry.songIDs, existingSong: baselineSong)
                    }
                    for song in cueSongs {
                        if let old = baselineSong(song.id) {
                            putSong(carriedOverCueTrack(existing: old, rebuilt: song, cueImage: cueImage))
                        } else {
                            putSong(song)
                        }
                    }
                    recordSyncItem(cueImage, songIDs: cueSongs.map(\.id), seenEpoch: scanEpoch, in: &index)
                    changedCount += 1
                    continue
                }
                if cueListing.skippedQuotaCueSheet {
                    let retained = retainedCueTracks(item, directory: directory, priorEntry: oldEntry, existing: existing)
                    if !retained.isEmpty {
                        let cueImage = SidecarHintResolver.cueImageItem(item, index: sidecarIndex)
                        for song in retained { putSong(song) }
                        recordSyncItem(cueImage, songIDs: retained.map(\.id), seenEpoch: scanEpoch, pendingCueRead: true, in: &index)
                        continue
                    }
                }

                let preferredID = (oldEntry?.songIDs.count == 1 ? oldEntry?.songIDs.first : nil)
                    ?? existing.songID(forOriginalPath: item.path)
                let songID = preferredID ?? generatedSongID(for: item, existingPath: { existing.originalFilePath(forID: $0) })
                let incoming = buildBareSong(from: item, songID: songID)
                if var old = preferredID.flatMap(baselineSong) {
                    if !Self.fileIdentityChanged(existing: old, item: item) {
                        old.filePath = item.path
                        old.fileSize = item.size
                        old.lastModified = old.lastModified ?? item.modifiedDate
                        old.revision = item.revision ?? old.revision
                        applySidecarHints(from: item, to: &old)
                        refreshSuspiciousSourceTitle(in: &old, from: item)
                        if let adopted = adoptingPeerSeed(intoUnreadRow: old) {
                            old = adopted
                            changedCount += 1
                        }
                        putSong(old)
                    } else {
                        var replacement = incoming
                        replacement.dateAdded = old.dateAdded
                        replacement = SongUserMetadataPolicy.preservingUserEdits(from: old, in: replacement)
                        putSong(replacement)
                        changedCount += 1
                    }
                } else {
                    putSong(adoptingPeerSeed(onto: incoming) ?? incoming)
                    changedCount += 1
                }
                recordSyncItem(item, songIDs: [songID], seenEpoch: scanEpoch, pendingCueRead: cueListing.skippedQuotaCueSheet, in: &index)
            }

            if requiresCompleteListings,
               let budgeted = connector as? any SnapshotReconciliationBudgetConnector {
                try await budgeted.checkSnapshotReconciliationBudget()
            }
            if requiresCompleteListings {
                let unconfirmedMissing = BaiduSnapshotDirectoryReconciliationPolicy.unconfirmedMissingKeys(
                    expectedKeys: Set(oldEntries.keys), listedKeys: rebuiltStableKeys,
                    confirmedDeletedKeys: deletedStableKeys, retainedMissingKeys: retainedMissingKeys
                )
                guard unconfirmedMissing.isEmpty else {
                    throw ConnectorSnapshotReconciliationError.incompleteDirectory(directory, unconfirmedMissing.sorted())
                }
            }
            changedCount += oldEntries.keys.filter { !rebuiltStableKeys.contains($0) && index[$0] == nil }.count
            completedDirectoryCount += 1
            if completedDirectoryCount.isMultiple(of: 5) || completedDirectoryCount == orderedDirectories.count {
                await progress?(completedDirectoryCount, orderedDirectories.count, directory)
            }
        }

        let orphanedKeys = SourceSyncDirectoryPruningPolicy.orphanedDescendantKeys(baseline: reconciliationBaseline, current: index)
        for key in orphanedKeys {
            guard let entry = index.removeValue(forKey: key) else { continue }
            for id in entry.songIDs { removeSong(id) }
        }
        changedCount += orphanedKeys.count
        try existing.checkCatalogFailure()

        let sortedNewOrUpdated: ([Song]) -> [Song] = { list in
            list.sorted {
                if let cat = existingCatalog {
                    switch (cat.start.position(of: $0.id), cat.start.position(of: $1.id)) {
                    case (let a?, let b?): return a < b
                    case (_?, nil): return true
                    case (nil, _?): return false
                    case (nil, nil): break
                    }
                }
                if $0.filePath == $1.filePath { return $0.id < $1.id }
                return $0.filePath < $1.filePath
            }
        }
        let upserts = sortedNewOrUpdated(Array(updatedByID.values))
        if existingCatalog != nil {
            return IncrementalResult(songs: [], upserts: upserts, removedSongIDs: removedIDs, index: index, changedCount: changedCount)
        }
        var seenExisting = Set<String>()
        var orderedSongs: [Song] = []
        orderedSongs.reserveCapacity(existingSongs.count + upserts.count)
        for song in existingSongs where !removedIDs.contains(song.id) && seenExisting.insert(song.id).inserted {
            orderedSongs.append(updatedByID[song.id] ?? song)
        }
        let newlyAdded = updatedByID.values.filter { !seenExisting.contains($0.id) }.sorted {
            if $0.filePath == $1.filePath { return $0.id < $1.id }
            return $0.filePath < $1.filePath
        }
        orderedSongs.append(contentsOf: newlyAdded)
        return IncrementalResult(songs: orderedSongs, upserts: upserts, removedSongIDs: removedIDs, index: index, changedCount: changedCount)
    }

    func scan(
        directories: [String],
        existingSongs: [Song] = [],
        startingCount: Int = 0,
        resumeState: SourceScanResumeState? = nil,
        identityIndex: SourceSyncIndex = SourceSyncIndex(),
        identityMissingStableKeys: [String: Int] = [:],
        scanEpoch: Int64 = 0,
        existingLookupShadow: ScanExistingSongsCatalogShadow? = nil,
        existingCatalog: ScanExistingSongsFromCatalog? = nil,
        fileWalkCarriesSnapshot: Bool = true
    ) -> AsyncThrowingStream<ScanUpdate, Error> {
        completedSyncIndex = SourceSyncIndex()
        completedReconciliation = nil
        completedMissingStableKeys = [:]
        skippedUnreadableDirectoryCount = 0
        pendingMetadataInspectedSongIDs.removeAll(keepingCapacity: true)
        pendingChangedSongs.removeAll(keepingCapacity: true)
        downloadQuotaExhausted = false
        // 只有终态那一条带完整快照, 中途全是进度。带上累积数组的那一条会被
        // 流缓冲和消费端各持有一份引用, 于是紧接着的 append 必然触发整份写时
        // 复制 —— 每 20 首一次, 7 万首的库里就是 O(n²)。中途新增/刷新的行改
        // 由 takePendingChangedSongs() 取, 累积在 actor 里, 所以
        // `.bufferingNewest(1)` 丢掉中间更新也不会丢行。
        return AsyncThrowingStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let task = Task {
                defer { finishCoverRevisions() }
                do {
                    plog("🔍 ConnectorScanner.scan source=\(sourceID) dirs=\(directories)")
                    try await connector.connect()
                    plog("🔍 ConnectorScanner.scan connected")
                    // 「这个源扫描开始时已有的歌」(旧根目录修正过)都经 `existingByID` 问;给了影子时同样的问题再问一遍曲库目录比对。
                    // 累积表与已有的歌共用开头那一份,改过的行另记(`ScanSongAccumulator`):原来第一次改一行就写时复制出整个源的
                    // 歌曲数组,整场扫描两份并存。歌曲模型不在内存里时两样都由曲库目录作答(`walkStart`)。
                    let start = try await walkStart(existingSongs, catalog: existingCatalog, shadow: existingLookupShadow)
                    var pendingRootRepairs = start.pendingRootRepairs
                    let existingSongs = start.songs
                    var allSongs = start.accumulator
                    let existingByID = start.existing
                    // Remove redundant child directories when a parent is already selected
                    let dirs = SynologyScanner.deduplicateDirectories(directories)
                    let selectedRoots = Set(dirs)

                    // Single-pass scan. Total count is unknown until we finish walking
                    // the tree — UI shows scannedCount as an indeterminate counter
                    // rather than X/Y. Skipping the prior Phase1 countAudioFiles pass
                    // avoids walking every directory twice (saved ~50% list-API time
                    // on large cloud trees).
                    let totalCount = 0
                    let initialCount = max(existingByID.count, startingCount)
                    var scannedCount = totalCount > 0 ? min(initialCount, totalCount) : initialCount
                    var addedCount = 0
                    var mutationCount = 0
                    // 每一处改动都经过这里登记。ScanService 的中间 flush 因此可以
                    // 只提交增量: 原本每 1.5 s 把整份累积目录再交给 addSongs 一次,
                    // 7 万首的库等于一遍遍重跑整库准入判定与索引合并, 全在主线程上。
                    // 行内容没变就什么都不算 —— 重扫时绝大多数行都走这一支。
                    func recordRow(_ song: Song, for songID: String) {
                        let wasRepaired = pendingRootRepairs.remove(songID) != nil
                        guard wasRepaired || existingByID[songID] != song else { return }
                        existingByID.update(song)
                        pendingChangedSongs.append(song)
                        mutationCount += 1
                    }
                    let usableResumeState = resumeState?.isUsable == true ? resumeState : nil
                    // 走过的条目与歌曲 ID 记在 `SourceScanWalkLog` 里:每个目录交一次快照
                    // 只拷段的列表,不像字典/集合那样被握着的快照逼着整份写时复制。
                    var walk = usableResumeState?.walkLog ?? SourceScanWalkLog()
                    // 已提交的索引叠上续扫带回来的进度(续扫的为准),都保持紧凑,不合成字典。
                    let identityBaseline = SourceSyncIndexOverlay(lower: identityIndex, upper: walk)
                    let observedChildren: ObservedChildPathIndex?
                    if connector is any DestructiveDirectoryListingConfirmingConnector {
                        // 逐条收进去,不先把整份索引的路径攒成数组。
                        var observed = ObservedChildPathIndex()
                        for (_, entry) in identityBaseline {
                            try observed.insert(path: entry.path)
                            if let parent = entry.parentPath {
                                try observed.insert(parentLink: (parent: parent, child: entry.path))
                            }
                        }
                        try existingByID.forEachStartPath { try observed.insert(path: $0) }
                        observedChildren = observed
                    } else {
                        observedChildren = nil
                    }
                    var hadDirectoryFailure = false
                    var successfulDirectoryCount = 0
                    var firstDirectoryError: Error?
                    var claimedIdentityKeys: Set<String> = []
                    // 只有按提供方 ID 认条目的连接器才查重(`validateStableIdentity`),
                    // 别的连接器从来不读它,不必把续扫进度展开一遍。
                    var observedStablePaths: [String: String] = [:]
                    if connector is any StableProviderSongIdentityConnector {
                        for (key, entry) in walk { observedStablePaths[key] = entry.path }
                    }
                    var cachedLegacyIdentityEntries: BaiduSnapshotDiffPolicy.LegacyEntries?
                    func legacyIdentityEntries() -> BaiduSnapshotDiffPolicy.LegacyEntries {
                        if let cachedLegacyIdentityEntries { return cachedLegacyIdentityEntries }
                        let entries = BaiduSnapshotDiffPolicy.legacyEntries(in: identityBaseline)
                        cachedLegacyIdentityEntries = entries
                        return entries
                    }
                    /// 交出快照前先封存走查进度的尾巴,快照与之后的改动不共用任何可变存储。
                    func walkResumeState(_ pendingDirectories: [String]) -> SourceScanResumeState {
                        walk.seal()
                        return SourceScanResumeState(pendingDirectories: pendingDirectories, walkLog: walk)
                    }
                    var preferredProviderHierarchies: [String: [SourceSyncIndexedItem]] = [:]
                    var lastProgressYieldAt = Date()
                    let songIDsByServerSongID: [String: String] = carriesServerSongIdentities
                        ? (existingByID.catalog.map {
                            SubsonicSongIdentityCarryPolicy.songIDsByServerSongID(ids: $0.start.ids, paths: $0.start.paths) {
                                NavidromeCanonicalIDPolicy.canonicalID($0)
                            }
                        } ?? SubsonicSongIdentityCarryPolicy.songIDsByServerSongID(existingSongs) {
                            NavidromeCanonicalIDPolicy.canonicalID($0)
                        })
                        : [:]

                    let carriesSnapshot = existingCatalog == nil && (fileWalkCarriesSnapshot || (connector is any SongScanningConnector))
                    if existingByID.count > 0 {
                        continuation.yield(
                            ScanUpdate(
                                scannedCount: scannedCount,
                                addedCount: addedCount,
                                mutationCount: mutationCount,
                                totalCount: totalCount,
                                currentFile: "",
                                songs: carriesSnapshot ? allSongs.songs : [],
                                carriesFullSnapshot: carriesSnapshot
                            )
                        )
                    }

                    if let songConnector = connector as? any SongScanningConnector {
                        // 服务器目录的扫描不交走查快照,歌曲 ID 就地用集合记。
                        var encounteredSongIDs = walk.songIDSet()
                        let enrichmentProvider = connector as? any ServerCatalogEnrichingConnector
                        let enrichmentScanID = UUID()
                        let revision = enrichmentProvider == nil ? nil : try? await (connector as? any ResumablePagedSongCatalogConnector)?.stableSongCatalogRevision()
                        try await enrichmentProvider?.beginCatalogEnrichment(scanID: enrichmentScanID, revision: revision)
                        defer { Task { await enrichmentProvider?.endCatalogEnrichment(scanID: enrichmentScanID) } }
                        for directory in dirs {
                            try Task.checkCancellation()
                            do {
                                let stream: AsyncThrowingStream<ConnectorScannedSong, Error>
                                if let fingerprintAware = songConnector as? any ExistingSongAwareScanningConnector {
                                    if let existingCatalog {
                                        stream = try await fingerprintAware.scanSongs(from: directory, existingCatalog: existingCatalog)
                                    } else {
                                        stream = try await fingerprintAware.scanSongs(from: directory, existingSongs: existingSongs)
                                    }
                                } else {
                                    stream = try await songConnector.scanSongs(from: directory)
                                }

                                for try await streamedSong in stream {
                                    try Task.checkCancellation()
                                    let scannedSong = songIDsByServerSongID.isEmpty
                                        ? streamedSong
                                        : streamedSong.carryingSongIdentity(
                                            isExistingSongID: { existingByID.contains($0) },
                                            songIDsByServerSongID: songIDsByServerSongID
                                        )
                                    encounteredSongIDs.insert(scannedSong.song.id)
                                    if !scannedSong.providerHierarchyItems.isEmpty {
                                        let existing = preferredProviderHierarchies[
                                            scannedSong.song.id
                                        ]
                                        if existing == nil
                                            || ConnectorProviderHierarchySelectionPolicy.prefers(
                                                candidate: scannedSong.providerHierarchyItems,
                                                over: existing ?? []
                                            ) {
                                            preferredProviderHierarchies[scannedSong.song.id] =
                                                scannedSong.providerHierarchyItems
                                        }
                                    }
                                    if scannedSong.titleMetadataInspected {
                                        pendingMetadataInspectedSongIDs.insert(scannedSong.song.id)
                                    }
                                    if Date().timeIntervalSince(lastProgressYieldAt)
                                        >= Self.progressHeartbeatInterval {
                                        lastProgressYieldAt = Date()
                                        continuation.yield(
                                            ScanUpdate(
                                                scannedCount: scannedCount,
                                                addedCount: addedCount,
                                                mutationCount: mutationCount,
                                                totalCount: totalCount,
                                                currentFile: scannedSong.displayName,
                                                songs: [],
                                                carriesFullSnapshot: false
                                            )
                                        )
                                    }
                                    let existing = existingByID[scannedSong.song.id]
                                    try existingByID.checkCatalogFailure()
                                    if let existing {
                                        // Same path can either be the same file (skip) or
                                        // a remote replacement (refresh). Decide on size
                                        // first since lastModified isn't always populated.
                                        if !songContentChanged(existing: existing, incoming: scannedSong.song) {
                                            if pendingRootRepairs.contains(existing.id) {
                                                recordRow(existing, for: existing.id)
                                            } else if connector is any RefreshingMetadataSongConnector {
                                                let refreshed = refreshServerMetadata(
                                                    existing: existing,
                                                    incoming: scannedSong.song
                                                )
                                                if refreshed != existing,
                                                   let idx = allSongs.index(ofID: scannedSong.song.id) {
                                                    allSongs[idx] = refreshed
                                                    recordRow(refreshed, for: scannedSong.song.id)
                                                }
                                            }
                                            continue
                                        }
                                        // Replaced — overwrite the entry already in
                                        // allSongs so the next library flush sees the
                                        // fresh size/mtime/sidecars instead of merging
                                        // back to stale metadata.
                                        var replacement = SongUserMetadataPolicy.preservingUserEdits(
                                            from: existing,
                                            in: scannedSong.song
                                        )
                                        if connector is any RefreshingMetadataSongConnector {
                                            replacement = ServerSongCatalogMergePolicy.mergingAddedDates(
                                                existing: existing, incoming: scannedSong.song, into: replacement
                                            )
                                        }
                                        if let idx = allSongs.index(ofID: scannedSong.song.id) {
                                            allSongs[idx] = replacement
                                        }
                                        recordRow(replacement, for: scannedSong.song.id)
                                        continue
                                    }

                                    scannedCount += 1
                                    addedCount += 1
                                    allSongs.append(scannedSong.song)
                                    recordRow(scannedSong.song, for: scannedSong.song.id)

                                    // Server-side song scanners can enumerate
                                    // thousands of tracks faster than the UI can
                                    // persist a full snapshot. Coalesce progress
                                    // just like the generic file scanner below.
                                    if mutationCount.isMultiple(of: Self.progressYieldStride) {
                                        lastProgressYieldAt = Date()
                                        continuation.yield(
                                            ScanUpdate(
                                                scannedCount: scannedCount,
                                                addedCount: addedCount,
                                                mutationCount: mutationCount,
                                                totalCount: totalCount,
                                                currentFile: scannedSong.displayName,
                                                songs: [],
                                                carriesFullSnapshot: false
                                            )
                                        )
                                    }
                                }
                                successfulDirectoryCount += 1
                            } catch is CancellationError {
                                throw CancellationError()
                            } catch {
                                hadDirectoryFailure = true
                                if firstDirectoryError == nil {
                                    firstDirectoryError = error
                                }
                                plog("⚠️ Failed to scan directory \(directory): \(error)")
                                continue
                            }
                        }

                        if successfulDirectoryCount == 0, let firstDirectoryError {
                            throw firstDirectoryError
                        }

                        if !hadDirectoryFailure {
                            try existingByID.compareTerminalDeletions(encountered: encounteredSongIDs)
                            if existingCatalog != nil {
                                scannedCount = allSongs.countIDs(in: encounteredSongIDs)
                            } else {
                                allSongs.removeAll { encounteredSongIDs.contains($0.id) == false }
                                scannedCount = allSongs.count
                            }
                        }

                        if let enrichment = try await enrichmentProvider?.finishCatalogEnrichment(scanID: enrichmentScanID, progress: nil) {
                            for index in allSongs.indices where encounteredSongIDs.contains(allSongs.id(at: index)) {
                                try Task.checkCancellation()
                                let previous = allSongs[index]
                                try existingByID.checkCatalogFailure()
                                let enriched = SongUserMetadataPolicy.preservingUserEdits(
                                    from: previous, in: enrichment.applying(to: previous))
                                if enriched != previous {
                                    allSongs[index] = enriched
                                    recordRow(enriched, for: enriched.id)
                                }
                            }
                        }

                        for hierarchy in preferredProviderHierarchies.values {
                            for item in hierarchy {
                                walk.updateValue(item, forKey: item.stableKey)
                            }
                        }
                        if existingCatalog != nil {
                            walk.insertSongIDs(encounteredSongIDs)
                        }

                        walk.consolidate()
                        completedSyncIndex = walk.materializedIndex()

                        if existingCatalog != nil {
                            continuation.yield(
                                ScanUpdate(
                                    scannedCount: scannedCount, addedCount: addedCount, mutationCount: mutationCount,
                                    totalCount: totalCount, currentFile: "", songs: [], carriesFullSnapshot: false,
                                    resumeState: walkResumeState([]),
                                    fileWalkOutcome: hadDirectoryFailure ? .incomplete : .complete
                                )
                            )
                        } else {
                            continuation.yield(
                                ScanUpdate(
                                    scannedCount: scannedCount, addedCount: addedCount, mutationCount: mutationCount,
                                    totalCount: totalCount, currentFile: "", songs: allSongs.songs
                                )
                            )
                        }
                        if let firstDirectoryError {
                            continuation.finish(throwing: firstDirectoryError)
                        } else {
                            continuation.finish()
                        }
                        return
                    }

                    // Walk each remote directory once. The same authoritative
                    // sibling listing drives CUE expansion, audio discovery,
                    // covers, lyrics and MV sidecars. The explicit queue is
                    // checkpointed after every directory, so interruption does
                    // not restart enumeration at the selected root.
                    var pendingSet: Set<String> = []
                    let initialPending = usableResumeState?.pendingDirectories ?? dirs
                    var pendingDirectories = initialPending.filter {
                        pendingSet.insert($0).inserted
                    }
                    var visitedDirectories: Set<String> = []
                    var failedDirectories: [String] = []
                    // 等过 Retry-After 仍被限流时停下这一轮: 再往下列只会把剩下的目录全撞成失败。
                    var rateLimitStopError: Error?

                    continuation.yield(
                        ScanUpdate(
                            scannedCount: scannedCount,
                            addedCount: addedCount,
                            mutationCount: mutationCount,
                            totalCount: totalCount,
                            currentFile: pendingDirectories.last ?? "",
                            songs: [],
                            carriesFullSnapshot: false,
                            resumeState: walkResumeState(pendingDirectories)
                        )
                    )

                    let listingConcurrency = max(1, min(8, connector.directoryListingConcurrency))
                    let listingConnector = connector
                    try await withThrowingTaskGroup(of: DirectoryListingResult.self) { group in
                        var inFlight: Set<String> = []
                        defer { group.cancelAll() }
                        func enqueueListings(_ group: inout ThrowingTaskGroup<DirectoryListingResult, Error>) {
                            for candidate in pendingDirectories.reversed() {
                                guard inFlight.count < listingConcurrency else { break }
                                guard !visitedDirectories.contains(candidate),
                                      inFlight.insert(candidate).inserted else { continue }
                                let observed = observedChildren?.childPaths(in: candidate) ?? []
                                group.addTask {
                                    do {
                                        try Task.checkCancellation()
                                        let siblings: [RemoteFileItem]
                                        if let confirming = listingConnector as?
                                            any DestructiveDirectoryListingConfirmingConnector {
                                            siblings = try await confirming.listFiles(
                                                at: candidate, confirmingPreviouslyObservedPaths: observed
                                            )
                                        } else {
                                            siblings = try await listingConnector.listFiles(at: candidate)
                                        }
                                        return DirectoryListingResult(directory: candidate, listing: .success(siblings))
                                    } catch {
                                        return DirectoryListingResult(directory: candidate, listing: .failure(error))
                                    }
                                }
                            }
                        }
                        directoryWalk: while !pendingDirectories.isEmpty {
                            try Task.checkCancellation()
                            enqueueListings(&group)
                            guard let result = try await group.next() else { break }
                            try Task.checkCancellation()
                            let directory = result.directory
                            inFlight.remove(directory)
                            // Keep admitted listings in the checkpoint queue until their
                            // results are consumed; cancellation must not lose those paths.
                            pendingDirectories.removeAll { $0 == directory }
                            pendingSet.remove(directory)
                            guard visitedDirectories.insert(directory).inserted else { continue }

                            let inFlightResumeState = walkResumeState(
                                pendingDirectories + [directory] + failedDirectories
                            )
                            continuation.yield(
                                ScanUpdate(
                                    scannedCount: scannedCount,
                                    addedCount: addedCount,
                                    mutationCount: mutationCount,
                                    totalCount: totalCount,
                                    currentFile: directory,
                                    songs: [],
                                    carriesFullSnapshot: false,
                                    resumeState: inFlightResumeState
                                )
                            )

                            do {
                                let siblings = try result.listing.get()
                                try existingByID.prepareDirectory(directory)
                                let sidecarIndex = await directoryIndex(siblings, of: directory)
                                for directoryItem in siblings where directoryItem.isDirectory {
                                    try validateStableIdentity(
                                        for: directoryItem,
                                        observedPaths: &observedStablePaths
                                    )
                                    recordSyncItem(
                                        directoryItem,
                                        songIDs: [],
                                        seenEpoch: scanEpoch,
                                        in: &walk
                                    )
                                }
                                for child in siblings
                                    .filter({ $0.isDirectory && !Self.skipsLoopingDirectory($0.path) })
                                    .map(\.path)
                                    .sorted()
                                    .reversed()
                                where !visitedDirectories.contains(child)
                                    && !failedDirectories.contains(child)
                                    && pendingSet.insert(child).inserted {
                                    pendingDirectories.append(child)
                                }
                                // Keep directory I/O moving while CUE/STRM reads process this result.
                                // Admitted children stay pending until consumed, including on cancellation.
                                if listingConcurrency > 1 { enqueueListings(&group) }
                                let cueListing = try await loadCueTracks(from: siblings)
                                let cueTracksByAudioPath = cueListing.tracks
                                for rawItem in siblings where !rawItem.isDirectory {
                                    if Self.isArtistArtworkCandidate(rawItem.name) {
                                        try validateStableIdentity(
                                            for: rawItem,
                                            observedPaths: &observedStablePaths
                                        )
                                        recordSyncItem(
                                            rawItem,
                                            songIDs: [],
                                            seenEpoch: scanEpoch,
                                            in: &walk
                                        )
                                        continue
                                    }
                                    guard let item = Self.scannableItem(rawItem, index: sidecarIndex) else { continue }
                                    if Self.lowercasedExtension(item.name) == "iso",
                                       !cueListing.invalidDiscPaths.contains(item.path),
                                       cueTracksByAudioPath[item.path]?.isEmpty != false { continue }
                                    try Task.checkCancellation()

                                    if Date().timeIntervalSince(lastProgressYieldAt) >= Self.progressHeartbeatInterval {
                                        lastProgressYieldAt = Date()
                                        continuation.yield(
                                            ScanUpdate(
                                                scannedCount: scannedCount,
                                                addedCount: addedCount,
                                                mutationCount: mutationCount,
                                                totalCount: totalCount,
                                                currentFile: item.name,
                                                songs: [],
                                                carriesFullSnapshot: false
                                            )
                                        )
                                    }

                                    try validateStableIdentity(
                                        for: item,
                                        observedPaths: &observedStablePaths
                                    )
                                    let stableKey = item.providerID ?? "path:\(item.path.lowercased())"
                                    let identityMatch = identityMatch(
                                        for: item,
                                        stableKey: stableKey,
                                        baseline: identityBaseline,
                                        legacyEntries: legacyIdentityEntries,
                                        claimedKeys: claimedIdentityKeys
                                    )
                                    let priorEntry = identityMatch?.item
                                    if let identityKey = identityMatch?.key {
                                        claimedIdentityKeys.insert(identityKey)
                                    }
                                    if cueListing.invalidDiscPaths.contains(item.path) {
                                        let tracks = retainedDiscTracks(item, priorEntry: priorEntry) { existingByID.discTracks(atPath: $0) }
                                        let ids = tracks.map(\.id)
                                        walk.insertSongIDs(ids)
                                        recordSyncItem(item, songIDs: ids, seenEpoch: scanEpoch, pendingCueRead: cueListing.skippedQuotaCueSheet, in: &walk)
                                        for song in tracks where existingByID[song.id] != song {
                                            if let index = allSongs.index(ofID: song.id) { allSongs[index] = song }
                                            recordRow(song, for: song.id)
                                        }
                                        continue
                                    }
                                    let preferredSongID: String? = {
                                        guard priorEntry?.songIDs.count == 1,
                                              let candidate = priorEntry?.songIDs.first,
                                              existingByID[candidate] != nil else {
                                            return existingByID.songID(forOriginalPath: item.path)
                                        }
                                        return candidate
                                    }()
                                    let songID = preferredSongID ?? generatedSongID(
                                        for: item, existingPath: { existingByID.originalFilePath(forID: $0) }
                                    )

                                    if PrimuseConstants.supportedStreamDescriptorExtensions.contains(
                                        Self.lowercasedExtension(item.name)
                                    ) {
                                        walk.insertSongID(songID)
                                        if let existing = existingByID[songID],
                                           STRMRevision.wrapperMatches(
                                               songRevision: existing.revision,
                                               wrapperRevision: item.revision,
                                               wrapperSize: item.size,
                                               wrapperModifiedDate: item.modifiedDate
                                           ) {
                                            recordSyncItem(item, songIDs: [songID], seenEpoch: scanEpoch, in: &walk)
                                            if let idx = allSongs.index(ofID: songID) {
                                                var refreshed = existing
                                                refreshed.filePath = item.path
                                                refreshed.lastModified = existing.lastModified ?? item.modifiedDate
                                                applySidecarHints(from: item, to: &refreshed)
                                                refreshSuspiciousSourceTitle(in: &refreshed, from: item)
                                                allSongs[idx] = refreshed
                                                recordRow(refreshed, for: songID)
                                            }
                                            continue
                                        }
                                        guard let descriptorSong = await buildSTRMSong(from: item, songID: songID) else {
                                            // Keep an existing row when a transient read or a
                                            // temporarily malformed regenerated descriptor is
                                            // encountered. A deep scan must never turn that
                                            // read failure into an inferred deletion.
                                            if existingByID[songID] != nil {
                                                recordSyncItem(item, songIDs: [songID], seenEpoch: scanEpoch, pendingCueRead: downloadQuotaExhausted, in: &walk)
                                            } else if downloadQuotaExhausted {
                                                recordSyncItem(item, songIDs: [], seenEpoch: scanEpoch, pendingCueRead: true, in: &walk)
                                            }
                                            continue
                                        }
                                        recordSyncItem(item, songIDs: [songID], seenEpoch: scanEpoch, in: &walk)
                                        if let existing = existingByID[songID] {
                                            if songContentChanged(existing: existing, incoming: descriptorSong),
                                               let idx = allSongs.index(ofID: songID) {
                                                var replacement = descriptorSong
                                                replacement.dateAdded = existing.dateAdded
                                                replacement = SongUserMetadataPolicy.preservingUserEdits(from: existing, in: replacement)
                                                allSongs[idx] = replacement
                                                recordRow(replacement, for: songID)
                                            } else if let idx = allSongs.index(ofID: songID) {
                                                var refreshed = existing
                                                refreshed.filePath = descriptorSong.filePath
                                                refreshed.lastModified = existing.lastModified ?? descriptorSong.lastModified
                                                applySidecarHints(from: item, to: &refreshed)
                                                allSongs[idx] = refreshed
                                                recordRow(refreshed, for: songID)
                                            }
                                        } else {
                                            allSongs.append(descriptorSong)
                                            recordRow(descriptorSong, for: songID)
                                            scannedCount += 1
                                            addedCount += 1
                                        }
                                        continue
                                    }

                                    if let descriptors = cueTracksByAudioPath[item.path], !descriptors.isEmpty {
                                        let cueImage = SidecarHintResolver.cueImageItem(item, index: sidecarIndex)
                                        var cueSongs = buildCueSongs(
                                            from: cueImage, descriptors: descriptors, sidecarIndex: sidecarIndex, cueImageCount: cueTracksByAudioPath.count
                                        )
                                        if let priorEntry {
                                            reuseCueSongIdentities(in: &cueSongs, priorSongIDs: priorEntry.songIDs, existingSong: { existingByID[$0] })
                                        }
                                        recordSyncItem(cueImage, songIDs: cueSongs.map(\.id), seenEpoch: scanEpoch, in: &walk)
                                        for cueSong in cueSongs {
                                            walk.insertSongID(cueSong.id)
                                            if let existing = existingByID[cueSong.id] {
                                                if let index = allSongs.index(ofID: cueSong.id) {
                                                    let carried = carriedOverCueTrack(existing: existing, rebuilt: cueSong, cueImage: cueImage)
                                                    allSongs[index] = carried
                                                    recordRow(carried, for: cueSong.id)
                                                }
                                                continue
                                            }
                                            allSongs.append(cueSong)
                                            recordRow(cueSong, for: cueSong.id)
                                            scannedCount += 1
                                            addedCount += 1
                                        }
                                        continue
                                    }
                                    if cueListing.skippedQuotaCueSheet {
                                        let retained = retainedCueTracks(item, directory: directory, priorEntry: priorEntry, existing: existingByID)
                                        if !retained.isEmpty {
                                            let cueImage = SidecarHintResolver.cueImageItem(item, index: sidecarIndex)
                                            let ids = retained.map(\.id)
                                            walk.insertSongIDs(ids)
                                            recordSyncItem(cueImage, songIDs: ids, seenEpoch: scanEpoch, pendingCueRead: true, in: &walk)
                                            for song in retained where existingByID[song.id] != song {
                                                if let idx = allSongs.index(ofID: song.id) { allSongs[idx] = song }
                                                recordRow(song, for: song.id)
                                            }
                                            continue
                                        }
                                    }

                                    walk.insertSongID(songID)
                                    recordSyncItem(item, songIDs: [songID], seenEpoch: scanEpoch, pendingCueRead: cueListing.skippedQuotaCueSheet, in: &walk)

                                    if let existing = existingByID[songID] {
                                        // Same path can either be unchanged (skip) or a
                                        // remote replacement (emit fresh bare song so
                                        // backfill re-runs against new bytes). Compare
                                        // size, mtime, AND provider revision — Baidu /
                                        // Aliyun / Dropbox listFiles return nil mtime
                                        // and a same-size overwrite would slip past the
                                        // first two checks.
                                        if !Self.fileIdentityChanged(existing: existing, item: item) {
                                            if let idx = allSongs.index(ofID: songID) {
                                                var refreshed = existing
                                                refreshed.filePath = item.path
                                                if item.size > 0 { refreshed.fileSize = item.size }
                                                // Keep persisted precision so a cold rescan does not republish every unchanged row.
                                                refreshed.lastModified = existing.lastModified ?? item.modifiedDate
                                                refreshed.revision = item.revision ?? existing.revision
                                                applySidecarHints(from: item, to: &refreshed)
                                                refreshSuspiciousSourceTitle(in: &refreshed, from: item)
                                                if let repairedDuration = AudioDurationPolicy.repairedStoredDTSDuration(
                                                    stored: refreshed.duration,
                                                    fileSize: refreshed.fileSize,
                                                    bitRateKbps: refreshed.bitRate,
                                                    fileExtension: autoreleasepool { (refreshed.filePath as NSString).pathExtension },
                                                    format: refreshed.fileFormat
                                                ) {
                                                    refreshed.duration = repairedDuration
                                                }
                                                if let adopted = adoptingPeerSeed(intoUnreadRow: refreshed) {
                                                    refreshed = adopted
                                                }
                                                // 没变的行不换掉:改字段时 Song 的存储已经写时复制了一份,
                                                // 换进去就和资料库里那份各占一份,整库重扫时多出一整份歌曲。
                                                if allSongs[idx] != refreshed {
                                                    allSongs[idx] = refreshed
                                                }
                                                recordRow(refreshed, for: songID)
                                            }
                                            continue
                                        }
                                        let refreshed = buildBareSong(from: item, songID: songID)
                                        if let idx = allSongs.index(ofID: songID) {
                                            var replacement = refreshed
                                            replacement.dateAdded = existing.dateAdded
                                            replacement = SongUserMetadataPolicy.preservingUserEdits(
                                                from: existing,
                                                in: replacement
                                            )
                                            allSongs[idx] = replacement
                                            recordRow(replacement, for: songID)
                                        }
                                        continue
                                    }

                                    let bareSong = buildBareSong(from: item, songID: songID)
                                    let newSong = adoptingPeerSeed(onto: bareSong) ?? bareSong
                                    allSongs.append(newSong)
                                    recordRow(newSong, for: songID)
                                    scannedCount += 1
                                    addedCount += 1

                                    // Yield progress every 20 items — yielding on every
                                    // file made the SwiftUI publisher chain the bottleneck
                                    // when scanning fast cloud listings.
                                    //
                                    // 不带累积数组: 这一条的 resume 状态把正在走的目录
                                    // 原样排回队列, checkpoint 要的本来就是上一个走完的
                                    // 目录那份快照。附上整份 allSongs 只会让下一次
                                    // append 触发整份写时复制。
                                    if addedCount % Self.progressYieldStride == 0 {
                                        continuation.yield(
                                            ScanUpdate(
                                                scannedCount: scannedCount,
                                                addedCount: addedCount,
                                                mutationCount: mutationCount,
                                                totalCount: totalCount,
                                                currentFile: item.name,
                                                songs: [],
                                                carriesFullSnapshot: false,
                                                resumeState: inFlightResumeState
                                            )
                                        )
                                        await Task.yield()
                                    }
                                }

                                successfulDirectoryCount += 1

                                continuation.yield(
                                    ScanUpdate(
                                        scannedCount: scannedCount,
                                        addedCount: addedCount,
                                        mutationCount: mutationCount,
                                        totalCount: totalCount,
                                        currentFile: "",
                                        songs: [],
                                        carriesFullSnapshot: false,
                                        resumeState: walkResumeState(pendingDirectories + failedDirectories)
                                    )
                                )
                            } catch is CancellationError {
                                throw CancellationError()
                            } catch {
                                let skipsUnreadable = ScanUnreadableDirectoryPolicy.skips(
                                    isUnreadable: error is RemoteLocationUnreadableError, isSelectedRoot: selectedRoots.contains(directory))
                                let disposition = skipsUnreadable ? ScanDirectoryFailureDisposition.discardMissingChild : ScanDirectoryFailurePolicy.disposition(
                                    isMissingPath: Self.isMissingPathError(error),
                                    isSelectedRoot: selectedRoots.contains(directory)
                                )
                                switch disposition {
                                case .failMissingRoot:
                                    // Do not write the missing root back into the
                                    // resume queue. ScanService clears the stale
                                    // checkpoint and keeps the existing library
                                    // snapshot until the user selects a new root.
                                    plog("⚠️ Selected scan root no longer exists: \(directory)")
                                    throw error
                                case .discardMissingChild:
                                    // A child captured by an older checkpoint may
                                    // have been moved or deleted. Dropping it lets
                                    // the rest of the tree finish and prevents an
                                    // endless Continue Scan loop on the same path.
                                    // Preserve its previously-committed subtree in
                                    // this scan result: absence of a listing is not
                                    // authoritative enough to delete user library
                                    // rows. A later parent listing/change feed can
                                    // reconcile a real move or deletion safely.
                                    let preserved = Self.indexedSubtree(
                                        rootedAt: directory,
                                        in: identityBaseline
                                    )
                                    for (key, entry) in preserved {
                                        walk.updateValue(entry, forKey: key)
                                        walk.insertSongIDs(entry.songIDs)
                                    }
                                    // Source edits and older libraries can leave
                                    // the identity index empty or incomplete.
                                    // Those rows still need the same protection.
                                    let preservedIDs = existingByID.songIDs(under: directory) {
                                        Self.immediateChildPath(descendant: $0, of: directory) != nil
                                    }
                                    for id in preservedIDs { walk.insertSongID(id) }
                                    // 读不了的文件夹跳过、记下数：它下面已经在曲库里的照旧留着，这一轮接着往下扫，能扫完。
                                    if skipsUnreadable { skippedUnreadableDirectoryCount += 1 }
                                    plog(skipsUnreadable ? "↷ Skipped unreadable directory [\(RemoteLocationFingerprint.describe(directory))]"
                                         : "↷ Dropped stale child directory from scan checkpoint: \(directory)")
                                    continuation.yield(
                                        ScanUpdate(
                                            scannedCount: scannedCount,
                                            addedCount: addedCount,
                                            mutationCount: mutationCount,
                                            totalCount: totalCount,
                                            currentFile: "",
                                            songs: [],
                                            carriesFullSnapshot: false,
                                            resumeState: walkResumeState(pendingDirectories + failedDirectories)
                                        )
                                    )
                                    continue
                                case .retainForResume:
                                    break
                                }
                                hadDirectoryFailure = true
                                if firstDirectoryError == nil {
                                    firstDirectoryError = error
                                }
                                if !failedDirectories.contains(directory) {
                                    failedDirectories.append(directory)
                                }
                                plog("⚠️ Failed to scan directory \(directory): \(error)")
                                continuation.yield(
                                    ScanUpdate(
                                        scannedCount: scannedCount,
                                        addedCount: addedCount,
                                        mutationCount: mutationCount,
                                        totalCount: totalCount,
                                        currentFile: directory,
                                        songs: [],
                                        carriesFullSnapshot: false,
                                        resumeState: walkResumeState(pendingDirectories + failedDirectories)
                                    )
                                )
                                let sharedCooldown = (error as? HTTPResponseFailure).map {
                                    $0.isRateLimited || $0.statusCode == 429 ||
                                        ($0.retryAfter.map { $0.isFinite && $0 >= 0 } ?? false)
                                } ?? false
                                if (error as? RemoteDirectoryHTTPStatusError)?.isRateLimited == true || sharedCooldown {
                                    rateLimitStopError = error
                                    plog("⏸ Directory listings remain rate limited; stopping with \(pendingDirectories.count + failedDirectories.count) directories left for Continue Scan")
                                    break directoryWalk
                                }
                            }
                        }

                    }

                    if successfulDirectoryCount == 0, let stopError = rateLimitStopError ?? firstDirectoryError {
                        throw stopError
                    }

                    if connector is any StableProviderSongIdentityConnector {
                        let unresolvedLegacy = legacyIdentityEntries().filter { key, entry in
                            !claimedIdentityKeys.contains(key)
                                && !entry.songIDs.isEmpty
                        }
                        if !unresolvedLegacy.isEmpty {
                            for (key, entry) in unresolvedLegacy {
                                let observations = (identityMissingStableKeys[key] ?? 0) + 1
                                guard observations < BaiduSnapshotDiffPolicy
                                    .deletionConfirmationCount else { continue }
                                walk.updateValue(entry, forKey: key)
                                walk.insertSongIDs(entry.songIDs)
                                completedMissingStableKeys[key] = observations
                            }
                            if !completedMissingStableKeys.isEmpty {
                                completedReconciliation = SourceSyncReconciliation(
                                    kind: .baiduIdentityAndDeletionConfirmation,
                                    unresolvedStableKeys: Array(completedMissingStableKeys.keys),
                                    detectedAt: Date()
                                )
                            }
                        }
                    }

                    if !hadDirectoryFailure {
                        let encounteredSongIDs = walk.songIDSet()
                        try existingByID.compareTerminalDeletions(encountered: encounteredSongIDs)
                        // 旧根目录修正过、这一轮遇到了却没有别的改动可记的行(读不出的 STRM、原样留下的
                        // 光盘分轨、缺失子目录下保住的行):原来只随终态快照入库,现在补记成改过的行。
                        for songID in pendingRootRepairs.sorted() where encounteredSongIDs.contains(songID) {
                            if let repaired = existingByID[songID] { pendingChangedSongs.append(repaired) }
                        }
                        pendingRootRepairs.removeAll()
                        if carriesSnapshot {
                            allSongs.removeAll { encounteredSongIDs.contains($0.id) == false }
                            scannedCount = allSongs.count
                        } else {
                            // 不交快照时只按 id 数一遍留下的行,不为了一个数拼出整份歌曲表(目录作答时也不取整首歌)。
                            scannedCount = allSongs.countIDs(in: encounteredSongIDs)
                        }
                    }

                    // 并成一段:终态的走查进度与提交用的索引共用这一份存储,不再另拷。
                    walk.consolidate()
                    completedSyncIndex = walk.materializedIndex()

                    // 终态:走完了没有,遇到的歌的 id 在走查进度里,改过的行已经记在
                    // `pendingChangedSongs`。completeScan 按这些提交和剪枝;整份快照只在要对照时才带。
                    continuation.yield(
                        ScanUpdate(
                            scannedCount: scannedCount,
                            addedCount: addedCount,
                            mutationCount: mutationCount,
                            totalCount: totalCount,
                            currentFile: "",
                            songs: carriesSnapshot ? allSongs.songs : [],
                            carriesFullSnapshot: carriesSnapshot,
                            resumeState: walkResumeState(pendingDirectories + failedDirectories),
                            fileWalkOutcome: hadDirectoryFailure ? .incomplete : .complete
                        )
                    )
                    if let stopError = rateLimitStopError ?? firstDirectoryError {
                        continuation.finish(throwing: stopError)
                    } else {
                        continuation.finish()
                    }
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { @Sendable _ in
                task.cancel()
            }
        }
    }

    // NSString 的路径方法每调一次都往当前的自动释放池里放一个对象。走查跑在并发线程上,
    // 那里的池子要到整次扫描结束才清:每个文件十来个,45 万首就攒下四五百万个、几百 MB。
    // 逐个文件要调的几处都包在小池子里,用完就清。
    private nonisolated static func lowercasedExtension(_ name: String) -> String {
        autoreleasepool { (name as NSString).pathExtension.lowercased() }
    }

    private nonisolated static func isArtistArtworkCandidate(_ name: String) -> Bool {
        autoreleasepool { SourceArtistArtworkCatalog.isSupportedCandidateFileName(name) }
    }

    private nonisolated static func scannableItem(
        _ item: RemoteFileItem,
        index: SidecarHintResolver.DirectoryIndex
    ) -> RemoteFileItem? {
        autoreleasepool { SidecarHintResolver.scannableItem(item, index: index) }
    }

    /// `rootPath` 这个目录本身与它之下的所有条目。先只沿目录条目一层层找出子树里的
    /// 目录路径,再扫一遍收下父目录落在其中的条目——与反复整份扫描直到不再变化的结果相同。
    private nonisolated static func indexedSubtree<Index: SourceSyncIndexReading>(
        rootedAt rootPath: String,
        in index: Index
    ) -> [String: SourceSyncIndexedItem] {
        var knownPaths: Set<String> = [rootPath]
        var directories: [SourceSyncIndexedItem] = []
        index.forEachDirectoryItem { directories.append($0) }
        var madeProgress = true
        while madeProgress {
            madeProgress = false
            for entry in directories where !knownPaths.contains(entry.path) {
                guard entry.path == rootPath
                        || entry.parentPath.map(knownPaths.contains) == true else { continue }
                knownPaths.insert(entry.path)
                madeProgress = true
            }
        }
        var result: [String: SourceSyncIndexedItem] = [:]
        for (key, entry) in index
        where entry.path == rootPath || entry.parentPath.map(knownPaths.contains) == true {
            result[key] = entry
        }
        return result
    }

    private struct CueTrackDescriptor: Sendable {
        let cuePath: String
        /// Listed name of the sheet; `cuePath` is an opaque ID on some providers.
        let cueName: String
        let albumTitle: String?
        let albumPerformer: String?
        let genre: String?
        let year: Int?
        let format: AudioFormat
        let track: CueTrack
    }

    private func retainedDiscTracks(
        _ item: RemoteFileItem, priorEntry: SourceSyncIndexedItem?, tracksAtPath: (String) -> [Song]?
    ) -> [Song] {
        let oldPath = priorEntry?.path ?? item.path
        guard oldPath != item.path, let movedTracks = tracksAtPath(oldPath) else { return tracksAtPath(item.path) ?? [] }
        return movedTracks.map { track in
            var moved = track
            moved.filePath = item.path
            if moved.cueSheetPath == oldPath { moved.cueSheetPath = item.path }
            return moved
        }
    }

    private func retainedCueTracks(
        _ item: RemoteFileItem, directory: String, priorEntry: SourceSyncIndexedItem?, existing: ScanExistingSongs
    ) -> [Song] {
        let oldPath = priorEntry?.path ?? item.path
        let candidateIDs = (priorEntry?.songIDs).flatMap { $0.isEmpty ? nil : $0 }
            ?? existing.songIDs(under: directory) { $0 == oldPath || $0 == item.path }
        return candidateIDs.compactMap { existing[$0] }.filter { $0.isCueTrack && !$0.isDiscImageTrack }.map { track in
            var retained = track
            retained.filePath = item.path
            if item.size > 0 { retained.fileSize = item.size }
            retained.lastModified = track.lastModified ?? item.modifiedDate
            retained.revision = item.revision ?? track.revision
            return retained
        }
    }

    private nonisolated static func isDownloadQuotaError(_ error: Error) -> Bool {
        if case CloudDriveError.downloadQuotaExceeded = error { return true }
        return false
    }

    private func fetchScanRange(path: String, offset: Int64, length: Int64) async throws -> Data {
        if downloadQuotaExhausted {
            throw CloudDriveError.downloadQuotaExceeded(service: "", detail: "")
        }
        do {
            return try await connector.fetchMetadataRange(path: path, offset: offset, length: length)
        } catch {
            if Self.isDownloadQuotaError(error) {
                downloadQuotaExhausted = true
                plog("⏸ Scan skipped remote file reads after download quota exhausted for source \(sourceID.prefix(8))")
            }
            throw error
        }
    }

    private struct CueListing {
        var tracks: [String: [CueTrackDescriptor]] = [:]
        var invalidDiscPaths: Set<String> = []
        var skippedQuotaCueSheet = false
    }

    private func loadCueTracks(from siblings: [RemoteFileItem]) async throws -> CueListing {
        var result = CueListing()
        let regularSiblings = siblings.filter { !$0.isDirectory }
        let siblingNames = regularSiblings.map(\.name)
        var externalSheets: [ISOAlbumMetadataPolicy.Sidecar] = []
        let ordered = regularSiblings.filter {
            PrimuseConstants.supportedVirtualTrackExtensions.contains(Self.lowercasedExtension($0.name))
        }.sorted {
            Self.lowercasedExtension($0.name) < Self.lowercasedExtension($1.name)
        }
        for cueItem in ordered {
            let cue: CueSheet
            if Self.lowercasedExtension(cueItem.name) == "iso" {
                do {
                    guard let parsed = try await ISOAudioReader.sheet(fileName: cueItem.name, size: cueItem.size, read: { [self] offset, length in
                        try await self.fetchScanRange(path: cueItem.path, offset: offset, length: length)
                    }) else { continue }
                    let tagged = try await SACDMetadataXML.loading(
                        into: parsed, imageFileName: cueItem.name,
                        files: regularSiblings.map { .init(name: $0.name, path: $0.path, size: $0.size) }
                    ) { [self] file, offset, length in
                        try await self.fetchScanRange(path: file.path, offset: offset, length: length)
                    }
                    cue = ISOAlbumMetadataPolicy.merging(tagged, imageFileName: cueItem.name, sidecars: externalSheets)
                } catch where ISOAudioReader.isDiscFormatError(error) {
                    result.invalidDiscPaths.insert(cueItem.path)
                    plog("Skipping ISO track scan for \(cueItem.path): \(error)")
                    continue
                } catch where Self.isDownloadQuotaError(error) {
                    result.invalidDiscPaths.insert(cueItem.path)
                    result.skippedQuotaCueSheet = true
                    continue
                }
            } else {
                let data: Data
                do {
                    data = try await cueSheetData(for: cueItem)
                } catch where Self.isDownloadQuotaError(error) {
                    result.skippedQuotaCueSheet = true
                    continue
                }
                guard let parsed = CueSheetParser.parse(data: data) else {
                    plog("⚠️ CUE: unable to parse '\(cueItem.name)'")
                    continue
                }
                cue = parsed
                externalSheets.append(.init(name: cueItem.name, sheet: parsed))
            }
            for cueFile in cue.filesForScanning(sheetFileName: cueItem.name) {
                guard let match = cue.resolveAudioFileName(
                    for: cueFile, sheetFileName: cueItem.name, siblingFileNames: siblingNames
                ), let audioItem = regularSiblings.first(where: {
                    $0.name.caseInsensitiveCompare(match.fileName) == .orderedSame
                }), var format = AudioFormat.from(
                    fileExtension: Self.lowercasedExtension(audioItem.name)
                ) else {
                    plog("⚠️ CUE: '\(cueItem.name)' references missing file '\(cueFile.name)'")
                    continue
                }
                if match.usedFallback {
                    plog("💿 CUE: '\(cueItem.name)' matched '\(audioItem.name)' (declared '\(cueFile.name)')")
                }
                if Self.lowercasedExtension(audioItem.name) == "wav", await wavContainsDTS(audioItem) {
                    format = .dts
                }
                for track in cueFile.tracks where track.type == "AUDIO" && track.startTime != nil {
                    let identity = CueTrackIdentity(sheet: cue, track: track)
                    result.tracks[audioItem.path, default: []].append(CueTrackDescriptor(
                        cuePath: cueItem.path, cueName: cueItem.name,
                        albumTitle: identity.albumTitle, albumPerformer: identity.albumArtist,
                        genre: identity.genre, year: identity.year,
                        format: track.isoAudioTrack?.format ?? format, track: track
                    ))
                }
            }
        }
        return result
    }

    private func cueSheetData(for item: RemoteFileItem) async throws -> Data {
        let version = CueSheetScanCache.FileVersion(size: item.size, modifiedDate: item.modifiedDate, revision: item.revision)
        if let cached = await cueSheetCache.sheet(path: item.path, version: version) { return cached }
        let requestedLength = min(max(item.size, 64 * 1024), Int64(CueSheetScanCache.maximumSheetBytes))
        let data = try await fetchScanRange(path: item.path, offset: 0, length: requestedLength)
        await cueSheetCache.storeSheet(data, path: item.path, version: version, requestedLength: requestedLength)
        return data
    }

    private func wavContainsDTS(_ item: RemoteFileItem) async -> Bool {
        let version = CueSheetScanCache.FileVersion(size: item.size, modifiedDate: item.modifiedDate, revision: item.revision)
        if let cached = await cueSheetCache.wavIsDTS(path: item.path, version: version) { return cached }
        let requestedLength: Int64 = 256 * 1024
        guard let prefix = try? await fetchScanRange(path: item.path, offset: 0, length: requestedLength) else { return false }
        let isDTS = FFmpegAudioDecoder.dataContainsDTSSync(prefix)
        await cueSheetCache.storeWAVIsDTS(isDTS, path: item.path, version: version, prefixByteCount: prefix.count, requestedLength: requestedLength)
        return isDTS
    }

    private func buildCueSongs(
        from item: RemoteFileItem,
        descriptors: [CueTrackDescriptor],
        sidecarIndex: SidecarHintResolver.DirectoryIndex,
        cueImageCount: Int
    ) -> [Song] {
        // 每一轨先认自己的分轨歌词,整轨同名的那份(提示里带的)只在没有时兜底。
        let audioBasename = (item.name as NSString).deletingPathExtension
        var trackLyricsBySheet: [String: [Int: RemoteFileItem]] = [:]
        for (cuePath, sheetDescriptors) in Dictionary(grouping: descriptors, by: \.cuePath) {
            trackLyricsBySheet[cuePath] = sidecarIndex.cueTrackLyrics(
                tracks: sheetDescriptors.map { descriptor in
                    CueTrackLyricsSidecarPolicy.Track(
                        number: descriptor.track.number,
                        title: descriptor.track.title,
                        performer: descriptor.track.performer ?? descriptor.albumPerformer
                    )
                },
                audioBasename: audioBasename,
                cueBasename: (sheetDescriptors[0].cueName as NSString).deletingPathExtension,
                cueImageCount: cueImageCount
            )
        }
        return descriptors.compactMap { descriptor in
            guard let start = descriptor.track.startTime else { return nil }
            let inferredContainerDuration = descriptor.format == .dts
                ? AudioDurationPolicy.provisionalStandaloneDTSDuration(
                    fileSize: item.size,
                    fileExtension: (item.name as NSString).pathExtension
                )
                : nil
            let end = descriptor.track.endTime
                ?? inferredContainerDuration.flatMap { $0 > start ? $0 : nil }
            let artist = descriptor.track.performer ?? descriptor.albumPerformer
            let albumArtist = AlbumGroupingPolicy.resolvedAlbumArtistName(
                albumArtistName: descriptor.albumPerformer,
                trackArtistName: artist
            )
            let artistID = artist.map { hash($0.lowercased()) }
            let albumID: String? = if let albumArtist, let album = descriptor.albumTitle {
                hash("\(albumArtist.lowercased()):\(album.lowercased())")
            } else {
                nil
            }
            let fallbackTitle = String(
                format: String(localized: "cue_track_title_format"),
                descriptor.track.number
            )
            let itemIdentity = SourceSongIdentityMaterialPolicy.itemIdentity(
                path: item.path,
                providerID: item.providerID,
                usesStableProviderIdentity: connector
                    is any StableProviderSongIdentityConnector
            )
            let songID = hash(
                "\(sourceID):\(itemIdentity)#cue:\(descriptor.cuePath)#track:\(descriptor.track.identityKey)"
            )
            var song = Song(
                id: songID,
                title: descriptor.track.title ?? fallbackTitle,
                albumID: albumID,
                artistID: artistID,
                albumTitle: descriptor.track.isoAudioTrack?.albumTitle ?? descriptor.albumTitle,
                artistName: artist,
                albumArtistName: albumArtist,
                trackNumber: descriptor.track.number,
                duration: end.map { max(0, $0 - start) } ?? 0,
                fileFormat: descriptor.format,
                filePath: item.path,
                sourceID: sourceID,
                fileSize: item.size,
                sampleRate: descriptor.track.isoAudioTrack?.sampleRate ?? (descriptor.format == .sacdISO ? 2_822_400 : nil),
                bitDepth: descriptor.track.isoAudioTrack?.bitDepth ?? (descriptor.format == .sacdISO ? 1 : nil),
                genre: descriptor.genre,
                year: descriptor.year,
                lastModified: item.modifiedDate,
                coverArtFileName: item.sidecarHints?.coverPath,
                lyricsFileName: trackLyricsBySheet[descriptor.cuePath]?[descriptor.track.number]?.path
                    ?? item.sidecarHints?.lyricsPath,
                mvPath: item.sidecarHints?.mvPath,
                cueSheetPath: descriptor.cuePath,
                cueStartTime: start,
                cueEndTime: end,
                sacdTrackNumber: descriptor.format == .sacdISO ? descriptor.track.number : nil,
                isoAudioTrack: descriptor.track.isoAudioTrack,
                revision: item.revision
            )
            song.applySACDMetadata(from: descriptor.track)
            song.applyReplayGain(from: descriptor.track)
            return song
        }
    }

    private func reuseCueSongIdentities(
        in incoming: inout [Song],
        priorSongIDs: [String],
        existingSong: (String) -> Song?
    ) {
        let priorSongs = priorSongIDs.compactMap(existingSong)
        func trackKey(_ song: Song) -> String? {
            song.isoAudioTrack?.key ?? (song.sacdTrackNumber ?? song.trackNumber).map(String.init)
        }
        let grouped = Dictionary(grouping: priorSongs, by: trackKey)
        for index in incoming.indices {
            guard let key = trackKey(incoming[index]),
                  let matches = grouped[key],
                  matches.count == 1,
                  let existing = matches.first else { continue }
            incoming[index].id = existing.id
            incoming[index].dateAdded = existing.dateAdded
        }
    }

    /// A CUE track already in the library, met again in a listing of its
    /// image. While the image and the track's cue entry are unchanged the row
    /// keeps what was read into it and only follows the image's path,
    /// identity and sidecars; otherwise the rebuilt track replaces it.
    private func carriedOverCueTrack(existing: Song, rebuilt cueSong: Song, cueImage: RemoteFileItem) -> Song {
        if songContentChanged(existing: existing, incoming: cueSong) {
            var replacement = cueSong
            replacement.dateAdded = existing.dateAdded
            return SongUserMetadataPolicy.preservingUserEdits(from: existing, in: replacement)
        }
        var refreshed = ISOAlbumMetadataPolicy.refreshingIdentity(of: existing, from: cueSong)
        refreshed.filePath = cueSong.filePath
        refreshed.fileSize = cueSong.fileSize
        refreshed.lastModified = existing.lastModified ?? cueSong.lastModified
        refreshed.revision = cueSong.revision ?? existing.revision
        applySidecarHints(from: cueImage, to: &refreshed)
        // 整轨的提示只带整张专辑的同名歌词;每一轨按自己挑出的分轨歌词对账。
        refreshed.lyricsFileName = SourceSidecarReferencePolicy.reconciledReference(
            existing: existing.lyricsFileName,
            incoming: cueSong.lyricsFileName,
            currentParentPath: cueImage.parentPath ?? (cueImage.path as NSString).deletingLastPathComponent,
            authoritative: cueImage.sidecarHints?.isAuthoritative == true
        )
        refreshed.cueSheetPath = cueSong.cueSheetPath
        refreshed.cueStartTime = cueSong.cueStartTime
        refreshed.cueEndTime = cueSong.cueEndTime
        refreshed.sacdTrackNumber = cueSong.sacdTrackNumber
        refreshed.isoAudioTrack = cueSong.isoAudioTrack
        // 行的版本只跟整轨文件走,.cue 后来写进的增益、能读 CUE 增益之前扫进来的行都靠这里补上。
        refreshed.adoptCueSheetReplayGain(from: cueSong)
        return refreshed
    }

    /// Whether the file at a stored row's path was replaced: its size,
    /// modification time or provider revision differ. Newly available identity
    /// fields are adopted by the unchanged-row path without discarding tags.
    private static func fileIdentityChanged(existing: Song, item: RemoteFileItem) -> Bool {
        let sizeChanged = item.size > 0 && existing.fileSize > 0 && item.size != existing.fileSize
        let mtimeChanged = ServerSongCatalogMergePolicy.modificationTimeChanged(
            existing: existing.lastModified, incoming: item.modifiedDate
        )
        let revisionChanged: Bool = {
            guard let a = item.revision, let b = existing.revision else { return false }
            return a != b
        }()
        return sizeChanged || mtimeChanged || revisionChanged
    }

    private func songContentChanged(existing: Song, incoming: Song) -> Bool {
        let sizeChanged = incoming.fileSize > 0
            && existing.fileSize > 0
            && incoming.fileSize != existing.fileSize
        let mtimeChanged = ServerSongCatalogMergePolicy.modificationTimeChanged(
            existing: existing.lastModified, incoming: incoming.lastModified
        )
        let revisionChanged: Bool = {
            guard let a = incoming.revision, let b = existing.revision else { return false }
            return a != b
        }()
        // First-time fingerprint/mtime backfill — not a content change,
        // but still needs to flow through addSongs so the merge path
        // refreshes existing.revision / existing.lastModified. Without
        // this, a connector that newly surfaces revision would see its
        // updates dropped at the scanner boundary and never reach the
        // library, leaving same-size overwrite detection permanently
        // blind on existing rows.
        let revisionAdded = incoming.revision != nil && existing.revision == nil
        let mtimeAdded = incoming.lastModified != nil && existing.lastModified == nil
        let cueChanged = existing.cueSheetPath != incoming.cueSheetPath
            || existing.cueStartTime != incoming.cueStartTime
            || existing.cueEndTime != incoming.cueEndTime
            || existing.title != incoming.title
            || existing.artistName != incoming.artistName
            || existing.albumArtistName != incoming.albumArtistName
            || existing.albumTitle != incoming.albumTitle
            || existing.trackNumber != incoming.trackNumber
            // 扫描按扩展名猜格式, 回填按文件签名修正格式 —— 两者对同一份字节
            // 给出不同答案是常态。见 AudioFormat.describeSameBytes。
            || !AudioFormat.describeSameBytes(existing.fileFormat, incoming.fileFormat)
        return sizeChanged || mtimeChanged || revisionChanged || revisionAdded || mtimeAdded
            || cueChanged
    }

    private func refreshServerMetadata(existing: Song, incoming: Song) -> Song {
        if existing.userMetadataEditedAt != nil {
            var refreshed = SongUserMetadataPolicy.preservingUserEdits(
                from: existing,
                in: incoming
            )
            refreshed.contentMetadata = SongContentMetadata.merging(previous: existing.contentMetadata, incoming: incoming.contentMetadata)
            if refreshed.duration <= 0 { refreshed.duration = incoming.duration }
            if refreshed.fileSize <= 0 { refreshed.fileSize = incoming.fileSize }
            if refreshed.bitRate == nil { refreshed.bitRate = incoming.bitRate }
            if refreshed.sampleRate == nil { refreshed.sampleRate = incoming.sampleRate }
            if refreshed.bitDepth == nil { refreshed.bitDepth = incoming.bitDepth }
            if refreshed.audioCodec == nil { refreshed.audioCodec = existing.audioCodec }
            return ServerSongCatalogMergePolicy.mergingAddedDates(
                existing: existing, incoming: incoming, into: refreshed
            )
        }

        var refreshed = existing
        refreshed.serverCatalogAlbum = incoming.serverCatalogAlbum ?? existing.serverCatalogAlbum
        refreshed.serverFilePath = incoming.serverFilePath
        refreshed.contentMetadata = SongContentMetadata.merging(previous: existing.contentMetadata, incoming: incoming.contentMetadata)
        // The server owns the location: a carried row keeps its song ID while
        // the id in its path follows the server.
        if !incoming.filePath.isEmpty { refreshed.filePath = incoming.filePath }

        if existing.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || MediaMetadataTextRepair.isSuspicious(existing.title) {
            refreshed.title = incoming.title
        }
        if (existing.artistName?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false
            || MediaMetadataTextRepair.isSuspicious(existing.artistName)),
           existing.artistName != incoming.artistName
            || existing.sourceArtistNames != incoming.sourceArtistNames {
            refreshed.artistName = incoming.artistName
            refreshed.sourceArtistNames = incoming.sourceArtistNames
            refreshed.artistID = incoming.artistID
        }
        if (existing.albumTitle?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false
            || MediaMetadataTextRepair.isSuspicious(existing.albumTitle)),
           existing.albumTitle != incoming.albumTitle {
            refreshed.albumTitle = incoming.albumTitle
            refreshed.albumID = incoming.albumID
        }
        // 一个只是回退成曲目艺术家的旧值不是服务端给过的答案, 必须让这次
        // 列表里真正的专辑艺术家覆盖它 —— 否则同一张专辑会一直按各自的曲目
        // 艺术家散成多张同名专辑。
        if (existing.albumArtistName?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false
            || MediaMetadataTextRepair.isSuspicious(existing.albumArtistName)
            || AlbumGroupingPolicy.isTrackArtistFallback(
                albumArtistName: existing.albumArtistName,
                trackArtistName: existing.artistName
            )),
           existing.albumArtistName != incoming.albumArtistName {
            refreshed.albumArtistName = incoming.albumArtistName
            refreshed.sourceAlbumArtistNames = incoming.sourceAlbumArtistNames
            refreshed.albumID = incoming.albumID
        } else if existing.albumArtistName == incoming.albumArtistName,
                  existing.sourceAlbumArtistNames != incoming.sourceAlbumArtistNames {
            refreshed.sourceAlbumArtistNames = incoming.sourceAlbumArtistNames
        }
        if existing.genre?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false
            || MediaMetadataTextRepair.isSuspicious(existing.genre) {
            refreshed.genre = incoming.genre
        }

        if refreshed.trackNumber == nil { refreshed.trackNumber = incoming.trackNumber }
        if refreshed.discNumber == nil { refreshed.discNumber = incoming.discNumber }
        if refreshed.year == nil { refreshed.year = incoming.year }
        if refreshed.duration <= 0 { refreshed.duration = incoming.duration }
        if refreshed.fileSize <= 0 { refreshed.fileSize = incoming.fileSize }
        if refreshed.bitRate == nil { refreshed.bitRate = incoming.bitRate }
        if refreshed.sampleRate == nil { refreshed.sampleRate = incoming.sampleRate }
        if refreshed.bitDepth == nil { refreshed.bitDepth = incoming.bitDepth }
        if refreshed.audioCodec == nil { refreshed.audioCodec = incoming.audioCodec }
        if refreshed.coverArtFileName == nil || SourceArtworkPolicy.shouldAdoptServerReference(
            existing: existing.coverArtFileName, incoming: incoming.coverArtFileName
        ) {
            refreshed.coverArtFileName = incoming.coverArtFileName
        }

        return ServerSongCatalogMergePolicy.mergingAddedDates(
            existing: existing, incoming: incoming, into: refreshed
        )
    }

    /// Applies the three-state sidecar result from a complete directory
    /// listing. Nil from a non-authoritative connector means "unknown"; nil
    /// from an authoritative listing can clear only a provider path in the
    /// currently listed directory. Local cache names and sidecars that still
    /// live in an old directory after an audio-only move are retained.
    private func applySidecarHints(from item: RemoteFileItem, to song: inout Song) {
        autoreleasepool { applySidecarHintsInPool(from: item, to: &song) }
    }

    private func applySidecarHintsInPool(from item: RemoteFileItem, to song: inout Song) {
        guard let hints = item.sidecarHints else { return }
        let parent = item.parentPath ?? (item.path as NSString).deletingLastPathComponent
        song.coverArtFileName = SourceSidecarReferencePolicy.reconciledReference(
            existing: song.coverArtFileName,
            incoming: hints.coverPath,
            currentParentPath: parent,
            authoritative: hints.isAuthoritative,
            preserveExisting: StoredArtworkOrigin.preservesLocalChoice(song.coverArtFileName)
        )
        song.lyricsFileName = SourceSidecarReferencePolicy.reconciledReference(
            existing: song.lyricsFileName,
            incoming: hints.lyricsPath,
            currentParentPath: parent,
            authoritative: hints.isAuthoritative
        )
        song.mvPath = SourceSidecarReferencePolicy.reconciledReference(
            existing: song.referencedMusicVideoPath,
            incoming: hints.mvPath,
            currentParentPath: parent,
            authoritative: hints.isAuthoritative
        )
        observeCoverRevision(hints: hints, song: song)
    }

    /// 封面直接指着文件夹里那张图的歌:图原地换了内容(路径不变)时丢掉本机缓存的封面,
    /// 否则界面先读缓存,会一直显示换之前的图。
    private func observeCoverRevision(hints: SidecarHints, song: Song) {
        guard let coverPath = hints.coverPath,
              song.coverArtFileName == coverPath,
              let signature = hints.coverSignature else { return }
        let store = MetadataAssetStore.shared
        var tracker = coverRevisions
            ?? SidecarCoverRevisionTracker(signatures: store.sidecarCoverRevisions(sourceID: sourceID))
        let observation = tracker.observe(coverPath: coverPath, signature: signature)
        coverRevisions = tracker
        let isStale: Bool
        switch observation {
        case .unchanged:
            return
        case .changed:
            isStale = true
        case .firstSeen:
            isStale = SidecarCoverRevisionTracker.cacheIsStale(
                cachedAt: store.coverCacheDate(forSongID: song.id),
                fileModifiedAt: hints.coverModifiedDate
            )
        }
        guard isStale else { return }
        store.invalidateCoverCacheSync(forSongID: song.id)
        coverRefreshedSongs.append(song)
    }

    /// 一个目录的旁挂文件索引。分碟子文件夹(CD1、Disc 2)自己没有封面图时带上上一层专辑
    /// 文件夹的那张;上一层这次已经列过就直接用,否则(续扫、只同步变了的目录)按路径列一次。
    private func directoryIndex(
        _ siblings: [RemoteFileItem],
        of directory: String,
        allowedParents: Set<String>? = nil
    ) async -> SidecarHintResolver.DirectoryIndex {
        let (index, ownCover, isGeneric) = autoreleasepool {
            () -> (SidecarHintResolver.DirectoryIndex, RemoteFileItem?, Bool) in
            let index = SidecarHintResolver.DirectoryIndex(siblings)
            return (
                index,
                index.folderCover(),
                FolderCoverNamePolicy.isGenericDirectory(named: (directory as NSString).lastPathComponent)
            )
        }
        // 「音乐」这类整个曲库的根目录里那张图不是哪张专辑的封面。
        if !isGeneric {
            for child in siblings where child.isDirectory && DiscFolderPolicy.isDiscFolderName(child.name) {
                discFolderParentCovers[child.path] = .some(ownCover)
            }
        }
        guard ownCover == nil else { return index }
        if let known = discFolderParentCovers[directory] {
            return index.inheriting(folderCover: known)
        }
        guard let parent = DiscFolderPolicy.parentDirectory(ofDiscFolder: directory),
              allowedParents?.contains(parent) != false,
              !FolderCoverNamePolicy.isGenericDirectory(named: (parent as NSString).lastPathComponent)
        else { return index }
        let parentCover = (try? await connector.listFiles(at: parent))
            .flatMap { SidecarHintResolver.DirectoryIndex($0).folderCover() }
        discFolderParentCovers[directory] = .some(parentCover)
        return index.inheriting(folderCover: parentCover)
    }

    private func finishCoverRevisions() {
        if let tracker = coverRevisions, tracker.hasChanges {
            MetadataAssetStore.shared.storeSidecarCoverRevisions(tracker.signatures, sourceID: sourceID)
        }
        coverRevisions = nil
        discFolderParentCovers = [:]
        let songs = coverRefreshedSongs
        coverRefreshedSongs = []
        guard !songs.isEmpty else { return }
        plog("🖼️ folder cover replaced, dropped cached covers songs=\(songs.count) source=\(sourceID)")
        Task { @MainActor in CachedArtworkView.invalidateCache(forSongs: songs) }
    }

    private struct SidecarRefs {
        var coverPath: String?   // e.g. /Music/Album/cover.jpg
        var lyricsPath: String?  // e.g. /Music/Album/song.lrc
        var mvPath: String?      // e.g. /Music/Album/song.mp4
    }

    /// Detect sidecar files (cover art, lyrics, MV) by checking the local file's directory.
    private func detectSidecarRefs(for item: RemoteFileItem, localURL: URL) -> SidecarRefs {
        var refs = SidecarRefs()

        // Cover art sidecar
        // 引用按「源里同一目录」拼出来,只认和音频同目录的那张。
        if let coverURL = SidecarMetadataLoader.findCoverArt(for: localURL),
           coverURL.deletingLastPathComponent().path == localURL.deletingLastPathComponent().path {
            let parentDir = (item.path as NSString).deletingLastPathComponent
            refs.coverPath = (parentDir as NSString).appendingPathComponent(coverURL.lastPathComponent)
        }

        // Lyrics sidecar
        if let lyricsURL = SidecarMetadataLoader.findLyrics(for: localURL) {
            let parentDir = (item.path as NSString).deletingLastPathComponent
            refs.lyricsPath = (parentDir as NSString).appendingPathComponent(lyricsURL.lastPathComponent)
        }

        // Music video sidecar
        if let mvURL = SidecarMetadataLoader.findMusicVideo(for: localURL) {
            let parentDir = (item.path as NSString).deletingLastPathComponent
            refs.mvPath = (parentDir as NSString).appendingPathComponent(mvURL.lastPathComponent)
        }

        return refs
    }

    /// Build a Song with no audio-byte reads. DTS carried in a `.wav` file is
    /// identified by the shared metadata pass, or by the mandatory remote WAV
    /// probe immediately before playback; reading the same 256 KB here made
    /// every new WAV pay for the header twice.
    private func buildBareSong(from item: RemoteFileItem, songID: String) -> Song {
        autoreleasepool { buildBareSongInPool(from: item, songID: songID) }
    }

    private func buildBareSongInPool(from item: RemoteFileItem, songID: String) -> Song {
        let ext = Self.lowercasedExtension(item.name)
        let format = AudioFormat.from(fileExtension: ext) ?? .mp3
        let fileBaseName = sourceTitle(from: item)
        let provisionalDuration = format == .dts
            ? AudioDurationPolicy.provisionalStandaloneDTSDuration(
                fileSize: item.size,
                fileExtension: ext
              ) ?? 0
            : 0
        return Song(
            id: songID,
            title: fileBaseName,
            albumID: nil,
            artistID: nil,
            albumTitle: nil,
            artistName: nil,
            trackNumber: nil,
            discNumber: nil,
            duration: provisionalDuration,
            fileFormat: format,
            filePath: item.path,
            sourceID: sourceID,
            fileSize: item.size,
            bitRate: nil,
            sampleRate: nil,
            bitDepth: nil,
            genre: nil,
            year: nil,
            lastModified: item.modifiedDate,
            dateAdded: Self.dateAddedForNewRow(),
            coverArtFileName: item.sidecarHints?.coverPath,
            lyricsFileName: item.sidecarHints?.lyricsPath,
            mvPath: item.sidecarHints?.mvPath,
            revision: item.revision
        )
    }

    /// `server_filename` and the final component of `path` are independent
    /// fields in cloud-list JSON. Prefer a clean value, repair only reversible
    /// mojibake, and keep the provider path itself byte-for-byte untouched.
    private func sourceTitle(from item: RemoteFileItem) -> String {
        let listedName = (item.name as NSString).deletingPathExtension
        let listedExtension = (item.name as NSString).pathExtension
        let pathComponent = (item.path as NSString).lastPathComponent
        let pathExtension = (pathComponent as NSString).pathExtension
        let pathName: String?
        if !listedExtension.isEmpty,
           listedExtension.caseInsensitiveCompare(pathExtension) == .orderedSame {
            pathName = (pathComponent as NSString).deletingPathExtension
        } else {
            // Some providers put an opaque file ID in `path`; it must never
            // replace a damaged display name just because the ID is ASCII.
            pathName = nil
        }
        return MediaMetadataTextRepair.preferred(
            embedded: listedName,
            fromFileName: pathName
        ) ?? listedName
    }

    private func refreshSuspiciousSourceTitle(
        in song: inout Song,
        from item: RemoteFileItem
    ) {
        autoreleasepool { refreshSuspiciousSourceTitleInPool(in: &song, from: item) }
    }

    private func refreshSuspiciousSourceTitleInPool(
        in song: inout Song,
        from item: RemoteFileItem
    ) {
        guard song.userMetadataEditedAt == nil, !song.isCueTrack else { return }
        let fileStem = sourceTitle(from: item)
        if let corrected = MetadataTitleResolutionPolicy.titleCorrectingDuplicatedArtist(
            title: song.title,
            artist: song.artistName,
            fileStem: fileStem
        ) {
            if let artist = MetadataTitleResolutionPolicy.artistCorrectingDuplicatedArtist(
                title: song.title,
                artist: song.artistName,
                fileStem: fileStem
            ) {
                // The album artist fell back to the same polluted track
                // artist, so it moves with it to keep the album together.
                if song.albumArtistName == song.artistName {
                    song.albumArtistName = artist
                    if let album = song.albumTitle {
                        song.albumID = hash("\(artist.lowercased()):\(album.lowercased())")
                    }
                }
                song.artistName = artist
                song.artistID = hash(artist.lowercased())
                song.sourceArtistNames = [artist]
                song.artistPinyin = nil
            }
            song.title = corrected
            song.titlePinyin = nil
            return
        }
        guard MediaMetadataTextRepair.isSuspicious(song.title) else { return }
        let candidate = sourceTitle(from: item)
        guard !MediaMetadataTextRepair.isSuspicious(candidate) else { return }
        song.title = candidate
        song.titlePinyin = nil
    }

    private func buildSTRMSong(from item: RemoteFileItem, songID: String) async -> Song? {
        guard !downloadQuotaExhausted else { return nil }
        do {
            let descriptor = try await connector.readSTRMDescriptor(
                path: item.path,
                knownSize: item.size > 0 ? item.size : nil
            )
            let fileBaseName = (item.name as NSString).deletingPathExtension
            let fallbackTitle = MediaMetadataTextRepair.fileNameTitle(from: fileBaseName) ?? fileBaseName
            let fallbackArtist = MediaMetadataTextRepair.fileNameArtist(from: fileBaseName)
            return Song(
                id: songID,
                title: descriptor.title ?? fallbackTitle,
                artistName: descriptor.artist ?? fallbackArtist,
                duration: descriptor.duration ?? 0,
                fileFormat: descriptor.format,
                filePath: item.path,
                sourceID: sourceID,
                // Wrapper bytes are not media bytes. Unknown runtime media
                // length deliberately keeps sparse Range streaming disabled.
                fileSize: 0,
                lastModified: item.modifiedDate,
                coverArtFileName: item.sidecarHints?.coverPath,
                lyricsFileName: item.sidecarHints?.lyricsPath,
                mvPath: item.sidecarHints?.mvPath,
                revision: STRMRevision.songRevision(
                    wrapperRevision: item.revision,
                    wrapperSize: item.size,
                    wrapperModifiedDate: item.modifiedDate,
                    contentRevision: descriptor.contentRevision
                )
            )
        } catch {
            if Self.isDownloadQuotaError(error) {
                downloadQuotaExhausted = true
                plog("⏸ Scan skipped remote file reads after download quota exhausted for source \(sourceID.prefix(8))")
            } else {
                plog("⚠️ STRM descriptor skipped: \(item.name) (\(error.localizedDescription))")
            }
            return nil
        }
    }

    private func buildSong(
        from item: RemoteFileItem,
        metadata: MetadataService.SongMetadata,
        songID: String,
        sidecarRefs: SidecarRefs = SidecarRefs()
    ) -> Song {
        let artistID = metadata.artist.map { hash("\($0.lowercased())") }
        let albumArtist = AlbumGroupingPolicy.resolvedAlbumArtistName(
            albumArtistName: metadata.albumArtist,
            trackArtistName: metadata.artist
        )
        let albumID: String? = if let albumArtist, let album = metadata.albumTitle {
            hash("\(albumArtist.lowercased()):\(album.lowercased())")
        } else {
            nil
        }

        let format = AudioFormat.from(fileExtension: (item.name as NSString).pathExtension) ?? .mp3

        // Priority: sidecar path > embedded/cached > nil
        let coverRef = sidecarRefs.coverPath ?? metadata.coverArtFileName
        let lyricsRef = sidecarRefs.lyricsPath ?? metadata.lyricsFileName
        let mvRef = sidecarRefs.mvPath ?? item.sidecarHints?.mvPath ?? metadata.mvPath

        return Song(
            id: songID,
            title: metadata.title,
            albumID: albumID,
            artistID: artistID,
            albumTitle: metadata.albumTitle,
            artistName: metadata.artist,
            sourceArtistNames: metadata.sourceArtistNames,
            albumArtistName: albumArtist,
            trackNumber: metadata.trackNumber,
            discNumber: metadata.discNumber,
            duration: metadata.duration,
            fileFormat: format,
            filePath: item.path,
            sourceID: sourceID,
            fileSize: item.size,
            bitRate: metadata.bitRate,
            sampleRate: metadata.sampleRate,
            bitDepth: metadata.bitDepth,
            genre: metadata.genre,
            year: metadata.year,
            lastModified: item.modifiedDate,
            dateAdded: Self.dateAddedForNewRow(),
            coverArtFileName: coverRef,
            lyricsFileName: lyricsRef,
            mvPath: mvRef,
            replayGainTrackGain: metadata.replayGainTrackGain,
            replayGainTrackPeak: metadata.replayGainTrackPeak,
            replayGainAlbumGain: metadata.replayGainAlbumGain,
            replayGainAlbumPeak: metadata.replayGainAlbumPeak,
            revision: item.revision,
            audioCodec: ContainerAudioCodecPolicy.storedCodec(metadata.audioCodec, container: format),
            contentMetadata: metadata.contentMetadata
        )
    }

    private func hash(_ input: String) -> String {
        let digest = SHA256.hash(data: Data(input.utf8))
        return digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    private func recordSyncItem(
        _ item: RemoteFileItem, songIDs: [String], seenEpoch: Int64 = 0, pendingCueRead: Bool = false, in index: inout SourceSyncIndex
    ) {
        let entry = syncIndexEntry(item, songIDs: songIDs, seenEpoch: seenEpoch, pendingCueRead: pendingCueRead)
        index[entry.stableKey] = entry
    }

    private func recordSyncItem(
        _ item: RemoteFileItem, songIDs: [String], seenEpoch: Int64 = 0, pendingCueRead: Bool = false, in walk: inout SourceScanWalkLog
    ) {
        let entry = syncIndexEntry(item, songIDs: songIDs, seenEpoch: seenEpoch, pendingCueRead: pendingCueRead)
        walk.updateValue(entry, forKey: entry.stableKey)
    }

    private func syncIndexEntry(
        _ item: RemoteFileItem, songIDs: [String], seenEpoch: Int64, pendingCueRead: Bool = false
    ) -> SourceSyncIndexedItem {
        let stableKey = item.providerID ?? "path:\(item.path.lowercased())"
        let parent = item.parentPath ?? autoreleasepool { () -> String in
            let value = (item.path as NSString).deletingLastPathComponent
            return value.isEmpty || value == "." ? "/" : value
        }
        return SourceSyncIndexedItem(
            stableKey: stableKey,
            path: item.path,
            displayName: item.name,
            parentPath: parent,
            isDirectory: item.isDirectory,
            songIDs: songIDs,
            size: item.size,
            modifiedDate: item.modifiedDate,
            revision: item.revision,
            sidecarFingerprint: pendingCueRead ? Self.pendingQuotaCueFingerprint : item.sidecarHints?.snapshotFingerprint,
            seenEpoch: seenEpoch
        )
    }

    struct ObservedChildPathIndex: Sendable {
        private var children: [String: Set<String>] = [:]
        /// 按 ID 寻址的网盘(115 的目录 id / pick_code)路径里没有「/」,按路径拆不出父子:
        /// 用同步索引里记下的父目录补上,确认列表才知道这个目录以前有过哪些子项。
        private var opaqueChildren: [String: Set<String>] = [:]
        private var insertedPathCount = 0
        private var insertedLinkCount = 0

        init() {}

        init<Paths: Sequence>(paths: Paths) throws where Paths.Element == String {
            for path in paths { try insert(path: path) }
        }

        init<Paths: Sequence, Links: Sequence>(paths: Paths, parentLinks: Links) throws
        where Paths.Element == String, Links.Element == (parent: String, child: String) {
            for path in paths { try insert(path: path) }
            for link in parentLinks { try insert(parentLink: link) }
        }

        /// 一条一条收,调用方不必先把整份索引的路径攒成数组。
        mutating func insert(path: String) throws {
            if insertedPathCount.isMultiple(of: 512) { try Task.checkCancellation() }
            insertedPathCount += 1
            let path = path.trimmingCharacters(in: .whitespacesAndNewlines)
            guard path.hasPrefix("/") else { return }
            var parent = ""
            for component in path.split(separator: "/", omittingEmptySubsequences: true) {
                children[parent, default: []].insert(String(component))
                parent += "/" + component.lowercased()
            }
        }

        mutating func insert(parentLink link: (parent: String, child: String)) throws {
            if insertedLinkCount.isMultiple(of: 512) { try Task.checkCancellation() }
            insertedLinkCount += 1
            // 路径式的子项上面已经按路径收过了,这里只补不带「/」的 ID。
            guard !link.child.isEmpty, !link.parent.isEmpty, !link.child.hasPrefix("/") else { return }
            opaqueChildren[link.parent, default: []].insert(link.child)
        }

        func childPaths(in directory: String) -> Set<String> {
            var base = directory
            while base.hasSuffix("/") { base.removeLast() }
            let prefix = base + "/"
            let pathChildren = Set((children[base.lowercased()] ?? []).map { prefix + $0 })
            guard let opaque = opaqueChildren[directory] else { return pathChildren }
            return pathChildren.union(opaque)
        }
    }

    private nonisolated static func immediateChildPath(
        descendant: String,
        of directory: String
    ) -> String? {
        var base = directory
        while base.count > 1, base.hasSuffix("/") {
            base.removeLast()
        }
        if base.isEmpty { base = "/" }
        let prefix = base == "/" ? "/" : "\(base)/"
        let candidate = descendant.trimmingCharacters(in: .whitespacesAndNewlines)
        guard candidate.count > prefix.count,
              candidate.lowercased().hasPrefix(prefix.lowercased()) else { return nil }
        let suffix = candidate.dropFirst(prefix.count)
        guard let component = suffix.split(separator: "/", omittingEmptySubsequences: true).first else {
            return nil
        }
        return prefix + component
    }

    private func generatedSongID(for item: RemoteFileItem, existingPath: (String) -> String?) -> String {
        let material = SourceSongIdentityMaterialPolicy.itemIdentity(
            path: item.path,
            providerID: item.providerID,
            usesStableProviderIdentity: connector
                is any StableProviderSongIdentityConnector
        )
        let generated = hash("\(sourceID):\(material)")
        guard !(connector is any StableProviderSongIdentityConnector) else { return generated }
        return PathSongIdentityPolicy.unoccupiedID(generatedID: generated, path: item.path,
            existingPath: existingPath,
            collisionID: { hash("\(sourceID):\(material):file-rename:\($0)") })
    }

    private func identityMatch(
        for item: RemoteFileItem,
        stableKey: String,
        baseline: SourceSyncIndexOverlay,
        legacyEntries: () -> BaiduSnapshotDiffPolicy.LegacyEntries,
        claimedKeys: Set<String>
    ) -> (key: String, item: SourceSyncIndexedItem)? {
        if let direct = baseline[stableKey], !claimedKeys.contains(stableKey) {
            return (stableKey, direct)
        }
        guard connector is any StableProviderSongIdentityConnector else { return nil }
        let probe = SourceSyncIndexedItem(
            stableKey: stableKey,
            path: item.path,
            displayName: item.name,
            parentPath: item.parentPath,
            isDirectory: item.isDirectory,
            size: item.size,
            modifiedDate: item.modifiedDate,
            revision: item.revision,
            sidecarFingerprint: item.sidecarHints?.snapshotFingerprint
        )
        return BaiduSnapshotDiffPolicy.migrationMatch(
            for: probe,
            previousIndex: baseline,
            cachedLegacyEntries: legacyEntries,
            claimedPreviousKeys: claimedKeys
        )
    }

    private func validateStableIdentity(
        for item: RemoteFileItem,
        observedPaths: inout [String: String]
    ) throws {
        guard connector is any StableProviderSongIdentityConnector,
              let stableKey = item.providerID else { return }
        if observedPaths[stableKey] != nil {
            throw BaiduSnapshotDiffError.duplicateStableKey(stableKey)
        }
        observedPaths[stableKey] = item.path
    }

    private nonisolated static func wrapperFingerprintMatches(
        _ indexed: SourceSyncIndexedItem,
        _ item: RemoteFileItem
    ) -> Bool {
        if let lhs = indexed.revision, let rhs = item.revision {
            return lhs == rhs
        }
        guard indexed.size == item.size else { return false }
        if let lhs = indexed.modifiedDate, let rhs = item.modifiedDate {
            return !ServerSongCatalogMergePolicy.modificationTimeChanged(existing: lhs, incoming: rhs)
        }
        return indexed.revision == nil && item.revision == nil
            && indexed.modifiedDate == nil && item.modifiedDate == nil
    }
}

enum ConnectorSnapshotReconciliationError: Error, Equatable, Sendable {
    case incompleteDirectory(String, [String])
}
