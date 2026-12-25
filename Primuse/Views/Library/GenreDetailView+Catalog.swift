import Foundation
import Observation
import PrimuseKit

/// 流派详情页在曲库目录上的分页歌曲查询：只持整列 4 字节行号，按可见窗口分页物化 `Song`。
struct LibraryGenreSongListQuery: LibraryListQuery {
    let genreID: String

    func fetchRows(_ catalog: LibraryCatalog) throws -> LibraryListRows {
        let list = try catalog.genreSongRowList(genreID: genreID)
        return LibraryListRows(ids: list.rowids, sections: list.sections, revision: list.revision)
    }

    func materialize(_ ids: [Int32], catalog: LibraryCatalog, rowCache: LibraryRowCache) throws -> [Int32: Song] {
        let songs = try rowCache.songs(forRowids: ids, in: catalog)
        var result: [Int32: Song] = [:]
        for (rowid, song) in zip(ids, songs) where song != nil {
            result[rowid] = song
        }
        return result
    }

    func isAffected(by change: LibraryCatalogChange) -> Bool {
        change.invalidatesEverything || change.changesMembership || !change.updatedRowids.isEmpty
    }
}

/// 流派详情页异步目录数据源：禁止在 `GenreDetailView.body` 中主线程同步全量查库。
/// 歌曲走 `LibraryListModel` 分页物化，专辑与背景代表曲在后台线程按有界 SQL 读取。
@MainActor
@Observable
final class GenreDetailCatalogModel {
    private(set) var songModel: LibraryListModel<LibraryGenreSongListQuery>?
    private(set) var albums: [Album] = []
    private(set) var albumCount: Int
    private(set) var songCount: Int
    private(set) var artworkTintSong: Song?
    // crash-pattern: allow library-array-property bounded up to 600 cover wall pool songs for one genre
    private(set) var coverWallSongs: [Song]?
    private(set) var isLoading = true
    // crash-pattern: allow library-array-property bounded fallback songs when catalog host is unavailable (capped at maxMaterializedRows)
    private(set) var fallbackSongs: [Song] = []
    #if os(iOS)
    // crash-pattern: allow song-id-collection-property bounded <= maxMaterializedRows for iOS in-genre search scope
    private(set) var boundedScopeSongIDs: Set<String> = []
    #endif

    @ObservationIgnored private weak var boundLibrary: MusicLibrary?
    @ObservationIgnored private var currentGenreID: String

    init(genre: LibraryGenre) {
        self.currentGenreID = genre.id
        self.albumCount = genre.albumCount
        self.songCount = genre.songCount
    }

    deinit {}
}

extension GenreDetailCatalogModel {
    struct LoadKey: Equatable {
        let genreID: String
        let catalogReadable: Bool
        let catalogRevision: UInt64
        let fallbackRevision: Int
        let wantsCoverWall: Bool
    }

    private struct CatalogPayload: Sendable {
        let albums: [Album]
        let albumCount: Int
        let songCount: Int
        let backdropSong: Song?
        // crash-pattern: allow library-array-property bounded up to 600 cover wall pool songs transferred from background task
        let coverWallSongs: [Song]?
        #if os(iOS)
        // crash-pattern: allow song-id-collection-property bounded <= maxMaterializedRows for iOS search scope
        let scopeSongIDs: Set<String>
        #endif
    }

    func loadKey(genre: LibraryGenre, library: MusicLibrary, wantsCoverWall: Bool) -> LoadKey {
        let readable = library.catalogHost?.revisions.isReadable == true
        let revision: UInt64
        if let rev = library.catalogHost?.revisions {
            revision = rev.everything &+ rev.membership &* 31 &+ rev.songs &* 131 &+ rev.albums &* 997
        } else {
            revision = 0
        }
        return LoadKey(
            genreID: genre.id,
            catalogReadable: readable,
            catalogRevision: revision,
            fallbackRevision: library.catalogHost == nil ? library.visibleSongCollectionRevision : 0,
            wantsCoverWall: wantsCoverWall
        )
    }

    var displayedSongCount: Int {
        if let songModel { return songModel.count }
        return fallbackSongs.count
    }

    var displayedHeaderSongCount: Int {
        if let songModel {
            return songModel.isLoading ? songCount : songModel.count
        }
        return isLoading ? songCount : fallbackSongs.count
    }

    var displayedHeaderAlbumCount: Int {
        albumCount
    }

    func song(at index: Int) -> Song? {
        if let songModel { return songModel.item(at: index) }
        return fallbackSongs.indices.contains(index) ? fallbackSongs[index] : nil
    }

    func materializedOrderedSongIDs() -> [String] {
        if let songModel {
            return songModel.materializedItems.map(\.id)
        }
        return fallbackSongs.map(\.id)
    }

    /// 播放全部 / 随机 / 点播 / 有界全选时在主线程外解析歌曲 id（不阻塞 `body`）。
    func orderedSongIDs(limit: Int? = nil) async -> [String]? {
        if let reader = boundLibrary?.readableCatalogReader {
            let genreID = currentGenreID
            let boundedLimit = limit.map { max(0, min($0, LibraryScale.maxMaterializedRows)) }
            do {
                return try await reader.read { catalog -> [String] in
                    let rowids = try catalog.genreSongRowList(genreID: genreID).rowids
                    guard !rowids.isEmpty else { return [] }
                    let slice: [Int32] = if let boundedLimit {
                        Array(rowids.prefix(boundedLimit))
                    } else {
                        Array(rowids)
                    }
                    return try catalog.songIDs(atRowids: slice).compactMap { $0 }
                }
            } catch {
                plog("📚 genre detail song IDs failed: \(error)")
                return nil
            }
        }
        if let limit {
            return Array(fallbackSongs.prefix(max(0, min(limit, LibraryScale.maxMaterializedRows))).map(\.id))
        }
        return fallbackSongs.map(\.id)
    }

    func load(genre: LibraryGenre, library: MusicLibrary, wantsCoverWall: Bool) async {
        boundLibrary = library
        if currentGenreID != genre.id {
            currentGenreID = genre.id
            songModel?.deactivate()
            songModel = nil
            albums = []
            albumCount = genre.albumCount
            songCount = genre.songCount
            artworkTintSong = nil
            coverWallSongs = nil
            fallbackSongs = []
            isLoading = true
        }

        if let host = library.catalogHost, host.revisions.isReadable {
            if songModel == nil || songModel?.query.genreID != genre.id {
                let model = LibraryListModel(
                    query: LibraryGenreSongListQuery(genreID: genre.id),
                    reader: host.reader,
                    revisions: host.revisions,
                    pageSize: 120,
                    prefetchDistance: 120,
                    debounce: .milliseconds(250)
                )
                songModel = model
                model.activate()
            }
            let representativeIDs = genre.representativeSongIDs
            let genreID = genre.id
            do {
                let payload = try await host.reader.read { catalog -> CatalogPayload in
                    let albumResult = try catalog.genreAlbums(genreID: genreID, limit: LibraryScale.maxMaterializedRows)
                    let backdrop = try catalog.genreBackdropSong(genreID: genreID, preferredIDs: representativeIDs)
                    let rowList = try catalog.genreSongRowList(genreID: genreID)
                    var wallSongs: [Song]?
                    #if os(iOS)
                    if wantsCoverWall, !rowList.rowids.isEmpty {
                        let sample = try catalog.songs(rowids: Array(rowList.rowids.prefix(600)))
                        let pooled = CollectionCoverWall.pool(from: sample, focusGroupKey: nil)
                        if CoverWallLayoutPolicy.prefersWall(distinctCoverCount: pooled.count) {
                            wallSongs = pooled.map(\.element)
                        }
                    }
                    let scopeIDs = Set(try catalog.songIDs(
                        atRowids: Array(rowList.rowids.prefix(LibraryScale.maxMaterializedRows))
                    ).compactMap { $0 })
                    return CatalogPayload(
                        albums: albumResult.albums,
                        albumCount: albumResult.totalCount,
                        songCount: rowList.rowids.count,
                        backdropSong: backdrop,
                        coverWallSongs: wallSongs,
                        scopeSongIDs: scopeIDs
                    )
                    #else
                    _ = wantsCoverWall
                    return CatalogPayload(
                        albums: albumResult.albums,
                        albumCount: albumResult.totalCount,
                        songCount: rowList.rowids.count,
                        backdropSong: backdrop,
                        coverWallSongs: wallSongs
                    )
                    #endif
                }
                guard !Task.isCancelled, currentGenreID == genre.id else { return }
                albums = payload.albums
                albumCount = payload.albumCount
                songCount = payload.songCount
                artworkTintSong = payload.backdropSong
                coverWallSongs = payload.coverWallSongs
                #if os(iOS)
                boundedScopeSongIDs = payload.scopeSongIDs
                #endif
                isLoading = false
            } catch {
                plog("📚 genre detail catalog load failed: \(error)")
            }
            return
        }

        guard library.catalogHost == nil, library.isReady else { return }
        fallbackSongs = []
        albums = []
        albumCount = 0
        songCount = 0
        artworkTintSong = genre.representativeSongIDs.lazy.compactMap { library.visibleSong(id: $0) }.first
        #if os(iOS)
        coverWallSongs = nil
        boundedScopeSongIDs = []
        #endif
        isLoading = false
    }

    func deactivate() {
        songModel?.deactivate()
    }
}
