import PrimuseKit
import SwiftUI

extension HomeView {
    /// 首页「我的歌单」和歌单页、Mac 侧栏用同一个排序方式（`PlaylistListOrder`），「自定义顺序」就是 `listed` 原来的先后。
    /// 按歌曲数排时用首页卡片上显示的那个数，不在主线程把每张歌单从头数一遍。
    static func homePlaylistTiles(
        _ listed: [Playlist],
        order: PlaylistListOrder = .resolved(UserDefaults.standard.string(forKey: PlaylistListOrder.storageKey) ?? ""),
        songCount: (String) -> Int
    ) -> [HomePlaylistTile] {
        let visible = PlaylistHiddenState.shared.visible(listed.filter { $0.id != MusicLibrary.likedSongsPlaylistID })
        return order.sorted(visible, songCount: songCount).prefix(playlistPoolLimit).map {
            HomePlaylistTile(playlist: $0, songCount: songCount($0.id))
        }
    }

    @ViewBuilder
    func playlistsSection(_ style: HomeSectionLayoutStyle) -> some View {
        let tiles = model.snapshot.playlists
        let cardWidth = coverCardWidth(for: .playlists)

        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text("home_section_playlists")
                    .font(.title3.weight(.bold))
                Spacer()
                homeViewAllLink(.playlists, id: "home.playlists.viewAll")
            }
            .padding(.horizontal, 20)

            switch style {
            case .carousel:
                let shownTiles = tiles.prefix(sectionItemCount(.playlists, usesPadMetrics ? 16 : 12))
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHGrid(
                        rows: carouselRows(
                            .playlists,
                            height: Self.coverCardHeight(width: cardWidth),
                            itemCount: shownTiles.count
                        ),
                        spacing: 14
                    ) {
                        ForEach(shownTiles) { tile in
                            NavigationLink(value: tile.playlist) {
                                playlistCard(tile, width: cardWidth)
                            }
                            .buttonStyle(.pmPressable)
                        }
                    }
                    .padding(.horizontal, 20)
                }
                .pmStopsAtVerticalBar()
            case .grid:
                // 歌单封面是固定尺寸视图,撑不满自适应列宽,所以列宽直接按卡片宽
                // 来定 —— 否则窄屏两列会在卡片之间裂开一道空隙。
                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: cardWidth), spacing: 16, alignment: .top)],
                    spacing: 20
                ) {
                    ForEach(tiles.prefix(sectionItemCount(.playlists, usesPadMetrics ? 12 : 6))) { tile in
                        NavigationLink(value: tile.playlist) {
                            playlistCard(tile, width: cardWidth)
                        }
                        .buttonStyle(.pmPressable)
                    }
                }
                .padding(.horizontal, 20)
                // iPhone Duo 竖栏:最右一列封面伸进竖栏,系统的玻璃胶囊浮在上面。
                .pmCoversExtendUnderVerticalBar()
            case .list:
                VStack(spacing: 0) {
                    let displayed = Array(tiles.prefix(sectionItemCount(.playlists, usesPadMetrics ? 5 : 4)))
                    ForEach(Array(displayed.enumerated()), id: \.element.id) { index, tile in
                        NavigationLink(value: tile.playlist) {
                            playlistListRow(tile)
                        }
                        .buttonStyle(.plain)

                        if index < displayed.count - 1 {
                            Divider()
                                .padding(.leading, 66)
                        }
                    }
                }
                .padding(.horizontal, 20)
            }
        }
    }

    /// 横排与网格共用一张卡,宽度固定 —— 否则 LazyHStack 会按内容自适应,
    /// 长短不一的歌单名把这一行撑得参差不齐。
    private func playlistCard(_ tile: HomePlaylistTile, width: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            homePlaylistArtwork(tile, size: width, cornerRadius: HomeCoverCardMetrics.cornerRadius)
                .mediaZoomSource(.playlist, id: tile.playlist.id, shape: .roundedRect(HomeCoverCardMetrics.cornerRadius))

            VStack(alignment: .leading, spacing: 2) {
                Text(tile.playlist.name)
                    .font(.caption)
                    .fontWeight(.medium)
                    .lineLimit(1)
                Text("\(tile.songCount) " + String(localized: "songs_count"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .frame(width: width, alignment: .leading)
    }

    @ViewBuilder
    func homePlaylistArtwork(
        _ tile: HomePlaylistTile,
        size: CGFloat,
        cornerRadius: CGFloat
    ) -> some View {
        PlaylistArtworkView(
            playlist: tile.playlist,
            size: size,
            cornerRadius: cornerRadius
        )
    }

    private func playlistListRow(_ tile: HomePlaylistTile) -> some View {
        let playlist = tile.playlist
        return HStack(spacing: 12) {
            homePlaylistArtwork(tile, size: 54, cornerRadius: 9)
                .mediaZoomSource(.playlist, id: playlist.id, shape: .roundedRect(9))

            VStack(alignment: .leading, spacing: 3) {
                Text(playlist.name)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text(
                    "\(tile.songCount) "
                        + String(localized: "songs_count")
                        + " · "
                        + playlist.updatedAt.formatted(.relative(presentation: .named))
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }

            Spacer(minLength: 8)

            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
        .padding(.vertical, 7)
        .contentShape(Rectangle())
    }
}
