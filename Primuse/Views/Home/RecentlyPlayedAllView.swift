import PrimuseKit
import SwiftUI

/// 首页「最近播放」标题右边「全部」进来的整页:排法与首页那一块同一份(`RecentPlaybackTiles`),只是更长
/// (至多 `RecentPlaybackHistory.pageLimit` 条,听歌记录看最近 `pageHistoryWindow` 条),每行右边是最近一次放的时候。
/// 顶上切「全部类型 / 只看歌曲」,与首页那一块是同一个偏好键(`HomeRecentlyPlayedFilter`),这里切了首页跟着变。
///
/// 条目在 `.task` 里读:歌、专辑、艺人都在主线程外按 id 一次读完,进页、切类型、最近播放或曲库变了才重读,
/// body 里不按 id 读曲库。离线模式下与首页那一块一样,单曲只留能离线放的。
/// iPhone、iPad 从首页的导航栈推进来;Mac 首页里整页替换(`onBack`)。
struct RecentlyPlayedAllView: View {
    /// Mac 首页里整页替换时的返回;iOS 走导航栈,不传。
    var onBack: (() -> Void)? = nil

    @AppStorage(HomeRecentlyPlayedFilter.songsOnlyKey) private var songsOnly = HomeRecentlyPlayedFilter.songsOnlyByDefault
    @Environment(MusicLibrary.self) private var library
    @Environment(AudioPlayerService.self) private var player
    @Environment(SourceManager.self) private var sourceManager
    @Environment(SourcesStore.self) private var sourcesStore
    @State private var loaded: Loaded?
    @State private var query = ""

    private struct Loaded {
        let key: RecentPlaybackTiles.PageKey
        /// 至多 `RecentPlaybackHistory.pageLimit` 张。
        let tiles: [RecentPlaybackTile]
        /// 离线模式滤掉了放不了的单曲。
        let hidesOfflineSongs: Bool
    }

    var body: some View {
        let key = RecentPlaybackTiles.pageKey(songsOnly: songsOnly, library: library, sourceManager: sourceManager)
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                header
                content
            }
            .padding(.horizontal, Self.horizontalPadding)
            .padding(.top, 12)
            .padding(.bottom, Self.bottomPadding)
        }
        .task(id: key) { await load(key) }
        #if os(iOS)
        .libraryPageFind(text: $query, prompt: "search_title")
        .navigationTitle("recently_played")
        .navigationBarTitleDisplayMode(.inline)
        #else
        .background(PMColor.bg.ignoresSafeArea())
        .navigationBarBackButtonHidden(true)
        #endif
        .accessibilityIdentifier("home.recentlyPlayed.all")
    }

    #if os(macOS)
    private static let horizontalPadding = PMSpace.xxxl
    /// 让出底部浮着的播放条(同 `MacHomeRecentlyAddedPage`)。
    private static let bottomPadding: CGFloat = 112
    #else
    private static let horizontalPadding: CGFloat = 20
    private static let bottomPadding: CGFloat = 24
    #endif

    @ViewBuilder
    private var header: some View {
        #if os(macOS)
        HStack(alignment: .bottom, spacing: 16) {
            VStack(alignment: .leading, spacing: 6) {
                Text("home_title")
                    .font(.system(size: 11, weight: .semibold))
                    .tracking(0.8)
                    .textCase(.uppercase)
                    .foregroundStyle(PMColor.textMuted)
                Text("recently_played")
                    .font(.system(size: 32, weight: .bold))
                    .foregroundStyle(PMColor.text)
                    .accessibilityAddTraits(.isHeader)
            }
            Spacer(minLength: 16)
            kindPicker
                .fixedSize()
            if let onBack {
                MacNavigationBackButton(accessibilityIdentifier: "home.recentlyPlayed.all.back", action: onBack)
            }
        }
        .padding(.top, 12)
        MacSheetSearchField(text: $query, prompt: Text("search_title"))
            .frame(maxWidth: 320)
        #else
        kindPicker
        #endif
    }

    /// 与首页编辑里那颗小胶囊(`HomeRecentlyPlayedFilterButton`)、Mac 设置里那一行是同一个开关。
    private var kindPicker: some View {
        Picker("home_recent_songs_only_setting", selection: $songsOnly) {
            Text("home_recent_all_kinds").tag(false)
            Text("home_recent_songs_only").tag(true)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .accessibilityIdentifier("home.recentlyPlayed.all.kinds")
    }

    private func matchingTiles(_ tiles: [RecentPlaybackTile]) -> [RecentPlaybackTile] {
        guard let find = LibraryFindPolicy.query(query) else { return tiles }
        return tiles.filter { tile in
            switch tile.content {
            case .song(let song):
                return LibraryFindPolicy.matches(find, song: song)
            case .album(let album):
                let fields: [String?] = [album.title, album.artistName, album.version]
                return LibraryFindPolicy.matches(find, fields: fields + (album.sourceArtistNames ?? []).map(Optional.some))
            default:
                return LibraryFindPolicy.matches(find, fields: [tile.content.title])
            }
        }
    }

    @ViewBuilder
    private var content: some View {
        if let loaded {
            let matches = matchingTiles(loaded.tiles)
            if loaded.tiles.isEmpty {
                emptyState(hidesOfflineSongs: loaded.hidesOfflineSongs)
            } else if matches.isEmpty {
                ContentUnavailableView.search(text: query)
                    .frame(maxWidth: .infinity, minHeight: 200)
            } else {
                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: 260), spacing: 16, alignment: .top)],
                    alignment: .leading,
                    spacing: 8
                ) {
                    ForEach(matches) { @Sendable tile in
                        LazyItemCell { RecentPlaybackTileLink(tile: tile, showsPlayedAt: true) }
                    }
                }
            }
        } else {
            ProgressView()
                .frame(maxWidth: .infinity, minHeight: 200)
        }
    }

    @ViewBuilder
    private func emptyState(hidesOfflineSongs: Bool) -> some View {
        if hidesOfflineSongs {
            EmptyStateView(
                titleKey: "filter_offline_available",
                descriptionKey: "filter_offline_available_empty_desc",
                systemImage: "wifi.slash"
            )
        } else {
            EmptyStateView(titleKey: "stats_empty_title", descriptionKey: "stats_empty_desc", systemImage: "clock.arrow.circlepath")
        }
    }

    private func load(_ key: RecentPlaybackTiles.PageKey) async {
        let previous = loaded
        // 进页、切了类型马上读;最近播放、曲库、离线状态变了(扫描时一批批地变)等一会儿再读,接连几次只读一回。
        if let previous, previous.key.songsOnly == key.songsOnly {
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled else { return }
        }
        guard var tiles = await library.untilTheCatalogAnswers({
            await RecentPlaybackTiles.pageTiles(songsOnly: key.songsOnly, library: library, player: player)
        }) else { return }
        var hidesOfflineSongs = false
        if key.isOfflineModeActive {
            // 同首页那一块(`HomeOfflinePlayable`):单曲只留能离线放的,专辑、歌单、艺人照常。核对完才换上,
            // 不先摆出一页空的再补回来。
            let playable = await sourceManager.offlinePlayableSongIDs(
                in: tiles.compactMap(\.song), localSourceIDs: SourceManager.localDeviceSourceIDs(in: sourcesStore.sources)
            )
            let shown = OfflinePresenceFilter.visible(tiles, isOfflineModeActive: true, playableIDs: playable) { $0.song?.id }
            hidesOfflineSongs = shown.count < tiles.count
            tiles = shown
        }
        guard !Task.isCancelled else { return }
        let next = Loaded(key: key, tiles: tiles, hidesOfflineSongs: hidesOfflineSongs)
        if let previous, previous.key.songsOnly != key.songsOnly {
            pmWithAnimation(.list) { loaded = next }
        } else {
            loaded = next
        }
    }
}
