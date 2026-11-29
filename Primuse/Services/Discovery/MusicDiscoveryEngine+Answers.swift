import Foundation
import PrimuseKit

/// 相似歌曲、歌曲电台、每日推荐的目录端回答:统一在曲库目录建的特征表上计算(`MusicDiscoveryCatalogTable`)。
extension MusicDiscoveryEngine {
    enum FallbackReason: String, Sendable {
        case userAction
        case carPlay
        case siri
        case playback
        case legacyPage
    }

    enum ReleasedFallback: Sendable {
        case hold(FallbackReason = .userAction)
        case unanswered
    }

    @MainActor
    static func settledDiscoveryCatalog(_ library: MusicLibrary) async -> LibraryCatalog? {
        if let catalog = await library.continuationCatalogOutsideTheModel() { return catalog }
        guard let host = library.catalogHost else { return nil }
        let writes = host.pendingWrites
        if writes.pendingCount > 0 || !writes.answersLikeMemory {
            guard await writes.waitUntilAcknowledged(through: writes.lastSequence, timeout: .seconds(2)) else { return nil }
        }
        return library.authoritativeCatalogLookup?.catalog ?? library.lookupOutsideTheModel?.catalog
    }

    /// 同 `similarSongs(to:in:history:limit:)`。
    @MainActor
    static func similarSongsAnswer(
        to seed: Song,
        in library: MusicLibrary,
        history: PlayHistoryStore = .shared,
        limit: Int = 24,
        fallback: ReleasedFallback,
        freshness: MusicDiscoveryCatalogTable.Freshness = .current
    ) async -> [MusicDiscoveryResult]? {
        _ = fallback
        let recentIDs = Set(history.entries(in: .month).map(\.songID))
        let excluded = library.dislikedSongIDs
        guard let catalog = await settledDiscoveryCatalog(library) else { return nil }
        return await MusicDiscoveryCatalogTable.compute(catalog, freshness: freshness) { pass in
            try pass.similarSongs(to: seed, recentIDs: recentIDs, excluding: excluded, limit: limit)
        }
    }

    /// 同 `songRadio(from:in:history:limit:now:)`(种子在第一首;相似的不够时用每日推荐补)。
    @MainActor
    static func songRadioAnswer(
        from seed: Song,
        in library: MusicLibrary,
        history: PlayHistoryStore = .shared,
        limit: Int = 48,
        now: Date = Date(),
        fallback: ReleasedFallback,
        freshness: MusicDiscoveryCatalogTable.Freshness = .current
    ) async -> [MusicDiscoveryResult]? {
        _ = fallback
        guard seed.isPlayable else { return [] }
        let recentMonthIDs = Set(history.entries(in: .month, now: now).map(\.songID))
        let excluded = library.dislikedSongIDs
        let snapshot = catalogRecommendationSnapshot(in: library, history: history, now: now)
        guard let catalog = await settledDiscoveryCatalog(library) else { return nil }
        return await MusicDiscoveryCatalogTable.compute(catalog, freshness: freshness) { pass in
            try pass.songRadio(from: seed, snapshot: snapshot, recentMonthIDs: recentMonthIDs, excluding: excluded, limit: limit)
        }
    }

    /// Siri 用:至多等 `timeout`(语音请求的预算),过了当答不了。特征表在后台照样建完,下一次就快。
    @MainActor
    static func songRadioAnswer(
        from seed: Song, in library: MusicLibrary, limit: Int, within timeout: Duration
    ) async -> [MusicDiscoveryResult]? {
        let work = Task { @MainActor in
            await songRadioAnswer(from: seed, in: library, limit: limit, fallback: .unanswered)
        }
        let timer = Task {
            try? await Task.sleep(for: timeout)
            work.cancel()
        }
        defer { timer.cancel() }
        return await work.value
    }

    /// 每日推荐:在曲库目录建的特征表上算。
    @MainActor
    static func catalogDailyRecommendations(
        in library: MusicLibrary, history: PlayHistoryStore = .shared, limit: Int = 12, now: Date = Date(),
        freshness: MusicDiscoveryCatalogTable.Freshness = .settled
    ) async -> [MusicDiscoveryResult]? {
        let snapshot = catalogRecommendationSnapshot(in: library, history: history, now: now)
        guard let catalog = await settledDiscoveryCatalog(library) else { return nil }
        return await MusicDiscoveryCatalogTable.compute(catalog, freshness: freshness) { pass in
            try pass.dailyRecommendations(from: snapshot, limit: limit, isCancelled: { Task.isCancelled })
        }
    }

    /// 首页主卡推荐(`HomeHeroRecommendationModel`)的候选:在曲库目录建的特征表上算。
    @MainActor
    static func catalogHeroSongCandidates(
        in library: MusicLibrary, rankedLimit: Int, theme: HomeHeroRecommendationTheme, minimumCount: Int,
        day: Int, round: Int, previous: Set<String>, history: PlayHistoryStore = .shared, now: Date = Date(),
        freshness: MusicDiscoveryCatalogTable.Freshness = .settled
    ) async -> [Song]? {
        let snapshot = catalogRecommendationSnapshot(in: library, history: history, now: now)
        guard let catalog = await settledDiscoveryCatalog(library) else { return nil }
        return await MusicDiscoveryCatalogTable.compute(catalog, freshness: freshness) { pass in
            let ranked = try pass.dailyRecommendations(from: snapshot, limit: rankedLimit, isCancelled: { Task.isCancelled })
            return try pass.heroSongCandidates(
                ranked: ranked.map(\.song), excludedSongIDs: snapshot.excludedSongIDs, theme: theme,
                minimumCount: minimumCount, day: day, round: round, previous: previous, isCancelled: { Task.isCancelled }
            )
        }
    }

    /// 续播在曲库目录建的特征表上走打分、榜与合并(`continuationSongIDs(seeds:index:…)`).
    static func continuationSongIDsAnswer(
        seeds: [Song], catalog: LibraryCatalog, recentIDs: Set<String>, excluding excluded: Set<String>, limit: Int
    ) async -> [String]? {
        await MusicDiscoveryCatalogTable.compute(catalog) { pass in
            continuationSongIDs(
                seeds: seeds, index: pass.table, recentIDs: recentIDs, excluding: excluded, limit: limit,
                isCancelled: { Task.isCancelled }
            )
        }
    }

    /// 每日推荐跟着变的曲库目录修订号。
    @MainActor
    static func catalogForYouRevision(_ library: MusicLibrary) -> UInt64 {
        guard let revisions = library.catalogHost?.revisions, revisions.isReadable else { return 0 }
        return revisions.songs
    }
}
