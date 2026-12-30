import PrimuseKit
import SwiftUI

/// 首页排行卡的「全部」：本机历史和每个服务端的播放合在一起排，每次收听只算一次。
/// 结果就是一张和别的来源一样的榜；本机历史先有，服务端快照到了再并进来，不等网络。
@MainActor
enum HomeListeningMergedRanking {
    struct Output {
        let ranks: [HomeListeningRank]
        let notes: MergedListeningNotes
    }

    /// 取消或读历史失败时保留已经显示的榜单。
    static func compute(
        sources: [MusicSource],
        stats: ServerListeningStatsService?,
        reader: LibraryCatalogReader?,
        limit: Int,
        membership: Int,
        folders: LibraryFolderIndex?,
        period: HomeListeningPeriod,
        category: HomeListeningCategory,
        calendar: Calendar,
        artistNameConfiguration: ArtistNameConfiguration,
        historyStore: PlayHistoryStore = .shared,
        onLocal: (@MainActor (Output) -> Void)? = nil
    ) async -> Output? {
        func board(_ gathered: MergedListeningServers.Gathered) async throws -> Output {
            let projection = try await historyStore.statistics(
                gathered: gathered, reader: reader, membership: membership, calendar: calendar
            )
            let worker = Task.detached(priority: gathered.servers.isEmpty ? .userInitiated : .utility) {
                let now = Date()
                return try Output(
                    ranks: projection.ledger.ranks(
                        period: period, category: category, limit: limit, now: now,
                        calendar: calendar, configuration: artistNameConfiguration, folders: folders
                    ),
                    notes: projection.notes(period.interval(now: now, calendar: calendar))
                )
            }
            return try await withTaskCancellationHandler {
                try await worker.value
            } onCancel: {
                worker.cancel()
            }
        }
        do {
            var local: Output?
            if let onLocal, !sources.isEmpty, stats != nil {
                let preview = try await board(.init())
                try Task.checkCancellation()
                if !preview.ranks.isEmpty { onLocal(preview) }
                local = preview
            }
            let gathered = await MergedListeningServers.gather(sources: sources, stats: stats, surface: .homeCard)
            try Task.checkCancellation()
            if let local, gathered.servers.isEmpty {
                var notes = local.notes
                notes.statuses = gathered.statuses
                return Output(ranks: local.ranks, notes: notes)
            }
            return try await board(gathered)
        } catch is CancellationError {
            return nil
        } catch {
            plog("Home listening ranking: \(error.localizedDescription)")
            return nil
        }
    }
}

struct HomeListeningSummary: View {
    @Environment(MusicLibrary.self) private var library
    @Environment(SourcesStore.self) private var sourcesStore: SourcesStore?
    @Environment(ServerListeningStatsService.self) private var serverStats: ServerListeningStatsService?
    @AppStorage("primuse.home.listeningPeriod") private var period = HomeListeningPeriod.all
    @State private var summary: ListeningLedger.Summary?
    @State private var loadedPeriod: HomeListeningPeriod?
    let homeCardSurface: Color

    private struct Request: Equatable {
        let history: PlayHistoryStore.SnapshotRevision
        let period: HomeListeningPeriod
        let day: Date
        let membership: Int
        let sources: [String]
        let version: Int
    }

    var body: some View {
        let sources = HomeListeningRankingSources.eligibleServerSources(in: sourcesStore?.sources ?? [])
        let calendar = ListeningCalendar.current
        let request = Request(
            history: PlayHistoryStore.shared.snapshotRevision, period: period, day: calendar.startOfDay(for: Date()),
            membership: MergedListeningServers.membershipRevision(of: library),
            sources: sources.map { $0.id + ServerListeningStatsFingerprint.configuration(for: $0) },
            version: serverStats?.snapshotsRevision ?? 0
        )
        VStack(spacing: 0) {
            if let summary, summary.plays > 0, loadedPeriod == period {
                statsGlimpseSection(.init(summary), range: PlayHistoryStore.Range(rawValue: period.rawValue) ?? .all)
            }
        }
        .task(id: request) {
            let gathered = await MergedListeningServers.gather(sources: sources, stats: serverStats, surface: .homeCard)
            guard
                let projection = try? await PlayHistoryStore.shared.statistics(
                    gathered: gathered, reader: PlaybackCatalogAccess.reader(for: library),
                    membership: request.membership, calendar: calendar
                )
            else { return }
            let value = try? await Task.detached(priority: .utility) {
                try projection.ledger.summary(period: request.period, calendar: calendar)
            }.value
            guard !Task.isCancelled else { return }
            loadedPeriod = request.period
            summary = value
        }
    }

    @ViewBuilder
    private func statsGlimpseSection(_ summary: PlayHistoryStore.Summary, range: PlayHistoryStore.Range) -> some View {
        NavigationLink {
            ListeningStatsScreen(initialRange: range)
                #if os(iOS)
            .minimalNavigationDetail()
                #endif
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "chart.bar.xaxis")
                    .font(.title3)
                    .foregroundStyle(.tint)
                    .frame(width: 32, height: 32)
                VStack(alignment: .leading, spacing: 2) {
                    Text("stats_title")
                        .font(.subheadline.weight(.semibold))
                    Text(
                        String(
                            format: String(localized: "home_stats_glimpse_format"),
                            summary.totalPlays,
                            formattedDuration(summary.totalSec),
                            summary.activeDays
                        )
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(14)
            .background {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(homeCardSurface)
                    .overlay {
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .stroke(.primary.opacity(0.06), lineWidth: 0.5)
                    }
            }
            .padding(.horizontal, 16)
        }
        .buttonStyle(.pmPressable)
    }

    /// Compact "Xh Ym" / "Ym" formatter for the stats glimpse line.
    /// Uses DateComponentsFormatter so locale-correct strings come
    /// out for Chinese / English without extra plumbing.
    private func formattedDuration(_ totalSec: TimeInterval) -> String {
        let formatter = DateComponentsFormatter()
        formatter.unitsStyle = .abbreviated
        formatter.allowedUnits = totalSec >= 3600 ? [.hour, .minute] : [.minute]
        formatter.maximumUnitCount = 2
        return formatter.string(from: totalSec) ?? "—"
    }
}
