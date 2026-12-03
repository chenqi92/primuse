#if os(tvOS)
import CryptoKit
import Foundation
import PrimuseKit

// MARK: - Catalog-backed source counts, scan helpers, snapshot reconciliation, and ID migration

extension TVStore {
    /// 全库(含停用源)每个源的歌曲数:优先用目录 GROUP BY 缓存与 `MusicLibrary` 源计数,不整库遍历 `[Song]`。
    func allSongCountsBySource() -> [String: Int] {
        if let counts = catalogLookups.songCountsBySource() { return counts }
        let counts = library.songCountsBySourceID()
        if !counts.isEmpty { return counts }
        return (try? caughtUpCatalog?.songCountsBySource(.everything)) ?? [:]
    }

    func sourceSongCount(_ sourceID: String) -> Int {
        if let count = allSongCountsBySource()[sourceID] { return count }
        return (try? caughtUpCatalog?.songCount(.source(sourceID))) ?? 0
    }

    func forEachStoredSongInSource(_ sourceID: String, _ body: (Song) -> Bool) {
        guard let catalog = caughtUpCatalog else { return }
        try? catalog.forEachSong(.source(sourceID)) { _, song in
            body(song)
        }
    }

    func storedSongsInSource(_ sourceID: String) -> [Song] {
        var collected: [Song] = []
        forEachStoredSongInSource(sourceID) { song in
            collected.append(song)
            return true
        }
        return collected
    }

    /// 装手机或 iCloud 快照前读电视本机扫过的歌(随新快照留下)。读不全就 nil,这次别装:漏读的歌会随整库替换从目录删掉,
    /// 歌单成员、喜欢、最近播放跟着清掉(局域网发送端会重传,云端下次引导再试)。先等目录落定 —— 路上的写都确认、分组重建
    /// 放掉冻结视图,最多等 `settle`;读或解码出错、读的途中目录换了版本(冻结、不可读、对账、重建)都算没读全。
    func locallyScannedSongs(settle: Duration = .seconds(30)) async -> [Song]? {
        guard !locallyScannedSourceIDs.isEmpty else { return [] }
        let deadline = ContinuousClock.now.advanced(by: settle)
        var token = await library.settledServerSyncRead()
        while token == nil, ContinuousClock.now < deadline, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(200))
            token = await library.settledServerSyncRead()
        }
        guard let token, let catalog = library.catalogHost?.mirror.caughtUpCatalog, !catalog.isFrozenView else {
            plog("⚠️ TVStore: catalog not settled; snapshot install skipped to keep TV-scanned songs")
            return nil
        }
        let sourceIDs = locallyScannedSourceIDs.sorted()
        let readResult: Result<[Song], Error> = await Task.detached(priority: .userInitiated) {
            var collected: [Song] = []
            do {
                for sourceID in sourceIDs {
                    try catalog.forEachSong(.source(sourceID)) { _, song in
                        if Task.isCancelled { return false }
                        collected.append(song)
                        return true
                    }
                    if Task.isCancelled { break }
                }
                return .success(collected)
            } catch {
                return .failure(error)
            }
        }.value
        guard !Task.isCancelled else { return nil }
        let collected: [Song]
        switch readResult {
        case .success(let songs):
            collected = songs
        case .failure(let error):
            plog("⚠️ TVStore: TV-scanned songs unreadable (\(error.localizedDescription)); snapshot install skipped")
            return nil
        }
        guard library.serverSyncReadToken() == token else {
            plog("⚠️ TVStore: catalog changed while reading TV-scanned songs; snapshot install skipped")
            return nil
        }
        return collected
    }

    func firstVisibleAlbum() -> TVAlbum? {
        _ = libraryContentRevision
        _ = albumArtworkPaletteRevision
        if let wall = catalogAlbumWall?.wall, wall.rows.count > 0 {
            let first = wall.rows.element(at: 0)
            if first.songCount > 0 { return albumMapper.map(first) }
        }
        if let catalog = caughtUpCatalog {
            var foundAlbumID: String?
            try? catalog.forEachSong(.visibleMusic) { _, song in
                guard let id = song.albumID, !id.isEmpty else { return true }
                foundAlbumID = id
                return false
            }
            if let id = foundAlbumID, let album = library.visibleAlbum(id: id) {
                return albumMapper.map(album)
            }
        }
        return albums.first(where: { !songIDs(forAlbum: $0.id).isEmpty }) ?? albums.first
    }

    func leadingVisibleSongs(limit: Int) -> [TVSong] {
        _ = libraryContentRevision
        let capped = max(0, min(limit, LibraryScale.maxMaterializedRows))
        guard capped > 0 else { return [] }
        if let catalog = caughtUpCatalog {
            var collected: [Song] = []
            collected.reserveCapacity(capped)
            try? catalog.forEachSong(.visibleMusic) { _, song in
                collected.append(song)
                return collected.count < capped
            }
            let mapper = songMapper
            return collected.map(mapper.map)
        }
        return Array(songs.prefix(capped))
    }

    func standaloneVisibleSongIDs() -> [String] {
        guard let catalog = caughtUpCatalog else { return [] }
        var standalone: [Song] = []
        try? catalog.forEachSong(.visible) { _, song in
            if song.albumID == nil {
                standalone.append(song)
            }
            return standalone.count < LibraryScale.maxMaterializedRows
        }
        return AlbumTrackOrder.sorted(standalone).map(\.id)
    }

    func spokenWordBookMembers(
        bookID: String,
        excludingSongID: String? = nil,
        sourceID: String? = nil
    ) -> [Song] {
        let bookIDs = library.spokenWordBookIDs
        var members: [Song] = []
        if let catalog = caughtUpCatalog {
            let scope = sourceID.map { LibrarySongScope(kinds: [.spokenWord], sourceID: $0) }
                ?? LibrarySongScope(kinds: [.spokenWord])
            try? catalog.forEachSong(scope) { _, song in
                guard song.id != excludingSongID, bookIDs[song.id] == bookID else { return true }
                members.append(song)
                return members.count < LibraryScale.maxMaterializedRows
            }
            return members
        }
        return library.catalogSpokenWordSongs().filter {
            $0.id != excludingSongID
                && (sourceID == nil || $0.sourceID == sourceID)
                && bookIDs[$0.id] == bookID
        }
    }

    /// Ting Reader 进度按章节算出的歌曲 id 在电视上取歌。电视存的是规范化的短 id(`TVScanPipelinePolicy.canonicalSongID`:
    /// 扫描入库与装快照后的迁移都这样存),按长 id 问一首也对不上;没迁移完的长 id 也一并问。nil:目录此刻答不了。
    func tingReaderChapterSongs(sourceID: String, ids: [String]) async -> [Song]? {
        await library.sourceVisibleSongsOffTheMain(sourceID, ids: ids.flatMap { [TVScanPipelinePolicy.canonicalSongID($0), $0] })
    }

    func localPodcastShowMembers(showID: String) -> [Song] {
        let showIDs = library.localPodcastBookIDs
        var members: [Song] = []
        if let catalog = caughtUpCatalog {
            try? catalog.forEachSong(LibrarySongScope(kinds: [.podcast])) { _, song in
                guard showIDs[song.id] == showID else { return true }
                members.append(song)
                return members.count < LibraryScale.maxMaterializedRows
            }
            return members
        }
        return library.catalogLocalPodcastSongs().filter { showIDs[$0.id] == showID }
    }

    func appleMusicLibraryRowID(for target: AppleMusicLikeTarget) -> String? {
        let index: AppleMusicTrackIdentityIndex
        if let cached = appleMusicIdentityIndexCache, cached.revision == libraryContentRevision {
            index = cached.index
        } else {
            var tracks: [AppleMusicTrackIdentity] = []
            forEachStoredSongInSource(AppleMusicLibraryIdentity.sourceID) { song in
                tracks.append(AppleMusicTrackIdentity(
                    itemID: song.id,
                    alternateIDs: [song.filePath],
                    title: song.title,
                    artist: song.artistName,
                    album: song.albumTitle,
                    duration: song.duration > 0 ? song.duration : nil
                ))
                return true
            }
            index = AppleMusicTrackIdentityIndex(tracks)
            appleMusicIdentityIndexCache = (libraryContentRevision, index)
        }
        guard let rowID = index.canonicalID(for: AppleMusicTrackIdentity(
            itemID: target.itemID, title: target.title, artist: target.artist,
            album: target.album, duration: target.duration
        )), library.song(id: rowID) != nil else { return nil }
        return rowID
    }

    func eligibleLANArtworkNames(assetStore: MetadataAssetStore = .shared) async -> Set<String> {
        if let cached = lanArtworkEligibleNames { return cached }
        guard let catalog = caughtUpCatalog else { return [] }
        let computed = await Task.detached(priority: .userInitiated) {
            (try? LibrarySnapshotSync.portableArtworkEligibleNamesFromCatalog(catalog, assetStore: assetStore)) ?? []
        }.value
        lanArtworkEligibleNames = computed
        return computed
    }

    func adoptTVSongIDsForLocallyScannedFiles(before: [Song]) async {
        let tvIDByFile = Dictionary(
            before.lazy
                .filter { self.locallyScannedSourceIDs.contains($0.sourceID) }
                .map { (Self.scanFileIdentity($0), $0.id) },
            uniquingKeysWith: { first, _ in first }
        )
        guard !tvIDByFile.isEmpty else { return }
        let sourceIDs = locallyScannedSourceIDs.sorted()
        let replacements: [String: String]
        if let catalog = caughtUpCatalog {
            replacements = await Task.detached(priority: .userInitiated) {
                var matched: [String: String] = [:]
                for sourceID in sourceIDs {
                    try? catalog.forEachSong(.source(sourceID)) { _, song in
                        if let tvID = tvIDByFile[Self.scanFileIdentity(song)], tvID != song.id {
                            matched[song.id] = tvID
                        }
                        return true
                    }
                }
                return matched
            }.value
        } else {
            var matched: [String: String] = [:]
            for sourceID in sourceIDs {
                forEachStoredSongInSource(sourceID) { song in
                    if let tvID = tvIDByFile[Self.scanFileIdentity(song)], tvID != song.id {
                        matched[song.id] = tvID
                    }
                    return true
                }
            }
            replacements = matched
        }
        guard !replacements.isEmpty, await library.remapSongIDsInBackground(replacements) else { return }
        applySongIDReplacements(replacements, remapLibrary: false)
        plog("TVStore: matched \(replacements.count) phone rows to TV-scanned files after sync")
    }

    func canonicalizeLegacySongIDs() async -> Bool {
        while !Task.isCancelled {
            let generation = library.songMutationGenerationForMaintenance
            guard let catalog = caughtUpCatalog else { return true }
            let types = Dictionary(
                sourcesStore.allSources.map { ($0.id, $0.type) },
                uniquingKeysWith: { first, _ in first }
            )
            let plan = await Task.detached(priority: .userInitiated) {
                Self.legacySongIDMigrationFromCatalog(catalog, sourceTypes: types)
            }.value
            guard !Task.isCancelled else { return false }
            guard generation == library.songMutationGenerationForMaintenance else { continue }
            guard await library.remapSongIDsInBackground(plan.replacements) else { return false }
            locallyScannedSourceIDs.formUnion(plan.sourceIDs)
            applySongIDReplacements(plan.replacements, remapLibrary: false)
            defaults.set(Array(locallyScannedSourceIDs), forKey: "tv.scannedSourceIDs")
            return true
        }
        return false
    }

    func migrateLegacySongIDs() {
        guard let catalog = caughtUpCatalog else { return }
        let types = Dictionary(
            sourcesStore.allSources.map { ($0.id, $0.type) },
            uniquingKeysWith: { first, _ in first }
        )
        let plan = Self.legacySongIDMigrationFromCatalog(catalog, sourceTypes: types)
        locallyScannedSourceIDs.formUnion(plan.sourceIDs)
        applySongIDReplacements(plan.replacements)
        defaults.set(Array(locallyScannedSourceIDs), forKey: "tv.scannedSourceIDs")
    }

    nonisolated static func legacySongIDMigration(
        songs: [Song],
        sourceTypes: [String: MusicSourceType]
    ) -> (replacements: [String: String], sourceIDs: Set<String>) {
        var replacements: [String: String] = [:]
        var sources = Set<String>()
        let hex = Array("0123456789abcdef".utf8)
        for raw in songs where raw.id.utf8.count == 64 {
            considerLegacySongID(
                id: raw.id, sourceID: raw.sourceID, filePath: raw.filePath,
                sourceTypes: sourceTypes, hex: hex,
                replacements: &replacements, sources: &sources
            )
        }
        return (replacements, sources)
    }

    nonisolated static func legacySongIDMigrationFromCatalog(
        _ catalog: LibraryCatalog,
        sourceTypes: [String: MusicSourceType]
    ) -> (replacements: [String: String], sourceIDs: Set<String>) {
        var replacements: [String: String] = [:]
        var sources = Set<String>()
        let hex = Array("0123456789abcdef".utf8)
        try? catalog.forEachSong(.everything) { _, raw in
            if raw.id.utf8.count == 64 {
                considerLegacySongID(
                    id: raw.id, sourceID: raw.sourceID, filePath: raw.filePath,
                    sourceTypes: sourceTypes, hex: hex,
                    replacements: &replacements, sources: &sources
                )
            }
            return true
        }
        return (replacements, sources)
    }

    nonisolated private static func considerLegacySongID(
        id: String,
        sourceID: String,
        filePath: String,
        sourceTypes: [String: MusicSourceType],
        hex: [UInt8],
        replacements: inout [String: String],
        sources: inout Set<String>
    ) {
        let canonical = TVScanPipelinePolicy.canonicalSongID(id)
        guard canonical != id else { return }
        let type = sourceTypes[sourceID]
        if type != .fnMusic && type != .daoliyu && type != .songloft && type != .audiobookshelf
            && type != .synologyAudioStation && type != .tingReader {
            let digest = SHA256.hash(data: Data("\(sourceID):\(filePath)".utf8))
            let encoded = String(decoding: digest.flatMap { [hex[Int($0 >> 4)], hex[Int($0 & 15)]] }, as: UTF8.self)
            guard id == encoded else { return }
        }
        replacements[id] = canonical
        sources.insert(sourceID)
    }

    /// 服务器曲库自动刷新记下的源身份。和手机同一口径带上连接器的字段版本：
    /// 版本升了（如飞牛补上 CUE 分轨起止时间）就当身份变了，整源重扫一次。
    func serverCatalogIdentity(for source: MusicSource) -> String {
        ServerCatalogAutoRefreshPolicy.identityFingerprint(
            scope: MusicSourceScopeFingerprint.make(for: source), type: source.type
        )
    }

    func postScanDeferredSongIDs(sourceID: String) async -> [String] {
        _ = await library.catalogHost?.waitUntilAuthoritativeWritesCommitted()
        guard let catalog = caughtUpCatalog else { return [] }
        return await Task.detached(priority: .utility) {
            var ids: [String] = []
            try? catalog.forEachSongIdentity(.source(sourceID)) { _, id, _ in
                ids.append(id)
                return true
            }
            return ids
        }.value
    }

    func serverFavoriteMatchedSongIDs(
        snapshot: ServerFavoriteSnapshot,
        source: MusicSource
    ) -> [String] {
        guard let catalog = caughtUpCatalog else { return [] }
        let favorites = Set(snapshot.itemIDs)
        let isComplete = snapshot.isComplete
        let sourceType = source.type
        var matched: [String] = []
        try? catalog.forEachSongIdentity(.source(source.id)) { _, id, filePath in
            if !isComplete, library.isLiked(songID: id) {
                matched.append(id)
                return true
            }
            if ServerFavoriteWritebackPolicy.songID(
                fromConnectorPath: filePath, sourceType: sourceType
            ).map(favorites.contains) == true {
                matched.append(id)
            }
            return true
        }
        return matched
    }

    func containerCodecCandidateSongIDs(
        for source: MusicSource,
        unreadableIDs: Set<String>
    ) -> [String] {
        var ids: [String] = []
        forEachStoredSongInSource(source.id) { song in
            if Self.needsContainerCodecRead(song, sourceType: source.type),
               ContainerAudioCodecPolicy.catalogBitRateWarrantsHeaderRead(
                   bitRateKbps: song.bitRate,
                   container: song.fileFormat
               ),
               !unreadableIDs.contains(song.id) {
                ids.append(song.id)
            }
            return true
        }
        return ids
    }

    func fetchAutoContinuationSongIDs(
        seeds: [Song],
        recentIDs: Set<String>,
        excluding: Set<String>
    ) async -> [String] {
        guard let catalog = await library.continuationCatalogOutsideTheModel() else { return [] }
        return await MusicDiscoveryCatalogTable.compute(catalog) { pass in
            MusicDiscoveryEngine.continuationSongIDs(
                seeds: seeds,
                index: pass.table,
                recentIDs: recentIDs,
                excluding: excluding,
                limit: QueueContinuationPolicy.batchSize,
                isCancelled: { Task.isCancelled }
            )
        } ?? []
    }

    func smartPlaylistMatchedSongIDs(for playlistID: String) -> [String] {
        guard let sp = library.smartPlaylists.first(where: { $0.id == playlistID }) else { return [] }
        return SmartPlaylistEngine.currentMatchedSongIDs(sp, in: library, history: .shared)
    }

    #if DEBUG
    func demoStandaloneArtworkSong() async -> Song? {
        guard let catalog = caughtUpCatalog else { return nil }
        var candidates: [Song] = []
        try? catalog.forEachSong(.visible) { _, song in
            if song.albumID?.isEmpty != false, song.coverArtFileName?.isEmpty == false {
                candidates.append(song)
            }
            return candidates.count < 64
        }
        for song in candidates {
            if await TVArtworkLoader.shared.songCover(
                songID: song.id,
                coverRef: song.coverArtFileName
            ) != nil {
                return song
            }
        }
        return nil
    }
    #endif
}
#endif
