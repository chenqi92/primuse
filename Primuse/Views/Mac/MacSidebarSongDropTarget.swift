#if os(macOS)
import PrimuseKit
import SwiftUI

/// 侧栏的歌单行接住从歌曲列表拖来的歌(`SongDragPayload`),同 Spotify:本地歌单和「我喜欢」直接加
/// (拖进「我喜欢」就是喜欢这几首),服务器歌单要这批歌都来自它那台服务器;智能歌单、只读的服务器歌单、
/// 文件夹歌单不接,也不亮。
struct MacSidebarSongDropTarget: ViewModifier {
    let playlistID: String
    @Environment(MusicLibrary.self) private var library
    @Environment(SourcesStore.self) private var sourcesStore: SourcesStore?
    @Environment(SourceManager.self) private var sourceManager: SourceManager?
    @State private var isTargeted = false

    @ViewBuilder
    func body(content: Content) -> some View {
        if MacSidebarSongDrop.acceptsDrops(onPlaylistID: playlistID, library: library) {
            content
                .overlay {
                    RoundedRectangle(cornerRadius: PMRadius.s, style: .continuous)
                        .fill(PMColor.brand.opacity(0.14))
                        .overlay {
                            RoundedRectangle(cornerRadius: PMRadius.s, style: .continuous)
                                .strokeBorder(PMColor.brand, lineWidth: 1.5)
                        }
                        .opacity(isTargeted ? 1 : 0)
                        .allowsHitTesting(false)
                }
                .pmAnimation(.hover, value: isTargeted)
                .dropDestination(for: String.self) { texts, _ in
                    guard let ids = SongDragPayload.decode(texts) else { return false }
                    return MacSidebarSongDrop.add(
                        ids, toPlaylistID: playlistID, library: library, sourcesStore: sourcesStore, sourceManager: sourceManager
                    )
                } isTargeted: { targeted in
                    isTargeted = targeted
                }
        } else {
            content
        }
    }
}

@MainActor
enum MacSidebarSongDrop {
    /// 侧栏这一行接不接:「我喜欢」总接(还没喜欢过歌时这张歌单还没建),别的看歌单本身。
    static func acceptsDrops(onPlaylistID playlistID: String, library: MusicLibrary) -> Bool {
        if playlistID == MusicLibrary.likedSongsPlaylistID { return true }
        return library.playlist(id: playlistID).map(accepts) ?? false
    }

    /// 按侧栏那一行的歌单 id 加:拖进「我喜欢」就是喜欢这几首(和点心形一样同步到服务器)。
    @discardableResult
    static func add(
        _ songIDs: [String],
        toPlaylistID playlistID: String,
        library: MusicLibrary,
        sourcesStore: SourcesStore?,
        sourceManager: SourceManager?
    ) -> Bool {
        guard !songIDs.isEmpty else { return false }
        if playlistID == MusicLibrary.likedSongsPlaylistID {
            library.likeSongs(songIDs)
            PlaylistQuickAdd.announceAdded(to: String(localized: "playlist_liked_name"))
            return true
        }
        guard let playlist = library.playlist(id: playlistID) else { return false }
        return add(songIDs, to: playlist, library: library, sourcesStore: sourcesStore, sourceManager: sourceManager)
    }

    /// 这个歌单接不接拖来的歌:能手动加歌的本地歌单(含「我喜欢」),或不是只读的服务器歌单。
    static func accepts(_ playlist: Playlist) -> Bool {
        if playlist.isDeleted { return false }
        if playlist.allowsManualSongMembership { return true }
        return ServerPlaylistIdentity.isMirrorPlaylist(playlist.id)
            && !ServerPlaylistMirror.readOnlyPlaylistIDs.contains(playlist.id)
    }

    /// 把拖来的歌加进去;加不了(服务器歌单而歌不是它那台服务器上的)返回 false,拖放算没成。
    @discardableResult
    static func add(
        _ songIDs: [String],
        to playlist: Playlist,
        library: MusicLibrary,
        sourcesStore: SourcesStore?,
        sourceManager: SourceManager?
    ) -> Bool {
        guard !songIDs.isEmpty, accepts(playlist) else { return false }
        if playlist.allowsManualSongMembership {
            PlaylistQuickAdd.add(songIDs: songIDs, to: playlist, library: library)
            return true
        }
        guard let sourcesStore, let sourceManager else { return false }
        // 一次至多 `SongDragPayload.maxSongs` 首,按 id 点查。
        let songs = songIDs.compactMap { library.song(id: $0) }
        guard !songs.isEmpty,
              ServerPlaylistAppendService.targets(for: songs, library: library, sourcesStore: sourcesStore)
                .contains(where: { $0.id == playlist.id }) else { return false }
        PlaylistQuickAdd.addToServer(
            songs, playlist: playlist, library: library, sourcesStore: sourcesStore, sourceManager: sourceManager
        )
        return true
    }
}
#endif
