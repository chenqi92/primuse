import Foundation
import PrimuseKit

// MARK: - 曲库目录驱动的扫描起步、分页对账与收尾提交(S4 / Phase B)

extension ScanService {
    /// 这台设备移除了的行在目录里可能还在(别的设备的快照带来的):同 `admittedOutsideTheModel` 筛掉。
    nonisolated static func deviceExclusionFilter(
        exclusions: Set<String>, prefix: String?
    ) -> @Sendable (Song) -> Bool {
        { song in
            exclusions.isEmpty || LibrarySongAdmissionPolicy.verdict(
                for: song, prefix: prefix, tombstones: [], deviceExclusions: exclusions
            ) != .blockedByDeviceExclusion
        }
    }

    /// 扫描读取曲库目录的统一入口(不论过渡期歌曲模型是否在内存里均走权威目录 + 在途写入覆盖层)。
    func scanCatalogLookup(_ library: MusicLibrary) -> LibraryCatalogSongLookup? {
        library.authoritativeCatalogLookup ?? library.lookupOutsideTheModel
    }

    /// 等待曲库进入可用态并构建单源扫描起步索引(`ScanExistingSongsFromCatalog`)。
    func buildScanCatalogStart(
        sourceID: String,
        matchesOriginalPaths: Bool,
        library: MusicLibrary,
        generation: Int,
        resumeSongs: [Song] = [],
        hiddenTracks: [Song] = [],
        collectionOnlyIDs: Set<String> = []
    ) async -> ScanExistingSongsFromCatalog? {
        if !library.isUsable {
            await library.whenUsable()
        }
        guard isCurrentScan(sourceID, generation: generation),
              let lookup = scanCatalogLookup(library) else { return nil }
        let started = ContinuousClock.now
        let pending = lookup.pendingWrites.pendingLookups()
        let catalog = lookup.catalog
        let admits = Self.deviceExclusionFilter(
            exclusions: library.deviceLocalExcludedSongIdentities,
            prefix: library.sourceIdentityResolver?(sourceID)
        )
        let read = await Task.detached(priority: .utility) { () -> ScanStartIndex? in
            try? Self.readScanStart(
                catalog: catalog, sourceID: sourceID, matchesOriginalPaths: matchesOriginalPaths, pending: pending,
                resumeSongs: resumeSongs, hiddenTracks: hiddenTracks, excluded: collectionOnlyIDs, admits: admits
            )
        }.value
        guard isCurrentScan(sourceID, generation: generation),
              let start = read,
              lookup.pendingWrites.answersLikeMemory,
              let currentLookup = scanCatalogLookup(library) else { return nil }
        let elapsed = Int((ContinuousClock.now - started) / .milliseconds(1))
        plog("🧠 S4: scan source=\(LogRedactionPolicy.digest(sourceID)) starts from catalog songs=\(start.count) "
             + "library=\(start.libraryRowCount) inFlight=\(pending.count) ms=\(elapsed)")
        sceneHistory.notePreparation(of: sourceID, milliseconds: elapsed)
        return ScanExistingSongsFromCatalog(
            start: start, overrides: resumeSongs + hiddenTracks,
            catalog: currentLookup.catalog, pendingWrites: currentLookup.pendingWrites
        )
    }

    func fileWalkCatalogStart(
        source: MusicSource, connector: any MusicSourceConnector, library: MusicLibrary, generation: Int,
        resumeSongs: [Song], hiddenTracks: [Song], collectionOnlyIDs: Set<String>
    ) async -> ScanExistingSongsFromCatalog? {
        let matchesOriginalPaths = !(connector is any SongScanningConnector)
        return await buildScanCatalogStart(
            sourceID: source.id,
            matchesOriginalPaths: matchesOriginalPaths,
            library: library,
            generation: generation,
            resumeSongs: resumeSongs,
            hiddenTracks: hiddenTracks,
            collectionOnlyIDs: collectionOnlyIDs
        )
    }

    /// 在目录的一个版本里读这个源的开始索引,盖上路上的写(含改名与新增)。
    nonisolated static func readScanStart(
        catalog: LibraryCatalog, sourceID: String, matchesOriginalPaths: Bool = true,
        pending: [String: LibrarySongOverlay.Lookup],
        resumeSongs: [Song], hiddenTracks: [Song], excluded: Set<String>, admits: (Song) -> Bool = { _ in true }
    ) throws -> ScanStartIndex {
        var renamedTargetByOldID: [String: String] = [:]
        for (newID, state) in pending {
            if case .renamed(let oldID) = state { renamedTargetByOldID[oldID] = newID }
        }
        var start = ScanStartIndex(sourceID: sourceID, matchesOriginalPaths: matchesOriginalPaths)
        for song in resumeSongs { start.append(song, isLibraryRow: false) }
        var seen = Set<String>()
        _ = try catalog.readingOneVersion { version in
            try version.forEachScanStartEntry(sourceID: sourceID, excluding: excluded, admits: admits) { entry in
                switch pending[entry.id] {
                case .deleted?:
                    seen.insert(entry.id)
                    if let newID = renamedTargetByOldID[entry.id], !excluded.contains(newID) {
                        seen.insert(newID)
                        start.append(
                            id: newID, filePath: entry.filePath, isCueTrack: entry.isCueTrack,
                            isDiscImageTrack: entry.isDiscImageTrack, isLibraryRow: true
                        )
                    }
                case .present(let song)?:
                    seen.insert(entry.id)
                    if song.sourceID == sourceID, admits(song) { start.append(song, isLibraryRow: true) }
                case .renamed?:
                    seen.insert(entry.id)
                    start.append(
                        id: entry.id, filePath: entry.filePath, isCueTrack: entry.isCueTrack,
                        isDiscImageTrack: entry.isDiscImageTrack, isLibraryRow: true
                    )
                case .unknown?, nil:
                    start.append(
                        id: entry.id, filePath: entry.filePath, isCueTrack: entry.isCueTrack,
                        isDiscImageTrack: entry.isDiscImageTrack, isLibraryRow: true
                    )
                }
                return true
            }
        }
        for (id, lookup) in pending.sorted(by: { $0.key < $1.key }) where !seen.contains(id) && !excluded.contains(id) {
            if case .present(let song) = lookup, song.sourceID == sourceID, admits(song) {
                start.append(song, isLibraryRow: true)
            }
        }
        for song in hiddenTracks { start.append(song, isLibraryRow: false) }
        return start
    }

    /// 单源在目录与在途写入中的有效歌曲 ID 集合(排除本机移除项与 `excluding`)。
    /// 目录答不了(查询不可用或读失败)时返回 nil, 不是空集: 空集会被调用方当成「库里没有这些歌」去剪枝。
    func catalogSourceSongIDs(
        sourceID: String, excluding: Set<String> = [], library: MusicLibrary
    ) async -> Set<String>? {
        if !library.isUsable { await library.whenUsable() }
        guard let lookup = scanCatalogLookup(library) else { return nil }
        let pending = lookup.pendingWrites.pendingLookups()
        let catalog = lookup.catalog
        let admits = Self.deviceExclusionFilter(
            exclusions: library.deviceLocalExcludedSongIdentities,
            prefix: library.sourceIdentityResolver?(sourceID)
        )
        return await Task.detached(priority: .utility) { () -> Set<String>? in
            guard let start = try? Self.readScanStart(
                catalog: catalog, sourceID: sourceID, matchesOriginalPaths: false, pending: pending,
                resumeSongs: [], hiddenTracks: [], excluded: excluding, admits: admits
            ) else { return nil }
            var ids = Set<String>(minimumCapacity: start.libraryRowCount)
            start.forEachLibraryID { ids.insert($0) }
            return ids
        }.value
    }

    /// 走查发现文件夹里有歌被删时, 收尾剪枝要保留的歌: 这个源现有的歌 + 本机移除项 + 这轮走到的歌, 减掉被删的。
    /// 目录没答上来(`existing` 为 nil)时返回 nil, 调用方不得剪枝: 少了「现有的歌」这一项, 没走到的歌都会被当成要删的。
    nonisolated static func folderRemovalKeepSet(
        existing: Set<String>?, locallyRemoved: [String], walked: Set<String>, removed: Set<String>
    ) -> Set<String>? {
        guard var keep = existing else { return nil }
        keep.formUnion(locallyRemoved)
        keep.formUnion(walked)
        keep.subtract(removed)
        return keep
    }

    /// 目录答不上来时最多读几次(每次间隔半秒)才放弃这一轮。
    nonisolated static let folderRemovalCatalogReadAttempts = 6

    /// 目录读不出这个源现有的歌时直接抛出, 不剪枝: 同步状态与检查点此时都还没落盘, 下一轮扫描会重新发现
    /// 这些被删的文件夹内容再剪, 比拿空集合当底把没走到的歌全剪掉安全。
    func folderRemovalKeepSet(
        sourceID: String, walked: Set<String>, removed: Set<String>, library: MusicLibrary
    ) async throws -> Set<String> {
        // 目录可能只是一时答不上来(正在整库重新分组、写入还没跟上): 等几次再放弃, 不为一瞬间的不可读让整轮扫描失败。
        var existing = await catalogSourceSongIDs(sourceID: sourceID, library: library)
        var attempts = 1
        while existing == nil, attempts < Self.folderRemovalCatalogReadAttempts, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(500))
            existing = await catalogSourceSongIDs(sourceID: sourceID, library: library)
            attempts += 1
        }
        guard let keep = Self.folderRemovalKeepSet(
            existing: existing, locallyRemoved: library.locallyRemovedEntries(forSourceID: sourceID).map { $0.song.id },
            walked: walked, removed: removed
        ) else {
            plog("source=\(LogRedactionPolicy.digest(sourceID)) folder removal prune skipped: catalog could not list the source's songs")
            throw LibraryCatalogReaderError.unavailable
        }
        return keep
    }

    /// 整个源提交了一遍(含剪枝,源里现有的歌都在目录里了)。曲库目录是从空重新开始的话(文件损坏或者不见了),
    /// 这个源算补齐;扫描过、没删掉的源(含停用的)都补齐之后记号自己去掉,歌单清理和自动上传恢复。
    func noteWholeSourceCommitted(_ sourceID: String, library: MusicLibrary, sourceStore: SourcesStore) {
        guard let host = library.catalogHost, host.rebuiltAfterCorruptionAt != nil else { return }
        let scanned = sourceStore.sources.filter { $0.lastScannedAt != nil }.map { $0.id }
        host.noteSourceRefilled(sourceID, requiredSourceIDs: Set(scanned))
    }

    /// 单源在目录与在途写入中的歌曲列表(仅供非文件走查的整源快照比较回退使用)。
    func catalogSourceSongs(
        sourceID: String, excluding: Set<String> = [], library: MusicLibrary
    ) async -> [Song] {
        if !library.isUsable { await library.whenUsable() }
        guard let lookup = scanCatalogLookup(library) else { return [] }
        let pending = lookup.pendingWrites.pendingLookups()
        let catalog = lookup.catalog
        let admits = Self.deviceExclusionFilter(
            exclusions: library.deviceLocalExcludedSongIdentities,
            prefix: library.sourceIdentityResolver?(sourceID)
        )
        return await Task.detached(priority: .utility) { () -> [Song] in
            var renamedTargets: [String: String] = [:]
            for (newID, state) in pending {
                if case .renamed(let oldID) = state { renamedTargets[oldID] = newID }
            }
            var seen = Set<String>()
            var result: [Song] = []
            try? catalog.forEachSong(.source(sourceID)) { _, song in
                let current: Song
                switch pending[song.id] {
                case .deleted?:
                    seen.insert(song.id)
                    guard let newID = renamedTargets[song.id] else { return true }
                    seen.insert(newID)
                    var moved = song
                    moved.id = newID
                    current = moved
                case .present(let updated)?:
                    seen.insert(song.id)
                    current = updated
                case .renamed?:
                    seen.insert(song.id)
                    current = song
                case .unknown?, nil:
                    current = song
                }
                guard current.sourceID == sourceID, !excluding.contains(current.id), admits(current) else { return true }
                result.append(current)
                return true
            }
            for id in pending.keys.sorted() where !seen.contains(id) && !excluding.contains(id) {
                guard case .present(let added)? = pending[id], added.sourceID == sourceID, admits(added) else { continue }
                result.append(added)
            }
            return result
        }.value
    }

    /// 从 `ScanExistingSongsFromCatalog` 恢复缺失的旧路径同步索引项(只对尚未入索引的旧行按需读整首歌)。
    nonisolated static func restoringLegacyPathIndexFromCatalog(
        base: SourceSyncState?,
        sourceID: String,
        scopeFingerprint: String,
        identityScopeFingerprint: String,
        catalog: ScanExistingSongsFromCatalog,
        directories: [String],
        pathFilter: ((String) -> Bool)? = nil
    ) -> SourceSyncState? {
        let alreadyIndexed = Set(base?.index.values.flatMap(\.songIDs) ?? [])
        var unindexedSongs: [Song] = []
        for pos in catalog.start.ids.indices where catalog.start.isLibraryRow(at: pos) {
            let id = catalog.start.ids[pos]
            let path = catalog.start.paths[pos]
            guard !alreadyIndexed.contains(id), !path.isEmpty else { continue }
            if let pathFilter, !pathFilter(path) { continue }
            if let song = catalog.startSong(id) {
                unindexedSongs.append(song)
            }
        }
        guard base != nil || !unindexedSongs.isEmpty else { return nil }
        return restoringLegacyPathIndex(
            base: base,
            sourceID: sourceID,
            scopeFingerprint: scopeFingerprint,
            identityScopeFingerprint: identityScopeFingerprint,
            songs: unindexedSongs,
            directories: directories
        )
    }

    /// 同 `restoringLegacyPathIndexFromCatalog`,在主线程外算:要把整个同步索引走两遍、建两个整库大小的 id 集合、
    /// 再补一遍路径的上级目录(真机一个 34 万首的源有 54 万条,扫描到这里在主线程上卡了 5 s)。纯计算,结果与同步版相同。
    nonisolated static func restoringLegacyPathIndexFromCatalogOffMain(
        base: SourceSyncState?,
        sourceID: String,
        scopeFingerprint: String,
        identityScopeFingerprint: String,
        catalog: ScanExistingSongsFromCatalog,
        directories: [String],
        pathFilter: (@Sendable (String) -> Bool)? = nil
    ) async -> SourceSyncState? {
        await Task.detached(priority: .userInitiated) {
            ScanService.restoringLegacyPathIndexFromCatalog(
                base: base, sourceID: sourceID, scopeFingerprint: scopeFingerprint,
                identityScopeFingerprint: identityScopeFingerprint, catalog: catalog,
                directories: directories, pathFilter: pathFilter
            )
        }.value
    }

    nonisolated static func restoringLegacyPathIndex(
        base: SourceSyncState?,
        sourceID: String,
        scopeFingerprint: String,
        identityScopeFingerprint: String,
        songs: [Song],
        directories: [String]
    ) -> SourceSyncState? {
        guard base != nil || !songs.isEmpty else { return nil }
        var state = base ?? SourceSyncState(
            sourceID: sourceID,
            scopeFingerprint: scopeFingerprint,
            identityScopeFingerprint: identityScopeFingerprint
        )
        state.scopeFingerprint = scopeFingerprint
        state.identityScopeFingerprint = identityScopeFingerprint
        let alreadyIndexed = Set(state.index.values.flatMap(\.songIDs))
        for song in songs where !alreadyIndexed.contains(song.id) && !song.filePath.isEmpty {
            var key = BaiduSnapshotIdentity.legacyPathKey(song.filePath)
            if var entry = state.index[key], entry.path == song.filePath {
                if !entry.songIDs.contains(song.id) {
                    entry.songIDs.append(song.id)
                    entry.songIDs.sort()
                }
                state.index[key] = entry
                continue
            }
            if state.index[key] != nil {
                key += "#song:\(song.id)"
            }
            let rawParent = (song.filePath as NSString).deletingLastPathComponent
            let parent = rawParent.isEmpty || rawParent == "." ? "/" : rawParent
            state.index[key] = SourceSyncIndexedItem(
                stableKey: key,
                path: song.filePath,
                displayName: (song.filePath as NSString).lastPathComponent,
                parentPath: parent,
                isDirectory: false,
                songIDs: [song.id],
                size: song.fileSize,
                modifiedDate: song.lastModified,
                revision: song.revision,
                seenEpoch: state.scanEpoch
            )
        }
        state.index = SourceSyncSubtreePolicy.restoringPathAncestors(in: state.index, selectedRoots: directories)
        return state
    }

    // MARK: Paged server catalogue scans (S7g)

    struct PagedCatalogSeed {
        enum Backing {
            case empty
            case catalog(start: ScanStartIndex, excluded: Set<String>, admits: @Sendable (Song) -> Bool)
        }
        var backing: Backing
        // crash-pattern: allow song-id-collection-property 仅 Subsonic 源一轮分页扫描期间的单源 ID 沿用表(受 SubsonicCatalogPagingPolicy 上限约束,收尾前 clear 清空)
        var songIDsByServerSongID: [String: String]

        func contains(_ id: String) -> Bool {
            switch backing {
            case .empty: false
            case .catalog(let start, _, _): start.contains(id)
            }
        }

        mutating func clear() {
            backing = .empty
            songIDsByServerSongID = [:]
        }
    }

    func preparePagedCatalogSeedFromCatalogOrModel(
        source: MusicSource, library: MusicLibrary, generation: Int
    ) async -> PagedCatalogSeed {
        if !library.isUsable { await library.whenUsable() }
        let collectionOnlyIDs = CollectionOnlySongStore.shared.songIDs(forSourceID: source.id)
        guard isCurrentScan(source.id, generation: generation),
              let lookup = scanCatalogLookup(library) else {
            return PagedCatalogSeed(backing: .empty, songIDsByServerSongID: [:])
        }
        let started = ContinuousClock.now
        let sourceID = source.id
        let isSubsonic = source.type.isSubsonicFamily
        let pending = lookup.pendingWrites.pendingLookups()
        let catalog = lookup.catalog
        let admits = Self.deviceExclusionFilter(
            exclusions: library.deviceLocalExcludedSongIdentities,
            prefix: library.sourceIdentityResolver?(sourceID)
        )
        let read = await Task.detached(priority: .utility) { () -> (ScanStartIndex, [String: String])? in
            guard let start = try? Self.readScanStart(
                catalog: catalog, sourceID: sourceID, matchesOriginalPaths: false, pending: pending,
                resumeSongs: [], hiddenTracks: [], excluded: collectionOnlyIDs, admits: admits
            ) else { return nil }
            let carried = isSubsonic
                ? SubsonicSongIdentityCarryPolicy.songIDsByServerSongID(ids: start.ids, paths: start.paths) {
                    NavidromeCanonicalIDPolicy.canonicalID($0)
                }
                : [:]
            return (start, carried)
        }.value
        guard isCurrentScan(source.id, generation: generation),
              let (start, carried) = read,
              lookup.pendingWrites.answersLikeMemory else {
            return PagedCatalogSeed(backing: .empty, songIDsByServerSongID: [:])
        }
        let elapsed = Int((ContinuousClock.now - started) / .milliseconds(1))
        plog("🧠 S7g: paged scan source=\(LogRedactionPolicy.digest(source.id)) starts from catalog "
             + "songs=\(start.count) inFlight=\(pending.count) ms=\(elapsed)")
        sceneHistory.notePreparation(of: sourceID, milliseconds: elapsed)
        return PagedCatalogSeed(
            backing: .catalog(start: start, excluded: collectionOnlyIDs, admits: admits),
            songIDsByServerSongID: carried
        )
    }

    /// 一页分页目录里要与已有行合并的那几首(`seed.contains`):按页内 id 在后台批量从目录取(最多一页 500 首)。
    func existingSongsForPagedPage(
        ids: [String], seed: inout PagedCatalogSeed, source: MusicSource, library: MusicLibrary, generation: Int
    ) async -> [String: Song] {
        let knownIDs = ids.filter { seed.contains($0) }
        guard !knownIDs.isEmpty else { return [:] }
        guard case .catalog(_, let excluded, let admits) = seed.backing,
              let lookup = scanCatalogLookup(library),
              lookup.pendingWrites.answersLikeMemory else { return [:] }
        let sourceID = source.id
        return await Task.detached(priority: .utility, operation: { () -> [String: Song] in
            guard let rows = try? lookup.songs(ids: knownIDs) else { return [:] }
            var byID: [String: Song] = [:]
            byID.reserveCapacity(rows.count)
            for case let song? in rows where song.sourceID == sourceID && !excluded.contains(song.id) && admits(song) {
                byID[song.id] = song
            }
            return byID
        }).value
    }

    /// 预览页筛掉「库里已经是这个样子」的行:按页内 id 在后台一次取完再比,不在主线程上逐首查 SQLite。
    /// - Parameter carriesAlbumEnrichment: Subsonic 系收尾时才套专辑补充信息, 预览页先照抄库里上次套上的那几项。
    func filterChangedPagedPreviewSongs(
        _ stagedPageSongs: [Song], library: MusicLibrary, carriesAlbumEnrichment: Bool = false
    ) async -> [Song] {
        guard !stagedPageSongs.isEmpty else { return [] }
        guard let lookup = scanCatalogLookup(library), lookup.pendingWrites.answersLikeMemory else {
            return stagedPageSongs.filter { !library.matchesStoredSong($0) }
        }
        let ids = stagedPageSongs.map(\.id)
        guard let storedList = await Task.detached(priority: .utility, operation: { try? lookup.songs(ids: ids) }).value,
              storedList.count == stagedPageSongs.count else {
            return stagedPageSongs.filter { !library.matchesStoredSong($0) }
        }
        var changed: [Song] = []
        // 新曲目没有旧值可以对照，不占用每个源一次的字段采样。
        let sourceKey = stagedPageSongs[0].sourceID
        let shouldSample = Self.pagedPreviewWhyChangedSources.count < Self.pagedPreviewWhyChangedSourceLimit
            && !Self.pagedPreviewWhyChangedSources.contains(sourceKey)
        var sample: [(Song, Song)] = []
        for (staged, stored) in zip(stagedPageSongs, storedList) {
            guard let stored else {
                changed.append(staged)
                continue
            }
            let song = carriesAlbumEnrichment
                ? ServerCatalogEnrichment.carryingAppliedEnrichment(from: stored, into: staged) : staged
            if stored == song { continue }
            var prepared = song
            if MusicLibrary.sharesGroupingInputs(stored, prepared) {
                prepared.albumID = stored.albumID
                prepared.artistID = stored.artistID
            } else {
                MusicLibrary.fillDerivedIDs(&prepared, configuration: library.artistNameConfiguration)
            }
            library.applyAutomaticArtistArtwork(to: &prepared)
            if stored != prepared {
                changed.append(song)
                if shouldSample, sample.count < 100 { sample.append((stored, prepared)) }
            }
        }
        if !sample.isEmpty {
            Self.pagedPreviewWhyChangedSources.insert(sourceKey)
            // 字段对照需要把两条记录各编码一次，留在主线程外，只记录字段名和数量。
            let summary = await Task.detached(priority: .utility) { [sample] in
                let differences = PagedSongCatalogFieldDifferences()
                for (stored, prepared) in sample { differences.recordPreview(existing: stored, incoming: prepared) }
                return differences.summary(topFields: 12)
            }.value
            plog("🔬 Paged preview why-changed source=\(LogRedactionPolicy.digest(sourceKey)) page=\(stagedPageSongs.count) "
                 + "changed=\(changed.count) \(summary)")
        }
        return changed
    }

    /// 这个进程里已经记过「差在哪些字段」的源(每个源只记头一页,一页一行)。
    static var pagedPreviewWhyChangedSources: Set<String> = []
    static let pagedPreviewWhyChangedSourceLimit = 8

    /// 分页曲库提交前等目录安定下来的耐心。
    nonisolated static let pagedCommitCatalogPatience: Duration = .seconds(90)

    /// 提交前要一份安定的目录读。目录只是一时答不了(为配置变更冻结着读取、路上的写还没被确认)时等它,
    /// 不让整轮扫描为这一会儿报成「音乐源响应异常」:分页都已经暂存好,只差这一步,大曲库上重新分组要好几秒。
    /// 每 250 毫秒问一次，连续 `patience` 没有重建进展才超时；扫描被取消、换了代即停。
    func settledCatalogReadForPagedCommit(
        sourceID: String, generation: Int, library: MusicLibrary,
        patience: Duration = ScanService.pagedCommitCatalogPatience
    ) async -> MusicLibrary.ServerSyncReadToken? {
        var deadline = ContinuousClock.now + patience
        let mirror = library.catalogHost?.mirror
        var progress = mirror?.statistics.groupingBatchProgress
        var waited = false
        while true {
            if let token = await library.settledAuthoritativeServerSyncRead() {
                if waited { plog("📚 Paged commit: the catalog settled source=\(LogRedactionPolicy.digest(sourceID))") }
                return token
            }
            // 冻不出视图时目录整个读不了（上次重建没做完就退出了），重建一样在往前走。
            if let mirror, mirror.statistics.groupingBatchProgress != progress {
                progress = mirror.statistics.groupingBatchProgress
                deadline = ContinuousClock.now + patience
                notePagedWorkProgress(sourceID: sourceID, generation: generation)
            }
            guard library.catalogHost != nil || scanCatalogLookup(library) != nil,
                  ContinuousClock.now < deadline, !Task.isCancelled,
                  isCurrentScan(sourceID, generation: generation) else { return nil }
            if !waited {
                waited = true
                plog("📚 Paged commit: waiting for the catalog to settle source=\(LogRedactionPolicy.digest(sourceID))")
            }
            try? await Task.sleep(for: .milliseconds(250))
        }
    }

    /// 分页服务器目录收尾的对账(`stagingStore.delta` + 层级索引 + 这个源此刻已有的 id):等中间页的写被目录确认后,
    /// 在目录的一个稳定版本里按 500 首一批流式比对暂存表。
    func preparePagedCatalogCommitFromCatalogOrModel(
        sourceID: String, generation: Int, library: MusicLibrary,
        stagingStore: PagedSongCatalogStagingStore, enrichment: ServerCatalogEnrichment?
    ) async throws -> (delta: PagedSongCatalogStageDelta, index: SourceSyncIndex, existingIDs: Set<String>, fromCatalog: Bool) {
        if !library.isUsable { await library.whenUsable() }
        if let writes = library.catalogHost?.pendingWrites {
            let deadline = ContinuousClock.now + .seconds(300)
            var inFlight = writes.pendingCount
            var lastProgress = ContinuousClock.now
            while writes.pendingCount > 0, ContinuousClock.now < deadline {
                if await writes.waitUntilAcknowledged(through: writes.lastSequence, timeout: .seconds(5)) { break }
                let now = writes.pendingCount
                if now < inFlight {
                    inFlight = now
                    lastProgress = ContinuousClock.now
                } else if ContinuousClock.now - lastProgress >= .seconds(30) {
                    break
                }
            }
        }
        var lastError: Error?
        for _ in 0..<3 {
            try Task.checkCancellation()
            guard isCurrentScan(sourceID, generation: generation) else { throw CancellationError() }
            guard let token = await settledCatalogReadForPagedCommit(sourceID: sourceID, generation: generation, library: library),
                  let lookup = scanCatalogLookup(library) else {
                lastError = LibraryCatalogReaderError.unavailable
                break
            }
            let publishedIndex = syncStates[sourceID]?.index ?? SourceSyncIndex()
            let admits = Self.deviceExclusionFilter(
                exclusions: library.deviceLocalExcludedSongIdentities,
                prefix: library.sourceIdentityResolver?(sourceID)
            )
            let catalog = lookup.catalog
            let worker = Task.detached(priority: .utility) { () throws -> (PagedSongCatalogStageDelta, SourceSyncIndex, Set<String>) in
                try Task.checkCancellation()
                let (delta, existingIDs) = try catalog.readingOneVersion { version -> (PagedSongCatalogStageDelta, Set<String>) in
                    var existingIDs = Set<String>()
                    try version.forEachScanStartEntry(sourceID: sourceID, excluding: [], admits: admits) { entry in
                        existingIDs.insert(entry.id)
                        return true
                    }
                    let delta = try stagingStore.delta(
                        sourceID: sourceID, existingCount: existingIDs.count, enrichment: enrichment
                    ) { batchIDs in
                        let rows = try version.regroupRows(ids: batchIDs)
                        var byID: [String: Song] = [:]
                        byID.reserveCapacity(rows.count)
                        for (id, row) in rows where row.song.sourceID == sourceID && admits(row.song) {
                            byID[id] = row.song
                        }
                        return byID
                    }
                    return (delta, existingIDs)
                }.value
                let index = try stagingStore.loadHierarchyIndex(sourceID: sourceID, reusing: publishedIndex)
                return (delta, index, existingIDs)
            }
            do {
                let (delta, index, existingIDs) = try await withTaskCancellationHandler {
                    try await worker.value
                } onCancel: {
                    worker.cancel()
                }
                guard isCurrentScan(sourceID, generation: generation) else { throw CancellationError() }
                if library.authoritativeServerSyncReadToken() == token {
                    return (delta, index, existingIDs, true)
                }
            } catch let error as PagedSongCatalogStagingError {
                throw error
            } catch where OperationCancellationPolicy.isCancellation(error) {
                throw error
            } catch {
                lastError = error
                break
            }
        }
        throw lastError ?? SourceError.connectionFailed("Unable to prepare paged catalogue commit from LibraryCatalog")
    }

    // MARK: The end

    /// 目录收尾提交在未装载旧模型时走 `prepareScanCommitWithoutTheModel`,已装载过渡期走 `addSongs`(Wave B1 已直达目录)。
    func committedScanWithoutTheModel(
        _ prepared: MusicLibrary.PreparedIncomingSongs, sourceID: String, generation: Int, catalogCommit: Bool, prunes: Bool,
        keeping kept: Set<String>?, mergeServerCatalogRows: Bool = false, scope: (fingerprint: String?, directories: [String]),
        library: MusicLibrary, sourceStore: SourcesStore
    ) async throws -> Bool {
        guard catalogCommit else { return false }
        func stillCurrent() throws {
            guard isCurrentScan(sourceID, generation: generation) else { throw CancellationError() }
            if let fingerprint = scope.fingerprint {
                try checkSourceScope(sourceID: sourceID, directories: scope.directories, scopeFingerprint: fingerprint, sourceStore: sourceStore)
            }
        }
        if let preparation = await library.prepareScanCommitWithoutTheModel(
            prepared, sourceID: sourceID, prunes: prunes, authoritativeIncomingIDs: kept,
            mergeServerCatalogRows: mergeServerCatalogRows
        ) {
            try stillCurrent()
            if library.applyPreparedIncomingSongs(preparation) { return true }
        }
        guard prunes else { return false }
        return try await committedLargePruneInBatches(
            prepared, sourceID: sourceID, generation: generation, keeping: kept,
            mergeServerCatalogRows: mergeServerCatalogRows, library: library, fence: { try stillCurrent() }
        )
    }

    // MARK: After the scan

    nonisolated static func artistArtworkCatalogNeedsUpdate(
        current: SourceArtistArtworkCatalog?, next: SourceArtistArtworkCatalog
    ) -> Bool {
        next != current && (current != nil || !next.candidatesByDirectory.isEmpty)
    }

    nonisolated static func deduplicatingLatestSongs(_ songs: [Song]) -> [Song] {
        guard songs.count > 1 else { return songs }
        var latestByID: [String: Song] = [:]
        latestByID.reserveCapacity(songs.count)
        for song in songs { latestByID[song.id] = song }
        guard latestByID.count < songs.count else { return songs }
        var seen = Set<String>(minimumCapacity: latestByID.count)
        return songs.compactMap { seen.insert($0.id).inserted ? latestByID[$0.id] : nil }
    }

    // MARK: The walk's own counts

    struct FileWalkKnownSongs {
        // crash-pattern: allow library-array-property 目录起步时恒为空数组,走查结束即放掉
        let songs: [Song]
        // crash-pattern: allow library-array-property 本机删掉的文件分段,以本机移除表为界
        let hidden: [Song]
        let catalog: ScanExistingSongsFromCatalog?

        var ids: Set<String> {
            guard let catalog else { return Set(songs.lazy.map(\.id)) }
            var ids = Set<String>(minimumCapacity: catalog.start.libraryRowCount + hidden.count)
            catalog.start.forEachLibraryID { ids.insert($0) }
            for song in hidden { ids.insert(song.id) }
            return ids
        }

        var libraryCount: Int { catalog?.start.libraryRowCount ?? songs.count - hidden.count }

        // 直接遍历起步索引，正常走查只为缺失行分配空间。重复的隐藏条目只计一次。
        func deletionDecision(
            walkedIDs: Set<String>?, snapshot: [Song], previousCounts: [String: Int], previousRevision: String?,
            resumed: Bool = false, emptyListingFloor: Int = ServerCatalogDeletionConfirmationPolicy.emptyListingFloor
        ) async -> (plan: ServerCatalogDeletionConfirmationPolicy.Plan, kept: Set<String>?, reconciliation: SourceSyncReconciliation?) {
            let start = catalog?.start
            let hidden = hidden
            let songs = songs
            return await Task.detached(priority: .utility) {
                let observed = walkedIDs ?? Set(snapshot.lazy.map(\.id))
                var missing: Set<String> = []
                let count: Int
                if let start {
                    start.forEachLibraryID { if !observed.contains($0) { missing.insert($0) } }
                    var extra: Set<String> = []
                    for song in hidden {
                        if let position = start.position(of: song.id), start.isLibraryRow(at: position) { continue }
                        extra.insert(song.id)
                        if !observed.contains(song.id) { missing.insert(song.id) }
                    }
                    count = start.libraryRowCount + extra.count
                } else {
                    let known = Set(songs.lazy.map(\.id))
                    count = known.count
                    missing = known.subtracting(observed)
                }
                let plan = ServerCatalogDeletionConfirmationPolicy.plan(
                    missing: missing, existingCount: count, listedNothing: observed.isEmpty, previousMissingCounts: previousCounts,
                    previousEvidenceRevision: previousRevision, currentRevision: UUID().uuidString, authority: .authoritative,
                    emptyListingFloor: emptyListingFloor
                )
                for image in (start?.partlyRemovedCueImages(removing: plan.confirmedDeletionSongIDs) ?? []).prefix(20) {
                    plog("⚠️ CUE image id=\(RemoteLocationFingerprint.key(image.path)) loses \(image.removed) track(s) and keeps \(image.kept) at the end of this scan (resumed=\(resumed))")
                }
                let kept = plan.hasPendingConfirmations ? observed.union(plan.pendingSongIDs) : nil
                let reconciliation = plan.holdsMassDisappearance ? SourceSyncReconciliation(
                    kind: .serverCatalogMassDisappearance,
                    unresolvedStableKeys: Array(plan.pendingSongIDs), detectedAt: Date()
                ) : nil
                return (plan, kept, reconciliation)
            }.value
        }

        func removesAny(notIn kept: Set<String>, pruning: Bool) async -> Bool {
            let songs = songs
            let count = libraryCount
            guard let catalog else {
                return await Task.detached(priority: .utility) {
                    pruning && songs.prefix(count).contains { !kept.contains($0.id) }
                }.value
            }
            let start = catalog.start
            return await Task.detached(priority: .utility) {
                var removes = false
                if pruning { start.forEachLibraryID { if !removes, !kept.contains($0) { removes = true } } }
                return removes
            }.value
        }
    }
}
