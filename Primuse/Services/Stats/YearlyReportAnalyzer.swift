import Foundation
import PrimuseKit

struct ListeningReportScope: Hashable, Sendable {
    let range: PlayHistoryStore.Range
    let selectedYear: Int?

    init(range: PlayHistoryStore.Range, selectedYear: Int? = nil) {
        self.range = selectedYear == nil ? range : .year
        self.selectedYear = selectedYear
    }

    var chartRange: PlayHistoryStore.Range {
        get { range }
        set { self = ListeningReportScope(range: newValue) }
    }

    var label: String {
        if let selectedYear { return String(selectedYear) }
        return String(localized: String.LocalizationValue(range.localizationKey))
    }

    func interval(now: Date, calendar: Calendar) -> DateInterval? {
        if let selectedYear {
            return ListeningYearReportPolicy.interval(year: selectedYear, now: now, calendar: calendar)
        }
        return range.statisticsInterval(now: now, calendar: calendar)
    }
}

enum YearlyReportAnalyzer {
    struct Analysis: Sendable {
        var report: YearlyReportData?
        var sourceSamples: [String: [String: String]] = [:]
    }

    /// 排行和总量与图表共用。按时间顺序遍历有日期的记录；无需保存历史明细或全库歌曲。
    nonisolated static func compute(
        input: ListeningReportInput,
        scope: ListeningReportScope,
        now: Date,
        calendar: Calendar,
        live: [MusicSource],
        deleted: [MusicSource]
    ) throws -> Analysis {
        var analysis = Analysis()
        let stats = input.snapshot
        let summary = stats.summary
        guard summary.totalPlays > 0, let interval = scope.interval(now: now, calendar: calendar) else { return analysis }
        let currentYear = calendar.component(.year, from: now)
        let referenceYear = scope.selectedYear ?? currentYear
        let previous = scope.range == .year
            ? ListeningYearReportPolicy.comparisonInterval(for: interval, calendar: calendar) : nil
        var previousPlays = 0
        var previousSeconds: TimeInterval = 0
        var accumulator = ListeningReportAccumulator(calendar: calendar, referenceYear: referenceYear)
        var sources: [String: (plays: Int, seconds: TimeInterval)] = [:]
        let liveIDs = Set(live.map(\.id))
        let recognized = Set(deleted.compactMap { deleted in
            ListeningSourceAttribution.connectionMatch(for: deleted, among: live) == nil ? nil : deleted.id
        })
        var sampleCount = 0
        try input.forEachMusic { play in
            try Task.checkCancellation()
            let date = play.playedAt
            let timestamp = date.timeIntervalSinceReferenceDate
            if let previous, timestamp >= previous.start.timeIntervalSinceReferenceDate, date < previous.end {
                previousPlays += 1
                previousSeconds += play.listenedSec
            }
            guard timestamp >= interval.start.timeIntervalSinceReferenceDate,
                  timestamp <= now.timeIntervalSinceReferenceDate,
                  date < interval.end || (date == now && referenceYear == currentYear) else { return }
            let event = ListeningRecapEvent(
                songID: play.songID, title: play.title, artist: play.artist, album: play.album,
                playedAt: date, seconds: play.listenedSec
            )
            accumulator.append(event, canonicalID: play.canonicalID, traits: .init(
                genre: play.genre, year: play.year, duration: play.duration,
                format: play.filePath.flatMap { AudioFormat.from(fileExtension: ($0 as NSString).pathExtension) }
            ))
            let id = play.sourceID
            sources[id, default: (0, 0)].plays += 1
            sources[id, default: (0, 0)].seconds += play.listenedSec
            if sampleCount < 1_024, !liveIDs.contains(id), !recognized.contains(id),
               (analysis.sourceSamples[id]?.count ?? 0) < 128, analysis.sourceSamples[id]?[play.songID] == nil {
                analysis.sourceSamples[id, default: [:]][play.songID] =
                    ListeningSourceAttribution.songKey(title: play.title, artist: play.artist) ?? ""
                sampleCount += 1
            }
        }

        var totals = ListeningRecap.Totals()
        totals.plays = summary.totalPlays
        totals.seconds = summary.totalSec
        totals.activeDays = summary.activeDays
        totals.uniqueSongs = summary.uniqueSongs
        totals.uniqueArtists = input.uniqueArtists
        totals.uniqueAlbums = input.uniqueAlbums
        var recap = accumulator.recap(
            totals: totals, topFiveArtistShare: input.topFiveArtistShare,
            previous: previous.map { _ in .init(plays: previousPlays, seconds: previousSeconds) },
            discoveries: input.discoveries
        )
        var highlights = accumulator.highlights
        try input.completeReport(&recap, &highlights, accumulator.incompleteGenres)
        analysis.report = YearlyReportData(
            year: referenceYear, interval: interval, isInProgress: referenceYear == currentYear,
            recap: recap, highlights: highlights,
            songs: stats.topSongs, artists: stats.topArtists, albums: stats.topAlbums,
            sources: sources.map { .init(sourceID: $0.key, plays: $0.value.plays, seconds: $0.value.seconds) },
            scope: scope
        )
        return analysis
    }

    /// 删除后重建的源优先按连接信息认回。只有没有连接线索的源才按听过的歌曲投票。
    @MainActor
    static func attributeSources(
        analysis: Analysis, live: [MusicSource], deleted: [MusicSource], library: MusicLibrary?
    ) async throws -> [String: ListeningSourceAttribution.Resolution] {
        let samples = analysis.sourceSamples
        let played = Set(analysis.report?.sources.map(\.sourceID) ?? [])
        var votes: [String: String] = [:]
        if !samples.isEmpty, !live.isEmpty, let library, let reader = LibraryCatalogAccess.reader(for: library) {
            let liveIDs = Set(live.map(\.id))
            votes = try await reader.readCancellable { catalog, cancellation in
                let wantedIDs = Set(samples.values.flatMap(\.keys))
                let wantedKeys = Set(samples.values.flatMap(\.values))
                var sourceBySongID: [String: String] = [:]
                var sourcesBySongKey: [String: Set<String>] = [:]
                var visited = 0
                try catalog.forEachSong(.everything) { _, song in
                    visited += 1
                    if visited.isMultiple(of: 512), cancellation.isCancelled { return false }
                    guard liveIDs.contains(song.sourceID) else { return true }
                    if wantedIDs.contains(song.id) { sourceBySongID[song.id] = song.sourceID }
                    if let key = ListeningSourceAttribution.songKey(title: song.title, artist: song.artistName),
                       wantedKeys.contains(key) {
                        sourcesBySongKey[key, default: []].insert(song.sourceID)
                    }
                    return true
                }
                try cancellation.check()
                return samples.compactMapValues { songs in
                    var librarySources: [String: Set<String>] = [:]
                    for (songID, key) in songs {
                        if let source = sourceBySongID[songID] {
                            librarySources[songID] = [source]
                        } else if let sources = sourcesBySongKey[key] {
                            librarySources[songID] = sources
                        }
                    }
                    return ListeningSourceAttribution.songVote(played: Set(songs.keys), librarySources: librarySources)
                }
            }
        }
        return ListeningSourceAttribution.resolve(
            playedSourceIDs: played, live: live, deleted: deleted, songVotes: votes
        )
    }

    /// 删除留下的源信息：「最近删除」里的，以及永久删除后删除台账里的墓碑。
    @MainActor
    static func deletedSources(in sourcesStore: SourcesStore) -> [MusicSource] {
        sourcesStore.recentlyDeletedSources + sourcesStore.sourceDeletionRecords.compactMap(\.tombstone)
    }

    /// 按归属把音乐源合并，写上名字和类别（分享图拍快照时不读环境也能显示对）。认回到现存源的
    /// 并进那个源；删了的写原来的名字并标上已删除，同名的并成一行；什么都没留下的并成一行
    /// 「已删除的音乐源」。
    @MainActor
    static func resolveSources(
        in data: inout YearlyReportData,
        attribution: [String: ListeningSourceAttribution.Resolution],
        sourcesStore: SourcesStore?
    ) {
        guard let sourcesStore else { return }
        let live = Dictionary(sourcesStore.sources.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var merged: [String: YearlyReportData.SourceShare] = [:]
        for share in data.sources {
            let resolution = attribution[share.sourceID]
                ?? (live[share.sourceID] == nil ? .unknown : .live(share.sourceID))
            var resolved: YearlyReportData.SourceShare
            switch resolution {
            case .live(let sourceID):
                resolved = .init(sourceID: sourceID, plays: share.plays, seconds: share.seconds)
                if let source = live[sourceID] {
                    resolved.name = source.name
                    resolved.kind = .init(source.type)
                    resolved.isDeleted = false
                }
            case .deleted(let name, let type):
                resolved = .init(sourceID: "deleted:\(type.rawValue):\(name)", plays: share.plays, seconds: share.seconds)
                resolved.name = name
                resolved.kind = .init(type)
            case .unknown:
                resolved = .init(sourceID: "deleted", plays: share.plays, seconds: share.seconds)
            }
            if var existing = merged[resolved.sourceID] {
                existing.plays += resolved.plays
                existing.seconds += resolved.seconds
                merged[resolved.sourceID] = existing
            } else {
                merged[resolved.sourceID] = resolved
            }
        }
        data.sources = merged.values.sorted {
            $0.seconds != $1.seconds ? $0.seconds > $1.seconds : $0.sourceID < $1.sourceID
        }
    }
}

// MARK: - Data model

struct YearlyReportData: Sendable, Identifiable {
    var id: ListeningReportScope { scope }
    let year: Int
    let interval: DateInterval
    let isInProgress: Bool
    let recap: ListeningRecap
    let highlights: ListeningYearHighlights
    let songs: [PlayHistoryStore.RankedItem]
    let artists: [PlayHistoryStore.RankedItem]
    let albums: [PlayHistoryStore.RankedItem]
    var sources: [SourceShare]
    let scope: ListeningReportScope

    var title: String {
        switch scope.range {
        case .all: String(localized: "stats_style_report")
        case .year: String(format: String(localized: "yearly_report_entry_title"), year)
        case .week, .month, .last7Days, .last30Days, .last90Days: scope.label
        }
    }

    var personality: MusicPersonality? { recap.personality.map(MusicPersonality.init) }

    /// 听歌时长和去年比：今年还没过完时只比到去年的同一天。
    var growth: Double? {
        recap.previous?.secondsChange(to: recap.totals.seconds).flatMap { $0.isFinite ? $0 : nil }
    }

    struct SourceShare: Sendable, Identifiable {
        var id: String { sourceID }
        let sourceID: String
        var plays: Int
        var seconds: TimeInterval
        var name = String(localized: "yearly_source_deleted_unknown")
        var kind: Kind = .server
        /// 源已经不在了（认不回现存的源）。
        var isDeleted = true

        /// 报告里的三种来源插画。
        enum Kind: Sendable {
            case device, server, cloud

            init(_ type: MusicSourceType) {
                switch type {
                case .local, .appleMusicLibrary:
                    self = .device
                case .synology, .qnap, .ugreen, .fnos, .fnMusic, .daoliyu, .songloft, .synologyAudioStation,
                     .audiobookshelf, .tingReader, .smb, .webdav, .openList, .ftp, .sftp, .nfs, .upnp,
                     .jellyfin, .emby, .plex, .subsonic, .navidrome, .airsonic, .gonic, .zspace:
                    self = .server
                case .baiduPan, .aliyunDrive, .oneDrive, .dropbox, .googleDrive, .drime, .pan115, .pan123,
                     .guangya, .pcloud, .infiniCloud, .s3, .appleMusic:
                    self = .cloud
                }
            }

            var artworkName: String {
                switch self {
                case .device: "decor_source_local"
                case .server: "decor_source_nas"
                case .cloud: "decor_source_cloud"
                }
            }

            var fallbackSymbol: String {
                switch self {
                case .device: "iphone"
                case .server: "externaldrive.fill"
                case .cloud: "icloud.fill"
                }
            }
        }
    }
}
