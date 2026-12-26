import Foundation
import os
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

    #if DEBUG
    /// 测试用:非 nil 时记下整库走的每一趟读的是哪个目录。
    nonisolated static let highlightWalksForTesting = OSAllocatedUnfairLock<[String]?>(initialState: nil)
    #endif

    /// 顶部封面「好久没听」那一组的整库排名,按目录的修订号和种子记住。以前每放完一首歌,只因为「近期放过的」多了一张专辑,
    /// 就把整座曲库逐首读一遍(八十万首时几十秒的处理器时间);曲库没变时从这里去掉放过的即可。
    private struct HeroRankings: Sendable {
        let catalog: ObjectIdentifier
        let path: String
        let revision: Int64
        let seeds: [UInt64]
        let rankings: [HomeHeroCarouselSelection.RediscoveryRanking]

        static let latest = OSAllocatedUnfairLock<HeroRankings?>(initialState: nil)

        /// 目录、种子都没变,去掉 `playedAlbumKeys` 之后又够用时给两个种子各自的候选。
        static func candidates(
            in catalog: LibraryCatalog, seeds: [UInt64], excluding playedAlbumKeys: Set<String>
        ) throws -> [[HomeHeroCarouselSelection.Candidate]]? {
            guard let latest = Self.latest.withLock({ $0 }), latest.catalog == ObjectIdentifier(catalog),
                  latest.path == catalog.path, latest.seeds == seeds,
                  try catalog.revision() == latest.revision else { return nil }
            let kept = latest.rankings.compactMap { $0.candidates(excluding: playedAlbumKeys) }
            return kept.count == seeds.count ? kept : nil
        }
    }

    /// 整库那一趟攒的是哪些,都相同才接着上次停下的地方走。最近播放不在内:收尾时才用到,停着的时候又放完一首也不用重走。
    private struct HighlightsWalkKey: Equatable, Sendable {
        /// 曲库里歌的增删、专辑、加入时间这些的版本(`LibraryCatalogDiscoveryKey`)。结果由首页按调用时的曲库版本记住,
        /// 所以从开始走到用上都得是同一版。
        let contentRevision: Int64
        let rebuildProgress: String?
        let seeds: [UInt64]
        /// 候选表留多宽;边走边排除放过的那些专辑时为 nil。
        let rankingWidth: Int?
        let excludedAlbumKeys: Set<String>
        let tracksLatest: Bool
        let tracksAlbums: Bool
        let includingExternalSongs: Bool
    }

    private struct WalkedHighlights: Sendable {
        let latest: [Song] // crash-pattern: allow library-array-property bounded top 60 recently added songs computed from catalog
        let rankings: [HomeHeroCarouselSelection.RediscoveryRanking]
        let latestDates: [String: Date]
        let externalAlbumIDs: Set<String>
    }

    /// 整库那一趟边走边攒的。
    private final class HighlightsWalkState {
        private static let latestLimit = 60
        private let key: HighlightsWalkKey
        private var latest: [Song] = [] // crash-pattern: allow library-array-property bounded top 60 recently added songs computed from catalog
        private var pools: [HomeHeroCarouselSelection.RediscoveryPool]
        private var latestDates: [String: Date] = [:]
        private var externalAlbumIDs = Set<String>()

        init(_ key: HighlightsWalkKey) {
            self.key = key
            pools = key.seeds.map { seed -> HomeHeroCarouselSelection.RediscoveryPool in
                guard let width = key.rankingWidth else {
                    return HomeHeroCarouselSelection.RediscoveryPool(seed: seed, playedAlbumKeys: key.excludedAlbumKeys)
                }
                return HomeHeroCarouselSelection.RediscoveryPool(seed: seed, playedAlbumKeys: [], limit: width)
            }
        }

        func walk() -> LibraryCatalogWalk<WalkedHighlights> {
            typealias Leg = LibraryCatalogWalk<WalkedHighlights>.Leg
            var legs = [Leg(.visibleMusic) { _, song in self.consider(song) }]
            if key.tracksAlbums {
                // 非音乐的可见内容(有声、播客、环境音、只在歌单里的)也算专辑的加入时间;标成「其他」的不在专辑页里,不算。
                let otherKinds = LibraryCatalogContentKind.libraryKinds.subtracting(LibraryCatalogContentKind.folderKinds)
                legs.append(Leg(LibrarySongScope(kinds: otherKinds)) { _, song in self.noteAlbumDate(song) })
            }
            return LibraryCatalogWalk(legs) { _ in
                WalkedHighlights(
                    latest: self.latest, rankings: self.pools.map { $0.ranking() },
                    latestDates: self.latestDates, externalAlbumIDs: self.externalAlbumIDs
                )
            }
        }

        private func consider(_ song: Song) {
            if key.tracksLatest,
               latest.count < Self.latestLimit || song.dateAdded > latest[latest.count - 1].dateAdded {
                // 相同加入时间的排在先出现的后面(稳定)。
                var low = 0
                var high = latest.count
                while low < high {
                    let middle = (low + high) / 2
                    if latest[middle].dateAdded.timeIntervalSinceReferenceDate >= song.dateAdded.timeIntervalSinceReferenceDate { low = middle + 1 } else { high = middle }
                }
                latest.insert(song, at: low)
                if latest.count > Self.latestLimit { latest.removeLast() }
            }
            if let albumKey = HomeView.heroAlbumKey(song) {
                for index in pools.indices {
                    pools[index].consider(songID: song.id, albumKey: albumKey, trackNumber: song.trackNumber)
                }
            }
            if key.tracksAlbums { noteAlbumDate(song) }
        }

        private func noteAlbumDate(_ song: Song) {
            guard let albumID = song.albumID, !albumID.isEmpty else { return }
            if !key.includingExternalSongs, song.isExternal == true {
                externalAlbumIDs.insert(albumID)
            } else {
                latestDates[albumID] = max(latestDates[albumID] ?? .distantPast, RecentlyAddedAlbumPolicy.date(for: song))
            }
        }
    }

    /// 离开首页、打开播放页时停在半路的那一趟;`Start` 是开始走时目录的修订号。
    nonisolated private static let parkedHighlights = ResumableLibraryPass<
        HighlightsWalkKey, Int64, LibraryCatalogWalk<WalkedHighlights>
    >(in: LibraryPasses.parked)

    /// - 最近加入:音乐按库内顺序走一遍,稳定地留加入时间最新的 60 首(同 `firstSorted(... > ...)`)。
    /// - 顶部封面:同一趟里喂两个种子的候选池(同 `makeHeroCoverSongs`)。
    /// - 最近添加的专辑:全部可见内容(音乐那一趟 + 非音乐一趟)按专辑记最新加入时间
    ///   (`RecentlyAddedAlbumPolicy.Index` 的规则),排好后只把前几张按 id 物化成可见专辑;
    ///   封面歌按库内顺序在这几张专辑的歌里挑(同 `makeRecentlyAddedAlbumTiles`)。
    ///
    /// 调用方的 Task 被取消(曲库又变了、换了一次刷新)时两趟遍历都停下、抛 `CancellationError`,不给半截的结果:
    /// 真机上这一趟要 30–40 s,扫描收尾时曲库连着变几次,旧的那趟以前要走完才停,和新的一趟叠在一起跑。
    /// 走到哪儿留着:切到别的标签页再回来、曲库没变时从停下的地方接着走。
    nonisolated static func catalogLibraryHighlights(
        reader: LibraryCatalogReader,
        cachedLatestAdded: [Song]?,
        cachedAlbumTiles: [HomeAlbumTile]?,
        recentSongs: [Song],
        playedAlbumKeys: Set<String>,
        seeds: HomeHeroCarouselSeeds,
        albumLimit: Int,
        includingExternalSongs: Bool,
        urgency: LibraryPassGate.Urgency = .awaited
    ) async throws -> CatalogLibraryHighlights {
        let seedOrder = [seeds.current, seeds.next]
        // 曲库没变、只是又放了一首歌:最近添加的都沿用,顶部封面按记住的排名重挑,不走整库。
        if let cachedLatestAdded, let cachedAlbumTiles {
            let repicked = try await reader.readCancellable(qos: .utility) { catalog, cancellation -> [[Song]]? in
                try cancellation.check()
                guard let rediscovery = try HeroRankings.candidates(
                    in: catalog, seeds: seedOrder, excluding: playedAlbumKeys
                ) else { return nil }
                return try Self.heroSongs(
                    rediscovery: rediscovery, seeds: seedOrder, recentSongs: recentSongs, latestAdded: cachedLatestAdded, in: catalog
                )
            }
            if let repicked {
                return CatalogLibraryHighlights(
                    latestAdded: cachedLatestAdded, heroCurrent: repicked[0], heroNext: repicked[1], albumTiles: cachedAlbumTiles
                )
            }
        }
        guard let ticket = await LibraryPasses.gate.admit(urgency, as: "home.highlights") else { throw CancellationError() }
        defer { if Task.isCancelled, parkedHighlights.holdsWalk { ticket.pause() } else { ticket.finish() } }
        let highlights = try await reader.readCancellable(qos: .utility) { catalog, cancellation -> CatalogLibraryHighlights in
            let job = HeavyJobLedger.begin("home.highlights")
            defer { HeavyJobLedger.end(job) }
            // 排名连放过的一起留(名额放宽到去掉它们仍够),下一首歌放完时不用重走。放过的太多时照旧边走边排除、不留。
            // 名额按几十张一档放宽:停着的时候又放过几张专辑,仍是同一趟。
            let keepsRankings = playedAlbumKeys.count <= HomeHeroCarouselSelection.RediscoveryRanking.maximumPlayedAlbums
            let content = try catalog.discoveryTableKey(includingIdentity: false)
            let key = HighlightsWalkKey(
                contentRevision: content.revision, rebuildProgress: content.rebuildProgress, seeds: seedOrder,
                rankingWidth: keepsRankings
                    ? HomeHeroCarouselSelection.RediscoveryRanking.width(playedAlbums: (playedAlbumKeys.count / 32 + 1) * 32) : nil,
                excludedAlbumKeys: keepsRankings ? [] : playedAlbumKeys,
                tracksLatest: cachedLatestAdded == nil, tracksAlbums: cachedAlbumTiles == nil,
                includingExternalSongs: includingExternalSongs
            )
            guard let walked = try parkedHighlights.run(key, in: catalog, shouldStop: { cancellation.isCancelled }, start: {
                #if DEBUG
                HomeView.highlightWalksForTesting.withLock { $0?.append(catalog.path) }
                #endif
                return (try catalog.revision(), HighlightsWalkState(key).walk())
            }) else { throw CancellationError() }
            try cancellation.check()
            let isUnchanged = try catalog.revision() == walked.start
            var latestAdded = cachedLatestAdded ?? walked.output.latest
            if cachedLatestAdded == nil, !isUnchanged {
                // 走着、停着的时候补过封面或标签的,换成此刻的那一份(至多 60 首)。
                let current = Dictionary(
                    try catalog.songs(ids: latestAdded.map(\.id), scope: .visibleMusic).map { ($0.id, $0) },
                    uniquingKeysWith: { first, _ in first }
                )
                latestAdded = latestAdded.compactMap { current[$0.id] }
            }

            if keepsRankings, isUnchanged {
                let rankings = HeroRankings(
                    catalog: ObjectIdentifier(catalog), path: catalog.path, revision: walked.start, seeds: seedOrder,
                    rankings: walked.output.rankings
                )
                HeroRankings.latest.withLock { $0 = rankings }
            }
            let picked = try Self.heroSongs(
                rediscovery: walked.output.rankings.map { $0.candidates(excluding: playedAlbumKeys) ?? [] },
                seeds: seedOrder, recentSongs: recentSongs, latestAdded: latestAdded, in: catalog
            )

            let albumTiles: [HomeAlbumTile]
            if let cachedAlbumTiles {
                albumTiles = cachedAlbumTiles
            } else {
                albumTiles = try Self.catalogRecentlyAddedAlbumTiles(
                    latestDates: walked.output.latestDates,
                    externalAlbumIDs: walked.output.externalAlbumIDs,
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
        // 正好在这时被打断的话首页用不上这一份:走完的留着,回来直接收尾。
        if !Task.isCancelled { parkedHighlights.finishedWalkWasUsed() }
        return highlights
    }

    /// 顶部封面:同 `makeHeroCoverSongs` 的收尾,每个种子一组。「好久没听」的候选只有 id,挑中的才按 id 取出整首。
    nonisolated private static func heroSongs(
        rediscovery: [[HomeHeroCarouselSelection.Candidate]],
        seeds: [UInt64],
        recentSongs: [Song],
        latestAdded: [Song],
        in catalog: LibraryCatalog
    ) throws -> [[Song]] {
        func candidate(_ song: Song) -> HomeHeroCarouselSelection.Candidate? {
            guard let key = Self.heroAlbumKey(song) else { return nil }
            return HomeHeroCarouselSelection.Candidate(songID: song.id, albumKey: key)
        }
        let recent = recentSongs.compactMap(candidate)
        let added = latestAdded.compactMap(candidate)
        let picked = zip(seeds, rediscovery).map { seed, candidates in
            HomeHeroCarouselSelection.pick(recent: recent, added: added, rediscovery: candidates, seed: seed)
        }
        var byID = Dictionary((recentSongs + latestAdded).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let missing = Set(picked.joined()).subtracting(byID.keys)
        for song in try catalog.songs(ids: Array(missing), scope: .visibleMusic) { byID[song.id] = song }
        return picked.map { ids in ids.compactMap { byID[$0] } }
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
        // 排在前面的可能是有声书、播客这类不算可见专辑的；按 id 主键逐张精取，取够即停，
        // 不再调 `albumKeys(visibleOnly: true)` 全量拉取十万张专辑键。
        var albums: [Album] = []
        albums.reserveCapacity(min(limit, ordered.count))
        for albumID in ordered {
            guard let album = try catalog.visibleAlbum(id: albumID) else { continue }
            albums.append(album)
            if albums.count >= limit { break }
        }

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
}
