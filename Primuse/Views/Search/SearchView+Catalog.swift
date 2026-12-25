import Foundation
import PrimuseKit

/// 搜索页从曲库目录读取的计数、集合与收听空间辅助方法。
@MainActor
enum SearchCatalogSupport {
    static func answersFromCatalog(_ library: MusicLibrary) -> Bool {
        library.isUsable
    }

    static func libraryIsEmpty(_ library: MusicLibrary) -> Bool {
        guard answersFromCatalog(library),
              let counts = LibraryHubCatalogCountsModel.shared(for: library)?.readableCounts else { return false }
        return counts.visibleSongCount == 0
    }

    enum Count { case music, albums, artists }

    static func countText(_ count: Count, _ library: MusicLibrary) -> String {
        guard answersFromCatalog(library),
              let counts = LibraryHubCatalogCountsModel.shared(for: library)?.readableCounts else { return "—" }
        switch count {
        case .music: return "\(counts.music)"
        case .albums: return "\(counts.albums)"
        case .artists: return "\(counts.artists)"
        }
    }

    static func needsTheSongModel(_ library: MusicLibrary, query: String, scope: LibrarySearchScope?, intelligent: Bool) -> Bool {
        false
    }

    // MARK: Albums and artists

    /// 专辑、艺人的命中从目录准备(`LibraryCatalogCollectionSearch`)时的范围;模型在内存里时 nil(照旧交整份数组)。
    static func collectionScope(_ library: MusicLibrary, albums: Bool, artists: Bool) -> SearchCollectionCatalogScope? {
        guard answersFromCatalog(library), albums || artists, let reader = library.readableCatalogReader,
              let revisions = library.catalogHost?.revisions else { return nil }
        return SearchCollectionCatalogScope(
            reader: reader, catalog: ObjectIdentifier(reader), albums: albums, artists: artists,
            revision: revisions.catalogRevision
        )
    }

    /// 要不要「歌名命中带出的专辑」(`LibrarySearchIndex.search` 的 `wantsAlbums`,也决定专辑块开着时要不要搜元数据):
    /// 模型在内存里时同以前看交进去的专辑数组;不在时(C1)专辑块开着、从目录准备专辑就要 —— 不再因为那份数组是空的
    /// 就不要,两种状态下这一句的答案相同。
    static func wantsAlbums(_ albums: [Album], _ catalog: SearchCollectionCatalogScope?) -> Bool {
        !albums.isEmpty || catalog?.albums == true
    }

    /// 专辑、艺人的命中:`catalog` 为 nil 时同以前交给 `index`(内存里的数组);否则从目录准备、打分与先后相同。
    static func collections(
        index: LibraryCatalogSearchIndex, query: String, albums: [Album], artists: [Artist],
        relatedAlbums: [Album] = [], semanticArtists: Bool = false, includePinyin: Bool = true,
        catalog: SearchCollectionCatalogScope?
    ) async -> LibraryCatalogSearchIndex.Output {
        guard let catalog else {
            return await index.search(
                query: query, albums: albums, artists: artists, relatedAlbums: relatedAlbums,
                semanticArtists: semanticArtists, includePinyin: includePinyin
            )
        }
        return await LibraryCatalogCollectionSearch.shared.search(
            query: query, scope: catalog, relatedAlbums: relatedAlbums,
            semanticArtists: semanticArtists, includePinyin: includePinyin
        )
    }

    // MARK: Spoken word and ambient spaces

    /// 有声书与本机播客的目录书架快照（读预分好的 `book` + `songBook`，不物化整库章节 `[Song]`）。
    struct CatalogSpokenShelfSnapshot: Sendable {
        let books: [SpokenWordBook]
        // crash-pattern: allow library-array-property one cover song per book capped by LibraryScale.maxMaterializedRows
        let coverSongsByBookID: [String: Song]
    }

    static func catalogSpokenBooks(
        _ library: MusicLibrary,
        store: SpokenWordStore = .shared
    ) async -> CatalogSpokenShelfSnapshot? {
        guard let booksShelf = await SpokenWordCatalogShelf.shelf(.books, in: library, store: store),
              let podcastsShelf = await SpokenWordCatalogShelf.shelf(.localPodcasts, in: library, store: store) else {
            return nil
        }
        var covers = booksShelf.coverSongsByBookID
        for (bookID, song) in podcastsShelf.coverSongsByBookID {
            guard covers.count < LibraryScale.maxMaterializedRows else { break }
            if covers[bookID] == nil {
                covers[bookID] = song
            }
        }
        return CatalogSpokenShelfSnapshot(
            books: booksShelf.index.books + podcastsShelf.index.books,
            coverSongsByBookID: covers
        )
    }

    /// 兼容旧测试入口：按目录顺序读取有声书与本机播客条目，但严格受 `LibraryScale.maxMaterializedRows` 上限约束。
    static func catalogSpokenSongs(_ library: MusicLibrary) async -> [Song]? {
        guard let reader = library.readableCatalogReader else { return nil }
        do {
            return try await reader.read { catalog in
                let bookRows = try catalog.rowList(LibrarySongScope(kinds: [.spokenWord])).rowids
                let books = try catalog.songs(rowids: bookRows.prefix(LibraryScale.maxMaterializedRows))
                let remaining = max(0, LibraryScale.maxMaterializedRows - books.count)
                guard remaining > 0 else { return books }
                let podcastRows = try catalog.rowList(LibrarySongScope(kinds: [.podcast])).rowids
                let podcasts = try catalog.songs(rowids: podcastRows.prefix(remaining))
                return books + podcasts
            }
        } catch {
            plog("🔎 spoken-word search from the catalog failed: \(error)")
            return nil
        }
    }

    /// 在后台线程按 id 从曲库目录解析搜索命中的艺人（关键词艺人 + 歌曲关联艺人 + 语义艺人），
    /// 避免 `SearchView.body` 单帧多次主线程同步查 SQLite。
    static func resolveMatchingArtists(
        keywordArtists: [Artist],
        songArtistIDs: [String],
        semanticArtists: [Artist],
        library: MusicLibrary
    ) async -> [Artist] {
        let keywordIDs = keywordArtists.map(\.id)
        guard !keywordIDs.isEmpty || !songArtistIDs.isEmpty || !semanticArtists.isEmpty else {
            return []
        }
        var orderedIDs: [String] = []
        var seen = Set<String>()
        orderedIDs.reserveCapacity(keywordIDs.count + songArtistIDs.count)
        for id in keywordIDs where seen.insert(id).inserted {
            orderedIDs.append(id)
        }
        for id in songArtistIDs where seen.insert(id).inserted {
            orderedIDs.append(id)
        }
        let boundedIDs = orderedIDs.count > LibraryScale.maxMaterializedRows
            ? Array(orderedIDs.prefix(LibraryScale.maxMaterializedRows))
            : orderedIDs

        var resolved: [Artist]
        if let reader = library.readableCatalogReader {
            do {
                resolved = try await reader.read { catalog -> [Artist] in
                    var found: [Artist] = []
                    found.reserveCapacity(boundedIDs.count)
                    for id in boundedIDs {
                        if Task.isCancelled { return [] }
                        if let artist = try catalog.visibleArtist(id: id) {
                            found.append(artist)
                        }
                    }
                    return found
                }
            } catch {
                plog("🔎 Search matchingArtists catalog resolve failed: \(error.localizedDescription)")
                resolved = keywordArtists
            }
        } else if library.catalogHost == nil, library.isReady {
            resolved = boundedIDs.compactMap { library.visibleArtist(id: $0) }
        } else {
            resolved = keywordArtists
        }
        guard !Task.isCancelled else { return [] }
        var finalSeen = Set(resolved.map(\.id))
        for artist in semanticArtists where finalSeen.insert(artist.id).inserted {
            resolved.append(artist)
        }
        return resolved
    }

    /// 分好的书按它缓存:不在内存里时跟着目录的归书修订号。
    static func catalogBookRevision(_ library: MusicLibrary) -> UInt64 {
        library.catalogHost?.revisions.books ?? 0
    }

    /// 环境音那一组:同 `ambientSongs`(可见的环境音,库内顺序),从目录读;环境音通常不多,至多
    /// `maxMaterializedRows` 段。读不了时 nil。最近一份留着给点播时排同组的几段。
    static func catalogAmbientSongs(_ library: MusicLibrary) async -> [Song]? {
        guard let reader = library.readableCatalogReader else { return nil }
        do {
            let songs = try await reader.read { catalog in
                let rows = try catalog.rowList(LibrarySongScope(kinds: [.ambient])).rowids
                return try catalog.songs(rowids: rows.prefix(LibraryScale.maxMaterializedRows))
            }
            lastAmbientSongs = songs
            return songs
        } catch {
            plog("🔎 ambient search from the catalog failed: \(error)")
            return nil
        }
    }

    // crash-pattern: allow library-array-property bounded up to maxMaterializedRows ambient sounds read from catalog
    private static var lastAmbientSongs: [Song] = []

    static func ambientSongsForPlayback(_ library: MusicLibrary) -> [Song] {
        lastAmbientSongs.isEmpty ? library.catalogAmbientSongs() : lastAmbientSongs
    }
}

/// 专辑、艺人命中从目录准备时带的东西:目录、要不要专辑 / 艺人,以及准备按哪一代目录排。
struct SearchCollectionCatalogScope: Sendable {
    let reader: LibraryCatalogReader
    /// 哪一个目录(一个进程里可能有几个曲库,测试里就是):换了目录整代重排。
    let catalog: ObjectIdentifier
    let albums: Bool
    let artists: Bool
    /// 目录修订号独立于当前搜索范围。
    let revision: Int64
}

extension SearchCollectionCatalogScope {
    /// 歌名命中带出的专辑按 id 从目录取(C1,交给 `LibrarySearchIndex.search(albumsByID:)`):一次批量的按 id 读
    /// (`albums(visibleIDs:)`,至多 `songLimit * 2` 个 id 的几倍,远在物化上限之内),给的专辑与 `visibleAlbums` 里同
    /// id 的那张相同、不可见的不给。不要专辑时 nil。读失败时空(同旁边按 id 回查歌的那一步:记日志,这一次搜索没有
    /// 这几张;目录下一次动时搜索页重搜)。
    var albumsByID: (@Sendable (Set<String>) async -> [String: Album])? {
        guard albums else { return nil }
        let reader = self.reader
        return { ids in
            do {
                let found = try await reader.read { try $0.albums(visibleIDs: ids) }
                return Dictionary(found.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            } catch {
                if !(error is CancellationError) {
                    plog("🔎 Song-matched albums from the catalog failed: \(error.localizedDescription)")
                }
                return [:]
            }
        }
    }
}

/// 专辑与艺人分批建索引。艺人独立于专辑区块，关闭专辑结果也能搜到只在专辑上署名的人。
actor LibraryCatalogCollectionSearch {
    static let shared = LibraryCatalogCollectionSearch()

    private var store: LibraryCollectionSearchStore?
    private var storeResolved = false
    private var preparedFor: (catalog: ObjectIdentifier, revision: Int64)?
    private var generation: Int64 = 0
    /// 艺人每一块读到的位置:搜索被取消之后同一代接着排,从停下的那一块续读,不从头翻。
    private var artistPageEnds: [Int64] = []

    private func resolveStore() async -> LibraryCollectionSearchStore? {
        if storeResolved { return store }
        let database = await LibrarySearchIndex.shared.collectionSearchDatabase()
        // 等搜索库打开时另一次搜索先建好了:用同一个,目录那份行只能有一个实例在记账。
        if storeResolved { return store }
        if let database {
            store = LibraryCollectionSearchStore.catalog(writer: database)
        } else {
            store = try? LibraryCollectionSearchStore.temporary()
        }
        storeResolved = true
        return store
    }

    func search(
        query: String, scope: SearchCollectionCatalogScope, relatedAlbums: [Album],
        semanticArtists: Bool, includePinyin: Bool
    ) async -> LibraryCatalogSearchIndex.Output {
        let empty = LibraryCatalogSearchIndex.Output(albums: [], artists: [])
        guard let store = await resolveStore() else { return empty }
        if preparedFor?.catalog != scope.catalog || preparedFor?.revision != scope.revision {
            preparedFor = (scope.catalog, scope.revision)
            generation &+= 1
        }
        let generation = generation
        do {
            let catalog = try await scope.reader.catalogHandle()
            var albumKeys: ContiguousArray<Int32>?
            let chunk = LibraryScale.maxMaterializedRows
            let ids = try store.searchRows(
                query: query,
                generation: generation, includeAlbums: scope.albums, includeArtists: scope.artists,
                albumRows: { index in
                    if albumKeys == nil { albumKeys = try catalog.albumKeys(visibleOnly: true).keys }
                    guard let keys = albumKeys, index * chunk < keys.count else { return [] }
                    return try catalog.albums(keys: keys[(index * chunk)..<min(keys.count, (index + 1) * chunk)])
                        .map { .init(id: $0.id, text: $0.displayTitle, secondary: $0.artistName ?? "") }
                },
                artistRows: { index in
                    artistPageEnds.removeLast(max(0, artistPageEnds.count - index))
                    while true {
                        let page = try catalog.searchArtistNames(after: artistPageEnds.last ?? 0)
                        guard let last = page.last else { return [] }
                        artistPageEnds.append(last.reference)
                        if artistPageEnds.count > index { return page.map { .init(id: $0.id, text: $0.name) } }
                    }
                },
                relatedAlbumIDs: relatedAlbums.map(\.id),
                semanticArtists: semanticArtists,
                includePinyin: includePinyin,
                isCancelled: { Task.isCancelled }
            )
            guard !Task.isCancelled else { return empty }
            let albums = try catalog.albums(visibleIDs: ids.albumIDs.prefix(LibraryScale.maxMaterializedRows))
            var artists: [Artist] = []
            for id in ids.artistIDs {
                guard !Task.isCancelled else { return empty }
                if let artist = try catalog.visibleArtist(id: id) ?? catalog.visibleAlbumArtist(id: id) {
                    artists.append(artist)
                    if artists.count == LibraryScale.maxMaterializedRows { break }
                }
            }
            return LibraryCatalogSearchIndex.Output(albums: albums, artists: artists)
        } catch {
            plog("🔎 Album/artist search from the catalog failed: \(error.localizedDescription)")
            return empty
        }
    }
}
