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

/// 统计页「全部」的合并结果。本机历史马上有（页面先用它画出来），服务端的快照到一份并进一份，
/// 全程不等网络；结果按（本机历史版本、每个服务端快照的身份、呈现条件）缓存，条件变了、或者来了更新的请求，
/// 旧的计算被取消。合并和统计都在主线程外做。
@MainActor
@Observable
final class MergedListeningStatsModel {
    private(set) var snapshot: ListeningStatsChartsView.StatsSnapshot?
    private(set) var snapshotKey: MergedListeningStatsKey?
    private(set) var notes = MergedListeningNotes()

    @ObservationIgnored fileprivate var computedFor: Request?

    init() {}
}

extension MergedListeningStatsModel {
    fileprivate struct Request: Equatable {
        let key: MergedListeningStatsKey
        let history: PlayHistoryStore.SnapshotRevision
        let serverIdentity: [String]
    }

    /// 呈现条件和已经算好的合并结果对得上时才给结果；条件变了（换了范围等）先用本机的，不拿别的范围的结果顶。
    func visibleSnapshot(for key: MergedListeningStatsKey) -> ListeningStatsChartsView.StatsSnapshot? {
        snapshotKey == key ? snapshot : nil
    }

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
        let request = Request(key: key, history: store.snapshotRevision, serverIdentity: gathered.identity)
        guard computedFor != request else { return }

        let reader = PlaybackCatalogAccess.reader(for: library)
        guard let inputs = await MergedListeningServers.inputs(
            for: gathered.servers, resolver: reader.map(CatalogRemoteIDResolver.init(reader:)),
            membership: MergedListeningServers.membershipRevision(of: library)
        ), !Task.isCancelled else { return }

        let entries = store.entries
        let classification = store.classification
        let now = Date()
        let task = Task.detached(priority: .userInitiated) { () -> (ListeningStatsChartsView.StatsSnapshot, MergedListeningAssembly)? in
            try? Self.compute(
                entries: entries, classification: classification, servers: inputs,
                key: key, calendar: calendar, now: now
            )
        }
        let result = await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        guard !Task.isCancelled, let result else { return }
        snapshot = result.0
        snapshotKey = key
        updatedNotes = notes
        updatedNotes.includesCountOnlyServer = result.1.includesCountOnlyServer
        updatedNotes.hasUnknownDuration = result.1.unknownDurationPlays > 0
        if updatedNotes != notes { notes = updatedNotes }
        computedFor = request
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
