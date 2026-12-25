#if os(macOS)
import PrimuseKit
import SwiftUI

/// 歌曲与待匹配条目都按当前显示顺序编号。
struct MacPlaylistTableRow: Identifiable {
    let entry: MusicLibrary.PlaylistEntry
    let songIndex: Int
    var id: String { entry.id }
}

struct MacPlaylistTableRows {
    let rows: [MacPlaylistTableRow]
    let songCount: Int
    let offsets: SongListScrollRowOffsets
}

/// 歌单表格分窗缓存：缓存键包含离线筛选状态与修订号、评分排序与修订号，确保全局离线模式或评分变更立即刷新可见行。
final class MacPlaylistTableRowsCache {
    struct Key: Equatable {
        let content: MusicLibrary.PlaylistContentVersion
        let playlistID: String
        let order: LibrarySongSortOrder?
        let playCountsVersion: UInt64
        let findText: String
        let effectiveOfflineOnly: Bool
        let offlineFilterRevision: UInt64
        let ratingSortOrder: MacSongRatingSortOrder?
        let reviewRevision: Int
    }

    private var key: Key?
    private var rows: MacPlaylistTableRows?

    func rows(for key: Key, make: () -> MacPlaylistTableRows) -> MacPlaylistTableRows {
        if key == self.key, let rows { return rows }
        let made = make()
        self.key = key
        rows = made
        return made
    }
}
#endif
