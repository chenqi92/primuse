import SwiftUI
import PrimuseKit

/// 歌单页上随歌单种类变的两样:封面占位图标与(Mac)空歌单的样子。「我喜欢」「不喜欢」两张系统歌单各有自己的。
extension PlaylistDetailView {
    /// 空态占位图标 ── Liked 用 heart, 其它歌单用列表图标。
    var coverPlaceholderIcon: String {
        if playlist.id == MusicLibrary.dislikedSongsPlaylistID { return "hand.thumbsdown" }
        return playlist.id == MusicLibrary.likedSongsPlaylistID ? LikeSymbolStyle.current.filled : "music.note.list"
    }

    #if os(macOS)
    @ViewBuilder
    var playlistEmptyState: some View {
        if playlist.id == MusicLibrary.likedSongsPlaylistID {
            EmptyStateView(
                titleKey: "liked_songs_empty_title",
                descriptionKey: "liked_songs_empty_desc",
                systemImage: LikeSymbolStyle.current.outline
            )
        } else if playlist.id == MusicLibrary.dislikedSongsPlaylistID {
            EmptyStateView(titleKey: "disliked_songs_empty", descriptionKey: "disliked_songs_footer", systemImage: "hand.thumbsdown")
        } else {
            EmptyStateView(
                titleKey: "no_songs",
                descriptionKey: PlaybackSurfaceCountsModel.musicSongCount(in: library) != 0
                    ? "playlist_empty_desc"
                    : "no_songs_desc",
                systemImage: "music.note.list"
            )
        }
    }
    #endif
}
