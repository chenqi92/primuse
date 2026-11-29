import Foundation
import PrimuseKit

// MARK: - 歌曲模型不在内存里时的一轮扫描(S7f)

/// 一轮扫描要知道「这个源扫描开始时已有哪些歌」(拿来跳过没变的文件、沿用 id、算这一轮少了哪些)。歌曲模型在内存里时
/// 它来自整库数组,一点不变。不在时(真放掉之后、这次启动没装):
/// - 按目录列文件的整源走查(本机文件夹、WebDAV / SMB / FTP / SFTP、网盘的整源走查)从曲库目录的一个版本起步
///   (`fileWalkCatalogStart`):每首只留 id、路径与几样标记(`ScanStartIndex`),整首歌在走查进到那个目录时现取;
///   收尾的剪枝按 S7a 的事先读好的那一份落地(`committedScanWithoutTheModel`),答不了照原来那样等模型装好再提交。
/// - 别的走法(服务器目录、群晖、增量同步、单个文件夹重扫、百度网盘快照)在要读整库数组的那一刻先把模型
///   占回来(`songModelForScan`),读到的是真的数组 —— 不再像以前那样读到空数组、把每个文件都当成新的。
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

    /// 整源文件走查在歌曲模型不在内存里时的「已有的歌」:能从目录起步时返回目录那一份(走查经它问,`knownExisting`
    /// 不用读);模型在内存里时返回 nil、什么都不做。这一轮走不了目录(不是整源文件走查、要走增量同步、目录答不了、读失败)
    /// 时先占住模型再返回 nil,调用方照原样读整库数组。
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
        // 这台设备移除了的行目录里可能还在(别的设备的快照带来的),整库数组里没有:同 `admittedOutsideTheModel` 筛掉。
        let exclusions = library.deviceLocalExcludedSongIdentities
        let prefix = library.sourceIdentityResolver?(sourceID)
        let admits: @Sendable (Song) -> Bool = { song in
            exclusions.isEmpty || LibrarySongAdmissionPolicy.verdict(
                for: song, prefix: prefix, tombstones: [], deviceExclusions: exclusions
            ) != .blockedByDeviceExclusion
        }
        let read = await Task.detached(priority: .utility) { () -> ScanStartIndex? in
            try? Self.readScanStart(
                catalog: catalog, sourceID: sourceID, pending: pending, resumeSongs: resumeSongs,
                hiddenTracks: hiddenTracks, excluded: collectionOnlyIDs, admits: admits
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

    /// 这一轮不从目录起步的理由;nil = 可以。只有整源的文件走查从目录起步:按服务器目录提交的源、服务器目录的扫描、
    /// 百度网盘快照、单个文件夹重扫、要走增量同步(或只做增量)的这一轮都不。
    nonisolated static func fileWalkCatalogStartRefusal(
        source: MusicSource, connector: any MusicSourceConnector, state: SourceSyncState?, folderRoots: Set<String>?,
        mode: SourceSyncMode, checkpoint: ScanCheckpoint?, scopeFingerprint: String
    ) -> String? {
        if source.type.isServerLibrary || source.type == .upnp { return "the source commits a server catalogue" }
        if connector is any SongScanningConnector { return "a server catalogue scan" }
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
        catalog: LibraryCatalog, sourceID: String, pending: [String: LibrarySongOverlay.Lookup],
        resumeSongs: [Song], hiddenTracks: [Song], excluded: Set<String>, admits: (Song) -> Bool = { _ in true }
    ) throws -> ScanStartIndex {
        if pending.values.contains(where: { if case .renamed = $0 { return true } else { return false } }) {
            throw LibraryCatalogReaderError.unavailable
        }
        var start = ScanStartIndex(sourceID: sourceID, matchesOriginalPaths: true)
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

    // MARK: The end

    /// 收尾要不要先等模型装好(`completeScan` 开头):模型不在内存里时,文件走查的提交在目录答得了(小状态落得了盘、前面没有
    /// 排着的突变)时不等 —— 它不读整库数组,剪枝按目录的一个版本落地(`committedScanWithoutTheModel`);别的提交照旧等。
    static func scanEndWaitsForTheModel(isFileWalk: Bool, library: MusicLibrary) -> Bool {
        !isFileWalk || !library.appliesIncomingSongsWithoutTheModel
    }

    /// 文件走查收尾的那一次提交在歌曲模型不在内存里时按 id 落地,返回 true(调用方不再 `addSongs`)。模型在内存里、不是文件
    /// 走查时立刻 false,照原路。事先读好那一份(`prepareScanCommitWithoutTheModel`),读的这一会儿扫描被取代、范围改了就按
    /// 取消收场;读不好、落地前核对不上就照原来那样等模型装好,返回 false,调用方按原路(装好的模型)提交。
    func committedScanWithoutTheModel(
        _ prepared: MusicLibrary.PreparedIncomingSongs, sourceID: String, generation: Int, fileWalk: Bool, prunes: Bool,
        keeping kept: Set<String>?, scope: (fingerprint: String?, directories: [String]),
        library: MusicLibrary, sourceStore: SourcesStore
    ) async throws -> Bool {
        guard !library.isReady, fileWalk else { return false }
        func stillCurrent() throws {
            guard isCurrentScan(sourceID, generation: generation) else { throw CancellationError() }
            if let fingerprint = scope.fingerprint {
                try checkSourceScope(sourceID: sourceID, directories: scope.directories, scopeFingerprint: fingerprint, sourceStore: sourceStore)
            }
        }
        if let preparation = await library.prepareScanCommitWithoutTheModel(
            prepared, sourceID: sourceID, prunes: prunes, authoritativeIncomingIDs: kept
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

    /// 扫描收尾那一趟(歌手图目录、文件夹歌单、服务端歌单与喜欢)占不占歌曲模型。模型在内存里时照旧占(立刻拿到)。不在时
    /// 只在真有要模型的活时占:这个源的歌手图目录变了(整源改写歌手图引用)、源上有文件夹歌单要重算、服务器源的歌单与喜欢;
    /// 都没有时不占 —— 原来不管有没有活都占,一轮扫描收尾就把模型装回来。歌手图目录变没变按收尾那一趟同样的算法在主线程外
    /// 先算一遍,与存着的(小状态)比。
    func postScanMaintenanceHold(
        _ library: MusicLibrary, source: MusicSource, syncState: SourceSyncState?, folderPlaylists: Bool
    ) async -> MusicLibrary.SongModelHold? {
        guard !library.isReady else { return await library.holdSongModel(.scan) }
        var reasons: [String] = []
        if source.type.isServerLibrary { reasons.append("server playlists and favourites") }
        if folderPlaylists, !library.folderPlaylistBindings(for: source).isEmpty { reasons.append("folder playlists") }
        if let syncState {
            let catalog = await Task.detached(priority: .utility) {
                let built = SourceArtistArtworkCatalog(sourceID: source.id, index: syncState.index)
                return built.candidatesByDirectory.isEmpty
                    ? SourceArtistArtworkCatalog(sourceID: source.id, index: SourceSyncIndex())
                    : built
            }.value
            if library.automaticArtistArtworkCatalogsBySource[source.id] != catalog { reasons.append("artist artwork catalogue changed") }
        }
        guard !reasons.isEmpty else {
            plog("🧠 S7f: post-scan maintenance source=\(LogRedactionPolicy.digest(source.id)) runs without the song model")
            return nil
        }
        plog("🧠 S7f: post-scan maintenance source=\(LogRedactionPolicy.digest(source.id)) takes the song model (\(reasons.joined(separator: ", ")))")
        return await library.holdSongModel(.scan)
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
