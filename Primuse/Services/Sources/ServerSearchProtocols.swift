import Foundation
import PrimuseKit

/// 一次实时搜索的回答。整张服务器专辑的曲目也用它，`albums` 空着。
struct ServerCatalogSearchPayload: Sendable {
    struct AlbumCandidate: Sendable {
        let albumID: String
        let title: String
        let artistName: String?
        let year: Int?
        let songCount: Int?
        let coverArtReference: String?
    }

    let songs: [Song] // crash-pattern: allow library-array-property transient single-query search batch bounded to <=500 songs per source
    let albums: [AlbumCandidate]
    /// `songs` 里服务器说已经喜欢的那几首（歌曲 id），别的就是没喜欢。nil 是这次回答里没有这一项，谁喜欢了都不知道。
    let likedOnServer: Set<String>?

    init(songs: [Song] = [], albums: [AlbumCandidate] = [], likedOnServer: Set<String>? = nil) {
        self.songs = songs
        self.albums = albums
        self.likedOnServer = likedOnServer
    }
}

/// 在单曲实时搜索基础上支持返回远端专辑候选并按需拉取整张专辑曲目（如 OpenSubsonic / Navidrome `search3`）。
protocol ServerAlbumSearchingConnector: ServerSongSearchingConnector {
    func searchServerCatalog(
        query: String,
        songLimit: Int,
        albumLimit: Int
    ) async throws -> ServerCatalogSearchPayload

    func fetchServerAlbumSongs(albumID: String) async throws -> ServerCatalogSearchPayload
}

/// 搜索结果的 ID 可能只在入库前有效。成功表示服务器已受理，未必已经出现在收藏列表。
protocol SubsonicSearchFavoriteConnector: MusicSourceConnector {
    func setSearchFavorite(itemID: String, isFavorite: Bool) async throws -> Song?
}
