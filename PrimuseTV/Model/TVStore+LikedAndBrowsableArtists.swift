#if os(tvOS)
import Foundation
import PrimuseKit

extension TVStore {
    /// 资料库「只看喜欢」的专辑墙(`prepareAlbumBrowseLayout(.liked)`)与首页那一排读:
    /// 目录可读时一律走异步主线程外查询，不在主线程同步扫整库专辑。
    func likedLibraryAlbums(_ favorites: LibraryFavoritesStore = .shared) -> [Album] {
        let favoritesRevision = favorites.revision
        if catalogLookups.isReadable {
            if let albums = catalogLookups.likedAlbums(
                favoritesRevision: favoritesRevision, likedOrder: Self.likedOrder(favorites, .album)
            ) {
                likedAlbumsCache = (libraryContentRevision, favoritesRevision, albums)
                return albums
            }
            if let albums: [Album] = catalogLookups.answerWhileRefreshing(.likedAlbums, tag: favoritesRevision) {
                return albums
            }
            if let albums = cachedLikedAlbums(favoritesRevision) { return albums }
            return catalogLookups.lastAnswer(.likedAlbums) ?? []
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

    func likedLibraryArtists(_ mode: ArtistBrowseMode) -> [Artist] {
        let favorites = LibraryFavoritesStore.shared
        let favoritesRevision = favorites.revision
        if catalogLookups.isReadable {
            switch mode {
            case .allArtists:
                if let artists = catalogLookups.likedArtists(
                    favoritesRevision: favoritesRevision, likedOrder: Self.likedOrder(favorites, .artist)
                ) {
                    likedArtistsCache = (mode, libraryContentRevision, favoritesRevision, artists)
                    return artists
                }
                if let artists: [Artist] = catalogLookups.answerWhileRefreshing(.likedArtists, tag: favoritesRevision) {
                    return artists
                }
                if let cache = likedArtistsCache, cache.mode == mode,
                   cache.library == libraryContentRevision, cache.favorites == favoritesRevision {
                    return cache.artists
                }
                return catalogLookups.lastAnswer(.likedArtists) ?? []
            case .albumArtists:
                let hidesSingleOnly = hidesSingleOnlyAlbumArtists
                let choicesRev = hidesSingleOnly ? AlbumReleaseCategoryStore.shared.revision : 0
                let tag = favoritesRevision &* 31 &+ choicesRev
                if let artists = catalogLookups.likedAlbumArtists(
                    hidesSingleOnly: hidesSingleOnly,
                    tag: tag,
                    likedOrder: Self.likedOrder(favorites, .artist),
                    releaseChoices: hidesSingleOnly ? AlbumReleaseCategoryStore.shared.snapshot : nil
                ) {
                    likedArtistsCache = (mode, libraryContentRevision, favoritesRevision, artists)
                    return artists
                }
                let key = TVCatalogLookups.Key.likedAlbumArtists(hidesSingleOnly: hidesSingleOnly)
                if let artists: [Artist] = catalogLookups.answerWhileRefreshing(key, tag: tag) {
                    return artists
                }
                if let cache = likedArtistsCache, cache.mode == mode,
                   cache.library == libraryContentRevision, cache.favorites == favoritesRevision {
                    return cache.artists
                }
                return catalogLookups.lastAnswer(key) ?? []
            }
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
        if catalogLookups.isReadable {
            let hidesSingleOnly = hidesSingleOnlyAlbumArtists
            let tag = hidesSingleOnly ? AlbumReleaseCategoryStore.shared.revision : 0
            if let count = catalogLookups.albumArtistCount(
                hidesSingleOnly: hidesSingleOnly,
                tag: tag,
                releaseChoices: hidesSingleOnly ? AlbumReleaseCategoryStore.shared.snapshot : nil
            ) {
                return count
            }
            let key = TVCatalogLookups.Key.albumArtistCount(hidesSingleOnly: hidesSingleOnly)
            return catalogLookups.lastAnswer(key) ?? visibleArtistCount
        }
        return browsableArtists(.albumArtists).count
    }

    func containsBrowsableArtist(id: String, mode: ArtistBrowseMode) -> Bool {
        if let layout = artistBrowseLayout(mode) {
            return layout.items.index(ofID: id, near: nil) != nil
        }
        if library.visibleArtist(id: id) != nil { return true }
        guard mode == .albumArtists, !catalogLookups.isReadable else { return false }
        return browsableArtists(.albumArtists).contains { $0.id == id }
    }
}
#endif
