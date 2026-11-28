import Foundation
import PrimuseKit

/// 资料库总览「专辑」入口小封面底下垫的那首(这一刻的封面挑选还没有时)。模型在内存里时照旧是专辑的首选封面歌;
/// 不在内存里时那张表是空的(读它只会记一次整库读、拿到 nil),这里不读:上面那层 `AlbumArtworkView` 不在内存里时
/// 自己从曲库目录问同一首(`ArtworkSongCatalogMemo`),画出来的是同一张封面(U11)。
@MainActor
enum LibraryHubAlbumFallback {
    static func songs(for album: Album, library: MusicLibrary) -> [Song] {
        guard library.isReady else { return [] }
        return library.preferredArtworkSong(forAlbumID: album.id).map { [$0] } ?? []
    }
}
