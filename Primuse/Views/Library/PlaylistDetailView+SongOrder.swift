import SwiftUI
import PrimuseKit

/// 歌单里歌的先后写回:本机歌单在本机改,服务器歌单写回服务器,写了就回到「歌单自己的顺序」。
extension PlaylistDetailView {
    func finishSongReordering() {
        defer { songOrderDraft = nil }
        guard let songOrderDraft,
              let order = songOrderDraft.changedOrder(
                availableIDs: Set(library.entries(forPlaylist: playlist.id).map(\.id))
              ) else { return }
        commitSongOrder(order)
    }

    /// 返回有没有写(服务器歌单写不了时不写)。
    @discardableResult
    func commitSongOrder(_ order: [String]) -> Bool {
        guard let currentPlaylist else { return false }
        if currentPlaylist.allowsManualSongMembership {
            library.reorderPlaylistSongs(playlistID: playlist.id, listedOrder: order)
        } else if reorderSource == nil || !reorderOnServer(order) {
            return false
        }
        displaySortRawValue = ""
        return true
    }
}
