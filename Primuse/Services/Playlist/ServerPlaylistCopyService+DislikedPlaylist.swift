import Foundation
import PrimuseKit

extension ServerPlaylistCopyService {
    /// 写到服务器上时用的歌单名。「不喜欢」用自己的默认名(「不喜欢 · Primuse」),服务器上同名的已有歌单照样优先;
    /// 别的歌单就用自己的名字。
    static func serverPlaylistName(for playlist: Playlist) -> String {
        playlist.id == MusicLibrary.dislikedSongsPlaylistID
            ? String(localized: "disliked_server_playlist_default_name") : playlist.name
    }
}
