import PrimuseKit
import SwiftUI

extension EnvironmentValues {
    /// 这张列表列的就是「不喜欢的歌」：行上不再按不喜欢压暗、带标记（见 `DislikedSongsPlaylistPolicy.marksRow`）。
    @Entry var songRowListsDislikedSongs = false
}

/// 标了「不喜欢」的歌在列表里压暗（歌名、副标题、封面），整张专辑、整个歌单播放时会跳过它们（#584）。
///
/// 只有这一层读「不喜欢」：按修订号缓存的集合，一次查找是 O(1)，和行上判断喜欢一样；不喜欢的名单变了
/// 只重算这一层，整行不跟着重算，也不在 `body` 里读曲库目录。
private struct SongRowDislikeDimming: ViewModifier {
    let songID: String
    @Environment(MusicLibrary.self) private var library
    @Environment(\.songRowListsDislikedSongs) private var listsDislikedSongs

    func body(content: Content) -> some View {
        let marks = DislikedSongsPlaylistPolicy.marksRow(
            isDisliked: library.isDisliked(songID: songID), listsDislikedSongs: listsDislikedSongs
        )
        content.opacity(marks ? DislikedSongsPlaylistPolicy.dimmedRowOpacity : 1)
    }
}

/// 行尾那枚「不喜欢」标记，和歌曲菜单里「不喜欢」用同一个符号。不压暗，看得清是为什么暗下去的。
/// iPhone、iPad 上可以在设置里只收起这枚标记：压暗和整张播放时跳过照旧。设置关着时不再读「不喜欢」名单。
struct SongRowDislikeMarker: View {
    let songID: String
    @Environment(MusicLibrary.self) private var library
    @Environment(\.songRowListsDislikedSongs) private var listsDislikedSongs

    var body: some View {
        if Self.showsMarker, DislikedSongsPlaylistPolicy.marksRow(
            isDisliked: library.isDisliked(songID: songID), listsDislikedSongs: listsDislikedSongs
        ) {
            Image(systemName: "hand.thumbsdown.fill")
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityLabel(Text("song_disliked_badge"))
        }
    }

    private static var showsMarker: Bool {
        #if os(iOS)
        SongRowPreferences.shared.showsDislikeMarker
        #else
        true
        #endif
    }
}

extension View {
    /// 这首歌标了「不喜欢」时压暗（列的就是「不喜欢的歌」时除外）。
    func songRowDislikeDimming(_ songID: String) -> some View {
        modifier(SongRowDislikeDimming(songID: songID))
    }
}
