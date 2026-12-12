import SwiftUI
import PrimuseKit

/// 歌单、智能歌单和歌单分组长按 / 右键菜单里的「隐藏」「取消隐藏」(#589)。藏起来的不在歌单页主列表、Mac 侧栏、
/// 首页歌单区块和车机里列,在歌单页最下面「已隐藏的歌单」里找回。本身藏起来的给「取消隐藏」;只因所在分组藏起来的
/// 什么都不给(跟着分组走,移出分组就回到列表);「我喜欢」这类系统歌单不给(「不喜欢的歌」有自己的那一项)。
struct PlaylistHideButton: View {
    private let reference: String?
    /// false:只在本身藏起来时给「取消隐藏」(「已隐藏的歌单」那一页里只因分组藏起来的那些)。
    private let allowsHiding: Bool

    init(playlist: Playlist, allowsHiding: Bool = true) {
        reference = MusicLibrary.isSystemPlaylist(playlist.id) ? nil : PlaylistGrouping.reference(id: playlist.id)
        self.allowsHiding = allowsHiding
    }

    init(smartPlaylist: SmartPlaylist, allowsHiding: Bool = true) {
        reference = PlaylistGrouping.reference(id: smartPlaylist.id, smart: true)
        self.allowsHiding = allowsHiding
    }

    init(groupID: String) {
        reference = PlaylistVisibility.groupReference(id: groupID)
        allowsHiding = true
    }

    var body: some View {
        if let reference {
            let state = PlaylistHiddenState.shared
            if state.visibility.contains(reference) {
                Button { state.setHidden(false, [reference]) } label: {
                    Label("playlist_unhide", systemImage: "eye")
                }
            } else if allowsHiding {
                Button { state.setHidden(true, [reference]) } label: {
                    Label("playlist_hide", systemImage: "eye.slash")
                }
            }
        }
    }
}
