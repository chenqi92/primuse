#if os(tvOS)
import Foundation
import PrimuseKit

extension TVStore {
    /// 首页「喜欢的专辑」那一排(至多 24 张),见 `likedAlbums(forHome:)`。
    var likedAlbums: [TVAlbum] { likedAlbums(forHome: .shared) }

    /// 首页「喜欢的专辑」那一排:只用主线程外读好的那一份(`TVCatalogLookups.likedAlbums`),目录或喜欢变了、新的一份
    /// 还在读时先给上一份;冷启动第一份到之前这一排不画(在首屏下面),不在主线程上把整库专辑读一遍、逐张折叠喜欢的键
    /// (冷启动时真机 Debug 版约 0.3 s)。用上的那一份记进 `likedAlbumsCache`:退到后台放掉了答案、回来重读时这一排
    /// 照旧在。目录读不了、这一版没读出来时照旧同步读(`likedLibraryAlbums`)。资料库「只看喜欢」那一页不走这里:
    /// 它排墙要整份,照旧(`prepareAlbumBrowseLayout(.liked)`)。
    func likedAlbums(forHome favorites: LibraryFavoritesStore) -> [TVAlbum] {
        _ = libraryContentRevision
        let favoritesRevision = favorites.revision
        let albums: [Album]
        if let answered = catalogLookups.likedAlbums(
            favoritesRevision: favoritesRevision, likedOrder: Self.likedOrder(favorites, .album)
        ) {
            albums = answered
            likedAlbumsCache = (libraryContentRevision, favoritesRevision, answered)
        } else if catalogLookups.isReading(.likedAlbums) {
            albums = catalogLookups.lastAnswer(.likedAlbums) ?? cachedLikedAlbums(favoritesRevision) ?? []
        } else {
            albums = likedLibraryAlbums(favorites)
        }
        return albums.prefix(24).map { albumMapper.map($0) }
    }
}
#endif
