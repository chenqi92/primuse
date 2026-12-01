import SwiftUI
import PrimuseKit

/// 首页排行卡的「全部」：本机历史和每个服务端的播放合在一起排，每次收听只算一次。
/// 结果就是一张和别的来源一样的榜；本机历史先有，服务端快照到了再并进来，不等网络。
@MainActor
enum HomeListeningMergedRanking {
    struct Output {
        let ranks: [HomeListeningRank]
        let notes: MergedListeningNotes
    }

    /// 读不了曲库或被取消时返回 nil，调用方什么也不改。
    static func compute(
        sources: [MusicSource],
        stats: ServerListeningStatsService?,
        reader: LibraryCatalogReader,
        membership: Int,
        folders: LibraryFolderIndex?,
        period: HomeListeningPeriod,
        category: HomeListeningCategory,
        calendar: Calendar,
        artistNameConfiguration: ArtistNameConfiguration
    ) async -> Output? {
        let gathered = await MergedListeningServers.gather(sources: sources, stats: stats, surface: .homeCard)
        guard !Task.isCancelled,
              let inputs = await MergedListeningServers.inputs(
                  for: gathered.servers, resolver: CatalogRemoteIDResolver(reader: reader), membership: membership),
              !Task.isCancelled else { return nil }

        let store = PlayHistoryStore.shared
        let entries = store.entries
        let classification = store.classification
        let now = Date()
        let interval = period.interval(now: now, calendar: calendar)
        let windowStart: Date? = period == .all
            ? nil
            : min(interval.start, period.previousInterval(now: now, calendar: calendar)?.start ?? interval.start)

        let task = Task.detached(priority: .utility) { () async -> (ranks: [HomeListeningRank], assembly: MergedListeningAssembly)? in
            do {
                // 音乐记录才排名：有声书的章节不是歌。
                let localMusic = PlayHistoryStore.musicEntries(entries, classification: classification)
                let assembly = try MergedListeningAssembler.assemble(
                    localMusic: localMusic, servers: inputs, windowStart: windowStart,
                    unknownDurationFrom: interval.start
                )
                let events = (localMusic + assembly.serverEntries).map(\.listeningEvent) + assembly.undatedEvents
                try Task.checkCancellation()
                let matched = try await reader.songsChunked(ids: Array(Set(events.map(\.songID))), scope: .visible)
                let songsByID = Dictionary(matched.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                try Task.checkCancellation()
                let ranks = HomeListeningRanking.ranks(
                    events: events, songs: songsByID, folders: folders, period: period, category: category,
                    now: now, calendar: calendar, artistNameConfiguration: artistNameConfiguration
                )
                return (ranks, assembly)
            } catch {
                return nil
            }
        }
        let result = await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        guard !Task.isCancelled, let result else { return nil }
        var notes = MergedListeningNotes()
        notes.statuses = gathered.statuses
        notes.includesCountOnlyServer = result.assembly.includesCountOnlyServer
        notes.hasUnknownDuration = result.assembly.unknownDurationPlays > 0
        return Output(ranks: result.ranks, notes: notes)
    }
}

extension HomeListeningRankingSection {
    var sourceChoice: ListeningStatsSourceChoice {
        .resolve(storedValue: selectedSourceID, serverSourceIDs: eligibleServerSources.map(\.id))
    }

    /// 排行卡上当前来源的名字和图标。
    var sourceLabel: String {
        switch sourceChoice {
        case .all: String(localized: "stats_source_all")
        case .device: HomeDiscoveryText.string("ranking_source_primuse")
        case .server: selectedServerSource?.name ?? HomeDiscoveryText.string("ranking_source_primuse")
        }
    }

    var sourceIcon: String {
        switch sourceChoice {
        case .all: "square.stack.3d.up"
        case .device: "iphone"
        case .server: "server.rack"
        }
    }
}
