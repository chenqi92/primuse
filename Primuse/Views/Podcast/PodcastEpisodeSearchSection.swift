import PrimuseKit
import SwiftUI

/// 播客主页顶部的收听统计与跨空间队列记忆恢复横幅。
struct PodcastLibraryOverviewHeader: View {
    @Environment(AudioPlayerService.self) private var player

    private var history: PlayHistoryStore { PlayHistoryStore.shared }
    private var savings: SpokenWordSmartSpeedSavings { SpokenWordSmartSpeedSavings.shared }

    var body: some View {
        let _ = PodcastQueueMemoryStore.shared.memory
        let _ = SpokenWordStore.shared.finishedAt.count
        let _ = history.classificationRevision
        let statsSummary = SpokenWordListeningStatsSummary(
            weekSeconds: history.listeningSeconds(for: .podcast, in: .week),
            allTimeSeconds: history.listeningSeconds(for: .podcast, in: .all),
            silenceSkipSavedSeconds: savings.totalSeconds
        )
        let hasRememberedQueue = player.rememberedPodcastQueueSummary != nil
        if statsSummary.hasAnyActivity || hasRememberedQueue {
            VStack(alignment: .leading, spacing: 12) {
                if statsSummary.hasAnyActivity {
                    SpokenWordListeningStatsStrip(space: .podcast)
                }
                if hasRememberedQueue {
                    PodcastRememberedQueueBanner()
                }
            }
            .padding(.horizontal, 16)
        }
    }
}

/// 跨节目单集搜索结果区：供播客主页（iOS 与 macOS）在查找框有输入时展示命中的已订阅单集。
struct PodcastEpisodeSearchResultsSection: View {
    let navigation: PodcastNavigationModel
    let query: String

    private var store: PodcastStore { PodcastStore.shared }
    private static let resultLimit = 50

    var body: some View {
        let matches = store.latestEpisodes(limit: Self.resultLimit, filter: .all, query: query)
        if !matches.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                PodcastSectionHeader(titleKey: "podcast_latest_episodes") {
                    Text(String(format: String(localized: "podcast_episode_count %lld"), matches.count))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                ForEach(Array(matches.enumerated()), id: \.element.id) { index, episode in
                    let continuing = Array(matches.dropFirst(index + 1).prefix(30))
                    PodcastEpisodeRow(
                        episode: episode,
                        show: store.show(id: episode.showID),
                        showsArtwork: true,
                        continuing: continuing,
                        showsDivider: index < matches.count - 1,
                        onOpen: { navigation.open(episodeID: episode.id) }
                    )
                    .podcastEpisodeContextMenu(
                        episode,
                        continuing: continuing,
                        openShow: navigation.open(showID:)
                    )
                }
            }
            .padding(.horizontal, 16)
        }
    }
}

/// 播客页「在本页里找」结果汇总：依次展示命中的本机节目、已订阅节目以及跨节目匹配的单集。
struct PodcastLibrarySearchResults: View {
    let navigation: PodcastNavigationModel
    let findText: String
    let findQuery: LibraryFindPolicy.Query
    let localFindAnswer: PodcastLocalFindAnswer?
    let organizes: Bool

    @Environment(MusicLibrary.self) private var library
    private var store: PodcastStore { PodcastStore.shared }

    var body: some View {
        let localMatches = PodcastLocalShowsSection.hasMatches(findQuery, in: library, catalogAnswer: localFindAnswer)
        let subscriptionMatches = !PodcastShowsGrid.shows(matching: findQuery, in: store.shows).isEmpty
        let episodeMatches = !store.latestEpisodes(limit: 1, filter: .all, query: findText).isEmpty
        if !subscriptionMatches && !localMatches && !episodeMatches {
            ContentUnavailableView.search(text: findText)
                .frame(maxWidth: .infinity)
                .padding(.top, 40)
        } else {
            VStack(alignment: .leading, spacing: 28) {
                if localMatches {
                    PodcastLocalShowsSection(navigation: navigation, findQuery: findQuery)
                }
                if subscriptionMatches {
                    PodcastShowsGrid(navigation: navigation, findQuery: findQuery, organizes: organizes)
                }
                if episodeMatches {
                    PodcastEpisodeSearchResultsSection(navigation: navigation, query: findText)
                }
            }
        }
    }
}
