#if os(tvOS)
import Foundation
import PrimuseKit

/// Top Shelf 上架的「在听的书」:正在放的那本在前,其余在听的按最近听过、同一时刻按 id,归档的不上,至多 8 本。
enum TVTopShelfBooks {
    static let limit = 8
    /// 「最近添加」那一节的专辑数。
    static let albumLimit = 12

    static func listening(
        _ books: [SpokenWordBook], currentBookID: String?, archivedBookIDs: Set<String>, limit: Int = TVTopShelfBooks.limit
    ) -> [SpokenWordBook] {
        Array(books
            .filter { ($0.isInProgress || $0.id == currentBookID) && !archivedBookIDs.contains($0.id) }
            .sorted {
                if ($0.id == currentBookID) != ($1.id == currentBookID) { return $0.id == currentBookID }
                let lhs = $0.lastListenedAt ?? .distantPast
                let rhs = $1.lastListenedAt ?? .distantPast
                return lhs == rhs ? $0.id < $1.id : lhs > rhs
            }
            .prefix(limit))
    }
}

/// Top Shelf 要的曲库内容:在听的书、每本书封面用的那一章、最近添加的专辑。都有上界(8 本书、8 首歌、12 张专辑)。
struct TVTopShelfLibraryContent: Sendable {
    var books: [SpokenWordBook] = []
    /// 书 id → 封面用的那一章(续听的那章,没有就第一章)。
    // crash-pattern: allow library-array-property 每本上架的书一首,至多 TVTopShelfBooks.limit(8)首
    var covers: [String: Song] = [:]
    /// 最近添加的专辑;一张也没有时是专辑墙打头的几张。
    var albums: [Album] = []
}

/// Top Shelf 上次从目录读到的内容与当时的依据。由 `TVStore` 持有,依据没变就不再读;目录此刻读不了时
/// 照旧用上一次的,不把架上的书和专辑先清空。
@MainActor
final class TVTopShelfLibraryCache {
    struct BooksKey: Equatable {
        let catalogRevision: UInt64
        let progressRevision: Int
        let currentBookID: String?
    }

    struct AlbumsKey: Equatable {
        let catalogRevision: UInt64
        let includesExternal: Bool
    }

    var booksKey: BooksKey?
    var albumsKey: AlbumsKey?
    var content = TVTopShelfLibraryContent()

    init() {}
}

extension TVStore {
    /// Top Shelf 的书与专辑,在主线程外从目录读(以前每次发布都在主线程上把有声书的章节整份解码、再分一遍书,
    /// 「最近添加」整表扫一遍;发布跟着收听进度、电台、播客的每次变化来)。书直接读目录里分好的
    /// 不解码歌、不重新分书,只保留要上架的几本。
    func topShelfLibraryContent(currentBookID: String?) async -> TVTopShelfLibraryContent {
        let cache = topShelfLibraryCache
        guard let host = library.catalogHost, let reader = readableCatalogReader else { return cache.content }
        let progressStore = SpokenWordStore.shared
        let includesExternal = UserDefaults.standard.bool(forKey: RecentlyAddedAlbumPolicy.showsExternalAlbumsKey)
        let booksKey = TVTopShelfLibraryCache.BooksKey(
            catalogRevision: host.revisions.songs, progressRevision: progressStore.revision, currentBookID: currentBookID
        )
        let albumsKey = TVTopShelfLibraryCache.AlbumsKey(
            catalogRevision: host.revisions.songs, includesExternal: includesExternal
        )
        let readsBooks = cache.booksKey != booksKey
        let readsAlbums = cache.albumsKey != albumsKey
        guard readsBooks || readsAlbums else { return cache.content }
        let progress = readsBooks
            ? TVSiriVocabularyRefresher.progress(positions: progressStore.positions, finishedAt: progressStore.finishedAt)
            : [:]
        let archived = readsBooks ? progressStore.archivedBookIDs : []
        let lookup = library.lookupOutsideTheModel
        let read: TVTopShelfLibraryRead
        do {
            read = try await reader.read(qos: .utility) { catalog in
                try TVTopShelfLibraryRead(
                    catalog: catalog, lookup: lookup,
                    books: readsBooks ? (progress: progress, archived: archived, currentBookID: currentBookID) : nil,
                    albumsIncludingExternal: readsAlbums ? includesExternal : nil
                )
            }
        } catch {
            plog("TV topShelf catalog read failed, keeping the last content (\(error))")
            return cache.content
        }
        // 读的途中又有一次发布接着读了(依据更新):这次的就不往缓存里放,免得旧的盖掉新的。
        guard !Task.isCancelled else { return cache.content }
        if let books = read.books {
            var covers: [String: Song] = [:]
            if let stored = read.coverSongs {
                // 按 id 读出的行套上本机移除与排队的字段改动,与 `library.song(id:)` 的答案相同。
                for (book, song) in zip(books, library.admittingStoredSongs(stored)) {
                    if let song { covers[book.id] = song }
                }
            } else {
                for book in books {
                    if let song = library.song(id: book.resumeItemID ?? book.items.first?.id ?? "") { covers[book.id] = song }
                }
            }
            cache.content.books = books
            cache.content.covers = covers
            cache.booksKey = booksKey
        }
        if let albums = read.albums {
            cache.content.albums = albums
            cache.albumsKey = albumsKey
        }
        return cache.content
    }
}

/// 一次主线程外的目录读:要读的才读(书或专辑),结果都有上界。
struct TVTopShelfLibraryRead: Sendable {
    var books: [SpokenWordBook]?
    /// 与 `books` 一一对应的封面那一章(按 id 读出、还没套本机移除);按 id 读不了时 nil。
    // crash-pattern: allow library-array-property 每本上架的书一首,至多 TVTopShelfBooks.limit(8)首
    var coverSongs: [Song?]?
    var albums: [Album]?

    init(
        catalog: LibraryCatalog,
        lookup: LibraryCatalogSongLookup?,
        books request: (progress: [String: SpokenWordBookProgressIndex.Progress], archived: Set<String>, currentBookID: String?)?,
        albumsIncludingExternal includesExternal: Bool?
    ) throws {
        if let request {
            var listening: [SpokenWordBook] = []
            try catalog.forEachSpokenWordBook(kind: .spokenWord, progress: request.progress) { book in
                guard book.isInProgress || book.id == request.currentBookID else { return }
                listening = TVTopShelfBooks.listening(
                    listening + [book], currentBookID: request.currentBookID, archivedBookIDs: request.archived
                )
            }
            books = listening
            let coverIDs = listening.map { $0.resumeItemID ?? $0.items.first?.id ?? "" }
            coverSongs = lookup.flatMap { try? $0.songs(ids: coverIDs) }
        }
        if let includesExternal {
            // 同 `MusicLibrary.recentlyAddedAlbums`;一张也没有时(只有外部专辑、又不显示外部的)用专辑墙打头的几张。
            var keys = try catalog.recentlyAddedAlbumBrowseKeys(includingExternalSongs: includesExternal).keys
                .prefix(TVTopShelfBooks.albumLimit)
            if keys.isEmpty {
                keys = try catalog.albumKeys(visibleOnly: true).keys.prefix(TVTopShelfBooks.albumLimit)
            }
            albums = try keys.isEmpty ? [] : catalog.albums(keys: keys, visibleCounts: true)
        }
    }
}

extension TVStore {
    /// 只查有进度和正在播放的单集，候选不受节目在库里位置的影响。
    private var topShelfEpisodeCandidates: [String] {
        var ids = SpokenWordStore.shared.positions.keys.filter { !PodcastIdentity.isEpisodeID($0) }
        if currentItemIsPodcast, currentPodcastEpisodeID == nil { ids.append(nowPlaying.songID) }
        return ids
    }

    func topShelfPodcastShowIDs() -> [String: String] {
        guard let catalog = caughtUpCatalog else { return [:] }
        return Self.podcastShowIDs(topShelfEpisodeCandidates, in: catalog)
    }

    func localPodcastShowIDsOffTheMain() async -> [String: String] {
        guard let catalog = caughtUpCatalog else { return [:] }
        let ids = topShelfEpisodeCandidates
        return await Task.detached(priority: .utility) { Self.podcastShowIDs(ids, in: catalog) }.value
    }

    private nonisolated static func podcastShowIDs(_ ids: [String], in catalog: LibraryCatalog) -> [String: String] {
        guard !ids.isEmpty, let placements = try? catalog.visiblePodcastShowPlacements(songIDs: ids) else { return [:] }
        return placements.mapValues(\.showID)
    }
}
#endif
