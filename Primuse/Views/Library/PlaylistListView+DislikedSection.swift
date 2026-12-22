import SwiftUI
import PrimuseKit

/// 歌单页上的系统歌单「不喜欢的歌」:列在最上面(iPhone / iPad 是列表的第一节,Mac 是网格上方的一张卡),
/// 有歌、没在设置里藏起来时才有;排序、多选时和「已隐藏的歌单」那一页里不出现。能播、能同步到服务器、能从列表里藏起来;
/// 不能改名、删除、移进分组。
extension PlaylistListView {
    var listedDislikedPlaylist: Playlist? {
        guard !isOrderingPlaylists, !isManagingPlaylists, !isHiddenScope,
              let disliked = library.listedDislikedPlaylist(showsInPlaylistList: showsDislikedPlaylist) else { return nil }
        return shown([disliked], name: \.name).first(where: playlistHasOfflineSongs)
    }

    /// 「只看离线可用」要探的那一张(列不列看设置,不看此刻在不在排序、多选)。
    var dislikedPlaylistsForOfflineProbe: [Playlist] {
        library.listedDislikedPlaylist(showsInPlaylistList: showsDislikedPlaylist).map { [$0] } ?? []
    }

    @ViewBuilder
    var dislikedPlaylistSection: some View {
        if let disliked = listedDislikedPlaylist {
            Section {
                NavigationLink(value: disliked) { playlistRow(disliked, usesZoomSource: true) }
                    .contextMenu {
                        copyToServerButton(for: disliked)
                        DislikedPlaylistHideButton()
                    }
            }
        }
    }

    #if os(macOS)
    @ViewBuilder
    var macDislikedPlaylistCard: some View {
        if let disliked = listedDislikedPlaylist {
            LazyVGrid(columns: macPlaylistGridColumns, alignment: .leading, spacing: 12) {
                NavigationLink(value: disliked) { playlistCard(disliked) }
                    .buttonStyle(.plain)
                    .contextMenu { macDislikedPlaylistContextMenu(disliked) }
                    .pmHoverLift()
            }
        }
    }

    /// 「不喜欢的歌」的右键菜单:能播、能同步到服务器、能藏起来;不能改名、删除、移进分组。
    @ViewBuilder
    func macDislikedPlaylistContextMenu(_ playlist: Playlist) -> some View {
        let isEmpty = library.playableSongCount(forPlaylist: playlist.id) == 0
        Button { playPlaylist(playlist) } label: { Label("play_all", systemImage: "play.fill") }
            .disabled(isEmpty)
        Button { playPlaylist(playlist, shuffled: true) } label: { Label("shuffle", systemImage: "shuffle") }
            .disabled(isEmpty)
        copyToServerButton(for: playlist)
        Divider()
        DislikedPlaylistHideButton()
    }
    #endif
}
