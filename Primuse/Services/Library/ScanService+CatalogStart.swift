import Foundation
import PrimuseKit

// MARK: - 歌曲模型不在内存里时的一轮扫描(S7f / S7g)

/// 一轮扫描要知道「这个源扫描开始时已有哪些歌」(拿来跳过没变的文件、沿用 id、算这一轮少了哪些)。歌曲模型在内存里时
/// 它来自整库数组,一点不变。不在时(真放掉之后、这次启动没装):
/// - 按目录列文件的整源走查、不向连接器直接传整库数组的服务器走查(`SongScanningConnector`),从曲库目录的一个版本起步
///   (`fileWalkCatalogStart`);分页暂存的服务器目录扫描(`ResumablePagedSongCatalogConnector`)也从目录的一个版本取开始索引与
///   收尾对账(`pagedCatalogStart` / `preparePagedCatalogCommitFromCatalog`);收尾剪枝走 `committedScanWithoutTheModel`。
/// - 仍要直接读整库数组的走法(向连接器传已有歌曲数组的扫描、群晖、增量同步、单个文件夹重扫、百度网盘快照)在要读整库数组的那一刻
///   先把模型占回来(`songModelForScan`),读到的是真的数组 —— 不再像以前那样读到空数组、把每个文件都当成新的。
/// 「答不了」不当成「没有」:目录读不出、读不全时照旧占模型读数组,收尾答不了时照旧等模型。
extension ScanService {
    /// 这一轮扫描中途为读整库数组占的歌曲模型,随扫描任务一起放手(`endLateSongModelHold`)。按扫描服务、源记。
    @MainActor private final class LateSongModelHolds {
        static let shared = LateSongModelHolds()
        var holds: [String: (generation: Int, hold: MusicLibrary.SongModelHold)] = [:]
    }

    private func lateHoldKey(_ sourceID: String) -> String { "\(ObjectIdentifier(self).hashValue)#\(sourceID)" }

    /// 模型此刻不在内存里时先占住它(装好才返回),这一轮扫描结束时放手;返回模型此刻在不在内存里。在内存里时什么都不做。
    /// 占了也装不回来(返回 false)时调用方读到的是空数组 —— 与以前不占时一样。
    func songModelForScan(_ library: MusicLibrary, sourceID: String, generation: Int) async -> Bool {
        guard !library.isReady else { return true }
        let key = lateHoldKey(sourceID)
        if LateSongModelHolds.shared.holds[key]?.generation != generation {
            LateSongModelHolds.shared.holds[key]?.hold.end()
            LateSongModelHolds.shared.holds[key] = nil
            plog("🧠 S7f: scan source=\(LogRedactionPolicy.digest(sourceID)) takes the song model to read the library arrays")
            let hold = await library.holdSongModel(.scan)
            guard isCurrentScan(sourceID, generation: generation) else {
                hold.end()
                return library.isReady
            }
            LateSongModelHolds.shared.holds[key] = (generation, hold)
        }
        return library.isReady
    }

    func endLateSongModelHold(sourceID: String, generation: Int) {
        let key = lateHoldKey(sourceID)
        guard let entry = LateSongModelHolds.shared.holds[key], entry.generation == generation else { return }
        entry.hold.end()
        LateSongModelHolds.shared.holds[key] = nil
    }

    // MARK: The start

    /// 这台设备移除了的行在目录里可能还在(别的设备的快照带来的),整库数组里没有:同 `admittedOutsideTheModel` 筛掉。
    nonisolated static func deviceExclusionFilter(
        exclusions: Set<String>, prefix: String?
    ) -> @Sendable (Song) -> Bool {
        { song in
            exclusions.isEmpty || LibrarySongAdmissionPolicy.verdict(
                for: song, prefix: prefix, tombstones: [], deviceExclusions: exclusions
            ) != .blockedByDeviceExclusion
        }
    }

    /// 整源走查在歌曲模型不在内存里时的「已有的歌」:能从目录起步时返回目录那一份(走查经它问,`knownExisting`
    /// 不用读);模型在内存里时返回 nil、什么都不做。这一轮走不了目录(要向连接器传已有歌曲数组、增量同步、单个文件夹重扫、
    /// 百度网盘快照、目录答不了、读失败)时先占住模型再返回 nil,调用方照原样读整库数组。
    ///
    /// 目录那一份是一个版本:先在主线程上取路上的写(还没被目录确认的),再在主线程外的一个读事务里按库内顺序读这个源;
    /// 路上的写盖在目录的行上(路上删掉的不算、路上新写入的补在后面),所以开始时在库里的歌一首不漏。顺序同交给走查的那份
    /// 数组:续扫带回来的行、曲库里这个源的歌、本机删掉的文件分段。
    func fileWalkCatalogStart(
        source: MusicSource, connector: any MusicSourceConnector, library: MusicLibrary, generation: Int,
        folderRoots: Set<String>?, mode: SourceSyncMode, checkpoint: ScanCheckpoint?, scopeFingerprint: String,
        resumeSongs: [Song], hiddenTracks: [Song], collectionOnlyIDs: Set<String>
    ) async -> ScanExistingSongsFromCatalog? {
        guard !library.isReady else { return nil }
        if let why = Self.fileWalkCatalogStartRefusal(
            source: source, connector: connector, state: syncStates[source.id], folderRoots: folderRoots, mode: mode,
            checkpoint: checkpoint, scopeFingerprint: scopeFingerprint
        ) {
            plog("🧠 S7f: scan source=\(LogRedactionPolicy.digest(source.id)) does not start from the catalog (\(why))")
            _ = await songModelForScan(library, sourceID: source.id, generation: generation)
            return nil
        }
        let started = ContinuousClock.now
        guard library.appliesIncomingSongsWithoutTheModel, let lookup = library.lookupOutsideTheModel else {
            plog("🧠 S7f: scan source=\(LogRedactionPolicy.digest(source.id)) does not start from the catalog (the catalog cannot answer now)")
            _ = await songModelForScan(library, sourceID: source.id, generation: generation)
            return nil
        }
        let sourceID = source.id
        let pending = lookup.pendingWrites.pendingLookups()
        let catalog = lookup.catalog
        let admits = Self.deviceExclusionFilter(
            exclusions: library.deviceLocalExcludedSongIdentities,
            prefix: library.sourceIdentityResolver?(sourceID)
        )
        let matchesOriginalPaths = !(connector is any SongScanningConnector)
        let read = await Task.detached(priority: .utility) { () -> ScanStartIndex? in
            try? Self.readScanStart(
                catalog: catalog, sourceID: sourceID, matchesOriginalPaths: matchesOriginalPaths, pending: pending,
                resumeSongs: resumeSongs, hiddenTracks: hiddenTracks, excluded: collectionOnlyIDs, admits: admits
            )
        }.value
        guard isCurrentScan(source.id, generation: generation) else { return nil }
        guard let start = read, lookup.pendingWrites.answersLikeMemory, library.lookupOutsideTheModel != nil else {
            plog("🧠 S7f: scan source=\(LogRedactionPolicy.digest(source.id)) does not start from the catalog (the start read failed)")
            _ = await songModelForScan(library, sourceID: source.id, generation: generation)
            return nil
        }
        let elapsed = Int((ContinuousClock.now - started) / .milliseconds(1))
        plog("🧠 S7f: scan source=\(LogRedactionPolicy.digest(source.id)) starts from the catalog songs=\(start.count) "
             + "library=\(start.libraryRowCount) inFlight=\(pending.count) ms=\(elapsed)")
        return ScanExistingSongsFromCatalog(
            start: start, overrides: resumeSongs + hiddenTracks, catalog: catalog, pendingWrites: lookup.pendingWrites
        )
    }

    /// 这一轮不从目录起步的理由;nil = 可以。要向连接器直接传已有歌曲数组的扫描、百度网盘快照、单个文件夹重扫、
    /// 要走增量同步(或只做增量)的这一轮不从目录起步。
    nonisolated static func fileWalkCatalogStartRefusal(
        source: MusicSource, connector: any MusicSourceConnector, state: SourceSyncState?, folderRoots: Set<String>?,
        mode: SourceSyncMode, checkpoint: ScanCheckpoint?, scopeFingerprint: String
    ) -> String? {
        if connector is any ExistingSongAwareScanningConnector { return "an existing-song-aware scan" }
        if connector is any ResumableSnapshotMusicSourceConnector { return "a snapshot source" }
        if folderRoots != nil { return "a folder rescan" }
        if checkpoint?.isQuickOnly == true || (checkpoint == nil && mode == .quick) { return "a quick-only refresh" }
        // 同 `scanConnectorSource` 里要不要先走增量同步的那几条(这类连接器的工作状态就是存着的同步状态)。
        let scoped = state.flatMap { $0.matchesScope(sourceID: source.id, scopeFingerprint: scopeFingerprint) ? $0 : nil }
        if checkpoint?.permitsStatefulRefresh != false, mode != .deep, connector is any IncrementalMusicSourceConnector,
           let scoped, scoped.isUsable(sourceID: source.id, scopeFingerprint: scopeFingerprint),
           !SourceSyncFolderTopologyPolicy.requiresRebuild(sourceType: source.type, state: scoped),
           !scoped.cursors.isEmpty {
            return "an incremental refresh"
        }
        return nil
    }

    /// 在目录的一个版本里读这个源的开始索引,盖上路上的写。路上有改名(id 换了)的写时不这样读(抛出,调用方占模型)。
    nonisolated static func readScanStart(
        catalog: LibraryCatalog, sourceID: String, matchesOriginalPaths: Bool = true,
        pending: [String: LibrarySongOverlay.Lookup],
        resumeSongs: [Song], hiddenTracks: [Song], excluded: Set<String>, admits: (Song) -> Bool = { _ in true }
    ) throws -> ScanStartIndex {
        if pending.values.contains(where: { if case .renamed = $0 { return true } else { return false } }) {
            throw LibraryCatalogReaderError.unavailable
        }
        var start = ScanStartIndex(sourceID: sourceID, matchesOriginalPaths: matchesOriginalPaths)
        for song in resumeSongs { start.append(song, isLibraryRow: false) }
        var seen = Set<String>()
        _ = try catalog.readingOneVersion { version in
            try version.forEachScanStartEntry(sourceID: sourceID, excluding: excluded, admits: admits) { entry in
                switch pending[entry.id] {
                case .deleted?:
                    break
                case .present(let song)?:
                    seen.insert(entry.id)
                    if song.sourceID == sourceID, admits(song) { start.append(song, isLibraryRow: true) }
                default:
                    start.append(id: entry.id, filePath: entry.filePath, isCueTrack: entry.isCueTrack,
                                 isDiscImageTrack: entry.isDiscImageTrack, isLibraryRow: true)
                }
                return true
            }
        }
        // 路上新写入、目录还没有的这个源的行(或者从别的源挪过来的)补在后面,按 id 排(没有库内位置可依)。
        for (id, lookup) in pending.sorted(by: { $0.key < $1.key }) where !seen.contains(id) && !excluded.contains(id) {
            if case .present(let song) = lookup, song.sourceID == sourceID, admits(song) { start.append(song, isLibraryRow: true) }
        }
        for song in hiddenTracks { start.append(song, isLibraryRow: false) }
        return start
    }

    // MARK: Paged server catalogue scans (S7g)

    /// 分页服务器目录扫描开头那一份「已有的歌」(S7g):模型在内存里时就是 `IndexedSongSnapshot`;不在时只留 `ScanStartIndex`
    /// (按 id 看在不在、带回 Subsonic 迁过 id 的旧行),每一页用到已有整首歌来合并本机编辑时按页内 id 批量从目录取,中途
    /// 目录答不了就升回占模型读数组 —— 不丢本机编辑,也不把「答不了」当成「新歌」。
    struct PagedCatalogSeed {
        enum Backing {
            case snapshot(IndexedSongSnapshot)
            case catalog(start: ScanStartIndex, excluded: Set<String>, admits: @Sendable (Song) -> Bool)
        }
        var backing: Backing
        // crash-pattern: allow song-id-collection-property 仅 Subsonic 源一轮分页扫描期间的单源 ID 沿用表(受 SubsonicCatalogPagingPolicy 上限约束,收尾前 clear 清空)
        var songIDsByServerSongID: [String: String]

        func contains(_ id: String) -> Bool {
            switch backing {
            case .snapshot(let snapshot): snapshot[id] != nil
            case .catalog(let start, _, _): start.contains(id)
            }
        }

        mutating func clear() {
            backing = .snapshot(IndexedSongSnapshot([]))
            songIDsByServerSongID = [:]
        }
    }

    func preparePagedCatalogSeedFromCatalogOrModel(
        source: MusicSource, library: MusicLibrary, generation: Int
    ) async -> PagedCatalogSeed {
        let collectionOnlyIDs = CollectionOnlySongStore.shared.songIDs(forSourceID: source.id)
        if !library.isReady, library.appliesIncomingSongsWithoutTheModel, let lookup = library.lookupOutsideTheModel {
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
            if !isCurrentScan(source.id, generation: generation) {
                return PagedCatalogSeed(backing: .snapshot(IndexedSongSnapshot([])), songIDsByServerSongID: [:])
            }
            if let (start, carried) = read, lookup.pendingWrites.answersLikeMemory, library.lookupOutsideTheModel != nil {
                let elapsed = Int((ContinuousClock.now - started) / .milliseconds(1))
                plog("🧠 S7g: paged scan source=\(LogRedactionPolicy.digest(source.id)) starts from the catalog "
                     + "songs=\(start.count) inFlight=\(pending.count) ms=\(elapsed)")
                return PagedCatalogSeed(
                    backing: .catalog(start: start, excluded: collectionOnlyIDs, admits: admits),
                    songIDsByServerSongID: carried
                )
            }
            plog("🧠 S7g: paged scan source=\(LogRedactionPolicy.digest(source.id)) start read fell back to the song model")
        }
        let (snapshot, carried) = await preparePagedCatalogSeed(source: source, library: library)
        return PagedCatalogSeed(backing: .snapshot(snapshot), songIDsByServerSongID: carried)
    }

    /// 一页分页目录里要与已有行合并的那几首(`seed.contains`):目录作答时按页内 id 在后台批量取(最多一页 500 首);
    /// 目录答不了就升回占模型读数组,保证本机编辑不会在预览页里漏掉。
    func existingSongsForPagedPage(
        ids: [String], seed: inout PagedCatalogSeed, source: MusicSource, library: MusicLibrary, generation: Int
    ) async -> [String: Song] {
        let knownIDs = ids.filter { seed.contains($0) }
        guard !knownIDs.isEmpty else { return [:] }
        switch seed.backing {
        case .snapshot(let snapshot):
            var result: [String: Song] = [:]
            result.reserveCapacity(knownIDs.count)
            for id in knownIDs { if let song = snapshot[id] { result[id] = song } }
            return result
        case .catalog(_, let excluded, let admits):
            if let lookup = library.lookupOutsideTheModel, lookup.pendingWrites.answersLikeMemory {
                let sourceID = source.id
                if let fetched = await Task.detached(priority: .utility, operation: { () -> [String: Song]? in
                    guard let rows = try? lookup.songs(ids: knownIDs) else { return nil }
                    var byID: [String: Song] = [:]
                    byID.reserveCapacity(rows.count)
                    for case let song? in rows where song.sourceID == sourceID && !excluded.contains(song.id) && admits(song) {
                        byID[song.id] = song
                    }
                    return byID
                }).value, lookup.pendingWrites.answersLikeMemory {
                    return fetched
                }
            }
            // 目录中途答不了:升回占模型读数组,这一页与后面的页都照数组答。
            let (snapshot, carried) = await preparePagedCatalogSeed(source: source, library: library)
            seed.backing = .snapshot(snapshot)
            if seed.songIDsByServerSongID.isEmpty { seed.songIDsByServerSongID = carried }
            var result: [String: Song] = [:]
            result.reserveCapacity(knownIDs.count)
            for id in knownIDs { if let song = snapshot[id] { result[id] = song } }
            return result
        }
    }

    /// 预览页要筛掉「库里已经是这个样子」的行:模型不在内存里时按页内 id 在后台一次取完再比,不在主线程上逐首查 SQLite。
    func filterChangedPagedPreviewSongs(_ stagedPageSongs: [Song], library: MusicLibrary) async -> [Song] {
        guard !stagedPageSongs.isEmpty else { return [] }
        guard !library.isReady, let lookup = library.lookupOutsideTheModel, lookup.pendingWrites.answersLikeMemory else {
            return stagedPageSongs.filter { !library.matchesStoredSong($0) }
        }
        let ids = stagedPageSongs.map(\.id)
        guard let storedList = await Task.detached(priority: .utility, operation: { try? lookup.songs(ids: ids) }).value,
              storedList.count == stagedPageSongs.count else {
            return stagedPageSongs.filter { !library.matchesStoredSong($0) }
        }
        var changed: [Song] = []
        for (song, stored) in zip(stagedPageSongs, storedList) {
            guard let stored else {
                changed.append(song)
                continue
            }
            if stored == song { continue }
            var prepared = song
            if MusicLibrary.sharesGroupingInputs(stored, prepared) {
                prepared.albumID = stored.albumID
                prepared.artistID = stored.artistID
            } else {
                MusicLibrary.fillDerivedIDs(&prepared, configuration: library.artistNameConfiguration)
            }
            library.applyAutomaticArtistArtwork(to: &prepared)
            if stored != prepared { changed.append(song) }
        }
        return changed
    }

    /// 分页服务器目录收尾的对账(`stagingStore.delta` + 层级索引 + 这个源此刻已有的 id):模型不在内存里时等中间页的写被目录确认,
    /// 在目录的一个稳定版本里按 500 首一批流式比对暂存表;答不了就回退到占模型走 `preparePagedCatalogCommit`。
    func preparePagedCatalogCommitFromCatalogOrModel(
        sourceID: String, generation: Int, library: MusicLibrary,
        stagingStore: PagedSongCatalogStagingStore, enrichment: ServerCatalogEnrichment?
    ) async throws -> (delta: PagedSongCatalogStageDelta, index: SourceSyncIndex, existingIDs: Set<String>, fromCatalog: Bool) {
        if !library.isReady, library.appliesIncomingSongsWithoutTheModel, let writes = library.catalogHost?.pendingWrites {
            let deadline = ContinuousClock.now + .seconds(300)
            var inFlight = writes.pendingCount
            var lastProgress = ContinuousClock.now
            while writes.pendingCount > 0, ContinuousClock.now < deadline, library.appliesIncomingSongsWithoutTheModel {
                if await writes.waitUntilAcknowledged(through: writes.lastSequence, timeout: .seconds(5)) { break }
                let now = writes.pendingCount
                if now < inFlight {
                    inFlight = now
                    lastProgress = ContinuousClock.now
                } else if ContinuousClock.now - lastProgress >= .seconds(30) {
                    break
                }
            }
            for _ in 0..<3 {
                try Task.checkCancellation()
                guard isCurrentScan(sourceID, generation: generation) else { throw CancellationError() }
                guard !library.isReady, library.appliesIncomingSongsWithoutTheModel,
                      let token = await library.settledServerSyncRead(),
                      let lookup = library.lookupOutsideTheModel else { break }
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
                    if library.serverSyncReadToken() == token {
                        return (delta, index, existingIDs, true)
                    }
                } catch let error as PagedSongCatalogStagingError {
                    throw error
                } catch where OperationCancellationPolicy.isCancellation(error) {
                    throw error
                } catch {
                    break
                }
            }
            plog("🧠 S7g: paged scan commit source=\(LogRedactionPolicy.digest(sourceID)) fell back to the song model")
        }
        let (delta, index, existingIDs) = try await preparePagedCatalogCommit(
            sourceID: sourceID, library: library, stagingStore: stagingStore, enrichment: enrichment
        )
        return (delta, index, existingIDs, false)
    }

    // MARK: The end

    /// 收尾要不要先等模型装好(`completeScan` 开头):模型不在内存里时,目录起步的提交在目录答得了(小状态落得了盘、前面没有
    /// 排着的突变)时不等 —— 它不读整库数组,剪枝按目录的一个版本落地(`committedScanWithoutTheModel`);别的提交照旧等。
    static func scanEndWaitsForTheModel(isCatalogCommit: Bool, library: MusicLibrary) -> Bool {
        !isCatalogCommit || !library.appliesIncomingSongsWithoutTheModel
    }

    /// 目录收尾的那一次提交在歌曲模型不在内存里时按 id 落地,返回 true(调用方不再 `addSongs`)。模型在内存里、不是目录提交时
    /// 立刻 false,照原路。事先读好那一份(`prepareScanCommitWithoutTheModel`),读的这一会儿扫描被取代、范围改了就按取消收场;
    /// 读不好、落地前核对不上就照原来那样等模型装好,返回 false,调用方按原路(装好的模型)提交。
    func committedScanWithoutTheModel(
        _ prepared: MusicLibrary.PreparedIncomingSongs, sourceID: String, generation: Int, catalogCommit: Bool, prunes: Bool,
        keeping kept: Set<String>?, mergeServerCatalogRows: Bool = false, scope: (fingerprint: String?, directories: [String]),
        library: MusicLibrary, sourceStore: SourcesStore
    ) async throws -> Bool {
        guard !library.isReady, catalogCommit else { return false }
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
        plog("🧠 S7f: scan commit source=\(LogRedactionPolicy.digest(sourceID)) waits for the song model as before")
        await library.whenReady()
        try stillCurrent()
        return false
    }

    // MARK: After the scan

    /// 歌手图目录算不算真变了:原本就没存过、这次算出来也是空的(服务器源、没有歌手图的文件源永远如此)不算变化,
    /// 不为一份空表去占模型、重扫一遍整库。之前存过非空目录、这次变空时照算变化(要把旧引用清掉)。
    nonisolated static func artistArtworkCatalogNeedsUpdate(
        current: SourceArtistArtworkCatalog?, next: SourceArtistArtworkCatalog
    ) -> Bool {
        next != current && (current != nil || !next.candidatesByDirectory.isEmpty)
    }

    /// 扫描收尾那一趟(歌手图目录、文件夹歌单、服务端歌单与喜欢)占不占歌曲模型。模型在内存里时照旧占(立刻拿到)。不在时:
    /// 文件夹歌单、服务端歌单与喜欢、观察到的服务端评分与续传都已经走曲库目录(单步答不了时各自按需占模型),这里只在
    /// 这个源的歌手图目录真有变化(要整源改写歌手图引用)时占模型。
    func postScanMaintenanceHold(
        _ library: MusicLibrary, source: MusicSource, syncState: SourceSyncState?
    ) async -> MusicLibrary.SongModelHold? {
        guard !library.isReady else { return await library.holdSongModel(.scan) }
        var reasons: [String] = []
        if let syncState {
            let catalog = await Task.detached(priority: .utility) {
                let built = SourceArtistArtworkCatalog(sourceID: source.id, index: syncState.index)
                return built.candidatesByDirectory.isEmpty
                    ? SourceArtistArtworkCatalog(sourceID: source.id, index: SourceSyncIndex())
                    : built
            }.value
            if Self.artistArtworkCatalogNeedsUpdate(
                current: library.automaticArtistArtworkCatalogsBySource[source.id], next: catalog
            ) {
                reasons.append("artist artwork catalogue changed")
            }
        }
        guard !reasons.isEmpty else {
            plog("🧠 S7g: post-scan maintenance source=\(LogRedactionPolicy.digest(source.id)) runs without the song model")
            return nil
        }
        plog("🧠 S7g: post-scan maintenance source=\(LogRedactionPolicy.digest(source.id)) takes the song model (\(reasons.joined(separator: ", ")))")
        return await library.holdSongModel(.scan)
    }

    /// `SongScanningConnector` 在一轮走查里可能先记一行、收尾富化又改同一行:同 id 留最后一份,保持第一次见到的先后。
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

    /// 走查收尾要的「开始时库里这个源的歌」:数组走的照旧(`knownExisting`,曲库里的行在前、本机删掉的分段在后),
    /// 目录走的从开始索引来(曲库里的行加上本机删掉的分段),只看 id。
    struct FileWalkKnownSongs {
        // crash-pattern: allow library-array-property 就是 `scanConnectorSource` 已经握着的这个源的歌(目录走的为空),走查结束即放掉
        let songs: [Song]
        // crash-pattern: allow library-array-property 本机删掉的文件分段,以本机移除表为界
        let hidden: [Song]
        let catalog: ScanExistingSongsFromCatalog?

        /// 开始时库里这个源的歌与本机删掉的分段的 id(同 `Set(knownExisting.map(\.id))`)。
        var ids: Set<String> {
            guard let catalog else { return Set(songs.lazy.map(\.id)) }
            var ids = Set<String>(minimumCapacity: catalog.start.libraryRowCount + hidden.count)
            catalog.start.forEachLibraryID { ids.insert($0) }
            for song in hidden { ids.insert(song.id) }
            return ids
        }

        /// 开始时库里这个源有几首(不算本机删掉的分段)。
        var libraryCount: Int { catalog?.start.libraryRowCount ?? songs.count - hidden.count }

        /// 剪枝时(`pruning`),开始时库里这个源的歌有没有不在 `kept` 里的(在主线程外看,不剪枝时也照样到后台走一趟)。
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
