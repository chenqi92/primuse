import PrimuseKit
import SwiftUI

/// 首页「最近播放」:歌、专辑、歌单、艺人按最近放过的先后排在一起,只看歌曲时只排歌(`HomeRecentlyPlayedFilter`);
/// 条目的取法与「全部」页同一份(`RecentPlaybackTiles`)。标题右边接一个入口(`trailing`):iPhone、iPad 是首页导航栈里的
/// 「全部」,Mac 是首页换页。离线模式下先滤掉放不了的单曲。
struct RecentPlaybackSection<Trailing: View>: View {
    var style: HomeSectionLayoutStyle = .grid
    /// 左右留白。Mac 首页外层已经留了边，传 0 和别的区块对齐（同 `StartListeningShelf`）。
    var horizontalInset: CGFloat = 20
    var limit = 12
    var rows = 2
    var startupSongs: [Song] = [] // crash-pattern: allow library-array-property bounded up to 30 startup recent songs
    /// 标题右边的入口(「全部」)。
    @ViewBuilder let trailing: () -> Trailing
    @AppStorage(HomeRecentlyPlayedFilter.songsOnlyKey) private var songsOnly = HomeRecentlyPlayedFilter.songsOnlyByDefault
    @Environment(MusicLibrary.self) private var library
    @Environment(AudioPlayerService.self) private var player

    @Environment(SourceManager.self) private var sourceManager
    @State private var loaded: (key: RecentPlaybackTiles.PageKey, tiles: [RecentPlaybackTile])?

    private var pageKey: RecentPlaybackTiles.PageKey {
        RecentPlaybackTiles.pageKey(
            songsOnly: songsOnly, library: library, sourceManager: sourceManager, sectionLimit: limit
        )
    }

    var body: some View {
        let key = pageKey
        VStack(spacing: 0) {
            HomeOfflinePlayable(tiles, song: \.song) { shown in
                if !shown.isEmpty { section(shown) }
            }
        }
        .task(id: key) {
            guard limit > 0, key.isUsable, key != loaded?.key else { return }
            if loaded?.key.songsOnly == key.songsOnly, loaded?.key.isOfflineModeActive == key.isOfflineModeActive {
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            }
            guard !Task.isCancelled, key == pageKey else { return }
            guard let tiles = await library.untilTheCatalogAnswers({
                await RecentPlaybackTiles.pageTiles(
                    songsOnly: key.songsOnly, library: library, player: player, sectionLimit: key.sectionLimit
                )
            }), !Task.isCancelled, key == pageKey else { return }
            loaded = (key, tiles)
        }
    }

    private var tiles: [RecentPlaybackTile] {
        guard limit > 0 else { return [] }
        let visibility = library.songVisibility
        if library.isUsable, let loaded, loaded.key.songsOnly == songsOnly,
           loaded.key.isOfflineModeActive == sourceManager.isGlobalOfflineMode {
            return Array(loaded.tiles.filter { $0.song.map { visibility.shows($0) } ?? true }.prefix(limit))
        }
        var seen = Set<String>()
        var result: [RecentPlaybackTile] = []
        for song in startupSongs where song.isPlayable && visibility.shows(song) {
            guard seen.insert(song.id).inserted else { continue }
            result.append(RecentPlaybackTile(id: "song:\(song.id)", content: .song(song), playedAt: nil))
            if result.count == limit { break }
        }
        return result
    }

    /// 卡片用 `LazyItemCell`:Mac 首页把这一块放在 `LazyVStack` 里,异步渲染帧会在别的线程上现建格子。
    func section(_ tiles: [RecentPlaybackTile]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text("recently_played").font(.title3.weight(.bold))
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 8)
                trailing()
            }
            switch style {
            case .carousel:
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHGrid(rows: Array(repeating: GridItem(.fixed(60), spacing: 10),
                                          count: max(1, min(rows, tiles.count))), spacing: 10) {
                        ForEach(tiles) { @Sendable tile in
                            LazyItemCell { RecentPlaybackTileLink(tile: tile).frame(width: 250, height: 60) }
                        }
                    }
                }
                .pmStopsAtVerticalBar()
            case .grid:
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 220), spacing: 12)], spacing: 12) {
                    ForEach(tiles) { @Sendable tile in LazyItemCell { RecentPlaybackTileLink(tile: tile) } }
                }
            case .list:
                LazyVStack(spacing: 8) {
                    ForEach(tiles) { @Sendable tile in LazyItemCell { RecentPlaybackTileLink(tile: tile) } }
                }
            }
        }
        .padding(.horizontal, horizontalInset)
    }
}

/// 「最近播放」的一张卡,首页那一块与「全部」页共用。跟着首页一起滚动:macOS 15 上不能用系统按钮和 NavigationLink,
/// 原因见 `PMScrollingButton`。单曲点一下只放这一首;专辑、歌单、艺人点进详情。
/// `showsPlayedAt`:右边多一行最近一次放的时候(「全部」页)。
struct RecentPlaybackTileLink: View {
    let tile: RecentPlaybackTile
    var showsPlayedAt = false
    @Environment(AudioPlayerService.self) private var player

    private var zoomScope: String {
        showsPlayedAt ? "recentlyPlayedAll" : "home.recent"
    }

    var body: some View {
        switch tile.content {
        case .song(let song):
            PMScrollingButton { Task { await player.play(queue: [song]) } } label: { label }
                .contextMenu { songMenu(song) }
        case .album(let album):
            #if os(macOS)
            MacHomeDetailLink(album: album) { label }
            #else
            NavigationLink(value: MediaZoomScopedDestination.album(album, scope: zoomScope)) { label }.buttonStyle(.plain)
            #endif
        case .playlist(let playlist):
            #if os(macOS)
            MacHomeDetailLink(playlist: playlist) { label }
            #else
            NavigationLink(value: MediaZoomScopedDestination.playlist(playlist, scope: zoomScope)) { label }.buttonStyle(.plain)
            #endif
        case .smartPlaylist(let playlist):
            #if os(macOS)
            MacHomeDetailLink(smartPlaylist: playlist) { label }
            #else
            NavigationLink(value: MediaZoomScopedDestination.smartPlaylist(playlist, scope: zoomScope)) { label }.buttonStyle(.plain)
            #endif
        case .artist(let artist):
            #if os(macOS)
            MacHomeDetailLink(artist: artist) { label }
            #else
            NavigationLink(value: MediaZoomScopedDestination.artist(artist, scope: zoomScope)) { label }.buttonStyle(.plain)
            #endif
        }
    }

    /// 点一下只放这一首；长按还能排到下一首或加到队尾，不打断正在放的（#524）。
    @ViewBuilder
    private func songMenu(_ song: Song) -> some View {
        Button { Task { await player.play(queue: [song]) } } label: {
            Label("play", systemImage: "play.fill")
        }
        Button {
            guard player.insertNextInQueue([song]) != nil else { return }
            QueueReceipt.announce(.next, systemImage: "text.line.first.and.arrowtriangle.forward")
        } label: {
            Label("insert_next", systemImage: "text.line.first.and.arrowtriangle.forward")
        }
        Button {
            player.appendToQueue([song])
            QueueReceipt.announce(.last, systemImage: "text.line.last.and.arrowtriangle.forward")
        } label: {
            Label("add_to_queue", systemImage: "text.line.last.and.arrowtriangle.forward")
        }
    }

    private var label: some View {
        HStack(spacing: 10) {
            artwork.frame(width: 48, height: 48)
            VStack(alignment: .leading, spacing: 3) {
                Text(tile.content.title).font(.subheadline.weight(.medium)).lineLimit(1)
                Text(tile.content.kindTitle).font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            if showsPlayedAt, let playedAt = tile.playedAt {
                Text(playedAt, format: .relative(presentation: .named))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .fixedSize()
            }
        }
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private var artwork: some View {
        switch tile.content {
        case .song(let song):
            CachedArtworkView(coverRef: song.coverArtFileName, songID: song.id, size: 48,
                              cornerRadius: 8, sourceID: song.sourceID)
        case .album(let album):
            AlbumArtworkView(album: album, size: 48, cornerRadius: 8)
                .mediaZoomSource(.album, id: album.id, scope: zoomScope, shape: .roundedRect(8))
        case .playlist(let playlist):
            PlaylistArtworkView(playlist: playlist, size: 48, cornerRadius: 8)
                .mediaZoomSource(.playlist, id: playlist.id, scope: zoomScope, shape: .roundedRect(8))
        case .smartPlaylist(let playlist):
            Image(systemName: "sparkles").font(.title2).foregroundStyle(Color.accentColor)
                .frame(width: 48, height: 48)
                .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
                .mediaZoomSource(.smartPlaylist, id: playlist.id, scope: zoomScope, shape: .roundedRect(8))
        case .artist(let artist):
            ArtistArtworkView(artist: artist, size: 48, cornerRadius: 24)
                .mediaZoomSource(.artist, id: artist.id, scope: zoomScope, shape: .circle)
        }
    }
}
