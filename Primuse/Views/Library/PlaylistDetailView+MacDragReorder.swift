#if os(macOS)
import PrimuseKit
import SwiftUI

/// Mac 上按歌单自己的顺序看、没在找歌也没只看离线的歌时,直接把行拖到别处调先后(同 Spotify),
/// 和「调整顺序」写回同一处(`commitSongOrder`)。按别的列排着看时拖不动:那时的先后由那一列定。
extension PlaylistDetailView {
    var allowsDragReorder: Bool {
        allowsReordering && displaySortOrder == nil && findQuery == nil && !effectiveOfflineOnly
            && !isReorderingSongs && library.songCount(forPlaylist: playlist.id) <= LibraryScale.maxMaterializedRows
    }

    func dropReorder(_ songIDs: [String], onto targetID: String, after: Bool) -> Bool {
        guard allowsDragReorder,
              let order = PlaylistDropReorder.order(
                displayEntries.map(\.id), moving: songIDs, onto: targetID, after: after
              ) else { return false }
        return commitSongOrder(order)
    }
}
#endif
