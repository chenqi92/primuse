import SwiftUI
import PrimuseKit

/// 首页上逐首列出歌的区块(顶部大卡、为你推荐、最近添加的歌、最近播放):全局离线模式下只把能离线播放的那几首交给
/// `content`,同资料库「歌曲」页的「离线可用」;不是一首歌的条目(专辑、歌单)照常交出。不在离线模式时原样交出。
///
/// 只核对传进来的这一小组(各区块自己的上限,几十首):`SourceManager.offlinePlayableSongIDs` 在主线程外按离线快照分拣,
/// 下载完成、离线开关变了再问一次;body 里只查一个小集合,不读曲库目录。
struct HomeOfflinePlayable<Item, Content: View>: View {
    let items: [Item]
    let song: (Item) -> Song?
    @ViewBuilder let content: ([Item]) -> Content

    @Environment(SourceManager.self) private var sourceManager
    @Environment(SourcesStore.self) private var sourcesStore
    @State private var playableIDs: Set<String>? // crash-pattern: allow song-id-collection-property bounded to one Home section's songs

    init(_ items: [Item], song: @escaping (Item) -> Song?, @ViewBuilder content: @escaping ([Item]) -> Content) {
        self.items = items
        self.song = song
        self.content = content
    }

    var body: some View {
        let query = OfflinePresenceFilter.Query(
            isOfflineModeActive: sourceManager.isGlobalOfflineMode,
            songIDs: items.compactMap { song($0)?.id },
            offlineRevision: sourceManager.offlineAudioSnapshotRevision
        )
        content(OfflinePresenceFilter.visible(
            items, isOfflineModeActive: query.isOfflineModeActive, playableIDs: playableIDs, songID: { song($0)?.id }
        ))
        .task(id: query) {
            guard query.isOfflineModeActive else {
                playableIDs = nil
                return
            }
            let songs = items.compactMap(song)
            let matched = await sourceManager.offlinePlayableSongIDs(
                in: songs, localSourceIDs: SourceManager.localDeviceSourceIDs(in: sourcesStore.sources)
            )
            guard !Task.isCancelled, matched != playableIDs else { return }
            playableIDs = matched
        }
    }
}

extension HomeOfflinePlayable where Item == Song {
    init(_ songs: [Song], @ViewBuilder content: @escaping ([Song]) -> Content) {
        self.init(songs, song: { $0 }, content: content)
    }
}

#if os(iOS)
/// 首页顶部封面轮播:离线模式下只轮播能离线播放的歌,不够几张(`HomeHeroCarouselSelection.minimumCardCount`)
/// 就换成 `fallback`(整库播放的那张卡)。
struct HomeOfflineHeroCarousel<Fallback: View>: View {
    let songs: [Song] // crash-pattern: allow library-array-property bounded up to 15 Home hero carousel songs
    let compactCanvasHeight: CGFloat?
    let isInteractive: Bool
    let playFromSong: (Song) -> Void
    let shuffleAll: () -> Void
    let playAll: () -> Void
    @ViewBuilder let fallback: () -> Fallback

    var body: some View {
        HomeOfflinePlayable(songs) { songs in
            if songs.count >= HomeHeroCarouselSelection.minimumCardCount {
                HomeHeroCarousel(
                    songs: songs,
                    compactCanvasHeight: compactCanvasHeight,
                    isInteractive: isInteractive,
                    playFromSong: playFromSong,
                    shuffleAll: shuffleAll,
                    playAll: playAll
                )
            } else {
                fallback()
            }
        }
    }
}
#endif

/// 首页「为你推荐」:离线模式下只显示能离线播放的歌,一首都没有时整块不出现。
/// 问智能服务的候选仍是整排(`results`),开关离线不重新问。
struct HomeOfflineForYouSection: View {
    let results: [MusicDiscoveryResult]
    let style: HomeSectionLayoutStyle
    let listLimit: Int
    let usesPadMetrics: Bool
    let editorMode: Bool
    let cardSurface: Color

    var body: some View {
        HomeOfflinePlayable(results, song: { $0.song }) { shown in
            if !shown.isEmpty {
                HomeForYouSection(
                    results: results,
                    shownSongIDs: OfflinePresenceFilter.shownIDs(shown.map(\.song.id), totalCount: results.count),
                    style: style,
                    listLimit: listLimit,
                    usesPadMetrics: usesPadMetrics,
                    editorMode: editorMode,
                    cardSurface: cardSurface
                )
            }
        }
    }
}

/// 首页「最近添加的歌曲」:离线模式下只摆、只排能离线播放的歌,一首都没有时整块不出现。
/// `limit` 是摆出来几首,`rows` 按实际摆出来的首数给行数。
struct HomeOfflineRecentlyAddedSongs<Trailing: View>: View {
    let pool: [Song] // crash-pattern: allow library-array-property bounded top 60 recently added songs on Home
    let limit: Int
    let style: HomeSectionLayoutStyle
    let rows: (Int) -> Int
    let usesPadMetrics: Bool
    let isCompactHeight: Bool
    let isInteractive: Bool
    @ViewBuilder let trailing: () -> Trailing

    var body: some View {
        HomeOfflinePlayable(pool) { pool in
            let shown = Array(pool.prefix(limit))
            if !shown.isEmpty {
                HomeRecentlyAddedSongsSection(
                    songs: shown,
                    queue: pool,
                    style: style,
                    rows: rows(shown.count),
                    usesPadMetrics: usesPadMetrics,
                    isCompactHeight: isCompactHeight,
                    isInteractive: isInteractive,
                    trailing: trailing
                )
            }
        }
    }
}

/// 「最近播放」:离线模式下单曲只留能离线播放的那些,专辑、歌单、艺人照常。
extension RecentPlaybackSection {
    var body: some View {
        HomeOfflinePlayable(tiles, song: { tile -> Song? in
            if case .song(let song) = tile.content { return song }
            return nil
        }) { tiles in
            if !tiles.isEmpty { section(tiles) }
        }
    }
}
