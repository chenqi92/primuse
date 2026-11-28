import Foundation
import PrimuseKit

/// 相似歌曲、歌曲电台、每日推荐的「回答」(R1)。装着歌曲模型时与原来相同(内存里那条路,同一个函数);不在内存里
/// (放掉了,或这次启动没装)时在曲库目录建的特征表上算(`MusicDiscoveryCatalogTable`),不占用、不装模型,答案与
/// 装着模型时对同一份曲库算的逐首相同、先后相同。
///
/// 目录此刻答不了(读不了、路上的写等不到确认、建表途中被放掉)时按 `fallback`,每个调用方只走其中一条:
/// - `.hold(reason)`:占用歌曲模型、等它装回来再照内存算 —— 用户点的操作(开电台、打开「相似歌曲」);
/// - `.unanswered`:不占用,nil —— 被动的界面、提示、Siri:留着手上的那一组,或这一轮不给。
/// nil 一律是「答不了」,不是「没有」:调用方不能把它当成空列表显示或记下。
extension MusicDiscoveryEngine {
    enum ReleasedFallback {
        case hold(MusicLibrary.SongModelHoldReason)
        case unanswered
    }

    /// 同 `similarSongs(to:in:history:limit:)`。
    @MainActor
    static func similarSongsAnswer(
        to seed: Song,
        in library: MusicLibrary,
        history: PlayHistoryStore = .shared,
        limit: Int = 24,
        fallback: ReleasedFallback
    ) async -> [MusicDiscoveryResult]? {
        if library.isReady { return similarSongs(to: seed, in: library, history: history, limit: limit) }
        let recentIDs = Set(history.entries(in: .month).map(\.songID))
        let excluded = library.dislikedSongIDs
        if let catalog = await library.continuationCatalogOutsideTheModel(),
           let answer = await MusicDiscoveryCatalogTable.compute(catalog, { pass in
               try pass.similarSongs(to: seed, recentIDs: recentIDs, excluding: excluded, limit: limit)
           }) {
            return answer
        }
        return await whenLoaded(library, fallback) { similarSongs(to: seed, in: library, history: history, limit: limit) }
    }

    /// 同 `songRadio(from:in:history:limit:now:)`(种子在第一首;相似的不够时用每日推荐补)。
    @MainActor
    static func songRadioAnswer(
        from seed: Song,
        in library: MusicLibrary,
        history: PlayHistoryStore = .shared,
        limit: Int = 48,
        now: Date = Date(),
        fallback: ReleasedFallback
    ) async -> [MusicDiscoveryResult]? {
        guard seed.isPlayable else { return [] }
        if library.isReady { return songRadio(from: seed, in: library, history: history, limit: limit, now: now) }
        let recentMonthIDs = Set(history.entries(in: .month, now: now).map(\.songID))
        let excluded = library.dislikedSongIDs
        let snapshot = catalogRecommendationSnapshot(in: library, history: history, now: now)
        if let catalog = await library.continuationCatalogOutsideTheModel(),
           let answer = await MusicDiscoveryCatalogTable.compute(catalog, { pass in
               try pass.songRadio(from: seed, snapshot: snapshot, recentMonthIDs: recentMonthIDs, excluding: excluded, limit: limit)
           }) {
            return answer
        }
        return await whenLoaded(library, fallback) {
            songRadio(from: seed, in: library, history: history, limit: limit, now: now)
        }
    }

    /// Siri 用:不占用模型,至多等 `timeout`(语音请求的预算),过了当答不了 —— 别等用户以为没成功之后才突然开播。
    /// 特征表在后台照样建完,下一次就快。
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

    /// 歌曲模型不在内存里时的每日推荐(与 `dailyRecommendations(from: recommendationSnapshot(in:).makeInput())`
    /// 相同)。模型在内存里、目录答不了时 nil:调用方在内存里那条路照旧算,或留着手上的。
    @MainActor
    static func catalogDailyRecommendations(
        in library: MusicLibrary, history: PlayHistoryStore = .shared, limit: Int = 12, now: Date = Date()
    ) async -> [MusicDiscoveryResult]? {
        guard !library.isReady else { return nil }
        let snapshot = catalogRecommendationSnapshot(in: library, history: history, now: now)
        guard let catalog = await library.continuationCatalogOutsideTheModel() else { return nil }
        return await MusicDiscoveryCatalogTable.compute(catalog) { pass in
            try pass.dailyRecommendations(from: snapshot, limit: limit, isCancelled: { Task.isCancelled })
        }
    }

    /// 首页主卡推荐(`HomeHeroRecommendationModel`)在歌曲模型不在内存里时的候选:同样的每日推荐排名(`rankedLimit` 首),
    /// 再按主题从整份音乐里补(`HomeHeroRecommendationPolicy.songCandidates`,曲库那一份是目录建的特征表)。
    /// 模型在内存里、目录答不了时 nil。
    @MainActor
    static func catalogHeroSongCandidates(
        in library: MusicLibrary, rankedLimit: Int, theme: HomeHeroRecommendationTheme, minimumCount: Int,
        day: Int, round: Int, previous: Set<String>, history: PlayHistoryStore = .shared, now: Date = Date()
    ) async -> [Song]? {
        guard !library.isReady else { return nil }
        let snapshot = catalogRecommendationSnapshot(in: library, history: history, now: now)
        guard let catalog = await library.continuationCatalogOutsideTheModel() else { return nil }
        return await MusicDiscoveryCatalogTable.compute(catalog) { pass in
            let ranked = try pass.dailyRecommendations(from: snapshot, limit: rankedLimit, isCancelled: { Task.isCancelled })
            return try pass.heroSongCandidates(
                ranked: ranked.map(\.song), excludedSongIDs: snapshot.excludedSongIDs, theme: theme,
                minimumCount: minimumCount, day: day, round: round, previous: previous, isCancelled: { Task.isCancelled }
            )
        }
    }

    /// 歌曲模型不在内存里时每日推荐跟着变的那个数:目录读得了时每次改动都变(`revisions.songs`),读不了时 0。
    /// 首页主卡推荐拿它当刷新的键(装着模型时用音乐列表的条数与修订号,与原来相同)。
    @MainActor
    static func catalogForYouRevision(_ library: MusicLibrary) -> UInt64 {
        guard let revisions = library.catalogHost?.revisions, revisions.isReadable else { return 0 }
        return revisions.songs
    }

    /// 目录答不了之后:模型这时已经在内存里就照内存算;`.hold` 时占用、等它装回来(至多 `SongModelArrayRead.defaultTimeout`)。
    @MainActor
    private static func whenLoaded<T>(
        _ library: MusicLibrary, _ fallback: ReleasedFallback, _ body: @MainActor () -> T
    ) async -> T? {
        if library.isReady { return body() }
        guard case .hold(let reason) = fallback,
              let hold = await SongModelArrayRead.hold(library, reason: reason) else { return nil }
        defer { hold.end() }
        plog("🧭 discovery: the catalog could not answer; answered from the song model under a \(reason.rawValue) hold")
        return body()
    }
}
