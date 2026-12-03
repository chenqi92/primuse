import Foundation
import PrimuseKit

/// 首页在歌曲模型不在内存里时读的东西(6c 单元 4 U1a)。模型在内存里时各处与以前相同,读内存模型。
extension HomeView {
    /// 首页在歌曲模型放掉之后照样从曲库目录刷新(不装模型、不占用):可用而不在内存里、目录读得到。
    /// 第一次发布之前(还没装过)不算,那时照旧走启动快照。
    @MainActor
    static func refreshesFromTheCatalog(_ library: MusicLibrary) -> Bool {
        library.isUsable && PlaybackCatalogAccess.reader(for: library) != nil
    }

    /// 播放记录里不算音乐的那几类(有声、播客、环境音),同 `nonMusicSongIDs` 的口径;只在歌单里的条目照样算。
    nonisolated static let recentMusicKinds: Set<LibraryCatalogContentKind> = [.music, .collectionOnly]

    /// 最近播放的音乐(S6),同 `recentlyPlayedSongs(limit:)`:按播放记录的先后,只要可见、不是有声或环境音的。
    /// 按 id 从曲库目录取;目录答不了时为 nil(调用方留着上一次的)。
    @MainActor
    static func recentMusicSongs(limit: Int, library: MusicLibrary) async -> [Song]? {
        guard let reader = PlaybackCatalogAccess.reader(for: library) else {
            return library.isReady ? library.recentlyPlayedSongs(limit: limit) : nil
        }
        var seen = Set<String>()
        let ids = library.recentPlaybackSongIDsForSync.filter { seen.insert($0).inserted }
        guard !ids.isEmpty else { return [] }
        do {
            let found = try await reader.songsChunked(ids: ids, scope: LibrarySongScope(kinds: recentMusicKinds))
            let byID = Dictionary(found.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            return Array(ids.lazy.compactMap { byID[$0] }.prefix(limit))
        } catch {
            plog("🏠 recent songs: catalog read failed (\(error))")
            return nil
        }
    }

    /// 这一首是不是有声、播客或环境音(点了单独放,不接整库),同 `nonMusicSongIDs.contains`。
    @MainActor
    static func isNonMusic(_ songID: String, library: MusicLibrary) async -> Bool? {
        if let reader = PlaybackCatalogAccess.reader(for: library),
           let kind = try? await reader.contentKind(songID: songID) {
            return !recentMusicKinds.contains(kind)
        }
        return library.isReady ? library.nonMusicSongIDs.contains(songID) : nil
    }
}

// MARK: - Library highlights from the catalog (P2)

extension HomeView {
    /// `scheduleLibraryHighlightsRefresh` 在目录上算的那一份:最近加入的前 60 首、顶部封面两组、
    /// 最近添加的专辑卡。与内存路径同一套规则,结果有界;遍历是流式的,内存只占一批。
    struct CatalogLibraryHighlights: Sendable {
        let latestAdded: [Song] // crash-pattern: allow library-array-property bounded top 60 recently added songs computed from catalog
        let heroCurrent: [Song] // crash-pattern: allow library-array-property bounded up to 15 Home hero carousel songs computed from catalog
        let heroNext: [Song] // crash-pattern: allow library-array-property bounded up to 15 next-session Home hero songs computed from catalog
        let albumTiles: [HomeAlbumTile]
    }

    /// - 最近加入:音乐按库内顺序走一遍,稳定地留加入时间最新的 60 首(同 `firstSorted(... > ...)`)。
    /// - 顶部封面:同一趟里喂两个种子的候选池(同 `makeHeroCoverSongs`)。
    /// - 最近添加的专辑:全部可见内容(音乐那一趟 + 非音乐一趟)按专辑记最新加入时间
    ///   (`RecentlyAddedAlbumPolicy.Index` 的规则),排好后只把前几张按 id 物化成可见专辑;
    ///   封面歌按库内顺序在这几张专辑的歌里挑(同 `makeRecentlyAddedAlbumTiles`)。
    ///
    /// 调用方的 Task 被取消(曲库又变了、换了一次刷新)时两趟遍历都停下、抛 `CancellationError`,不给半截的结果:
    /// 真机上这一趟要 30–40 s,扫描收尾时曲库连着变几次,旧的那趟以前要走完才停,和新的一趟叠在一起跑。
    nonisolated static func catalogLibraryHighlights(
        reader: LibraryCatalogReader,
        cachedLatestAdded: [Song]?,
        cachedAlbumTiles: [HomeAlbumTile]?,
        recentSongs: [Song],
        playedAlbumKeys: Set<String>,
        seeds: HomeHeroCarouselSeeds,
        albumLimit: Int,
        includingExternalSongs: Bool
    ) async throws -> CatalogLibraryHighlights {
        try await reader.readCancellable { catalog, cancellation in
            let job = HeavyJobLedger.begin("home.highlights")
            defer { HeavyJobLedger.end(job) }
            let latestLimit = 60
            let tracksAlbums = cachedAlbumTiles == nil
            var latest: [Song] = []
            let seedOrder = [seeds.current, seeds.next]
            var pools = seedOrder.map {
                HomeHeroCarouselSelection.RediscoveryPool(seed: $0, playedAlbumKeys: playedAlbumKeys)
            }
            var byID: [String: Song] = [:]
            var latestDates: [String: Date] = [:]
            var externalAlbumIDs = Set<String>()

            func noteAlbumDate(_ song: Song) {
                guard let albumID = song.albumID, !albumID.isEmpty else { return }
                if !includingExternalSongs, song.isExternal == true {
                    externalAlbumIDs.insert(albumID)
                } else {
                    latestDates[albumID] = max(latestDates[albumID] ?? .distantPast, RecentlyAddedAlbumPolicy.date(for: song))
                }
            }

            try catalog.forEachSong(.visibleMusic) { _, song in
                if cachedLatestAdded == nil,
                   latest.count < latestLimit || song.dateAdded > latest[latest.count - 1].dateAdded {
                    // 相同加入时间的排在先出现的后面(稳定)。
                    var low = 0
                    var high = latest.count
                    while low < high {
                        let middle = (low + high) / 2
                        if latest[middle].dateAdded.timeIntervalSinceReferenceDate >= song.dateAdded.timeIntervalSinceReferenceDate { low = middle + 1 } else { high = middle }
                    }
                    latest.insert(song, at: low)
                    if latest.count > latestLimit { latest.removeLast() }
                }
                if let key = Self.heroAlbumKey(song) {
                    for index in pools.indices {
                        if pools[index].consider(songID: song.id, albumKey: key, trackNumber: song.trackNumber) {
                            byID[song.id] = song
                        }
                    }
                }
                if tracksAlbums { noteAlbumDate(song) }
                return !cancellation.isCancelled
            }
            try cancellation.check()
            let latestAdded = cachedLatestAdded ?? latest

            // 顶部封面:同 `makeHeroCoverSongs` 的收尾。
            func candidate(_ song: Song) -> HomeHeroCarouselSelection.Candidate? {
                guard let key = Self.heroAlbumKey(song) else { return nil }
                return HomeHeroCarouselSelection.Candidate(songID: song.id, albumKey: key)
            }
            let recent = recentSongs.compactMap(candidate)
            let added = latestAdded.compactMap(candidate)
            for song in recentSongs + latestAdded { byID[song.id] = byID[song.id] ?? song }
            let picked = zip(seedOrder, pools).map { seed, pool in
                HomeHeroCarouselSelection.pick(
                    recent: recent,
                    added: added,
                    rediscovery: pool.candidates(),
                    seed: seed
                ).compactMap { byID[$0] }
            }

            let albumTiles: [HomeAlbumTile]
            if let cachedAlbumTiles {
                albumTiles = cachedAlbumTiles
            } else {
                // 非音乐的可见内容(有声、播客、环境音、只在歌单里的)也算专辑的加入时间,同内存路径用 `visibleSongs`。
                let otherKinds = Set(LibraryCatalogContentKind.allCases).subtracting([.music])
                try catalog.forEachSong(LibrarySongScope(kinds: otherKinds)) { _, song in
                    noteAlbumDate(song)
                    return !cancellation.isCancelled
                }
                try cancellation.check()
                albumTiles = try Self.catalogRecentlyAddedAlbumTiles(
                    latestDates: latestDates,
                    externalAlbumIDs: externalAlbumIDs,
                    limit: albumLimit,
                    includingExternalSongs: includingExternalSongs,
                    in: catalog
                )
            }
            return CatalogLibraryHighlights(
                latestAdded: latestAdded,
                heroCurrent: picked[0],
                heroNext: picked[1],
                albumTiles: albumTiles
            )
        }
    }

    /// 最近添加的专辑卡:按专辑最新加入时间从新到旧、同时间按 id(`RecentlyAddedAlbumPolicy.sorted`),
    /// 只要可见专辑(全是外部歌曲的专辑在不含外部时不要);前几张按 id 物化。
    nonisolated private static func catalogRecentlyAddedAlbumTiles(
        latestDates: [String: Date],
        externalAlbumIDs: Set<String>,
        limit: Int,
        includingExternalSongs: Bool,
        in catalog: LibraryCatalog
    ) throws -> [HomeAlbumTile] {
        guard limit > 0, !latestDates.isEmpty else { return [] }
        // 有日期的专辑都满足「不全是外部歌曲」;没有日期的可见专辑排在最后,前 `limit` 张里轮不到它们
        // (可见专辑都有可见音乐,音乐那一趟已经记过日期)。
        let ordered = latestDates.keys.sorted { lhs, rhs in
            let left = latestDates[lhs] ?? .distantPast
            let right = latestDates[rhs] ?? .distantPast
            return left == right ? lhs < rhs : left > right
        }
        // 排在前面的可能是有声书、播客这类不算可见专辑的;取不够就多看一段。
        var prefixCount = min(ordered.count, max(limit * 2, limit + 16))
        var albums: [Album] = []
        while true {
            let wanted = Set(ordered.prefix(prefixCount))
            let byID = try Self.visibleAlbumsByID(wanted, in: catalog)
            albums = ordered.prefix(prefixCount).compactMap { byID[$0] }
            if albums.count >= limit || prefixCount >= ordered.count { break }
            prefixCount = min(ordered.count, prefixCount * 4)
        }
        albums = Array(albums.prefix(limit))

        // 封面歌:这张专辑可见的歌里按库内顺序看,先有封面的、再任意一首,按曲号、标题挑最前的。
        return try albums.map { album in
            let rowids = try catalog.albumSongRowList(albumID: album.id).rowids.sorted()
            var firstSong: Song?
            var firstCoveredSong: Song?
            for song in try catalog.songs(rowids: rowids.prefix(LibraryScale.maxMaterializedRows)) {
                guard includingExternalSongs || song.isExternal != true, song.albumID == album.id else { continue }
                if let current = firstSong {
                    if Self.homeAlbumSongPrecedes(song, current) { firstSong = song }
                } else {
                    firstSong = song
                }
                if song.coverArtFileName?.isEmpty == false {
                    if let covered = firstCoveredSong {
                        if Self.homeAlbumSongPrecedes(song, covered) { firstCoveredSong = song }
                    } else {
                        firstCoveredSong = song
                    }
                }
            }
            return HomeAlbumTile(album: album, artworkSong: firstCoveredSong ?? firstSong)
        }
    }

    /// 按 id 找可见专辑(目录按专辑键分批物化,找齐就停)。
    nonisolated private static func visibleAlbumsByID(_ wanted: Set<String>, in catalog: LibraryCatalog) throws -> [String: Album] {
        guard !wanted.isEmpty else { return [:] }
        let keys = try catalog.albumKeys(visibleOnly: true).keys
        var byID: [String: Album] = [:]
        var start = 0
        while start < keys.count, byID.count < wanted.count {
            let end = min(keys.count, start + LibraryScale.maxMaterializedRows)
            for album in try catalog.albums(keys: keys[start..<end], visibleCounts: true)
            where wanted.contains(album.id) && byID[album.id] == nil {
                byID[album.id] = album
            }
            start = end
        }
        return byID
    }
}
