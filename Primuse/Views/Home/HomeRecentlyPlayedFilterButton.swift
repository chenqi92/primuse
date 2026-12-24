import PrimuseKit
import SwiftUI

/// 首页编辑里「最近播放」那一块的筛选:全部类型 / 只看歌曲(`HomeRecentlyPlayedFilter`)。
struct HomeRecentlyPlayedFilterButton: View {
    var showsWholeText = false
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
        .homeEditCapsule(showsWholeText: showsWholeText)
        .accessibilityLabel(Text("home_recent_songs_only_setting"))
        .accessibilityValue(Text(title))
        .accessibilityIdentifier("home.edit.recentFilter")
    }
}

extension View {
    /// 首页编辑里每一块那排小胶囊按钮(样式、行数、列数、封面大小、筛选)的样子。
    /// `showsWholeText`:这一排放得下全文时按全文的宽度占位。不然一排里按个数平分宽度,后面还空着,前面的字就被截断了。
    func homeEditCapsule(showsWholeText: Bool = false) -> some View {
        buttonStyle(.bordered)
            .buttonBorderShape(.capsule)
            .controlSize(.small)
            .fixedSize(horizontal: showsWholeText, vertical: false)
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
