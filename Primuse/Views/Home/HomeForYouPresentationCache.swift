import Foundation
import PrimuseKit

/// 「为你推荐」这一刻要显示的东西:按推荐单位排好的卡片,以及取卡片内容用的索引。
@MainActor
struct HomeForYouPresentation {
    let key: String
    let isAvailable: Bool
    let isIntelligent: Bool
    let unit: AIRecommendationUnit
    let entries: [AIRecommendationFeedEntry]
    let songs: [MusicDiscoveryResult]
    let songsByID: [String: MusicDiscoveryResult]
    let songOrdinals: [String: Int]
    let albumsByID: [String: AlbumRecommendation]
    let albumCandidates: [AIRecommendationAlbumCandidate]
    /// 要专辑时,等本地专辑推荐算出来再去问智能服务,免得冷启动时先问一次只有歌曲的。
    let isReadyToAsk: Bool

    init(
        results: [MusicDiscoveryResult],
        unit: AIRecommendationUnit,
        excludesCurrentAlbumPick: Bool,
        library: MusicLibrary,
        intelligence: MusicIntelligenceService,
        feed: HomeForYouAIFeed, shownSongIDs: Set<String>? = nil
    ) {
        let albumPool = unit.includesAlbums
            ? AlbumRecommendationService.shared.forYouAlbumCandidates(
                excludingCurrentPick: excludesCurrentAlbumPick
            ).filter { library.visibleAlbum(id: $0.albumID) != nil }
            : []
        let albumCandidates = HomeForYouAIFeed.albumCandidates(albumPool, library: library)
        let albumsReady = !unit.includesAlbums
            || AlbumRecommendationService.shared.recommendations != nil
        let key = HomeForYouAIFeed.requestKey(
            candidateIDs: results.map(\.song.id),
            albumKeys: albumCandidates.map(\.albumKey),
            unit: unit,
            albumsReady: albumsReady,
            intelligence: intelligence
        )
        isReadyToAsk = albumsReady
        let isAvailable = HomeForYouAIFeed.isAvailable(intelligence)
        let songs = feed.orderedResults(results, key: key, isAvailable: isAvailable).filter { shownSongIDs?.contains($0.song.id) ?? true }
        self.key = key
        self.isAvailable = isAvailable
        self.isIntelligent = feed.isShowingIntelligentOrder(key: key, isAvailable: isAvailable)
        self.unit = unit
        self.songs = songs
        self.albumCandidates = albumCandidates
        songsByID = Dictionary(songs.map { ($0.song.id, $0) }, uniquingKeysWith: { first, _ in first })
        albumsByID = Dictionary(albumPool.map { ($0.albumID, $0) }, uniquingKeysWith: { first, _ in first })
        entries = AIRecommendationFeedComposer.compose(
            unit: unit,
            intelligentAlbumKeys: feed.intelligentAlbumKeys(key: key, isAvailable: isAvailable),
            localAlbumKeys: albumPool.map(\.albumID),
            songIDs: songs.map(\.song.id)
        )
        songOrdinals = Dictionary(entries.compactMap { entry -> String? in
            if case .song(let id) = entry { return id }
            return nil
        }.enumerated().map { ($0.element, $0.offset + 1) }, uniquingKeysWith: { first, _ in first })
    }

    /// 点歌曲时的队列:这一排里的歌,按显示的顺序。
    var playableSongs: [Song] { songs.map(\.song).filteredPlayable() }
}

// MARK: - 「为你推荐」的呈现只在输入变了时重算

extension HomeForYouPresentation {
    /// 不可观察的那几样输入:这一排候选、推荐单位、要不要让开情景推荐那张、选的场景(存在本机设置里)。
    /// 其余输入(专辑推荐、曲库里的专辑、智能服务的设置与结果)都是可观察的,由 `ObservedDerivation` 跟着。
    struct Inputs: Equatable {
        let results: [MusicDiscoveryResult]
        let unit: AIRecommendationUnit
        let excludesCurrentAlbumPick: Bool
        let scene: String?
        /// 离线模式下这一排里能离线播放的歌,只影响显示;nil 是都显示。问智能服务的候选仍是整排,开关离线不重新问。
        let shownSongIDs: Set<String>? // crash-pattern: allow song-id-collection-property at most the 30 For You songs
    }

    /// 输入没变时给上次算好的那份:`body` 因为别的原因重跑(上层重画、后台里无关的属性变了)时不再重排、
    /// 不再逐张查专辑。显示的内容与顺序和每次现算的一样。
    static func cached(
        in derivation: ObservedDerivation<Inputs, HomeForYouPresentation>,
        results: [MusicDiscoveryResult],
        unit: AIRecommendationUnit,
        excludesCurrentAlbumPick: Bool,
        library: MusicLibrary,
        intelligence: MusicIntelligenceService,
        feed: HomeForYouAIFeed,
        shownSongIDs: Set<String>? = nil
    ) -> HomeForYouPresentation {
        let inputs = Inputs(
            results: results, unit: unit, excludesCurrentAlbumPick: excludesCurrentAlbumPick,
            scene: UserDefaults.standard.string(forKey: HomeForYouAIFeed.sceneKey), shownSongIDs: shownSongIDs
        )
        return derivation.value(for: inputs) {
            // 曲库目录还答不了时专辑查不到、这一份里少了专辑;目录一有变化就重算(查得到之后补回来)。
            _ = library.catalogHost?.revisions.albums
            return HomeForYouPresentation(
                results: results, unit: unit, excludesCurrentAlbumPick: excludesCurrentAlbumPick,
                library: library, intelligence: intelligence, feed: feed, shownSongIDs: shownSongIDs
            )
        }
    }
}
