import Foundation
import PrimuseKit

/// 「不喜欢的歌」作为系统歌单露面。成员仍在 `dislikedSongsPlaylistID` 那张记录歌单里(不进
/// `playlists`,所以加歌面板、导入、合并都看不到它);各端歌单页另外把它和「我喜欢」放在一起列出来,
/// 规则见 `DislikedSongsPlaylistPolicy`。
extension MusicLibrary {
    /// 「我喜欢」「不喜欢」两张系统歌单:不能删除、不能改名;「不喜欢」只能在播放页、长按菜单里标记来加歌。
    nonisolated static func isSystemPlaylist(_ id: String) -> Bool {
        id == likedSongsPlaylistID || id == dislikedSongsPlaylistID
    }

    /// 「不喜欢」里的条目数:看得见的歌加上歌被移出曲库后留下的置灰占位。
    var dislikedPlaylistEntryCount: Int {
        songCount(forPlaylist: Self.dislikedSongsPlaylistID) + pendingEntryCount(forPlaylist: Self.dislikedSongsPlaylistID)
    }

    /// 歌单页上的「不喜欢的歌」。名字按这台设备的语言写:记录歌单是第一次标记时按当时的语言建的,
    /// 经 iCloud 到了别的语言的设备上不该显示成那边的字。
    var dislikedPlaylistForDisplay: Playlist {
        var playlist = playlist(id: Self.dislikedSongsPlaylistID).flatMap { $0.isDeleted ? nil : $0 }
            ?? Playlist(id: Self.dislikedSongsPlaylistID, name: "")
        playlist.name = String(localized: "playlist_disliked_name")
        return playlist
    }

    /// 歌单列表此刻要不要摆「不喜欢的歌」;不摆时为 nil。
    func listedDislikedPlaylist(showsInPlaylistList: Bool) -> Playlist? {
        guard DislikedSongsPlaylistPolicy.isListed(
            entryCount: dislikedPlaylistEntryCount, showsInPlaylistList: showsInPlaylistList
        ) else { return nil }
        return dislikedPlaylistForDisplay
    }

    /// 在「不喜欢」里移掉这些歌 = 取消不喜欢(和歌曲菜单里的「取消不喜欢」同一件事)。
    func undislike(songIDs: [String]) {
        for id in songIDs { setDisliked(songID: id, isDisliked: false) }
    }
}
