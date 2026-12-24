#if os(macOS)
import PrimuseKit
import SwiftUI

/// Mac 首页艺术家那一排：圆形头像，或者人像卡片（设置里选，和 iPhone、iPad 的首页同一个选项）。
struct MacHomeArtistsRow: View {
    let artists: ArraySlice<Artist>
    let style: HomeArtistStyle

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(alignment: .top, spacing: style == .portraitCard ? PMSpace.m16 : PMSpace.l) {
                ForEach(artists) { @Sendable artist in LazyItemCell {
                    MacHomeDetailLink(artist: artist) {
                        switch style {
                        case .round: chip(artist)
                        case .portraitCard: card(artist)
                        }
                    }
                } }
            }
            .padding(.horizontal, 2)
            // 卡片的投影不被这一排裁掉。
            .padding(.vertical, style == .portraitCard ? 4 : 0)
        }
        // 系统"总是显示滚动条"设置下 showsIndicators 不生效, 直接在底层
        // NSScrollView 上强制隐藏横向滚动条。
        .pmForceHideScrollers()
        // 鼠标按住可拖动滚动 — SwiftUI 横向 ScrollView 默认只响应触控板/滚轮,
        // 这个 modifier 在底层 NSScrollView 上加 pan gesture, 鼠标拖也能滚。
        .pmEnableHorizontalDragScroll()
    }

    private func chip(_ artist: Artist) -> some View {
        VStack(spacing: 8) {
            ArtistArtworkView(
                artist: artist,
                size: 92,
                cornerRadius: 46
            )
            .shadow(color: .black.opacity(0.18), radius: 6, y: 3)
            Text(artist.name)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(PMColor.text)
                .lineLimit(1)
            Text("\(artist.songCount)")
                .font(.system(size: 10.5))
                .foregroundStyle(PMColor.textFaint)
        }
        .frame(width: 100)
    }

    /// 大小、圆角和旁边在听的书、播客那几排的封面卡一样。
    private func card(_ artist: Artist) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HomeArtistCardFace(
                artist: artist,
                side: MacHomeShelfCardMetrics.side,
                cornerRadius: MacHomeShelfCardMetrics.cornerRadius
            )
            .shadow(color: .black.opacity(0.18), radius: 6, y: 3)
            VStack(alignment: .leading, spacing: 2) {
                Text(artist.name)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(PMColor.text)
                    .lineLimit(1)
                Text(LibraryCountText.songs(artist.songCount))
                    .font(.system(size: 11))
                    .foregroundStyle(PMColor.textFaint)
                    .lineLimit(1)
            }
        }
        .frame(width: MacHomeShelfCardMetrics.side, alignment: .leading)
        .contentShape(Rectangle())
    }
}

/// Mac 设置里首页那张列表下面：哪几块开着，就接着列出它们各自的选项。
struct MacHomeSectionOptionGroups: View {
    let showsRecentlyPlayed: Bool
    let showsArtists: Bool

    var body: some View {
        if showsRecentlyPlayed { MacHomeRecentlyPlayedFilterGroup() }
        if showsArtists {
            MacSTGroup {
                MacSTRow(String(localized: "home_artist_style_title"), divider: false, block: true) {
                    HomeArtistStylePicker()
                        .tint(PMColor.brand)
                }
                .settingsAnchor("home.artistStyle")
            }
            .pmAppearFade(.contentAppear)
        }
    }
}
#endif
