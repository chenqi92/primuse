import Foundation
import PrimuseKit

extension PlayHistoryStore.Range {
    var localizationKey: String {
        switch self {
        case .week: "stats_range_week"
        case .month: "stats_range_month"
        case .year: "stats_range_year"
        case .last7Days: "stats_range_last_7"
        case .last30Days: "stats_range_last_30"
        case .last90Days: "stats_range_last_90"
        case .all: "stats_range_all"
        }
    }

    var rollingDays: Int? {
        switch self {
        case .last7Days: 7
        case .last30Days: 30
        case .last90Days: 90
        case .week, .month, .year, .all: nil
        }
    }

    /// Discovery measures elapsed time. Charts include today and the preceding N−1 calendar dates.
    func startDate(now: Date = Date(), calendar: Calendar = ListeningCalendar.current) -> Date {
        let days: Int
        switch self {
        case .week, .last7Days: days = 7
        case .month, .last30Days: days = 30
        case .last90Days: days = 90
        case .year: days = 365
        case .all: return .distantPast
        }
        return calendar.date(byAdding: .day, value: -days, to: now) ?? now
    }

    func statisticsStartDate(now: Date = Date(), calendar: Calendar = ListeningCalendar.current) -> Date {
        if let days = rollingDays {
            let today = calendar.startOfDay(for: now)
            let first = calendar.date(byAdding: .day, value: 1 - days, to: today) ?? today
            return calendar.startOfDay(for: first)
        }
        return HomeListeningPeriod(rawValue: rawValue)?.interval(now: now, calendar: calendar).start ?? .distantPast
    }

    func statisticsInterval(now: Date, calendar: Calendar) -> DateInterval {
        DateInterval(start: statisticsStartDate(now: now, calendar: calendar), end: now)
    }
}

struct ListeningReportInput: Sendable {
    let snapshot: ListeningStatsChartsView.StatsSnapshot
    let notes: MergedListeningNotes
    let years: [Int]
    let recent: [PlayHistoryStore.Entry]
    let forEachMusic: @Sendable (_ visit: (ListeningLedger.Play) throws -> Void) throws -> Void
    let completeReport: @Sendable (inout ListeningRecap, inout ListeningYearHighlights, Bool) throws -> Void
    let uniqueArtists: Int
    let topFiveArtistShare: Double
    let uniqueAlbums: Int
    let discoveries: Int?
}

struct ListeningStatistics: Sendable {
    let ledger: ListeningLedger
    let statuses: [MergedListeningSourceStatus]
    let countOnly: Bool

    @MainActor static func dropCachedProjections() async {
        ListeningProjectionCache.shared.invalidate()
        await MergedListeningPreparedCache.shared.dropAll()
    }

    func notes(_ interval: DateInterval) throws -> MergedListeningNotes {
        var notes = MergedListeningNotes()
        notes.statuses = statuses
        notes.includesCountOnlyServer = countOnly
        notes.hasUnknownDuration = try ledger.hasUnknownDuration(in: interval)
        return notes
    }
}

/// Home and the two statistics presentations use one projection of the current server snapshots.
/// A new local edit, library membership revision or server generation invalidates that projection.
@MainActor
private final class ListeningProjectionCache {
    struct Key: Equatable {
        let database: ObjectIdentifier
        let history: PlayHistoryStore.SnapshotRevision
        let membership: Int
        let identities: [String]
        let resolved: Bool
    }

    static let shared = ListeningProjectionCache()
    private var task: Task<ListeningLedger, Error>?
    private var key: Key?

    func invalidate() {
        task?.cancel()
        task = nil
        key = nil
    }

    func projection(
        local: ListeningLedger, inputs: [MergedListeningServerInput], key: Key, calendar: Calendar
    ) async throws -> ListeningLedger {
        if let task, key == self.key { return try await task.value }
        task?.cancel()
        self.key = key
        let next = Task.detached(priority: .utility) {
            let servers = inputs.map {
                ListeningLedger.Server(
                    sourceID: $0.sourceID, payload: $0.payload,
                    plays: $0.prepared.plays, aggregateKeys: $0.prepared.aggregateKeys)
            }
            return try local.merging(servers, calendar: calendar)
        }
        task = next
        do {
            return try await next.value
        } catch {
            if self.key == key { self.task = nil }
            throw error
        }
    }
}

extension PlayHistoryStore {
    func statistics(
        gathered: MergedListeningServers.Gathered, reader: LibraryCatalogReader?, membership: Int, calendar: Calendar
    ) async throws -> ListeningStatistics {
        let local = try await historyDatabase()
        try Task.checkCancellation()
        guard !gathered.servers.isEmpty else {
            return ListeningStatistics(ledger: local, statuses: gathered.statuses, countOnly: false)
        }
        let resolver = reader.map(CatalogRemoteIDResolver.init(reader:))
        var inputs: [MergedListeningServerInput] = []
        var identities: [String] = []
        var statuses = gathered.statuses
        for server in gathered.servers {
            let prepared = await MergedListeningServers.inputs(
                for: [server], resolver: resolver, membership: membership)
            try Task.checkCancellation()
            guard let input = prepared?.first else {
                // Keep the local chart and other sources while this catalog is unavailable.
                if let index = statuses.firstIndex(where: { $0.id == server.source.id }) {
                    statuses[index] = .init(id: server.source.id, name: server.source.name, kind: .unavailable)
                }
                continue
            }
            inputs.append(input)
            identities.append(server.source.id + "@" + server.identity)
        }
        guard !inputs.isEmpty else {
            return ListeningStatistics(ledger: local, statuses: statuses, countOnly: false)
        }
        let key = ListeningProjectionCache.Key(
            database: ObjectIdentifier(local), history: snapshotRevision,
            membership: membership, identities: identities, resolved: reader != nil)
        let ledger = try await ListeningProjectionCache.shared.projection(
            local: local, inputs: inputs, key: key, calendar: calendar)
        let countOnly = inputs.contains { $0.payload.temporalDetail != .events && !$0.payload.tracks.isEmpty }
        return ListeningStatistics(ledger: ledger, statuses: statuses, countOnly: countOnly)
    }

    func reportInput(
        range: Range, selectedYear: Int?, calendar: Calendar, now: Date,
        library: MusicLibrary?, sources: [MusicSource], stats: ServerListeningStatsService?,
        artistNameConfiguration: ArtistNameConfiguration,
        surface: MergedListeningRefreshPolicy.Surface = .statisticsPage
    ) async throws -> ListeningReportInput {
        let gathered = await MergedListeningServers.gather(sources: sources, stats: stats, surface: surface)
        var end = now
        let selection: Range = selectedYear == nil ? range : .year
        if let selectedYear, let next = calendar.date(from: DateComponents(year: selectedYear + 1, month: 1, day: 1)),
            next.timeIntervalSinceReferenceDate <= now.timeIntervalSinceReferenceDate
        {
            end = Date(timeIntervalSince1970: next.timeIntervalSince1970.nextDown)
        }
        return try await statisticsInput(
            range: selection, calendar: calendar, now: end, displayYear: selectedYear, library: library,
            gathered: gathered,
            configuration: artistNameConfiguration, limit: 20, includeRecent: surface == .statisticsPage, includeChartBreakdown: false
        )
    }

    func statisticsInput(
        range: Range, calendar: Calendar, now: Date, displayYear: Int?, library: MusicLibrary?,
        gathered: MergedListeningServers.Gathered, configuration: ArtistNameConfiguration, limit: Int,
        includeRecent: Bool = false, includeChartBreakdown: Bool = true
    ) async throws -> ListeningReportInput {
        let projection = try await statistics(
            gathered: gathered, reader: library.flatMap { PlaybackCatalogAccess.reader(for: $0) },
            membership: library.map { MergedListeningServers.membershipRevision(of: $0) } ?? 0, calendar: calendar
        )
        let local = try await historyDatabase()
        let worker = Task.detached(priority: .userInitiated) {
            let interval = range.statisticsInterval(now: now, calendar: calendar)
            let previous = ListeningStatsChartsView.statsPreviousRangeInterval(
                range: range, now: now, currentStart: interval.start, calendar: calendar
            )
            let data = try projection.ledger.statistics(
                interval: interval, calendar: calendar, displayYear: displayYear, previous: previous,
                configuration: configuration, limit: limit, includeChartBreakdown: includeChartBreakdown
            )
            var snapshot = ListeningStatsChartsView.StatsSnapshot(
                hasHistory: data.hasHistory, summary: Summary(data.summary), timeline: data.timeline,
                previousPlayCount: data.previous,
                heavyRotationCount: data.heavyRotation, topSongs: Self.items(data.songs, .songs),
                topArtists: Self.items(data.artists, .artists), topAlbums: Self.items(data.albums, .albums),
                spokenWordSec: data.spokenWordSeconds,
                breakdown: .init(genres: data.genres, uniqueArtists: data.uniqueArtists, streak: data.streak)
            )
            #if os(macOS)
            snapshot.heatmap = ListeningStatsChartsView.makeMacHeatmapSnapshot(
                timeline: data.timeline, range: range, now: now, calendar: calendar
            )
            #endif
            let recent =
                includeRecent
                ? try local.page(
                    since: calendar.date(byAdding: .day, value: -60, to: Date()), limit: Self.maxRetainedEntries,
                    musicOnly: true
                ).map(Entry.init(play:)) : []
            let streamStart = range == .year ? previous?.start ?? interval.start : interval.start
            return try ListeningReportInput(
                snapshot: snapshot, notes: projection.notes(interval), years: data.years, recent: recent,
                forEachMusic: { try projection.ledger.forEachMusic(since: streamStart, $0) },
                completeReport: { recap, highlights, needsGenres in
                    try projection.ledger.completeReport(
                        recap: &recap, highlights: &highlights, needsGenres: needsGenres,
                        interval: interval, calendar: calendar)
                },
                uniqueArtists: data.uniqueArtists, topFiveArtistShare: data.topFiveArtistShare,
                uniqueAlbums: data.uniqueAlbums, discoveries: data.discoveries
            )
        }
        return try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    nonisolated static func items(_ ranks: [HomeListeningRank], _ category: HomeListeningCategory) -> [RankedItem] {
        ranks.map { rank in
            RankedItem(
                id: category == .songs ? rank.songIDs.first ?? rank.id : rank.id, title: rank.title,
                subtitle: category == .artists
                    ? String(
                        format: String(localized: "stats_unique_songs_format"),
                        rank.totalSongCount ?? rank.songGroups.count)
                    : rank.subtitle,
                playCount: rank.playCount, totalSec: rank.listenedSeconds, artworkSongID: rank.artworkSongID,
                songIDs: rank.songIDs
            )
        }
    }
}

extension PlayHistoryStore.Summary {
    nonisolated init(_ value: ListeningLedger.Summary) {
        self.init(
            totalPlays: value.plays, totalSec: value.seconds, activeDays: value.days, uniqueSongs: value.uniqueSongs)
    }
}
