import Foundation
import Observation
import PrimuseKit

/// 统计页「全部」的呈现条件：和统计页本来的快照用同一组（范围、年份、日历、艺人名规则），不含数据版本。
struct MergedListeningStatsKey: Equatable, Sendable {
    let range: PlayHistoryStore.Range
    let displayYear: Int?
    let day: Date
    let localeIdentifier: String
    let timeZoneIdentifier: String
    let artistNameConfiguration: ArtistNameConfiguration
    let rankLimit: Int

    init(range: PlayHistoryStore.Range, displayYear: Int?, calendar: Calendar,
         artistNameConfiguration: ArtistNameConfiguration, rankLimit: Int) {
        self.range = range
        self.displayYear = displayYear
        day = calendar.startOfDay(for: Date())
        localeIdentifier = calendar.locale?.identifier ?? Locale.current.identifier
        timeZoneIdentifier = calendar.timeZone.identifier
        self.artistNameConfiguration = artistNameConfiguration
        self.rankLimit = rankLimit
    }
}

/// 缓存统计页当前选择的范围与服务器快照。
@MainActor
@Observable
final class MergedListeningStatsModel {
    private(set) var snapshot: ListeningStatsChartsView.StatsSnapshot?
    private(set) var snapshotKey: MergedListeningStatsKey?
    private(set) var notes = MergedListeningNotes()
    private(set) var readFailed = false

    @ObservationIgnored fileprivate var computedFor: Request?

    init() {}
}

extension MergedListeningStatsModel {
    fileprivate struct Request: Equatable {
        let key: MergedListeningStatsKey
        let history: PlayHistoryStore.SnapshotRevision
        let serverIdentity: [String]
        let membership: Int
    }

    /// 呈现条件和已经算好的合并结果对得上时才给结果；条件变了（换了范围等）先用本机的，不拿别的范围的结果顶。
    func visibleSnapshot(for key: MergedListeningStatsKey) -> ListeningStatsChartsView.StatsSnapshot? {
        snapshotKey == key ? snapshot : nil
    }

    /// 清空失败标记与去重请求记录，供用户手动点击「重试」时重新读取曲库与统计快照。
    func prepareRetry() {
        readFailed = false
        computedFor = nil
    }

    #if DEBUG
    func setReadFailedForTesting(_ failed: Bool) {
        readFailed = failed
        if failed { computedFor = nil }
    }
    #endif

    /// 更新来源状态，必要时重算合并结果。取消后不留半截结果。
    func update(
        key: MergedListeningStatsKey,
        calendar: Calendar,
        sources: [MusicSource],
        stats: ServerListeningStatsService?,
        library: MusicLibrary
    ) async {
        let gathered = await MergedListeningServers.gather(sources: sources, stats: stats, surface: .statisticsPage)
        guard !Task.isCancelled else { return }
        var updatedNotes = notes
        updatedNotes.statuses = gathered.statuses
        if updatedNotes != notes { notes = updatedNotes }

        let store = PlayHistoryStore.shared
        let request = Request(key: key, history: store.snapshotRevision, serverIdentity: gathered.identity,
                              membership: MergedListeningServers.membershipRevision(of: library))
        guard computedFor != request || readFailed else { return }

        do {
            let input = try await store.statisticsInput(
                range: key.range, calendar: calendar, now: Date(), displayYear: key.displayYear,
                library: library, gathered: gathered, configuration: key.artistNameConfiguration, limit: key.rankLimit
            )
            guard !Task.isCancelled, store.snapshotRevision == request.history else { return }
            readFailed = false
            snapshot = input.snapshot
            snapshotKey = key
            notes = input.notes
            computedFor = request
        } catch is CancellationError {
        } catch {
            guard !Task.isCancelled else { return }
            plog("Listening charts: \(error.localizedDescription)")
            readFailed = true
            computedFor = nil
        }
    }

    /// 合并加统计的全部计算，纯函数，可在任意线程跑，循环里查取消。
    nonisolated static func compute(
        entries: [PlayHistoryStore.Entry],
        classification: PlayHistoryStore.Classification,
        servers: [MergedListeningServerInput],
        key: MergedListeningStatsKey,
        calendar: Calendar,
        now: Date
    ) throws -> (ListeningStatsChartsView.StatsSnapshot, MergedListeningAssembly) {
        let localMusic = PlayHistoryStore.musicEntries(entries, classification: classification)
        try Task.checkCancellation()
        let assembly = try MergedListeningAssembler.assemble(
            localMusic: localMusic,
            servers: servers,
            windowStart: ListeningStatsChartsView.mergedWindowStart(
                range: key.range, displayYear: key.displayYear, now: now, calendar: calendar
            ),
            unknownDurationFrom: key.range.statisticsStartDate(now: now, calendar: calendar)
        )
        try Task.checkCancellation()
        let snapshot = ListeningStatsChartsView.makeStatsSnapshot(
            entries: entries,
            classification: classification,
            range: key.range,
            displayYear: key.displayYear,
            now: now,
            calendar: calendar,
            rankLimit: key.rankLimit,
            artistNameConfiguration: key.artistNameConfiguration,
            mergedPlays: assembly
        )
        try Task.checkCancellation()
        return (snapshot, assembly)
    }
}
