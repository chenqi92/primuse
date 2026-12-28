import PrimuseKit
import SwiftUI

extension HomeView {
    struct HomePlaylistTile: Identifiable {
        let playlist: Playlist
        let songCount: Int
        /// 挑进首页的智能歌单。这时 `playlist` 只借来放它的 id、名字和更新时间,封面、说明和点开看这里。
        var smart: SmartPlaylist?

        var id: String { smart == nil ? playlist.id : entry.id }
        var entry: HomePlaylistEntry { smart.map(HomePlaylistEntry.smart) ?? .playlist(playlist) }
    }

    /// 侧栏切走时首页的观察者可能已卸载。回到首页时只核对这份列表，保留推荐等其他区块。
    struct PlaylistSection {
        /// 只放选中的(`HomePlaylistSelection`)、却一张都放不出来:这一块留着,说明原因、给一个去挑的键。
        enum Guidance {
            case nothingChosen, nothingToShow
        }

        private struct Inputs: Equatable {
            let order: PlaylistListOrder
            let selection: String
            let collection: Int
            let visibility: Int
            let display: UInt64
            let readable: Bool
            let usable: Bool

            @MainActor init(_ library: MusicLibrary, order: PlaylistListOrder, selection: String) {
                self.order = order
                self.selection = selection
                collection = library.playlistCollectionRevision
                visibility = PlaylistHiddenState.shared.revision
                display = library.playlistDisplay.revision
                readable = library.catalogHost?.revisions.isReadable == true
                usable = library.isUsable
            }
        }

        private let inputs: Inputs?
        /// 全部歌单:没挑过时这一块放的,也是自由排版「全部歌单」那一块列的。
        let tiles: [HomePlaylistTile]
        /// 只放选中的时,这一块放的;nil 是放全部。
        let chosen: [HomePlaylistTile]?
        let guidance: Guidance?

        init() {
            inputs = nil
            tiles = []
            chosen = nil
            guidance = nil
        }

        /// `selection` 是 `HomePlaylistSelection` 存档里的那串。
        @MainActor init(_ listed: [Playlist], library: MusicLibrary, order: PlaylistListOrder, selection rawSelection: String = "") {
            inputs = Inputs(library, order: order, selection: rawSelection)
            tiles = HomeView.homePlaylistTiles(listed, order: order) { id in
                order.criterion == .songCount
                    ? library.playlistCountIfReadyForDisplay(id)
                    : library.playlistCountForDisplay(id)
            }
            let selection = HomePlaylistSelection.decode(rawSelection)
            guard selection.scope == .chosen else {
                chosen = nil
                guidance = nil
                return
            }
            let hidden = PlaylistHiddenState.shared
            let shown = selection.resolve(playlists: hidden.visible(listed), smartPlaylists: hidden.visible(library.smartPlaylists))
                .prefix(HomeView.playlistPoolLimit)
                .map { HomePlaylistTile($0, library: library) }
            chosen = shown
            // 歌单还没装好时列不出来不算数,先不说。
            if shown.isEmpty, library.isUsable {
                guidance = selection.references.isEmpty ? .nothingChosen : .nothingToShow
            } else {
                guidance = nil
            }
        }

        /// 首页这一块实际放的。
        var shown: [HomePlaylistTile] { chosen ?? tiles }
        var isShown: Bool { !shown.isEmpty || guidance != nil }

        @MainActor func needsRefresh(_ library: MusicLibrary, order: PlaylistListOrder, selection: String = "") -> Bool {
            inputs != Inputs(library, order: order, selection: selection)
        }
    }

    /// 首页「我的歌单」和歌单页、Mac 侧栏用同一个排序方式（`PlaylistListOrder`），「自定义顺序」就是 `listed` 原来的先后。
    /// 按歌曲数排时用首页卡片上显示的那个数，不在主线程把每张歌单从头数一遍。
    static func homePlaylistTiles(
        _ listed: [Playlist],
        order: PlaylistListOrder,
        songCount: (String) -> Int?
    ) -> [HomePlaylistTile] {
        let visible = PlaylistHiddenState.shared.visible(listed.filter { $0.id != MusicLibrary.likedSongsPlaylistID })
        if order.criterion == .songCount {
            // 每张缺数的歌单都要排入同一轮后台读取。全部就绪后再选前 30 张，未加载的不能按空歌单排。
            var pending = false
            for playlist in visible where songCount(playlist.id) == nil { pending = true }
            if pending { return [] }
        }
        return order.sorted(visible) { songCount($0) ?? 0 }.prefix(playlistPoolLimit).map {
            HomePlaylistTile(playlist: $0, songCount: songCount($0.id) ?? 0)
        }
    }

    /// 只放选中的时,选了几个就放几个,不按条目数,首页编辑里也不给条目数;放全部和别的区块是 nil。
    func chosenPlaylistCount(in section: HomeSectionKind) -> Int? {
        section == .playlists ? model.snapshot.playlistSection.chosen?.count : nil
    }

    /// `choose`:说明卡上的「选择歌单」。那一页由首页弹出,不挂在这一块上(见 `HomeSectionContentPickerHost`)。
    @ViewBuilder
    func playlistsSection(_ style: HomeSectionLayoutStyle, choose: @escaping () -> Void) -> some View {
        let tiles = model.snapshot.playlistSection.shown
        let cardWidth = coverCardWidth(for: .playlists)

        HomePlaylistsSectionFrame(guidance: model.snapshot.playlistSection.guidance, choose: choose) {
            homeViewAllLink(.playlists, id: "home.playlists.viewAll")
        } content: {
            switch style {
            case .carousel:
                let shownTiles = tiles.prefix(sectionItemCount(.playlists))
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
                            playlistLink(tile) {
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
                // 来定(`HomeGridPolicy`)—— 否则窄屏两列会在卡片之间裂开一道空隙。
                HomeSectionGrid(
                    section: .playlists, items: tiles, chosenCount: chosenItemCount(.playlists),
                    baseCount: defaultItemCount(.playlists), rowSpacing: 20
                ) { tile, _ in
                    playlistLink(tile) {
                        playlistCard(tile, width: cardWidth)
                    }
                    .buttonStyle(.pmPressable)
                }
                .padding(.horizontal, 20)
                // iPhone Duo 竖栏:最右一列封面伸进竖栏,系统的玻璃胶囊浮在上面。
                .pmCoversExtendUnderVerticalBar()
            case .list:
                VStack(spacing: 0) {
                    let displayed = Array(tiles.prefix(sectionItemCount(.playlists)))
                    ForEach(Array(displayed.enumerated()), id: \.element.id) { index, tile in
                        playlistLink(tile) {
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

    private func playlistLink<Label: View>(
        _ tile: HomePlaylistTile, @ViewBuilder label: () -> Label
    ) -> NavigationLink<Label, Never> {
        if let smart = tile.smart {
            return NavigationLink(value: MediaZoomScopedDestination.smartPlaylist(smart, scope: "home.playlists"), label: label)
        }
        return NavigationLink(value: MediaZoomScopedDestination.playlist(tile.playlist, scope: "home.playlists"), label: label)
    }

    /// 横排与网格共用一张卡,宽度固定 —— 否则 LazyHStack 会按内容自适应,
    /// 长短不一的歌单名把这一行撑得参差不齐。
    private func playlistCard(_ tile: HomePlaylistTile, width: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            homePlaylistArtwork(tile, size: width, cornerRadius: HomeCoverCardMetrics.cornerRadius)
                .mediaZoomSource(
                    tile.zoomKind,
                    id: tile.playlist.id,
                    scope: "home.playlists",
                    shape: .roundedRect(HomeCoverCardMetrics.cornerRadius)
                )

            VStack(alignment: .leading, spacing: 2) {
                Text(tile.entry.displayName)
                    .font(.caption)
                    .fontWeight(.medium)
                    .lineLimit(1)
                Text(tile.countText)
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
        HomePlaylistEntryArtwork(
            entry: tile.entry,
            size: size,
            cornerRadius: cornerRadius
        )
    }

    private func playlistListRow(_ tile: HomePlaylistTile) -> some View {
        let playlist = tile.playlist
        return HStack(spacing: 12) {
            homePlaylistArtwork(tile, size: 54, cornerRadius: 9)
                .mediaZoomSource(tile.zoomKind, id: playlist.id, scope: "home.playlists", shape: .roundedRect(9))

            VStack(alignment: .leading, spacing: 3) {
                Text(tile.entry.displayName)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text(
                    tile.countText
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
