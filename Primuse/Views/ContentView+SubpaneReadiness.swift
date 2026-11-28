#if os(iOS)
import Foundation

extension SidebarItem {
    /// iPad 侧栏里资料库子页交给 `LibraryReadyContent` 的分类:决定这一页的就绪规则(读目录的页面不等歌曲模型)
    /// 与准备中的那张预览。每个子页与 iPhone 上同一分类同一条规则 —— 以前 MV 子页没给分类,在 iPad 上成了
    /// 还要整库数组的页面(U11)。「为你推荐」从 R2 起也给:推荐页读曲库目录,不给分类就还是等歌曲模型的页面;收藏不走子页。
    var librarySubpaneSection: LibrarySection? {
        switch self {
        case .libraryFolders: .folders
        case .libraryStatistics: .statistics
        case .librarySongs: .songs
        case .librarySpokenWord: .spokenWord
        case .libraryAlbums: .albums
        case .libraryArtists: .artists
        case .libraryGenres: .genres
        case .libraryPlaylists: .playlists
        case .libraryRadio: .radio
        case .libraryReleaseDate: .releaseDate
        case .libraryPodcasts: .podcasts
        case .libraryAmbient: .ambient
        case .libraryMusicVideos: .musicVideos
        case .libraryRecommendations: .recommendations
        case .home, .library, .libraryFavorites, .search, .settings: nil
        }
    }
}
#endif
