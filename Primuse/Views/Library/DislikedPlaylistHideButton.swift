import SwiftUI
import PrimuseKit

/// 「不喜欢的歌」长按 / 右键菜单里的「不在歌单列表显示」。藏起来以后从「设置 › 不喜欢的歌」里的
/// 「在歌单列表显示」再打开;歌和标记都不动。
struct DislikedPlaylistHideButton: View {
    @AppStorage(DislikedSongsPlaylistPolicy.showsInPlaylistListKey)
    private var showsInPlaylistList = DislikedSongsPlaylistPolicy.showsInPlaylistListByDefault

    var body: some View {
        Button {
            showsInPlaylistList = false
        } label: {
            Label("disliked_playlist_hide_from_list", systemImage: "eye.slash")
        }
    }
}

/// 「设置 › 不喜欢的歌」里的「在歌单列表显示」,和上面那一项是同一个开关。
struct DislikedPlaylistShowToggle: View {
    @AppStorage(DislikedSongsPlaylistPolicy.showsInPlaylistListKey)
    private var showsInPlaylistList = DislikedSongsPlaylistPolicy.showsInPlaylistListByDefault

    var body: some View {
        Toggle(isOn: $showsInPlaylistList) {
            SettingsInfoLabel("disliked_playlist_show_in_list") {
                Text("disliked_playlist_show_in_list_footer")
            }
        }
    }
}
