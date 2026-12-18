#if os(tvOS)
import Foundation
import PrimuseKit

// MARK: - Catalog-backed counts, browse walls, artist shelves, and search

extension TVStore {
    struct TVSearchHit: Identifiable {
        let song: TVSong
        let isLyric: Bool
        let lyricSnippet: String?
        let relatedConcept: String?
        var id: String { song.id }
    }

    struct TVSearchResults {
        let artists: [TVArtist]
        let albums: [TVAlbum]
        let songs: [TVSearchHit]
        let relatedConcepts: [String]
        let libraryRevision: Int
    }

    // MARK: - Counts & Presence

    var visibleAlbumCount: Int {
        _ = libraryContentRevision
        return catalogLookups.presence()?.albums ?? library.catalogAlbumCount()
    }

    var musicSongCount: Int {
        _ = libraryContentRevision
        return catalogLookups.presence()?.musicSongCount ?? library.catalogMusicSongCount()
    }

    var visibleArtistCount: Int {
        _ = libraryContentRevision
        return catalogLookups.presence()?.artists ?? library.catalogArtistCount()
    }

    var musicVideoSongCount: Int {
        _ = libraryContentRevision
        if let catalog = caughtUpCatalog, let count = try? catalog.musicVideoRowList().rowids.count {
            return count
        }
        return library.catalogMusicVideoSongs().count
    }

    var totalMusicDuration: TimeInterval {
        _ = libraryContentRevision
        if let duration = catalogLookups.totalMusicDuration() { return duration }
        if let catalog = caughtUpCatalog, let agg = try? catalog.aggregates(.visibleMusic) {
            return agg.totalDuration
        }
        return 0
    }

    /// 有没有可见的本机播客单集、可见的有声内容(顶栏「有声」页签、播客页):主线程外按目录修订读好的那一份,
    /// 第一份读到之前是上次记下的(见 `TVLibraryContentPresence`)。body 里读,不读目录。
    var hasLocalPodcastSongs: Bool {
        catalogLookups.contentPresence.flags(library: library, defaults: defaults).hasLocalPodcasts
    }

    var hasSpokenWordSongs: Bool {
        catalogLookups.contentPresence.flags(library: library, defaults: defaults).hasSpokenWord
    }

    var hasRealLibrary: Bool {
        _ = libraryContentRevision
        if let presence = catalogLookups.presence() {
            return VisibleLibraryPresencePolicy.hasContent(
                songCount: presence.musicSongCount,
                albumCount: presence.albums
            )
        }
        return VisibleLibraryPresencePolicy.hasContent(
            songCount: library.catalogMusicSongCount(),
            albumCount: library.catalogAlbumCount()
        )
    }

    func firstVisibleMusicSong() -> TVSong? {
        songs.first
    }

    var spokenWordDisplayTitleLookup: (@Sendable (String) -> String?)? {
        guard library.hasSpokenWordContent,
              let catalog = library.catalogHost?.mirror.readableCatalog else { return nil }
        let spokenIDs = library.spokenWordSongIDs
        guard !spokenIDs.isEmpty else { return nil }
        return { id in
            guard spokenIDs.contains(id) else { return nil }
            let placement = try? catalog.bookPlacementAtPoint(songID: id)
            return placement?.kind == .spokenWord ? placement?.displayTitle : nil
        }
    }

    func isVisibleMusicSong(_ id: String) -> Bool {
        isVisibleSong(id) && !library.nonMusicSongIDs.contains(id)
    }

    func visibleMusicSongsByID(_ ids: Set<String>) async -> [String: Song] {
        guard !ids.isEmpty else { return [:] }
        if let reader = readableCatalogReader,
           let found = try? await reader.songsChunked(ids: Array(ids), scope: .visibleMusic) {
            return Dictionary(found.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        }
        var result: [String: Song] = [:]
        for id in ids.prefix(LibraryScale.maxMaterializedRows) where isVisibleMusicSong(id) {
            if let song = library.visibleSong(id: id) { result[id] = song }
        }
        return result
    }

    /// 有 MV 的音乐(独立 MV 与带同名 MV 的歌),新添加的在前。资料库「MV」页列的是筛过的 `shownMusicVideoSongIDs`。
    var musicVideoSongIDs: [String] {
        let revision = library.musicVideoContentRevision &+ (library.catalogHost?.revisions.songs ?? 0)
        if let cache = musicVideoBrowse.songIDsCache, cache.revision == revision { return cache.ids }
        let ids: [String]
        if let catalog = caughtUpCatalog, let rows = try? catalog.musicVideoRowList().rowids {
            var pairs: [(id: String, added: Date)] = []
            for chunk in stride(from: 0, to: rows.count, by: 512) {
                let slice = Array(rows[chunk..<min(rows.count, chunk + 512)])
                if let batch = try? catalog.songs(rowids: slice) {
                    for song in batch where song.hasMusicVideo {
                        pairs.append((song.id, song.dateAdded))
                    }
                }
            }
            ids = pairs.sorted { $0.added > $1.added }.map(\.id)
        } else {
            ids = library.catalogMusicVideoSongs().sorted { $0.dateAdded > $1.dateAdded }.map(\.id)
        }
        musicVideoBrowse.songIDsCache = (revision, ids)
        return ids
    }

    // MARK: - Paged Catalog Lists (`albums`, `songs`, `artists`, `songIDs`)

    var albums: TVAlbumList {
        _ = libraryContentRevision
        _ = albumArtworkPaletteRevision
        _ = library.catalogHost?.revisions.albums
        if let catalog = caughtUpCatalog {
            _ = ensureCatalogBrowseLists(for: catalog)
            if let rows = catalogBrowseListsCache?.albums {
                return TVAlbumList(catalog: rows, mapper: albumMapper)
            }
            if let list = try? catalog.albumKeys(visibleOnly: true) {
                let rows = TVCatalogWalls.albumRows(list.keys, catalog: catalog)
                catalogBrowseListsCache?.albums = rows
                return TVAlbumList(catalog: rows, mapper: albumMapper)
            }
        }
        return TVAlbumList(source: library.catalogAlbums(), mapper: albumMapper)
    }

    var songs: TVSongList {
        _ = libraryContentRevision
        _ = library.catalogHost?.revisions.songs
        if let catalog = caughtUpCatalog {
            _ = ensureCatalogBrowseLists(for: catalog)
            if let rows = catalogBrowseListsCache?.songs {
                return TVSongList(catalog: rows, mapper: songMapper)
            }
            if let list = try? catalog.rowList(.visibleMusic) {
                let rows = TVCatalogWalls.songRows(list.rowids, catalog: catalog)
                catalogBrowseListsCache?.songs = rows
                return TVSongList(catalog: rows, mapper: songMapper)
            }
        }
        return TVSongList(source: library.catalogScopedSongs(.visibleMusic), mapper: songMapper)
    }

    var artists: TVArtistList {
        _ = libraryContentRevision
        _ = library.catalogHost?.revisions.artists
        if let catalog = caughtUpCatalog {
            _ = ensureCatalogBrowseLists(for: catalog)
            if let rows = catalogBrowseListsCache?.artists {
                return TVArtistList(catalog: rows, mapper: TVArtistMapper())
            }
            if let list = try? catalog.artistKeys(visibleOnly: true) {
                let rows = TVCatalogWalls.artistRows(list.keys, catalog: catalog)
                catalogBrowseListsCache?.artists = rows
                return TVArtistList(catalog: rows, mapper: TVArtistMapper())
            }
        }
        return TVArtistList(source: library.catalogArtists(), mapper: TVArtistMapper())
    }

    /// 按需从目录读取可见音乐 ID 列表(只读两列,不常驻整库数组)。
    var songIDs: [String] {
        _ = libraryContentRevision
        _ = library.catalogHost?.revisions.songs
        guard let catalog = caughtUpCatalog else {
            return library.catalogScopedSongs(.visibleMusic).map(\.id)
        }
        var ids: [String] = []
        try? catalog.forEachSongIdentity(.visibleMusic) { _, id, _ in
            ids.append(id)
            return true
        }
        return ids
    }

    /// 沉浸式播放页封面画廊的有界抽样(至多 `limit` 首,流式两趟,不构建整库数组)。
    func gallerySongs(excludingSongID currentID: String, limit: Int = 14) -> [TVSong] {
        guard limit > 0, let catalog = caughtUpCatalog else { return [] }
        var eligibleCount = 0
        try? catalog.forEachSong(.visibleMusic) { _, song in
            if song.id != currentID,
               !(song.coverArtFileName?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) {
                eligibleCount += 1
            }
            return true
        }
        guard eligibleCount > 0 else { return [] }
        let cappedLimit = min(limit, eligibleCount)
        let seedText = currentID.isEmpty ? "primuse" : currentID
        let seed = seedText.unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) & 0x7fffffff }
        let start = seed % eligibleCount
        let rawStride = max(1, eligibleCount / max(cappedLimit, 1))
        let step = rawStride.isMultiple(of: 2) ? rawStride + 1 : rawStride
        var wantedIndices: [Int] = []
        var wantedSet = Set<Int>()
        var cursor = start
        var attempts = 0
        while wantedIndices.count < cappedLimit && attempts < eligibleCount * 2 {
            let idx = cursor % eligibleCount
            if wantedSet.insert(idx).inserted { wantedIndices.append(idx) }
            cursor += step
            attempts += 1
        }
        if wantedIndices.count < cappedLimit {
            for idx in 0..<eligibleCount where wantedSet.insert(idx).inserted {
                wantedIndices.append(idx)
                if wantedIndices.count == cappedLimit { break }
            }
        }
        var byIndex: [Int: TVSong] = [:]
        let mapper = songMapper
        var currentEligibleIndex = 0
        try? catalog.forEachSong(.visibleMusic) { _, song in
            guard song.id != currentID,
                  !(song.coverArtFileName?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) else {
                return true
            }
            if wantedSet.contains(currentEligibleIndex) {
                byIndex[currentEligibleIndex] = mapper.map(song)
            }
            currentEligibleIndex += 1
            return byIndex.count < wantedIndices.count
        }
        return wantedIndices.compactMap { byIndex[$0] }
    }

    // MARK: - Album, Artist, and Song Browse Walls

    var libraryBrowseRevision: Int { libraryContentRevision }

    func albumBrowseLayout(_ order: LibraryAlbumBrowseOrder) -> TVBrowseLayout<TVAlbumMapper>? {
        _ = browseLayoutRevision
        _ = albumArtworkPaletteRevision
        if TVCatalogWalls.servesAlbums(order),
           let cached = catalogAlbumWall, cached.order == order {
            return TVBrowseLayout(
                items: TVAlbumList(catalog: cached.wall.rows, mapper: albumMapper),
                sections: cached.wall.sections
            )
        }
        guard let cached = albumBrowseLayoutCache, cached.order == order else { return nil }
        return TVBrowseLayout(
            items: TVAlbumList(source: cached.layout.items, mapper: albumMapper),
            sections: cached.layout.sections
        )
    }

    func prepareAlbumBrowseLayout(_ order: LibraryAlbumBrowseOrder) async {
        if TVCatalogWalls.servesAlbums(order), await prepareCatalogAlbumWall(order) { return }
        let revision = albumBrowseRevision(order)
        let cached = albumBrowseLayoutCache?.order == order ? albumBrowseLayoutCache : nil
        if let cached, cached.revision == revision { return }
        let albums = order == .liked ? likedLibraryAlbums() : library.catalogAlbums()
        let unknownArtistName = String(localized: "unknown_artist")
        let startedAt = ProcessInfo.processInfo.systemUptime
        let result = await Task.detached(priority: .userInitiated) {
            let fingerprint = LibraryAlbumBrowseLayoutBuilder.fingerprint(albums: albums)
            return (
                fingerprint: fingerprint,
                layout: LibraryAlbumBrowseLayoutBuilder.layout(
                    albums: albums, order: order, songs: [], unknownArtistName: unknownArtistName
                )
            )
        }.value
        guard !Task.isCancelled, revision == albumBrowseRevision(order) else { return }
        albumBrowseLayoutCache = (order, revision, result.fingerprint, result.layout)
        browseLayoutRevision &+= 1
        plog("TV album layout order=\(order.rawValue) albums=\(albums.count) sections=\(result.layout.sections.count) ms=\(Int((ProcessInfo.processInfo.systemUptime - startedAt) * 1000))")
    }

    private func prepareCatalogAlbumWall(_ order: LibraryAlbumBrowseOrder) async -> Bool {
        guard let host = library.catalogHost,
              let catalog = host.mirror.caughtUpCatalog ?? host.mirror.readableCatalog else { return false }
        let cachedRev = catalogAlbumWall?.order == order ? catalogAlbumWall?.wall.catalogRevision : nil
        let unknownArtistName = String(localized: "unknown_artist")
        let currentYear = Calendar.current.component(.year, from: Date())
        let startedAt = ProcessInfo.processInfo.systemUptime
        let browse: LibraryCatalogBrowseKeys
        do {
            let fetched = try await host.reader.read { dbCatalog -> LibraryCatalogBrowseKeys?? in
                if let cachedRev, (try? dbCatalog.currentRevision()) == cachedRev { return .some(nil) }
                if order == .recentlyAdded { return .some(try dbCatalog.recentlyAddedAlbumBrowseKeys()) }
                return .some(try dbCatalog.albumBrowseKeys(order: order, unknownArtistName: unknownArtistName, currentYear: currentYear))
            }
            guard let unwrapped = fetched else { return false }
            guard let resolved = unwrapped else { return true }
            browse = resolved
        } catch {
            plog("TV album layout catalog read failed (\(error))")
            return false
        }
        guard !Task.isCancelled else { return true }
        if let cached = catalogAlbumWall, cached.order == order, cached.wall.catalogRevision == browse.revision { return true }
        catalogAlbumWall = (order, TVCatalogWall(
            catalogRevision: browse.revision,
            rows: TVCatalogWalls.albumRows(browse.keys, catalog: catalog),
            sections: browse.sections
        ))
        albumBrowseLayoutCache = nil
        browseLayoutRevision &+= 1
        plog("TV album layout order=\(order.rawValue) albums=\(browse.keys.count) sections=\(browse.sections.count) catalog=yes ms=\(Int((ProcessInfo.processInfo.systemUptime - startedAt) * 1000))")
        return true
    }

    func albumBrowseRevision(_ order: LibraryAlbumBrowseOrder) -> Int {
        let albums = library.visibleAlbumsRevision &+ Int(truncatingIfNeeded: library.catalogHost?.revisions.albums ?? 0)
        switch order {
        case .artist, .title, .year:
            return albums
        case .recentlyAdded:
            return albums &+ libraryContentRevision &+ Int(truncatingIfNeeded: library.catalogHost?.revisions.songs ?? 0)
        case .liked:
            return albums &+ LibraryFavoritesStore.shared.revision
        }
    }

    /// 资料库「只看喜欢」的专辑墙(`prepareAlbumBrowseLayout(.liked)`,排墙要整份)与首页那一排读不了时用:
    /// 答案还在路上、也没有上一版时同步读。
    func likedLibraryAlbums(_ favorites: LibraryFavoritesStore = .shared) -> [Album] {
        let favoritesRevision = favorites.revision
        if let albums = catalogLookups.likedAlbums(
            favoritesRevision: favoritesRevision, likedOrder: Self.likedOrder(favorites, .album)
        ) {
            return albums
        }
        // 新答案还在路上时先给上一版的,不为它同步读整库专辑(没有上一版的冷启动照旧读)。
        if let albums: [Album] = catalogLookups.answerWhileRefreshing(.likedAlbums, tag: favoritesRevision) {
            return albums
        }
        if let albums = cachedLikedAlbums(favoritesRevision) { return albums }
        let albums = favorites.likedAlbums(in: library.catalogAlbums())
        likedAlbumsCache = (libraryContentRevision, favoritesRevision, albums)
        return albums
    }

    func cachedLikedAlbums(_ favoritesRevision: Int) -> [Album]? {
        guard let cache = likedAlbumsCache, cache.library == libraryContentRevision,
              cache.favorites == favoritesRevision else { return nil }
        return cache.albums
    }

    private func likedLibraryArtists(_ mode: ArtistBrowseMode) -> [Artist] {
        let favorites = LibraryFavoritesStore.shared
        let favoritesRevision = favorites.revision
        if mode == .allArtists, let artists = catalogLookups.likedArtists(
            favoritesRevision: favoritesRevision, likedOrder: Self.likedOrder(favorites, .artist)
        ) {
            return artists
        }
        if let cache = likedArtistsCache, cache.mode == mode,
           cache.library == libraryContentRevision, cache.favorites == favoritesRevision {
            return cache.artists
        }
        let artists = favorites.likedArtists(in: browsableArtists(mode))
        likedArtistsCache = (mode, libraryContentRevision, favoritesRevision, artists)
        return artists
    }

    static func likedOrder(_ favorites: LibraryFavoritesStore, _ kind: LibraryFavoriteKind) -> [String: Int] {
        Dictionary(
            favorites.ledger.active(kind).enumerated().map { ($0.element.id, $0.offset) },
            uniquingKeysWith: { first, _ in first }
        )
    }

    func likedArtistBrowseLayout(_ mode: ArtistBrowseMode) -> TVBrowseLayout<TVArtistMapper> {
        _ = libraryContentRevision
        return TVBrowseLayout(
            items: TVArtistList(source: likedLibraryArtists(mode), mapper: TVArtistMapper()),
            sections: []
        )
    }

    func browsableArtists(_ mode: ArtistBrowseMode) -> [Artist] {
        _ = libraryContentRevision
        guard mode == .albumArtists else { return library.catalogArtists() }
        guard let catalog = caughtUpCatalog else { return [] }
        let keeping: Set<String>?
        if hidesSingleOnlyAlbumArtists,
           let overrides = LibraryCatalogHost.releaseCategoryOverrides(
               AlbumReleaseCategoryStore.shared.snapshot, catalog: catalog
           ) {
            keeping = try? LibraryFullReleaseArtistFilter(overrides: overrides).artistIDs(catalog: catalog)
        } else {
            keeping = nil
        }
        guard let browse = try? catalog.albumArtistBrowse(order: .library, keeping: keeping) else { return [] }
        let slice = browse.keys.prefix(LibraryScale.maxMaterializedRows)
        guard let byKey = try? catalog.albumArtists(keys: slice, in: browse) else { return [] }
        return slice.compactMap { byKey[$0] }
    }

    func browsableArtistCount(_ mode: ArtistBrowseMode) -> Int {
        _ = libraryContentRevision
        if mode == .allArtists { return visibleArtistCount }
        if let layout = artistBrowseLayout(.albumArtists) { return layout.items.count }
        return browsableArtists(.albumArtists).count
    }

    func containsBrowsableArtist(id: String, mode: ArtistBrowseMode) -> Bool {
        if let layout = artistBrowseLayout(mode) {
            return layout.items.index(ofID: id, near: nil) != nil
        }
        if mode == .allArtists { return library.visibleArtist(id: id) != nil }
        return browsableArtists(.albumArtists).contains { $0.id == id }
    }

    func artistBrowseLayout(_ mode: ArtistBrowseMode) -> TVBrowseLayout<TVArtistMapper>? {
        _ = browseLayoutRevision
        let hidesSingleOnly = mode == .albumArtists ? hidesSingleOnlyAlbumArtists : false
        if let cached = catalogArtistWall,
           cached.mode == mode,
           cached.hidesSingleOnly == hidesSingleOnly {
            return TVBrowseLayout(
                items: TVArtistList(catalog: cached.wall.rows, mapper: TVArtistMapper()),
                sections: cached.wall.sections
            )
        }
        guard let cached = artistBrowseLayoutCache, cached.mode == mode,
              cached.hidesSingleOnly == hidesSingleOnlyAlbumArtists else { return nil }
        return TVBrowseLayout(
            items: TVArtistList(source: cached.layout.items, mapper: TVArtistMapper()),
            sections: cached.layout.sections
        )
    }

    func artistBrowseRevision(_ mode: ArtistBrowseMode) -> Int {
        let base = libraryContentRevision
            &+ Int(truncatingIfNeeded: library.catalogHost?.revisions.artists ?? 0)
            &+ Int(truncatingIfNeeded: library.catalogHost?.revisions.albums ?? 0)
        guard mode == .albumArtists else { return base }
        return base &+ AlbumReleaseCategoryStore.shared.revision &+ (hidesSingleOnlyAlbumArtists ? 1 : 0)
    }

    func prepareArtistBrowseLayout(_ mode: ArtistBrowseMode) async {
        if await prepareCatalogArtistWall(mode) { return }
        let revision = artistBrowseRevision(mode)
        let hidesSingleOnly = hidesSingleOnlyAlbumArtists
        let cached = artistBrowseLayoutCache.flatMap {
            $0.mode == mode && $0.hidesSingleOnly == hidesSingleOnly ? $0 : nil
        }
        if let cached, cached.revision == revision { return }
        let artists = browsableArtists(mode)
        let unknownArtistName = String(localized: "unknown_artist")
        let startedAt = ProcessInfo.processInfo.systemUptime
        let result = await Task.detached(priority: .userInitiated) {
            let fingerprint = LibraryArtistBrowseLayoutBuilder.fingerprint(artists: artists)
            return (
                fingerprint: fingerprint,
                layout: LibraryArtistBrowseLayoutBuilder.layout(
                    artists: artists, unknownArtistName: unknownArtistName
                )
            )
        }.value
        guard !Task.isCancelled, revision == artistBrowseRevision(mode) else { return }
        artistBrowseLayoutCache = (mode, hidesSingleOnly, revision, result.fingerprint, result.layout)
        browseLayoutRevision &+= 1
        plog("TV artist layout mode=\(mode.rawValue) artists=\(artists.count) sections=\(result.layout.sections.count) ms=\(Int((ProcessInfo.processInfo.systemUptime - startedAt) * 1000))")
    }

    private func prepareCatalogArtistWall(_ mode: ArtistBrowseMode) async -> Bool {
        guard let host = library.catalogHost,
              let catalog = host.mirror.caughtUpCatalog ?? host.mirror.readableCatalog else { return false }
        let unknownArtistName = String(localized: "unknown_artist")
        let hidesSingleOnly = mode == .albumArtists ? hidesSingleOnlyAlbumArtists : false
        let choicesSnapshot = hidesSingleOnly ? AlbumReleaseCategoryStore.shared.snapshot : nil
        let choicesRev = hidesSingleOnly ? Int64(AlbumReleaseCategoryStore.shared.revision) : 0
        let startedAt = ProcessInfo.processInfo.systemUptime
        do {
            switch mode {
            case .allArtists:
                let cachedRev = catalogArtistWall?.mode == .allArtists ? catalogArtistWall?.wall.catalogRevision : nil
                guard let browse = try await host.reader.read({ dbCatalog -> LibraryCatalogBrowseKeys? in
                    if let cachedRev, (try? dbCatalog.currentRevision()) == cachedRev { return nil }
                    return try dbCatalog.artistBrowseKeys(unknownArtistName: unknownArtistName)
                }) else { return true }
                guard !Task.isCancelled else { return true }
                if let cached = catalogArtistWall, cached.mode == .allArtists, cached.wall.catalogRevision == browse.revision { return true }
                catalogArtistWall = (
                    mode: .allArtists,
                    hidesSingleOnly: false,
                    wall: TVCatalogWall(
                        catalogRevision: browse.revision,
                        rows: TVCatalogWalls.artistRows(browse.keys, catalog: catalog),
                        sections: browse.sections
                    )
                )
                artistBrowseLayoutCache = nil
                browseLayoutRevision &+= 1
                plog("TV artist layout mode=allArtists artists=\(browse.keys.count) sections=\(browse.sections.count) catalog=yes ms=\(Int((ProcessInfo.processInfo.systemUptime - startedAt) * 1000))")
                return true
            case .albumArtists:
                let cachedRev = (catalogArtistWall?.mode == .albumArtists && catalogArtistWall?.hidesSingleOnly == hidesSingleOnly)
                    ? catalogArtistWall?.wall.catalogRevision : nil
                let fetched = try await host.reader.read { dbCatalog -> LibraryAlbumArtistBrowse?? in
                    if let cachedRev, let dbRev = try? dbCatalog.currentRevision(), (dbRev &* 31 &+ choicesRev) == cachedRev {
                        return .some(nil)
                    }
                    var keeping: Set<String>?
                    if let choicesSnapshot {
                        guard let overrides = LibraryCatalogHost.releaseCategoryOverrides(choicesSnapshot, catalog: dbCatalog) else { return nil }
                        keeping = try LibraryFullReleaseArtistFilter(overrides: overrides).artistIDs(catalog: dbCatalog)
                    }
                    return .some(try dbCatalog.albumArtistBrowse(order: .reading(unknownArtistName: unknownArtistName), keeping: keeping))
                }
                guard let unwrapped = fetched else { return false }
                guard let browse = unwrapped else { return true }
                guard !Task.isCancelled else { return true }
                let combinedRev = browse.revision &* 31 &+ choicesRev
                if let cached = catalogArtistWall, cached.mode == .albumArtists, cached.hidesSingleOnly == hidesSingleOnly,
                   cached.wall.catalogRevision == combinedRev { return true }
                catalogArtistWall = (
                    mode: .albumArtists,
                    hidesSingleOnly: hidesSingleOnly,
                    wall: TVCatalogWall(
                        catalogRevision: combinedRev,
                        rows: TVCatalogWalls.albumArtistRows(browse, catalog: catalog),
                        sections: browse.sections
                    )
                )
                artistBrowseLayoutCache = nil
                browseLayoutRevision &+= 1
                plog("TV artist layout mode=albumArtists artists=\(browse.keys.count) sections=\(browse.sections.count) catalog=yes ms=\(Int((ProcessInfo.processInfo.systemUptime - startedAt) * 1000))")
                return true
            }
        } catch {
            plog("TV artist layout catalog read failed (\(error))")
            return false
        }
    }

    func songBrowseLayout() -> TVSongBrowseLayout? {
        _ = browseLayoutRevision
        guard let page = catalogSongPage else { return nil }
        return TVSongBrowseLayout(items: TVSongIDList(catalog: page.rows), sections: page.sections)
    }

    var songBrowseRevision: Int {
        libraryContentRevision &+ Int(truncatingIfNeeded: library.catalogHost?.revisions.songs ?? 0)
    }

    func prepareSongBrowseLayout() async {
        _ = await prepareCatalogSongPage()
    }

    private func prepareCatalogSongPage() async -> Bool {
        guard let host = library.catalogHost,
              let catalog = host.mirror.caughtUpCatalog ?? host.mirror.readableCatalog else { return false }
        let cachedRev = catalogSongPage?.catalogRevision
        let startedAt = ProcessInfo.processInfo.systemUptime
        let list: LibraryRowList
        do {
            guard let fetched = try await host.reader.read({ dbCatalog -> LibraryRowList? in
                if let cachedRev, (try? dbCatalog.currentRevision()) == cachedRev { return nil }
                return try dbCatalog.songRowList(order: .title, scope: .visibleMusic)
            }) else { return true }
            list = fetched
        } catch {
            guard let fallback = try? catalog.songRowList(order: .title, scope: .visibleMusic) else {
                plog("TV song layout catalog read failed (\(error))")
                return false
            }
            list = fallback
        }
        guard !Task.isCancelled else { return true }
        if let cached = catalogSongPage, cached.catalogRevision == list.revision { return true }
        catalogSongPage = TVCatalogSongPage(
            catalogRevision: list.revision,
            rowids: list.rowids,
            rows: TVCatalogWalls.songIDRows(list.rowids, catalog: catalog),
            sections: TVCatalogWalls.songSections(list.sections, count: list.rowids.count)
        )
        browseLayoutRevision &+= 1
        plog("TV song layout songs=\(list.rowids.count) sections=\(catalogSongPage?.sections.count ?? 0) catalog=yes ms=\(Int((ProcessInfo.processInfo.systemUptime - startedAt) * 1000))")
        return true
    }

    func catalogSongsPageQueue() async -> [String]? {
        guard let page = catalogSongPage, let host = library.catalogHost, host.revisions.isReadable else { return nil }
        return try? await host.reader.songIDs(rowids: page.rowids, scope: .visibleMusic)
    }

    func playableMusicIDsFromCatalog() async -> [String]? {
        guard let host = library.catalogHost, host.revisions.isReadable else { return nil }
        return try? await host.reader.playbackSongIDs(excluding: library.dislikedSongIDs)
    }

    @discardableResult
    func playFromSongsPage(_ song: TVSong) async -> Bool {
        songsPageQueueRequest &+= 1
        let request = songsPageQueueRequest
        let ids = await catalogSongsPageQueue()
        guard request == songsPageQueueRequest, !Task.isCancelled else { return false }
        guard let ids else {
            play(song)
            return true
        }
        return play(song, in: ids)
    }

    // MARK: - Artist Detail Shelves & Album Track Lookups

    func artistSongsOffTheMain(_ id: String) async -> [TVSong]? {
        let revision = libraryContentRevision
        guard let rows = await library.artistSongsOffTheMain(id),
              !Task.isCancelled, revision == libraryContentRevision else { return nil }
        let nonMusicIDs = library.nonMusicSongIDs
        let mapper = songMapper
        return rows.compactMap { nonMusicIDs.contains($0.id) ? nil : mapper.map($0) }
    }

    func artistAlbumShelvesKey(for artist: TVArtist) -> TVArtistAlbumShelvesKey {
        TVArtistAlbumShelvesKey(
            artistID: artist.id,
            artistName: artist.name,
            libraryContent: libraryContentRevision,
            albumCredits: library.albumArtistCreditsRevision,
            releaseCategories: library.releaseCategoryRevision,
            releaseMembership: library.releaseCategoryMembershipRevision,
            manualCategories: AlbumReleaseCategoryStore.shared.revision
        )
    }

    func cachedArtistAlbumShelves(for artist: TVArtist) -> TVArtistAlbumShelves? {
        guard let cache = artistAlbumShelvesCache, cache.key == artistAlbumShelvesKey(for: artist) else {
            return nil
        }
        return cache.shelves
    }

    func artistAlbumShelves(for artist: TVArtist, songs: [TVSong]) async -> TVArtistAlbumShelves? {
        let key = artistAlbumShelvesKey(for: artist)
        if let cache = artistAlbumShelvesCache, cache.key == key { return cache.shelves }
        let manualSnapshot = AlbumReleaseCategoryStore.shared.snapshot
        let manual: [String: Set<AlbumReleaseCategory>]
        if manualSnapshot.isEmpty {
            manual = [:]
        } else {
            guard let resolved = await library.resolvedReleaseOverrides(manualSnapshot) else { return nil }
            manual = resolved
        }
        guard !Task.isCancelled, key == artistAlbumShelvesKey(for: artist) else { return nil }
        let songAlbumIDs = Set(songs.lazy.map(\.albumID).filter { !$0.isEmpty })
        let trimmedName = artist.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayName = trimmedName.isEmpty ? String(localized: "unknown_artist") : trimmedName
        let artistID = artist.id
        let startedAt = ProcessInfo.processInfo.systemUptime
        guard let catalog = caughtUpCatalog else { return nil }
        let reader = readableCatalogReader ?? LibraryCatalogReader(catalog: { catalog })
        guard let (candidates, automaticByAlbumID) = try? await reader.read({ catalog in
            let result = try catalog.artistAlbumShelfCandidates(
                artistID: artistID, displayName: displayName, songAlbumIDs: songAlbumIDs
            )
            return (result, try? catalog.albumReleaseCategories(albumIDs: result.albums.map(\.id)))
        }), !Task.isCancelled, key == artistAlbumShelvesKey(for: artist) else { return nil }
        let worker = Task.detached(priority: .userInitiated) {
            let partition = ArtistAlbumShelfPolicy.partition(
                albums: candidates.albums,
                artistID: artistID,
                displayName: displayName,
                songAlbumIDs: songAlbumIDs,
                isCredited: { candidates.creditedAlbumIDs.contains($0.id) }
            )
            let releaseShelves = ArtistAlbumShelfPolicy.releaseShelves(partition.releases) { album in
                manual[album.id] ?? automaticByAlbumID?[album.id] ?? AlbumReleaseCategoryRule.titleFlags(album.title).categories
            }
            return TVArtistAlbumShelves(partition: partition, releaseShelves: releaseShelves)
        }
        let shelves = await withTaskCancellationHandler {
            await worker.value
        } onCancel: { worker.cancel() }
        guard !Task.isCancelled, key == artistAlbumShelvesKey(for: artist) else { return nil }
        artistAlbumShelvesCache = (key, shelves)
        plog("TV artist albums candidates=\(candidates.albums.count) shown=\(shelves.albumCount) shelves=\(shelves.shelves.count) ms=\(Int((ProcessInfo.processInfo.systemUptime - startedAt) * 1000))")
        return shelves
    }

    /// 首页「为你推荐」:专辑墙顺序里的最后 6 张,主线程外读好的那一份(`TVHomeAlbumRow`,连同卡片借封面的那首);
    /// 新的一版在读时先给上一份,冷启动第一份到之前是空的(这一排先不画),不为它在主线程上给整库专辑排序。
    var recommended: [TVAlbum] {
        _ = libraryContentRevision
        _ = albumArtworkPaletteRevision
        return homeLibrarySummaryCache.recommendedRow.albums(library: library).map(albumMapper.map)
    }

    // MARK: - Chunked Catalog Search (Zero Whole-Library Materialization)

    func releaseSearchCache() {
        searchCache = LibrarySearchCache()
        catalogLookups.removeAll()
    }

    func searchResults(_ query: String, relatedConcepts: [String] = []) async -> TVSearchResults {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let revision = library.searchRevision
        let empty = TVSearchResults(
            artists: [], albums: [], songs: [], relatedConcepts: relatedConcepts, libraryRevision: revision
        )
        guard !q.isEmpty, !Task.isCancelled, let catalog = caughtUpCatalog else { return empty }
        let sourceTypes = sourcesStore.typesByID
        let initialCache = searchCache
        let songLimit = Self.searchRelatedAlbumSongLimit
        let worker = Task.detached(priority: .userInitiated) {
            let fast = Self.computeFastSearch(
                query: q, catalog: catalog, cache: initialCache, sourceTypes: sourceTypes,
                artistLimit: 12, includeAlbums: true, songLimit: songLimit
            )
            let primary: LibrarySearchOutput
            let matchedArtists: [Artist]
            if !fast.output.songResults.isEmpty || !fast.output.albumResults.isEmpty || !fast.artists.isEmpty {
                primary = fast.output
                matchedArtists = fast.artists
            } else {
                primary = Self.computeCatalogSearch(
                    query: q, catalog: catalog, cache: initialCache, sourceTypes: sourceTypes,
                    includeAlbums: true, songLimit: songLimit
                )
                matchedArtists = Self.matchingVisibleArtists(in: catalog, query: q, limit: 12)
            }
            var secondary: [(String, LibrarySearchOutput)] = []
            var rollingCache = primary.cache
            for concept in relatedConcepts.prefix(5) where !Task.isCancelled {
                let fastConcept = Self.computeFastSearch(
                    query: concept, catalog: catalog, cache: rollingCache, sourceTypes: sourceTypes,
                    artistLimit: 0, includeAlbums: false, songLimit: 120
                )
                let out = !fastConcept.output.songResults.isEmpty ? fastConcept.output : Self.computeCatalogSearch(
                    query: concept, catalog: catalog, cache: rollingCache, sourceTypes: sourceTypes,
                    includeAlbums: false, songLimit: 120
                )
                rollingCache = out.cache
                secondary.append((concept, out))
            }
            return (primary, fast.compilationAlbums, secondary, rollingCache, matchedArtists)
        }
        let (primary, compilationAlbums, secondary, updatedCache, matchedArtists) = await withTaskCancellationHandler {
            await worker.value
        } onCancel: { worker.cancel() }
        guard !Task.isCancelled, revision == library.searchRevision else { return empty }
        searchCache = updatedCache
        let spokenWordIDs = library.spokenWordSongIDs
        var seen = Set<String>()
        var hits: [TVSearchHit] = []
        for (concept, output) in [(Optional<String>.none, primary)] + secondary.map({ (Optional($0.0), $0.1) }) {
            for hit in output.songResults where hits.count < 24 {
                guard !spokenWordIDs.contains(hit.song.id),
                      seen.insert(hit.song.id).inserted, let song = song(hit.song.id) else { continue }
                hits.append(.init(
                    song: song, isLyric: hit.matchKind == .lyrics,
                    lyricSnippet: hit.lyricSnippet, relatedConcept: concept
                ))
            }
        }
        let candidateAlbumIDs = Set(
            primary.songResults.lazy
                .filter { ($0.matchKind == .metadata || $0.matchKind == .fuzzy) && !spokenWordIDs.contains($0.song.id) }
                .compactMap(\.song.albumID)
        ).union(compilationAlbums.lazy.filter { !spokenWordIDs.contains($0.songID) }.map(\.albumID))
        let extraAlbums = (try? catalog.albums(visibleIDs: candidateAlbumIDs)) ?? []
        return .init(
            artists: matchedArtists.map(TVArtistMapper().map),
            albums: Self.searchAlbums(primary, albums: extraAlbums, excludingSongIDs: spokenWordIDs).map(albumMapper.map),
            songs: hits,
            relatedConcepts: relatedConcepts,
            libraryRevision: revision
        )
    }

    nonisolated private static func computeFastSearch(
        query: String, catalog: LibraryCatalog, cache: LibrarySearchCache,
        sourceTypes: [String: MusicSourceType], artistLimit: Int, includeAlbums: Bool, songLimit: Int
    ) -> (artists: [Artist], output: LibrarySearchOutput, compilationAlbums: [(albumID: String, songID: String)]) {
        guard let literal = try? catalog.literalSearchMatches(
            query: query, scope: .visible, artistLimit: artistLimit,
            albumLimit: includeAlbums ? LibraryScale.maxMaterializedRows : 0,
            songLimit: max(songLimit * 2, 480)
        ) else {
            return ([], LibrarySearchOutput(songResults: [], albumResults: [], cache: cache), [])
        }
        let output = LibrarySearchWorker.compute(
            query: query, songs: literal.songs, albums: literal.albums, cache: cache,
            sourceTypes: sourceTypes, includeLyrics: false, songLimit: songLimit,
            albumLimit: includeAlbums ? literal.albums.count : 0
        )
        return (literal.artists, output, literal.compilationAlbums)
    }

    nonisolated static func searchAlbums(
        _ output: LibrarySearchOutput,
        albums: [Album],
        excludingSongIDs: Set<String>
    ) -> [Album] {
        var seen = Set(output.albumResults.map(\.id))
        var result = output.albumResults
        let albumByID = Dictionary(albums.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for hit in output.songResults where hit.matchKind == .metadata || hit.matchKind == .fuzzy {
            guard !excludingSongIDs.contains(hit.song.id),
                  let albumID = hit.song.albumID,
                  let album = albumByID[albumID],
                  seen.insert(albumID).inserted else { continue }
            result.append(album)
        }
        return result
    }

    func searchHits(_ query: String) -> (top: TVArtist?, songs: [TVSearchHit]) {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty, let catalog = caughtUpCatalog else { return (nil, []) }
        let fast = Self.computeFastSearch(
            query: q, catalog: catalog, cache: searchCache, sourceTypes: sourcesStore.typesByID,
            artistLimit: 1, includeAlbums: false, songLimit: 120
        )
        let out = (!fast.output.songResults.isEmpty || !fast.artists.isEmpty) ? fast.output : Self.computeCatalogSearch(
            query: q, catalog: catalog, cache: searchCache,
            sourceTypes: sourcesStore.typesByID, includeAlbums: false, songLimit: 120
        )
        searchCache = out.cache
        let spokenWordIDs = library.spokenWordSongIDs
        var hits: [TVSearchHit] = []
        for r in out.songResults where hits.count < 24 {
            guard !spokenWordIDs.contains(r.song.id), let tv = song(r.song.id) else { continue }
            hits.append(TVSearchHit(
                song: tv,
                isLyric: r.matchKind == .lyrics,
                lyricSnippet: r.lyricSnippet,
                relatedConcept: nil
            ))
        }
        let topArtist = fast.artists.first ?? Self.matchingVisibleArtists(in: catalog, query: q, limit: 1).first
        return (topArtist.map(TVArtistMapper().map), hits)
    }

    func searchHits(
        _ query: String,
        relatedConcepts: [String]
    ) -> (top: TVArtist?, songs: [TVSearchHit]) {
        let primary = searchHits(query)
        var intelligentCandidates: [TVSearchHit] = []
        for concept in relatedConcepts {
            let related = searchHits(concept)
            for hit in related.songs {
                intelligentCandidates.append(TVSearchHit(
                    song: hit.song,
                    isLyric: hit.isLyric,
                    lyricSnippet: hit.lyricSnippet,
                    relatedConcept: concept
                ))
            }
        }
        let composition = LibrarySearchCompositionPolicy.compose(
            primaryResultIDs: primary.songs.map(\.id),
            intelligentResultIDs: intelligentCandidates.map(\.id),
            intelligentAvailable: true,
            supplementLimit: max(0, 24 - primary.songs.count)
        )
        let candidatesByID = Dictionary(
            intelligentCandidates.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let supplement = composition.intelligentSupplementIDs.compactMap { candidatesByID[$0] }
        return (primary.top, primary.songs + supplement)
    }

    /// 没输入时是最近听过的艺人(内存里的播放记录,不查目录);输入了是名字对得上的艺人,对不上就不给。
    func searchSuggestions(_ query: String) -> [String] {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else {
            return RecentArtistSuggestions.names(from: PlayHistoryStore.shared.musicEntries.lazy.map(\.artistName))
        }
        let revision = libraryContentRevision
        if let cached = searchSuggestionsCache, cached.query == q, cached.revision == revision {
            return cached.names
        }
        guard let catalog = caughtUpCatalog else { return [] }
        let names = Self.matchingVisibleArtists(in: catalog, query: q, limit: 5).map(\.name)
        searchSuggestionsCache = (q, revision, names)
        return names
    }

    nonisolated private static func computeCatalogSearch(
        query: String,
        catalog: LibraryCatalog,
        cache: LibrarySearchCache,
        sourceTypes: [String: MusicSourceType],
        includeAlbums: Bool,
        songLimit: Int
    ) -> LibrarySearchOutput {
        var cache = cache
        let pageSize = 512
        var page: [Song] = []
        page.reserveCapacity(pageSize)
        var globalBase = 0
        func rank(_ lhs: LibrarySearchResult, _ rhs: LibrarySearchResult) -> ComparisonResult {
            if lhs.score != rhs.score { return lhs.score > rhs.score ? .orderedAscending : .orderedDescending }
            return lhs.song.title.localizedCaseInsensitiveCompare(rhs.song.title)
        }
        var topSongs = TopKBuffer<(offset: Int, hit: LibrarySearchResult)>(limit: max(1, songLimit)) { lhs, rhs in
            let order = rank(lhs.hit, rhs.hit)
            return order == .orderedSame ? lhs.offset < rhs.offset : order == .orderedAscending
        }
        func flushSongPage() {
            guard !page.isEmpty else { return }
            let offsetByID = Dictionary(
                page.enumerated().map { ($0.element.id, globalBase + $0.offset) },
                uniquingKeysWith: { first, _ in first }
            )
            let out = LibrarySearchWorker.compute(
                query: query, songs: page, albums: [], cache: cache,
                sourceTypes: sourceTypes, songLimit: songLimit, albumLimit: 0
            )
            cache = out.cache
            for hit in out.songResults {
                topSongs.insert((offsetByID[hit.song.id] ?? globalBase, hit))
            }
            globalBase += page.count
            page.removeAll(keepingCapacity: true)
        }
        try? catalog.forEachSong(.visible) { _, song in
            if Task.isCancelled { return false }
            page.append(song)
            if page.count >= pageSize { flushSongPage() }
            return true
        }
        if !Task.isCancelled { flushSongPage() }

        var albumResults: [Album] = []
        if includeAlbums, !Task.isCancelled, let keys = try? catalog.albumKeys(visibleOnly: true).keys, !keys.isEmpty {
            var matchedAlbums: [Album] = []
            for start in stride(from: 0, to: keys.count, by: pageSize) {
                if Task.isCancelled { break }
                let chunk = Array(keys[start..<min(keys.count, start + pageSize)])
                guard let batch = try? catalog.albums(keys: chunk, visibleCounts: true), !batch.isEmpty else { continue }
                let chunkHits = LibrarySearchWorker.compute(
                    query: query, songs: [], albums: batch, cache: .init(),
                    includeLyrics: false, songLimit: 0, albumLimit: batch.count
                ).albumResults
                for album in chunkHits where matchedAlbums.count < LibraryScale.maxMaterializedRows {
                    matchedAlbums.append(album)
                }
            }
            if !matchedAlbums.isEmpty, !Task.isCancelled {
                albumResults = LibrarySearchWorker.compute(
                    query: query, songs: [], albums: matchedAlbums, cache: .init(),
                    includeLyrics: false, songLimit: 0, albumLimit: matchedAlbums.count
                ).albumResults
            }
        }
        return LibrarySearchOutput(songResults: topSongs.sorted().map(\.hit), albumResults: albumResults, cache: cache)
    }

    nonisolated private static func matchingVisibleArtists(in catalog: LibraryCatalog, query: String, limit: Int) -> [Artist] {
        guard limit > 0, let keys = try? catalog.artistKeys(visibleOnly: true).keys, !keys.isEmpty else { return [] }
        var matched: [Artist] = []
        for start in stride(from: 0, to: keys.count, by: 512) {
            if Task.isCancelled || matched.count >= limit { break }
            let chunk = Array(keys[start..<min(keys.count, start + 512)])
            guard let batch = try? catalog.artists(keys: chunk, visibleCounts: true) else { continue }
            for artist in batch where artist.name.localizedCaseInsensitiveContains(query) {
                matched.append(artist)
                if matched.count >= limit { break }
            }
        }
        return matched
    }
}
#endif
