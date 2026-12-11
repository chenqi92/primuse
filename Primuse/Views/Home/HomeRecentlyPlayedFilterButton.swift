import PrimuseKit
import SwiftUI

/// 首页编辑里「最近播放」那一块的筛选:全部类型 / 只看歌曲(`HomeRecentlyPlayedFilter`)。
struct HomeRecentlyPlayedFilterButton: View {
    @AppStorage(HomeRecentlyPlayedFilter.songsOnlyKey) private var songsOnly = HomeRecentlyPlayedFilter.songsOnlyByDefault

    var body: some View {
        let title = LocalizedStringKey(songsOnly ? "home_recent_songs_only" : "home_recent_all_kinds")
        Button {
            pmWithAnimation(.list) { songsOnly.toggle() }
        } label: {
            Label(title, systemImage: songsOnly ? "music.note" : "square.stack")
                .font(.caption.weight(.semibold))
                .lineLimit(1)
        }
        .homeEditCapsule()
        .accessibilityLabel(Text("home_recent_songs_only_setting"))
        .accessibilityValue(Text(title))
        .accessibilityIdentifier("home.edit.recentFilter")
    }
}

extension View {
    /// 首页编辑里每一块那排小胶囊按钮(样式、行数、列数、封面大小、筛选)的样子。
    func homeEditCapsule() -> some View {
        buttonStyle(.bordered)
            .buttonBorderShape(.capsule)
            .controlSize(.small)
    }
}

#if os(macOS)
/// Mac 设置里首页那一节:「最近播放」开着时多一行「只显示歌曲」。
struct MacHomeRecentlyPlayedFilterGroup: View {
    @AppStorage(HomeRecentlyPlayedFilter.songsOnlyKey) private var songsOnly = HomeRecentlyPlayedFilter.songsOnlyByDefault

    var body: some View {
        MacSTGroup {
            MacSTRow(String(localized: "home_recent_songs_only_setting"), divider: false) {
                MacSTToggle(isOn: $songsOnly)
            }
        }
        .pmAppearFade(.contentAppear)
    }
}
#endif
