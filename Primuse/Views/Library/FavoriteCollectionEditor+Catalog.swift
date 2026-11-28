import Foundation
import Observation
import PrimuseKit

/// 一次整库筛选的产物。这部分放到后台算完再整体交给视图；已收藏的那几条则在
/// 主线程同步解析（都是 O(1) 查找），勾选后立刻出现，不用等后台那一轮。
struct FavoriteCollectionEditorContent: Sendable {
    var albums: [Album] = []
    var artists: [Artist] = []
    var playlists: [Playlist] = []
    var playlistSongCounts: [String: Int] = [:]
}

/// 整库筛选的实际工作。写成文件作用域的自由函数，明确不带任何 actor 隔离，
/// 可以直接在后台任务里跑。
func buildFavoriteCollectionEditorContent(
    pins: [QuickAccessPinReference],
    albums: [Album],
    artists: [Artist],
    playlists: [Playlist],
    playlistSongCounts: [String: Int],
    query: String
) -> FavoriteCollectionEditorContent {
    let pinnedAlbumIDs = Set(pins.lazy.filter { $0.kind == .album }.map(\.itemID))
    let pinnedArtistIDs = Set(pins.lazy.filter { $0.kind == .artist }.map(\.itemID))
    let pinnedPlaylistIDs = Set(pins.lazy.filter { $0.kind == .playlist }.map(\.itemID))

    return FavoriteCollectionEditorContent(
        albums: QuickAccessCandidatePolicy.filtered(
            albums,
            id: \.id,
            pinnedIDs: pinnedAlbumIDs,
            query: query,
            searchFields: { [$0.title, $0.artistName] }
        ),
        artists: QuickAccessCandidatePolicy.filtered(
            artists,
            id: \.id,
            pinnedIDs: pinnedArtistIDs,
            query: query,
            searchFields: { [$0.name] }
        ),
        playlists: QuickAccessCandidatePolicy.filtered(
            playlists,
            id: \.id,
            pinnedIDs: pinnedPlaylistIDs,
            query: query,
            searchFields: { [$0.name] }
        ),
        playlistSongCounts: playlistSongCounts
    )
}

// MARK: - 歌曲模型不在内存里时的候选(U11)

/// 「编辑收藏」的专辑或艺人候选在曲库目录上:可见专辑按专辑墙的先后(`albumKeys(visibleOnly: true)`,同 `visibleAlbums`)、
/// 可见艺人按艺人列表的先后(`artistKeys(visibleOnly: true)`,同 `visibleArtists`),去掉已收藏的,再按搜索词筛 ——
/// 同 `buildFavoriteCollectionEditorContent` 用的 `QuickAccessCandidatePolicy.filtered`(同样的字段、同样的比较)。
/// 不搜索时只看键(已收藏的几个按 id 换成键去掉),不物化;搜索时分批物化来看字段。候选按页物化。
struct FavoriteCandidateCatalogQuery: LibraryListQuery {
    enum Kind: Sendable {
        case albums
        case artists
    }

    let kind: Kind
    let pinnedIDs: Set<String>
    let query: String

    func fetchRows(_ catalog: LibraryCatalog) throws -> LibraryListRows {
        let list = kind == .albums ? try catalog.albumKeys(visibleOnly: true) : try catalog.artistKeys(visibleOnly: true)
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            let pinned = kind == .albums ? try catalog.albumKeys(forIDs: pinnedIDs) : try catalog.artistKeys(forIDs: pinnedIDs)
            return LibraryListRows(ids: list.keys.filter { !pinned.contains($0) }, sections: [], revision: list.revision)
        }
        var kept = ContiguousArray<Int32>()
        // 专辑、艺人按键物化不经行缓存(行缓存只缓存歌),给一份空的就行。
        let rowCache = LibraryRowCache(capacity: 1)
        var start = 0
        while start < list.keys.count {
            let end = min(list.keys.count, start + LibraryScale.maxMaterializedRows)
            let chunk = Array(list.keys[start..<end])
            for (key, candidate) in try fields(chunk, catalog: catalog, rowCache: rowCache) where !pinnedIDs.contains(candidate.id)
                && QuickAccessCandidatePolicy.matches(query: trimmed, fields: candidate.fields) {
                kept.append(key)
            }
            start = end
        }
        return LibraryListRows(ids: kept, sections: [], revision: list.revision)
    }

    func materialize(_ ids: [Int32], catalog: LibraryCatalog, rowCache: LibraryRowCache) throws -> [Int32: FavoriteCandidate] {
        switch kind {
        case .albums:
            try LibraryAlbumListQuery(visibleOnly: true).materialize(ids, catalog: catalog, rowCache: rowCache).mapValues { .album($0) }
        case .artists:
            try LibraryArtistListQuery(visibleOnly: true).materialize(ids, catalog: catalog, rowCache: rowCache).mapValues { .artist($0) }
        }
    }

    func isAffected(by change: LibraryCatalogChange) -> Bool { true }

    /// 一批键的 id 与搜索要看的字段,先后不变(物化不到的键跳过)。
    private func fields(
        _ keys: [Int32], catalog: LibraryCatalog, rowCache: LibraryRowCache
    ) throws -> [(Int32, (id: String, fields: [String?]))] {
        let materialized = try materialize(keys, catalog: catalog, rowCache: rowCache)
        return keys.compactMap { key in
            switch materialized[key] {
            case .album(let album)?: (key, (album.id, [album.title, album.artistName]))
            case .artist(let artist)?: (key, (artist.id, [artist.name]))
            case nil: nil
            }
        }
    }
}

enum FavoriteCandidate: Sendable {
    case album(Album)
    case artist(Artist)
}

struct FavoriteCandidateCatalogKey: Hashable, Sendable {
    let pins: [String]
    let query: String
}

typealias FavoriteCandidateCatalogList = LibraryCatalogBrowseList<FavoriteCandidateCatalogQuery, FavoriteCandidateCatalogKey>

/// 「编辑收藏」页在歌曲模型不在内存里时的两份候选。目录答得了时页面不再为候选占用模型;答不了(目录读不了、读失败)时
/// 照旧占用(`.songModelPage`),装回来按内存里的数组列 —— 不拿空列表当「没有可加的」。
@MainActor
@Observable
final class FavoriteCatalogCandidates {
    let albums = FavoriteCandidateCatalogList()
    let artists = FavoriteCandidateCatalogList()
    /// 最近一次按什么条件要的候选:这一组读失败过就不再从目录列。
    private(set) var requested: FavoriteCandidateCatalogKey?
    /// 两份列表在用(模型装回来时放掉,只放一次)。
    @ObservationIgnored private var listing = false

    init() {}
}

extension FavoriteCatalogCandidates {
    /// 这一刻候选从目录列:模型不在内存里、曲库可用、目录可读,而且这一组条件没有读失败过。
    func answers(_ library: MusicLibrary) -> Bool {
        guard !library.isReady, library.isUsable, let host = library.catalogHost, host.revisions.isReadable else { return false }
        guard let requested else { return true }
        return albums.failedKey != requested && artists.failedKey != requested
    }

    /// 按眼下已收藏的、搜索词更新两份候选;返回 false:模型在内存里(页面照旧用数组,目录这两份放掉),
    /// 或目录答不了(页面照旧等模型)。
    @discardableResult
    func update(pins: [QuickAccessPinReference], query: String, library: MusicLibrary) -> Bool {
        guard !library.isReady else {
            if listing {
                listing = false
                albums.reset()
                artists.reset()
            }
            return false
        }
        let key = FavoriteCandidateCatalogKey(pins: pins.map(\.id), query: query)
        if requested != key { requested = key }
        guard answers(library), let host = library.catalogHost else { return false }
        let albumIDs = Set(pins.lazy.filter { $0.kind == .album }.map(\.itemID))
        let artistIDs = Set(pins.lazy.filter { $0.kind == .artist }.map(\.itemID))
        listing = true
        albums.update(key, host: host, query: FavoriteCandidateCatalogQuery(kind: .albums, pinnedIDs: albumIDs, query: query))
        artists.update(key, host: host, query: FavoriteCandidateCatalogQuery(kind: .artists, pinnedIDs: artistIDs, query: query))
        return true
    }

    /// 两份候选还有没取到的(页面摆「正在加载」)。
    var isPending: Bool { albums.model == nil || artists.model == nil }
}
