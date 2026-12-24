#if os(iOS)
import Foundation
import Observation
import PrimuseKit

@MainActor
final class HomeHeroRecommendationCatalog {
    let albums = HomeHeroRecommendationModel()
    private let collections = Dictionary(uniqueKeysWithValues: HomeHeroRecommendationTheme.allCases.map {
        ($0, HomeHeroRecommendationModel(theme: $0))
    })

    func collection(_ theme: HomeHeroRecommendationTheme) -> HomeHeroRecommendationModel {
        collections[theme]!
    }
}

@MainActor
@Observable
final class HomeHeroRecommendationModel {
    struct Configuration: Equatable, Sendable {
        var content: HomeHeroRecommendationContent
        var songCount: Int
        var albumCount: Int

        init(content: HomeHeroRecommendationContent, songCount: Int, albumCount: Int) {
            self.content = content
            self.songCount = HomeHeroRecommendationPolicy.songCount(songCount)
            self.albumCount = HomeHeroRecommendationPolicy.albumCount(albumCount)
        }
    }

    private struct Snapshot: Codable {
        let day: Int
        let round: Int
        let content: String
        let count: Int
        // crash-pattern: allow song-id-collection-property persisted hero card recommendation picks (<= 24 songs)
        let songIDs: [String]
        let albumIDs: [String]
        let providerName: String?
        let usesAI: Bool
        let routingSignature: String
    }

    let theme: HomeHeroRecommendationTheme
    // crash-pattern: allow library-array-property active hero card recommendation songs (<= configuration.songCount, <= 24)
    private(set) var songs: [Song] = []
    private(set) var albums: [Album] = []
    /// 推荐的这几张专辑的歌(卡片封面、拼图、详情页头图与「全部播放」用),在主线程外读好(`loadAlbumSongs`)。
    // crash-pattern: allow library-array-property songs of the recommended albums only (<= albumCount albums)
    private(set) var albumSongs: [String: [Song]] = [:]
    @ObservationIgnored private var albumSongsKey: AlbumSongsKey?
    private(set) var providerName: String?
    private(set) var isLoading = false
    private(set) var revision = 0
    /// 完整挑出来过一次,或按上次存的还原过。
    private(set) var hasAnswered = false
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let recommendationLoader: ((AIRecommendationRequest) async -> AIRecommendationOutcome)?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var loadedSettingsRevision: UInt64?
    @ObservationIgnored private var loadedRegionRevision: UInt64?
    /// 上一次 `refresh` 时曲库目录答不了(不是「没有可推荐的」,也不是被取消)。
    @ObservationIgnored private var missedCatalog = false
    private static let cacheKey = "primuse.home.heroRecommendations.v2"

    init(
        theme: HomeHeroRecommendationTheme = .daily,
        defaults: UserDefaults = .standard,
        recommendationLoader: ((AIRecommendationRequest) async -> AIRecommendationOutcome)? = nil
    ) {
        self.theme = theme
        self.defaults = defaults
        self.recommendationLoader = recommendationLoader
    }

    func refresh(
        configuration: Configuration,
        library: MusicLibrary,
        intelligence: MusicIntelligenceService,
        force: Bool = false,
        now: Date = Date()
    ) async {
        guard !Task.isCancelled else { return }
        generation &+= 1
        let operation = generation
        missedCatalog = false
        let day = HomeHeroRecommendationPolicy.dayStamp(now)
        let key = Self.cacheKey + "." + configuration.content.rawValue + "." + theme.rawValue
        let saved = defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(Snapshot.self, from: $0) }
        let count = configuration.content == .songs ? configuration.songCount : configuration.albumCount
        let settingsRevision = intelligence.settingsStore.revision
        let regionRevision = intelligence.regionAvailability.revision
        let usesAI = recommendationLoader != nil || intelligence.isPersonalizedRecommendationsConfigured
        let routingSignature = "\(intelligence.settingsStore.prefersPrimuseAI)#" + intelligence
            .routedProviders(for: .recommendations).map { "\($0.id):\($0.generationModel)" }.joined(separator: "|")
        let settingsChanged = loadedSettingsRevision.map { $0 != settingsRevision } ?? false
        let regionChanged = loadedRegionRevision.map { $0 != regionRevision } ?? false
        let disliked = library.dislikedSongIDs
        if !force, !settingsChanged, !regionChanged, let saved,
           saved.day == day, saved.count == count,
           saved.usesAI == usesAI, saved.routingSignature == routingSignature {
            let restoredSongs = saved.songIDs.compactMap { library.unobservedVisibleSong(id: $0) }
                .filter { $0.isPlayable && SpokenWordStore.shared.isMusic($0) && !disliked.contains($0.id) }
            let restoredAlbums = saved.albumIDs.compactMap { library.visibleAlbum(id: $0) }
            if restoredSongs.count == saved.songIDs.count,
               restoredAlbums.count == saved.albumIDs.count, !restoredSongs.isEmpty,
               configuration.content == .songs || !restoredAlbums.isEmpty || PlaybackSurfaceCountsModel.visibleAlbumCount(in: library) == 0 {
                songs = restoredSongs
                albums = restoredAlbums
                providerName = saved.providerName
                isLoading = false
                loadedSettingsRevision = settingsRevision
                loadedRegionRevision = regionRevision
                if !hasAnswered { hasAnswered = true }
                return
            }
        }

        // 6c(Q1)、R1:重新挑要整份音乐的特征。歌曲模型不在内存里时在曲库目录建的特征表上挑(与装着模型时同样的候选);
        // 目录答不了时不挑,手上这一组(或上面按 id 还原的)留着,不记成空的,下一次再挑。
        guard library.isReady || library.isUsable else { return }
        isLoading = true
        defer { if operation == generation { isLoading = false } }
        let round = force && saved?.day == day ? (saved?.round ?? 0) + 1 : 0
        let previousSongs = Set(saved?.songIDs ?? [])
        let previousAlbums = Set(saved?.albumIDs ?? [])
        let theme = self.theme
        guard let candidates = await MusicDiscoveryEngine.catalogHeroSongCandidates(
            in: library, rankedLimit: HomeHeroRecommendationPolicy.rankedSongLimit, theme: theme,
            minimumCount: configuration.songCount, day: day, round: round, previous: previousSongs, now: now,
            freshness: force ? .current : .settled
        ) else {
            missedCatalog = operation == generation && !Task.isCancelled
            return
        }
        guard operation == generation, !Task.isCancelled else { return }
        var seenAlbums = Set<String>()
        let availableAlbums = candidates.compactMap { song -> Album? in
            guard let id = song.albumID, seenAlbums.insert(id).inserted else { return nil }
            return library.visibleAlbum(id: id)
        }
        let albumIDs = HomeHeroRecommendationPolicy.candidates(
            rankedIDs: availableAlbums.map(\.id), day: day, round: round,
            excluding: previousAlbums,
            limit: min(AIRecommendationRequest.maximumAlbumCandidates,
                       max(configuration.albumCount, availableAlbums.filter { !previousAlbums.contains($0.id) }.count))
        )
        let albumByID = Dictionary(availableAlbums.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        songs = Array(candidates.prefix(configuration.songCount))
        albums = configuration.content == .albums ? Array(albumIDs.prefix(configuration.albumCount)).compactMap { albumByID[$0] } : []
        providerName = nil
        var selectedSongs: [String] = []
        var selectedAlbums: [String] = []
        var source: String?

        // The provider's per-request limits stay intact; larger collections are
        // assembled from disjoint pages through the existing authorized router.
        if usesAI {
            var remaining = candidates
            let unit: AIRecommendationUnit = configuration.content == .albums ? .albums : .songs
            // 候选专辑的歌在主线程外一次读完:同步读要在主线程上排目录的读连接(PM-NTWKF2)。
            let candidateTracks = await library.albumSongsOffTheMain(albumIDs) ?? [:]
            guard operation == generation, !Task.isCancelled else { return }
            let albumCandidates = albumIDs.compactMap { id -> AIRecommendationAlbumCandidate? in
                guard let album = albumByID[id] else { return nil }
                let tracks = (candidateTracks[id] ?? []).filteredPlayable()
                return AIRecommendationAlbumCandidate(
                    albumKey: id, title: album.title, artist: album.artistName ?? "", genre: album.genre,
                    year: album.year, trackCount: tracks.count,
                    durationSeconds: Int(min(360_000, tracks.reduce(0) { $0 + ($1.duration.isFinite ? max(0, $1.duration) : 0) }))
                )
            }
            var remainingAlbums = albumCandidates
            for _ in 0..<5 {
                let needed = count - (configuration.content == .songs ? selectedSongs.count : selectedAlbums.count)
                guard needed > 0, !remaining.isEmpty,
                      var request = AIRecommendationContextBuilder.request(
                        scene: .automatic, intent: theme.intent, candidates: remaining,
                        maximumResults: min(needed, AIRecommendationRequest.maximumSongSelections),
                        minimumResults: min(needed, 10), candidateLimit: AIRecommendationRequest.maximumCandidates,
                        unit: unit, albumCandidates: remainingAlbums, followsTimeOfDay: false
                      ) else { break }
                if configuration.content == .albums {
                    request.maximumAlbumResults = min(needed, AIRecommendationRequest.maximumAlbumSelections, remainingAlbums.count)
                }
                let outcome: AIRecommendationOutcome
                if let recommendationLoader {
                    outcome = await recommendationLoader(request)
                } else {
                    outcome = await intelligence.recommendationOutcome(for: request, forceRefresh: true)
                }
                guard operation == generation, !Task.isCancelled else { return }
                guard case .success(let execution) = outcome else { break }
                let newSongs = execution.plan.songSelections.map(\.songID).filter { id in remaining.contains { $0.id == id } }
                let newAlbums = execution.plan.albumSelections.compactMap(\.albumKey).filter { id in remainingAlbums.contains { $0.albumKey == id } }
                guard configuration.content == .songs ? !newSongs.isEmpty : !newAlbums.isEmpty else { break }
                source = execution.providerName
                selectedSongs += newSongs
                selectedAlbums += newAlbums
                let pickedSongs = Set(selectedSongs)
                let pickedAlbums = Set(selectedAlbums)
                remaining.removeAll { pickedSongs.contains($0.id) }
                remainingAlbums.removeAll { pickedAlbums.contains($0.albumKey) }
                if configuration.content == .albums, remainingAlbums.isEmpty { break }
            }
        }
        guard operation == generation, !Task.isCancelled else { return }
        let songIDs = HomeHeroRecommendationPolicy.merged(preferred: selectedSongs, fallback: candidates.map(\.id), limit: configuration.songCount)
        let chosenAlbumIDs = configuration.content == .albums
            ? HomeHeroRecommendationPolicy.merged(preferred: selectedAlbums, fallback: albumIDs, limit: configuration.albumCount) : []
        let byID = Dictionary(candidates.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        songs = songIDs.compactMap { byID[$0] }
        albums = chosenAlbumIDs.compactMap { albumByID[$0] }
        providerName = source
        loadedSettingsRevision = settingsRevision
        loadedRegionRevision = regionRevision
        revision &+= 1
        if !hasAnswered { hasAnswered = true }
        let result = Snapshot(day: day, round: round, content: configuration.content.rawValue, count: count,
                              songIDs: songIDs, albumIDs: chosenAlbumIDs, providerName: source,
                              usesAI: usesAI, routingSignature: routingSignature)
        if !songs.isEmpty, let data = try? JSONEncoder().encode(result) { defaults.set(data, forKey: key) }
    }
}

extension HomeHeroRecommendationModel {
    /// 挑到为止:目录暂时答不了时隔一会儿再挑,占位不会因为错过这一次就一直留着。视图换了键或离开时取消。
    func refreshUntilAnswered(
        configuration: Configuration, library: MusicLibrary, intelligence: MusicIntelligenceService, force: Bool = false
    ) async {
        _ = await library.untilTheCatalogAnswers { () -> Bool? in
            await self.refresh(configuration: configuration, library: library, intelligence: intelligence, force: force)
            return self.missedCatalog ? nil : true
        }
    }

    /// 刷新键里跟着曲库内容变的那一段。第一次还没挑完时不跟:大曲库第一次要先建一整份特征表,扫描期间
    /// 目录每提交一批就取消重来,占位会一直等下去;挑完之后键跟着变,再按最新的目录补一次。
    static func catalogKey(for models: [HomeHeroRecommendationModel], in library: MusicLibrary) -> String {
        if models.contains(where: { !$0.hasAnswered }) { return "first#\(library.musicSongCount > 0)" }
        return "\(library.musicSongCount)#\(MusicDiscoveryEngine.catalogForYouRevision(library))"
    }

    struct AlbumSongsKey: Equatable {
        let albumIDs: [String]
        let version: MusicLibrary.VisibleSongsVersion
        /// 曲库目录的修订号(歌、成员、整份):目录变了重读。没开目录时 nil。
        let catalog: [UInt64]?
    }

    /// 这一刻要读的那一组:在视图 body 里取,推荐换了专辑、目录变了都会换键。
    func albumSongsKey(library: MusicLibrary) -> AlbumSongsKey {
        let revisions = library.catalogHost?.revisions
        return AlbumSongsKey(albumIDs: albums.map(\.id), version: library.visibleSongsVersion,
                             catalog: revisions.map { [$0.songs, $0.membership, $0.everything] })
    }

    /// 推荐卡上这张专辑的歌:读好的那一份;界面编辑的预览(`preview` 给了)从预览歌里取,不读目录。
    func songs(ofAlbum albumID: String, preview: [Song]? = nil) -> [Song] {
        preview.map { $0.filter { $0.albumID == albumID } } ?? albumSongs[albumID] ?? []
    }

    /// 在主线程外读这几张专辑的歌。以前卡片、封面墙、详情页头图在 body 里各自同步读,目录的读连接被整库计算占着时
    /// 主线程排在后面等,等过看门狗的时限就被杀(PM-NTWKF2)。重读期间留着上一份,不闪空。
    func loadAlbumSongs(library: MusicLibrary) async {
        let key = albumSongsKey(library: library)
        guard key != albumSongsKey else { return }
        guard !key.albumIDs.isEmpty else {
            albumSongs = [:]
            albumSongsKey = key
            return
        }
        guard let loaded = await library.untilTheCatalogAnswers({ await library.albumSongsOffTheMain(key.albumIDs) }),
              !Task.isCancelled else { return }
        if loaded != albumSongs { albumSongs = loaded }
        albumSongsKey = key
    }
}
#endif
