#if os(macOS)
import PrimuseKit
import SwiftUI
import WidgetKit

/// Gathers macOS-side data into the App Group snapshots the widget extension
/// reads. Playback / recent albums are already published by AudioPlayerService;
/// this adds recent and all-time statistics and music sources. All
/// secondary publishing is gated by the "Push to Widget" toggle.
@MainActor
enum MacWidgetDataPublisher {
    private static var reportTask: Task<Void, Never>?

    static func publishAll(
        player: AudioPlayerService,
        sources: SourcesStore,
        sourceManager: SourceManager
    ) {
        publishFromSettings(player: player, sourceManager: sourceManager, sources: sources)
    }

    static func publishFromSettings(
        player: AudioPlayerService,
        sourceManager: SourceManager,
        sources: SourcesStore? = nil
    ) {
        player.publishWidgetStateForMacWidgetSync()
        reportTask?.cancel()
        let syncEnabled = WidgetSettings.syncEnabled()
        let sourcesEnabled = WidgetSettings.widgetEnabled(PrimuseConstants.widgetSourcesEnabledKey)
        syncSourcesSnapshot(
            syncEnabled: syncEnabled,
            sourcesWidgetEnabled: sourcesEnabled,
            sources: (sources ?? AppServices.shared.sourcesStore).sources
        )
        guard syncEnabled else {
            LyricsSnapshot.clear()
            RecentAlbumsStore.clear()
            clearListeningStatistics()
            return
        }
        let monthly = WidgetSettings.widgetEnabled(PrimuseConstants.widgetListeningStatsEnabledKey)
        let allTime = WidgetSettings.widgetEnabled(PrimuseConstants.widgetWrappedEnabledKey)
        if !monthly { ListeningStatsSnapshot.clear() }
        if !allTime { WrappedSnapshot.clear() }
        if monthly || allTime {
            reportTask = Task { await publishStatistics(monthly: monthly, allTime: allTime) }
        }
        if !WidgetSettings.widgetEnabled(PrimuseConstants.widgetRecentAlbumsEnabledKey) {
            RecentAlbumsStore.clear()
        }
        WidgetCenter.shared.reloadAllTimelines()
    }

    static func clearListeningStatistics() {
        reportTask?.cancel()
        ListeningStatsSnapshot.clear()
        WrappedSnapshot.clear()
        WidgetCenter.shared.reloadAllTimelines()
    }

    static func makeSourcesSnapshot(from sources: [MusicSource]) -> SourcesSnapshot {
        let entries = sources.map { source in
            WidgetSourceEntry(
                id: source.id,
                name: source.name,
                iconName: source.type.iconName,
                songCount: source.songCount,
                status: source.isEnabled ? .online : .disabled
            )
        }
        return SourcesSnapshot(
            totalIndexed: entries.reduce(0) { $0 + $1.songCount },
            sources: entries
        )
    }

    static func syncSourcesSnapshot(
        syncEnabled: Bool,
        sourcesWidgetEnabled: Bool,
        sources: [MusicSource],
        publish: (SourcesSnapshot) -> Void = { $0.save() },
        clear: () -> Void = { SourcesSnapshot.clear() }
    ) {
        if syncEnabled, sourcesWidgetEnabled {
            publish(makeSourcesSnapshot(from: sources))
        } else {
            clear()
        }
    }

    static func publishSources(_ sources: SourcesStore) {
        makeSourcesSnapshot(from: sources.sources).save()
    }

    private static func publishStatistics(monthly: Bool, allTime: Bool) async {
        let services = AppServices.shared
        let servers = services.sourcesStore.sources.filter {
            $0.isEnabled && !$0.isDeleted && $0.type.serverListeningStatsCapability != .unavailable
        }
        let now = Date()
        let calendar = ListeningCalendar.current
        for range in [PlayHistoryStore.Range.month, .all] where range == .month ? monthly : allTime {
            guard !Task.isCancelled else { return }
            guard let input = try? await PlayHistoryStore.shared.reportInput(
                range: range, selectedYear: nil, calendar: calendar, now: now,
                library: services.musicLibrary, sources: servers, stats: services.serverListeningStats,
                artistNameConfiguration: .load(from: .standard), surface: .homeCard
            ) else { continue }
            guard !Task.isCancelled, WidgetSettings.syncEnabled() else { return }
            let stats = input.snapshot
            let total = stats.summary
            let song = stats.topSongs.first
            if range == .month, WidgetSettings.widgetEnabled(PrimuseConstants.widgetListeningStatsEnabledKey) {
                ListeningStatsSnapshot(
                    totalPlays: total.totalPlays, totalSeconds: total.totalSec, dailyCounts: stats.dailyStats.map(\.count),
                    topSongTitle: song?.title, topSongArtist: song?.subtitle, updatedAt: now
                ).save()
                WidgetCenter.shared.reloadTimelines(ofKind: "ListeningStatsWidget")
            } else if range == .all, WidgetSettings.widgetEnabled(PrimuseConstants.widgetWrappedEnabledKey) {
                if total.totalPlays > 0 {
                    WrappedSnapshot(
                        totalPlays: total.totalPlays, totalSeconds: total.totalSec,
                        topArtist: stats.topArtists.first?.title, topSong: song?.title, updatedAt: now
                    ).save()
                } else {
                    WrappedSnapshot.clear()
                }
                WidgetCenter.shared.reloadTimelines(ofKind: "YearInReviewWidget")
            }
        }
    }
}

/// Metadata for macOS widgets actually shipped in `PrimuseWidgetExtension`.
enum MacShippedWidgetCatalog {
    struct Entry: Identifiable, Equatable {
        let id: String
        let title: String
        let sizesText: String
    }

    static var smallMediumText: String {
        "\(Lz("Small")) / \(Lz("Medium"))"
    }

    /// Additional shipped widgets controlled by the global widget sync toggle
    /// alongside the 6 individually toggled widgets.
    static var additionalShippedEntries: [Entry] {
        [
            Entry(
                id: "NowPlayingClassicWidget",
                title: PMString("ext.widget.nowPlayingClassic.displayName"),
                sizesText: Lz("Small / Medium / Large")
            ),
            Entry(
                id: "SpokenWordShelfWidget",
                title: PMString("ext.widget.spokenWordShelf.displayName"),
                sizesText: smallMediumText
            ),
            Entry(
                id: "PodcastWidget",
                title: PMString("ext.widget.podcast.title"),
                sizesText: Lz("Small / Medium / Large")
            ),
            Entry(
                id: "RecentPodcastWidget",
                title: PMString("ext.widget.recentPodcast.title"),
                sizesText: Lz("Small / Medium / Large")
            ),
            Entry(
                id: "RadioWidget",
                title: PMString("ext.widget.radio.title"),
                sizesText: Lz("Small / Medium / Large")
            ),
            Entry(
                id: "ListeningDeskWidget",
                title: PMString("ext.widget.desk.title"),
                sizesText: Lz("Medium / Large")
            ),
        ]
    }
}

struct MacAdditionalShippedWidgetRows: View {
    var body: some View {
        ForEach(MacShippedWidgetCatalog.additionalShippedEntries) { entry in
            VStack(spacing: 0) {
                Rectangle().fill(PMColor.divider).frame(height: 0.5)
                HStack(spacing: 12) {
                    Image(systemName: "rectangle.grid.2x2")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(PMColor.textMuted)
                        .frame(width: 18)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: entry.title)
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(PMColor.text)
                        Text(verbatim: entry.sizesText)
                            .font(.system(size: 11))
                            .foregroundStyle(PMColor.textFaint)
                    }
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            }
        }
    }
}
#endif
