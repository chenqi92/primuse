import Foundation
import os
import PrimuseKit

/// The album for the moment, shared by the iPhone/iPad home card, the Mac home
/// hero and the Apple TV home hero.
///
/// Everything that walks the library runs off the main actor: the candidate
/// index (whole albums, one pass over the music songs) is rebuilt at most every
/// five minutes while the library changes, and the picks themselves are
/// recomputed only when the moment changes (morning → commute → …), the index
/// was rebuilt, or a pick was dismissed — so the card holds still while you
/// listen and moves on with the day. "Another one" steps through the
/// alternates of the same moment; "don't recommend" is kept on this device.
@MainActor
@Observable
final class AlbumRecommendationService {

    private(set) var recommendations: AlbumRecommendationSet?
    /// Ranked right after `picks`, so the two never show the same album.
    private(set) var forYouAlbums: [AlbumRecommendation] = []
    private(set) var selectedIndex = 0
    /// Bumped whenever a refresh lands, for views that key work on it.
    private(set) var revision = 0

    /// How many albums the iPhone/iPad home section shows at once (home
    /// editor, 1–10). Mac and Apple TV show one and never change it.
    private(set) var visibleCount = 1

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var index: AlbumCandidateIndex?
    @ObservationIgnored private var indexBuiltAt: Date?
    /// 退到后台 / 内存告警时放掉的那份索引是按哪一版曲库建的、是不是空的。回来以后照原来的
    /// 规则判断它算不算过期: 放掉过不是重排推荐的理由, 这一刻真要重排时才在主线程外重建。
    @ObservationIgnored private var releasedIndexIdentity: (libraryGeneration: UInt64, isEmpty: Bool)?
    @ObservationIgnored private var indexReleaseCount = 0
    /// Track-ordered song IDs of every pick, resolved with the picks.
    @ObservationIgnored private var trackOrder: [String: [String]] = [:]
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    /// 切标签页、打开播放页时停在半路的那一趟候选表(走整库的那一段):回来接着走,不从第一首重来。
    @ObservationIgnored private let parkedIndex = IndexPass(in: LibraryPasses.parked)
    @ObservationIgnored private var refreshPending = false
    @ObservationIgnored private var refreshPauses: Set<HomeRecommendationPause> = []
    @ObservationIgnored private var settleRefresh: Task<Void, Never>?
    @ObservationIgnored private var forcePicksOnNextRefresh = false
    @ObservationIgnored private var picksVisibleAlbumsRevision: Int?
    @ObservationIgnored private var momentTimer: Task<Void, Never>?
    @ObservationIgnored private weak var library: MusicLibrary?
    /// 回填读到标签后可见集合是稍后才换上的,只靠首页的 `searchRevision` 会漏掉这一次。
    @ObservationIgnored private let musicSongsWatcher = LibraryMusicSongsWatcher()
    @ObservationIgnored private var startupStabilizationDeferred = false

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

}

extension AlbumRecommendationService {
    static let shared = AlbumRecommendationService()

    /// Album IDs never to recommend again. Local to this device, not synced.
    nonisolated static let dismissedKey = "primuse.albumPick.dismissed.v1"
    /// "Another one": which alternate is showing, for which moment.
    nonisolated static let selectionKey = "primuse.albumPick.selection.v1"
    nonisolated static let dismissedLimit = 500
    /// The home section's switch (iPhone/iPad home editor, Mac settings).
    nonisolated static let homeVisibilityKey = "primuse.home.showAlbumPick"
    /// Whole albums ranked after the moment's picks, for the album cards at
    /// the head of "For You" (and the candidates an AI service reranks).
    nonisolated static let forYouAlbumCount = 12

    var picks: [AlbumRecommendation] { recommendations?.picks ?? [] }

    var currentPick: AlbumRecommendation? {
        let picks = picks
        guard !picks.isEmpty else { return nil }
        return picks[min(max(0, selectedIndex), picks.count - 1)]
    }

    var moment: ListeningMoment? { recommendations?.moment }
    var canShowAnother: Bool { picks.count > 1 }

    /// The batch the iPhone/iPad home section shows: `visibleCount` picks
    /// from the current one on, wrapping round.
    var visiblePicks: [AlbumRecommendation] {
        let picks = picks
        return AlbumPickBatchPolicy.indices(start: selectedIndex, count: visibleCount, total: picks.count)
            .map { picks[$0] }
    }

    /// Chinese festivals only for listeners who would expect them.
    nonisolated static var observesLunarFestivals: Bool {
        let locale = Locale.current
        if locale.language.languageCode?.identifier == "zh" { return true }
        let region = locale.region?.identifier ?? ""
        return ["CN", "HK", "MO", "TW", "SG", "MY"].contains(region)
    }

    func setRefreshSuspended(_ suspended: Bool, for reason: HomeRecommendationPause) {
        if suspended {
            guard refreshPauses.insert(reason).inserted else { return }
            if reason == .applicationBackground { releaseCandidateIndex() }
            settleRefresh?.cancel()
            settleRefresh = nil
            if refreshTask != nil {
                refreshPending = true
                forcePicksOnNextRefresh = true
                refreshTask?.cancel()
            }
            momentTimer?.cancel()
            momentTimer = nil
        } else if refreshPauses.remove(reason) != nil,
                  refreshPauses.isEmpty, !startupStabilizationDeferred, let library {
            refreshAfterInteractionSettles(library: library)
        }
    }

    func setStartupStabilizationDeferred(_ deferred: Bool) {
        guard startupStabilizationDeferred != deferred else { return }
        startupStabilizationDeferred = deferred
        if !deferred, refreshPauses.isEmpty, refreshPending, let library {
            refreshPending = false
            refreshAfterInteractionSettles(library: library)
        }
    }

    /// 收起播放页时收起动画还在走：等它停稳（最多几秒）再补这一轮，不和动画抢。
    private func refreshAfterInteractionSettles(library: MusicLibrary) {
        settleRefresh?.cancel()
        settleRefresh = Task { @MainActor [weak self, weak library] in
            #if os(iOS) || os(macOS)
            await UserScrollActivityMonitor.shared.waitUntilSettled(maximumHold: 5)
            #endif
            guard let self, let library, !Task.isCancelled, self.refreshPauses.isEmpty else { return }
            self.settleRefresh = nil
            self.refresh(library: library)
        }
    }

    // MARK: Refreshing

    /// Cheap to call on every appearance and library change: it coalesces,
    /// reuses the index for five minutes, and only re-picks when needed.
    func refresh(library: MusicLibrary, now currentDate: Date = Date()) {
        self.library = library
        musicSongsWatcher.watch(library) { [weak self] in
            guard let self, let library = self.library else { return }
            self.refresh(library: library)
        }
        #if DEBUG
        // Screenshot hook: pick for another moment, e.g. PRIMUSE_DEBUG_ALBUM_PICK_AT=2026-10-05T08:10:00+08:00.
        let pinned = ProcessInfo.processInfo.environment["PRIMUSE_DEBUG_ALBUM_PICK_AT"]
            .flatMap { ISO8601DateFormatter().date(from: $0) }
        let now = pinned ?? currentDate
        let followsClock = pinned == nil
        #else
        let now = currentDate
        let followsClock = true
        #endif
        guard refreshPauses.isEmpty else {
            refreshPending = true
            return
        }
        guard !startupStabilizationDeferred else {
            refreshPending = true
            return
        }
        guard library.isReady else { return }
        if refreshTask != nil {
            refreshPending = true
            return
        }
        let moment = ListeningMoment.resolve(
            at: now,
            calendar: ListeningCalendar.current,
            observesLunarFestivals: Self.observesLunarFestivals
        )
        if followsClock { scheduleMomentChange(at: moment.validUntil) }

        let generation = library.musicSongsRevision
        let indexIdentity: (libraryGeneration: UInt64, isEmpty: Bool)? = index.map {
            (libraryGeneration: $0.libraryGeneration, isEmpty: $0.candidates.isEmpty)
        } ?? releasedIndexIdentity
        let indexIsStale = indexIdentity.map { identity in
            guard identity.libraryGeneration != generation else { return false }
            // The library moved on: rebuild, but not more often than the
            // other whole-library derivations while a scan keeps it moving.
            return identity.isEmpty
                || now.timeIntervalSince(indexBuiltAt ?? .distantPast)
                    >= ListeningIntentEngine.refreshInterval(songCount: library.musicSongCountForThrottling())
        } ?? true
        let albumsRevision = library.visibleAlbumsRevision
        let baseStale = forcePicksOnNextRefresh
            || recommendations == nil
            || recommendations?.moment != moment
            || indexIsStale
        let needsCatalogVisibilityVerify: Bool
        let picksAreStale: Bool
        if baseStale {
            needsCatalogVisibilityVerify = false
            picksAreStale = true
        } else if picksVisibleAlbumsRevision == albumsRevision {
            needsCatalogVisibilityVerify = false
            picksAreStale = false
        } else if library.catalogHost != nil {
            // 有曲库目录宿主时绝不在 `@MainActor` 同步逐张查 `visibleAlbum(id:)`,改在下面的异步任务里核实。
            needsCatalogVisibilityVerify = true
            picksAreStale = true
        } else {
            needsCatalogVisibilityVerify = false
            let missing = picks.contains { library.visibleAlbum(id: $0.albumID) == nil }
            if !missing { picksVisibleAlbumsRevision = albumsRevision }
            picksAreStale = missing
        }
        guard picksAreStale else { return }
        forcePicksOnNextRefresh = false
        let existingPickAlbumIDs = needsCatalogVisibilityVerify ? picks.map(\.albumID) : []

        // Everything below is captured on the main actor and walked in the worker.
        // 曲库目录可读时候选表、播放记录对应的专辑、推荐专辑的曲目顺序和喜欢的专辑 / 艺人都在目录上取
        // (同交整库数组的结果),不先取整库音乐;读失败时这一轮照旧走内存。
        let catalogReader = library.catalogHost.flatMap { $0.revisions.isReadable ? $0.reader : nil }
        let favorites = LibraryFavoritesStore.shared
        let likedAlbums = favorites.hasLikedAlbums ? favorites.ledger.active(.album) : []
        let likedArtistKeys = favorites.hasLikedArtists
            ? Set(favorites.ledger.active(.artist).map { ListeningTextKey.folded($0.artistName) }.filter { !$0.isEmpty })
            : Set<String>()
        let ranking = RankingInputs(
            moment: moment, now: now, dismissedAlbumIDs: dismissedAlbumIDs,
            pickCount: AlbumPickBatchPolicy.poolSize(visibleCount: visibleCount)
        )
        let reusableIndex = indexIsStale ? nil : index
        let startedAt = ProcessInfo.processInfo.systemUptime
        let releaseCountAtStart = indexReleaseCount
        let parkedIndex = self.parkedIndex
        let disabledSourceIDs = library.disabledSourceIDs
        let cacheURL = Self.candidateIndexCacheURL()

        refreshTask = Task { @MainActor [weak self, weak library] in
            #if os(iOS)
            await UserScrollActivityMonitor.shared.waitUntilSettled(maximumHold: 3)
            #endif
            let cancelled = OSAllocatedUnfairLock(initialState: false)
            let isCancelled: @Sendable () -> Bool = { cancelled.withLock { $0 } }
            var outcome: (result: RefreshResult, source: String)??
            let resolvedReader: LibraryCatalogReader?
            if let catalogReader {
                resolvedReader = catalogReader
            } else {
                resolvedReader = await library?.catalogReaderCaughtUp()
            }
            if !Task.isCancelled, let resolvedReader {
                let history = await PlayHistoryStore.shared.musicEntriesOffTheMain()
                do {
                    if needsCatalogVisibilityVerify, !existingPickAlbumIDs.isEmpty {
                        let allStillVisible = try await resolvedReader.read(qos: .utility) { catalog in
                            try existingPickAlbumIDs.allSatisfy { try catalog.visibleAlbum(id: $0) != nil }
                        }
                        if allStillVisible {
                            guard let self else { return }
                            self.refreshTask = nil
                            if !Task.isCancelled, !self.startupStabilizationDeferred, self.refreshPauses.isEmpty {
                                self.picksVisibleAlbumsRevision = albumsRevision
                            }
                            if self.refreshPending, let library = self.library {
                                self.refreshPending = false
                                self.refresh(library: library)
                            }
                            return
                        }
                    }
                    let unknown = String(localized: "unknown_artist")
                    let diskCached: (index: AlbumCandidateIndex, builtAt: Date)? = if reusableIndex == nil {
                        try? await resolvedReader.read(qos: .utility) { catalog in
                            let rev = try catalog.revision()
                            return SavedAlbumCandidateIndex.load(
                                from: cacheURL,
                                catalogRevision: rev,
                                disabledSourceIDs: disabledSourceIDs,
                                libraryGeneration: generation
                            )
                        }
                    } else {
                        nil
                    }
                    let preloadedIndex = reusableIndex ?? diskCached?.index
                    let indexSource = reusableIndex != nil ? "reused" : (diskCached != nil ? "cached" : "rebuilt")
                    // 候选表在手（内存或有效磁盘缓存）时只重排,不占整库通道、不扫全库歌曲。
                    let ticket = preloadedIndex == nil
                        ? await LibraryPasses.gate.admit(self?.recommendations == nil ? .awaited : .refreshing, as: "albums.recommend") : nil
                    defer { if Task.isCancelled, parkedIndex.holdsWalk { ticket?.pause() } else { ticket?.finish() } }
                    // 间隔从真的开始走算起:排队比间隔还久时,不能刚建好又当成过期、接着再走一遍。
                    let walkedAt = now.addingTimeInterval(ProcessInfo.processInfo.systemUptime - startedAt)
                    let fromCatalog = try await withTaskCancellationHandler {
                        try await resolvedReader.read(qos: .utility) { catalog -> RefreshResult? in
                            let job = HeavyJobLedger.begin("albums.recommend")
                            defer { HeavyJobLedger.end(job) }
                            // 最久的一段先走:停在它半路时留着走到哪儿,停在后面几步时它已经走完。
                            let index: AlbumCandidateIndex
                            var builtAt = diskCached?.builtAt ?? walkedAt
                            if let preloadedIndex {
                                index = preloadedIndex
                            } else {
                                let startRevision = try? catalog.revision()
                                guard let walked = try parkedIndex.run(disabledSourceIDs, in: catalog, shouldStop: isCancelled, start: {
                                    (walkedAt, AlbumCandidateIndex.walk(scope: .visibleMusic, libraryGeneration: generation))
                                }) else { return nil }
                                index = walked.output
                                builtAt = walked.start
                                if let startRevision, (try? catalog.revision()) == startRevision {
                                    SavedAlbumCandidateIndex.save(
                                        index: index,
                                        catalogRevision: startRevision,
                                        disabledSourceIDs: disabledSourceIDs,
                                        builtAt: builtAt,
                                        to: cacheURL
                                    )
                                }
                            }
                            let likedAlbumIDs = try Self.resolveLikedAlbumIDs(
                                likedAlbums: likedAlbums,
                                candidates: index.candidates,
                                unknownArtistName: unknown,
                                in: catalog,
                                isCancelled: isCancelled
                            )
                            guard !isCancelled(), let likedAlbumIDs else { return nil }
                            let albumIDs = try LibraryCatalogReader.songsByID(
                                Array(Set(history.map(\.songID))), scope: .visible, in: catalog
                            ).mapValues(\.albumID)
                            let (set, forYou, ranked) = Self.rank(
                                index: index, history: history, albumID: { albumIDs[$0] ?? nil },
                                likedAlbumIDs: likedAlbumIDs, likedArtistKeys: likedArtistKeys, inputs: ranking
                            )
                            guard !isCancelled() else { return nil }
                            return (index, builtAt, set, forYou, try Self.trackOrder(for: ranked, in: catalog))
                        }
                    } onCancel: {
                        cancelled.withLock { $0 = true }
                    }
                    outcome = fromCatalog.map { ($0, indexSource) }
                } catch {
                    plog("🎯 Album picks catalog read failed (\(error))")
                }
            }
            let computed = outcome ?? nil
            #if os(iOS) || os(macOS)
            await UserScrollActivityMonitor.shared.waitUntilSettled(maximumHold: 3)
            #endif
            guard let self else { return }
            self.refreshTask = nil
            let result = Task.isCancelled || self.startupStabilizationDeferred || !self.refreshPauses.isEmpty ? nil : computed
            if let result {
                let (index, builtAt, set, forYou, order) = result.result
                parkedIndex.finishedWalkWasUsed()
                // 算的这一会儿索引被放掉过(退到后台了): 推荐照常换上, 索引不再留着。
                if reusableIndex == nil, self.indexReleaseCount == releaseCountAtStart {
                    self.index = index
                    self.indexBuiltAt = builtAt
                    self.releasedIndexIdentity = nil
                }
                if self.forYouAlbums != forYou {
                    self.forYouAlbums = forYou
                }
                self.picksVisibleAlbumsRevision = library?.visibleAlbumsRevision ?? albumsRevision
                self.apply(set, trackOrder: order)
                plog(String(
                    format: "🎯 album pick %@ picks=%d candidates=%d index=%@ %.0fms",
                    set.moment.seedKey,
                    set.picks.count,
                    index.candidates.count,
                    result.source,
                    (ProcessInfo.processInfo.systemUptime - startedAt) * 1000
                ))
            }
            if self.refreshPending, let library = self.library {
                self.refreshPending = false
                self.refresh(library: library)
            }
        }
    }

    /// 退到后台 / 内存告警时调用(`MusicLibrary.releaseRebuildableCaches()`)。整库一遍算出来的
    /// 候选索引能随时重建; 已经选好的推荐和曲目顺序很小, 照留, 首页卡片不变。
    func releaseCandidateIndex() {
        indexReleaseCount &+= 1
        guard let index else { return }
        releasedIndexIdentity = (libraryGeneration: index.libraryGeneration, isEmpty: index.candidates.isEmpty)
        self.index = nil
    }

    private func apply(_ set: AlbumRecommendationSet, trackOrder: [String: [String]]) {
        let stored = defaults.dictionary(forKey: Self.selectionKey)
        let nextIndex: Int
        if stored?["moment"] as? String == set.moment.seedKey,
           let index = stored?["index"] as? Int, set.picks.indices.contains(index) {
            nextIndex = index
        } else {
            nextIndex = 0
        }
        guard recommendations != set || self.trackOrder != trackOrder || selectedIndex != nextIndex else { return }
        if recommendations != set { recommendations = set }
        if self.trackOrder != trackOrder { self.trackOrder = trackOrder }
        if selectedIndex != nextIndex { selectedIndex = nextIndex }
        revision &+= 1
    }

    /// Re-pick when the moment ends, even if nobody touched the library.
    private func scheduleMomentChange(at date: Date) {
        momentTimer?.cancel()
        let delay = max(1, date.timeIntervalSinceNow + 1)
        momentTimer = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self, let library = self.library else { return }
            self.refresh(library: library)
        }
    }

    /// 停用着的音乐源相同才接着走;`Start` 是开始走的时刻,停几次都不变。
    private typealias IndexPass = ResumableLibraryPass<Set<String>, Date, LibraryCatalogWalk<AlbumCandidateIndex>>
    private typealias RefreshResult = (AlbumCandidateIndex, Date, AlbumRecommendationSet, [AlbumRecommendation], [String: [String]])

    /// 一轮排名要的、在主线程上取好的输入。
    private struct RankingInputs: Sendable {
        let moment: ListeningMoment
        let now: Date
        let dismissedAlbumIDs: Set<String>
        let pickCount: Int
    }

    nonisolated private static func candidateIndexCacheURL() -> URL {
        FileManager.default.primuseDirectoryURL(for: .cachesDirectory)
            .appendingPathComponent("Primuse", isDirectory: true)
            .appendingPathComponent("album-candidate-index-v1.plist")
    }

    /// 直接利用内存中的候选专辑（必要时辅以 `titleKey` 索引点查少量未命中收藏标题）解析收藏专辑 ID，
    /// 避免在几十万首曲库上全量分批调用 `catalog.albums(visibleCounts: true)` 触发数万次 `albumSourceStat` 聚合子查询。
    nonisolated private static func resolveLikedAlbumIDs(
        likedAlbums: [LibraryFavorite],
        candidates: [AlbumCandidate],
        unknownArtistName: String,
        in catalog: LibraryCatalog,
        isCancelled: () -> Bool
    ) throws -> Set<String>? {
        guard !likedAlbums.isEmpty else { return [] }
        let wantedFavoriteIDs = Set(likedAlbums.map(\.id))
        var matchedFavoriteIDs = Set<String>()
        var likedAlbumIDs = Set<String>()
        for (offset, candidate) in candidates.enumerated() {
            if offset.isMultiple(of: 1_024), isCancelled() { return nil }
            let key = LibraryFavoriteKey.id(
                kind: .album,
                albumTitle: candidate.title,
                artistName: candidate.artistName,
                unknownArtistName: unknownArtistName
            )
            if wantedFavoriteIDs.contains(key) {
                likedAlbumIDs.insert(candidate.albumID)
                matchedFavoriteIDs.insert(key)
            }
        }
        let unmatched = likedAlbums.filter { !matchedFavoriteIDs.contains($0.id) }
        if !unmatched.isEmpty, unmatched.count <= 64 {
            let candidateAlbumIDs = Set(candidates.map(\.albumID))
            var queriedTitles = Set<String>()
            for favorite in unmatched {
                if isCancelled() { return nil }
                let foldedTitle = LibraryFavoriteKey.foldedAlbum(favorite.albumTitle)
                guard !foldedTitle.isEmpty, queriedTitles.insert(foldedTitle).inserted else { continue }
                for album in try catalog.visibleAlbumCandidates(titled: favorite.albumTitle)
                where candidateAlbumIDs.contains(album.id) {
                    let key = LibraryFavoriteKey.id(
                        kind: .album,
                        albumTitle: album.title,
                        artistName: album.artistName ?? "",
                        unknownArtistName: unknownArtistName
                    )
                    if wantedFavoriteIDs.contains(key) {
                        likedAlbumIDs.insert(album.id)
                    }
                }
            }
        }
        return likedAlbumIDs
    }

    /// One ranked list: its head is exactly `recommend`'s picks, the rest
    /// feeds the album cards in "For You". `albumID` maps a played song to its album.
    nonisolated private static func rank(
        index: AlbumCandidateIndex,
        history: [PlayHistoryStore.Entry],
        albumID: (String) -> String?,
        likedAlbumIDs: Set<String>,
        likedArtistKeys: Set<String>,
        inputs: RankingInputs
    ) -> (AlbumRecommendationSet, [AlbumRecommendation], [AlbumRecommendation]) {
        let events = history.map { entry in
            AlbumListeningEvent(
                songID: entry.songID,
                albumID: albumID(entry.songID),
                artistName: entry.artistName,
                playedAt: entry.playedAt
            )
        }
        let ranked = AlbumRecommender.rankedCandidates(
            index: index,
            context: AlbumRecommendationContext(
                moment: inputs.moment,
                now: inputs.now,
                events: events,
                likedAlbumIDs: likedAlbumIDs,
                likedArtistKeys: likedArtistKeys,
                dismissedAlbumIDs: inputs.dismissedAlbumIDs
            ),
            limit: inputs.pickCount + Self.forYouAlbumCount
        )
        let set = AlbumRecommendationSet(moment: inputs.moment, picks: Array(ranked.prefix(inputs.pickCount)))
        return (set, Array(ranked.dropFirst(inputs.pickCount)), ranked)
    }

    /// `trackOrder(for:in:)` on the catalog: each picked album's songs (the
    /// same album membership as `songs(forAlbum:)`), kept to playable music in
    /// the visible library, in disc/track order. An "album" bigger than the
    /// materialization cap is left out; `songsInTrackOrder` looks it up when played.
    nonisolated private static func trackOrder(
        for picks: [AlbumRecommendation],
        in catalog: LibraryCatalog
    ) throws -> [String: [String]] {
        try catalog.playableAlbumTrackOrder(albumIDs: Set(picks.map(\.albumID)))
    }

    /// Album songs in disc/track order, for the few albums picked.
    nonisolated private static func trackOrder(
        for picks: [AlbumRecommendation],
        in songs: [Song],
        isCancelled: () -> Bool
    ) -> [String: [String]] {
        let wanted = Set(picks.map(\.albumID))
        guard !wanted.isEmpty else { return [:] }
        var grouped: [String: [Song]] = [:]
        for (position, song) in songs.enumerated() {
            if position.isMultiple(of: 512), isCancelled() { return [:] }
            guard let albumID = song.albumID, wanted.contains(albumID), song.isPlayable else { continue }
            grouped[albumID, default: []].append(song)
        }
        return grouped.mapValues { AlbumTrackOrder.sorted($0).map(\.id) }
    }

    /// The home editor's album count. A bigger batch needs a bigger pool
    /// behind it, so the moment is ranked again on the next refresh.
    func setVisibleCount(_ count: Int) {
        let range = AlbumPickBatchPolicy.visibleCountRange
        let count = min(max(count, range.lowerBound), range.upperBound)
        guard count != visibleCount else { return }
        let poolChanges = AlbumPickBatchPolicy.poolSize(visibleCount: count)
            != AlbumPickBatchPolicy.poolSize(visibleCount: visibleCount)
        visibleCount = count
        if poolChanges { forcePicksOnNextRefresh = true }
    }

    // MARK: Actions

    /// "Another one": the next alternate for this moment, round and round.
    func showAnother() {
        step(by: 1)
    }

    /// "Another set": the whole batch on show moves on to the next one.
    func showAnotherBatch() {
        step(by: visibleCount)
    }

    private func step(by count: Int) {
        let picks = picks
        guard picks.count > count, let moment else { return }
        selectedIndex = AlbumPickBatchPolicy.nextStart(after: selectedIndex, count: count, total: picks.count)
        defaults.set(["moment": moment.seedKey, "index": selectedIndex], forKey: Self.selectionKey)
    }

    /// "Don't recommend this album": never again on this device.
    func dismiss(albumID: String) {
        var dismissed = Array(dismissedAlbumIDsInOrder.filter { $0 != albumID })
        dismissed.append(albumID)
        if dismissed.count > Self.dismissedLimit { dismissed.removeFirst(dismissed.count - Self.dismissedLimit) }
        defaults.set(dismissed, forKey: Self.dismissedKey)
        if let set = recommendations {
            let remaining = set.picks.filter { $0.albumID != albumID }
            recommendations = AlbumRecommendationSet(moment: set.moment, picks: remaining)
            selectedIndex = remaining.isEmpty ? 0 : min(selectedIndex, remaining.count - 1)
            revision &+= 1
        }
        forYouAlbums.removeAll { $0.albumID == albumID }
        forcePicksOnNextRefresh = true
        if let library { refresh(library: library) }
    }

    var dismissedAlbumIDs: Set<String> { Set(dismissedAlbumIDsInOrder) }

    /// Album cards for the head of "For You": the albums ranked after the
    /// moment's picks. A small library that runs out there borrows the
    /// moment's alternates — never the ones the album section is showing now.
    func forYouAlbumCandidates(excludingCurrentPick: Bool) -> [AlbumRecommendation] {
        guard forYouAlbums.isEmpty else { return forYouAlbums }
        let shown = excludingCurrentPick ? Set(visiblePicks.map(\.albumID)) : []
        return picks.filter { !shown.contains($0.albumID) }
    }

    private var dismissedAlbumIDsInOrder: [String] {
        defaults.stringArray(forKey: Self.dismissedKey) ?? []
    }

    /// The album's songs in disc and track order, ready to play. Resolved
    /// with the picks; another album falls back to the library's own lookup.
    func songsInTrackOrder(albumID: String, library: MusicLibrary) -> [Song] {
        if let ids = trackOrder[albumID] {
            let songs = ids.compactMap { library.unobservedVisibleSong(id: $0) }
            if !songs.isEmpty { return songs }
        }
        return library.albumSongs(albumID).filteredPlayable()
    }
}

// MARK: - Copy

extension ListeningGenreFamily {
    /// Localization key of the family's name, e.g. `album_pick_genre_jazz`.
    var nameKey: String { "album_pick_genre_" + rawValue }
}

extension AlbumRecommendationReason {
    /// One line of copy under the album.
    var text: String {
        switch self {
        case .holiday:
            return String(localized: "album_pick_reason_holiday")
        case .likedAlbum:
            return String(localized: "album_pick_reason_liked_album")
        case .artistPlayedThisWeek(let artist, let count):
            return String(format: String(localized: "album_pick_reason_artist_week %@ %lld"), artist, count)
        case .recentVibe(let family):
            return String(
                format: String(localized: "album_pick_reason_recent_vibe %@"),
                String(localized: String.LocalizationValue(family.nameKey))
            )
        case .likedArtist(let artist):
            return String(format: String(localized: "album_pick_reason_liked_artist %@"), artist)
        case .addedNotHeard(let weeks):
            guard weeks > 0 else { return String(localized: "album_pick_reason_added_recently") }
            return String(format: String(localized: "album_pick_reason_added_weeks %lld"), weeks)
        case .artistPlayedRecently(let artist, let count):
            return String(format: String(localized: "album_pick_reason_artist_recent %@ %lld"), artist, count)
        case .notHeardInAWhile:
            return String(localized: "album_pick_reason_not_heard")
        case .fitsMoment(let situation):
            return String(localized: String.LocalizationValue("album_pick_reason_fits_" + situation.rawValue))
        case .libraryPick:
            return String(localized: "album_pick_reason_library")
        }
    }
}

extension ListeningMoment {
    /// The section title: "Tonight", "On your commute", "Weekend afternoon"…
    var title: String { String(localized: String.LocalizationValue(titleKey)) }
}

extension AlbumRecommendation {
    /// 交给智能服务重排的整张专辑候选;流派取曲库里这张专辑自己的。
    func intelligenceCandidate(genre: String?) -> AIRecommendationAlbumCandidate {
        let duration = totalDuration.isFinite ? max(0, totalDuration) : 0
        return AIRecommendationAlbumCandidate(
            albumKey: albumID,
            title: title,
            artist: artistName,
            genre: genre,
            year: year,
            trackCount: trackCount,
            durationSeconds: Int(min(duration, 360_000).rounded())
        )
    }

    /// "2001 · 12 songs · 48 min"
    var detailLine: String {
        var parts: [String] = []
        if let year, year > 0 { parts.append(String(year)) }
        parts.append(String(format: String(localized: "album_pick_tracks %lld"), trackCount))
        let minutes = Int((totalDuration / 60).rounded())
        if minutes > 0 { parts.append(String(format: String(localized: "album_pick_minutes %lld"), minutes)) }
        return parts.joined(separator: " · ")
    }
}

// MARK: - Library watcher

/// 曲库「音乐」那份数组每换一次就回调一次:扫描入库、回填读到标签、有声与音乐重新分类之后。
///
/// 只盯 `searchRevision` 不够:回填写回的那一刻搜索版本先变,整理好的可见集合稍后才换上,
/// 之后不会再有搜索版本的变化,按整库算的派生结果(意图点亮、情景推荐专辑)就停在旧标签上。
@MainActor
final class LibraryMusicSongsWatcher {
    private weak var library: MusicLibrary?
    private var onChange: (@MainActor () -> Void)?

    init() {}

    /// 换了曲库才重新挂;同一个曲库重复调用什么都不做。
    func watch(_ library: MusicLibrary, onChange: @escaping @MainActor () -> Void) {
        guard self.library !== library else { return }
        self.library = library
        self.onChange = onChange
        arm()
    }

    private func arm() {
        guard let library else { return }
        withObservationTracking {
            _ = library.musicSongsRevision
            _ = library.catalogHost?.revisions.songs
            _ = library.isUsable
        } onChange: { [weak self] in
            // 在值换上之前回调:下一拍再读,拿到的才是新数组。
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.arm()
                self.onChange?()
            }
        }
    }
}
