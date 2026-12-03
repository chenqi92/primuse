import PrimuseKit
import SwiftUI

/// 跨节目单集搜索结果区：只负责渲染由后台索引计算好的命中结果，不在 `body` 里搜索或解析 HTML。
struct PodcastEpisodeSearchResultsSection: View {
    static let defaultLimit = 50

    let navigation: PodcastNavigationModel
    let matches: [PodcastEpisode]

    private var store: PodcastStore { PodcastStore.shared }

    var body: some View {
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
/// 单集搜索经防抖与后台缓存索引单次算好后传入子视图，不在 `body` 中反复扫描或解析节目说明。
struct PodcastLibrarySearchResults: View {
    private struct EpisodeSearchKey: Equatable {
        let query: String
        let catalogSignature: Int
    }

    let navigation: PodcastNavigationModel
    let findText: String
    let findQuery: LibraryFindPolicy.Query
    let localFindAnswer: PodcastLocalFindAnswer?
    let organizes: Bool

    @Environment(MusicLibrary.self) private var library
    @State private var matchedEpisodes: [PodcastEpisode] = []
    @State private var completedSearchKey: EpisodeSearchKey?

    private var store: PodcastStore { PodcastStore.shared }
    private static let debounceInterval: Duration = .milliseconds(150)

    var body: some View {
        let localMatches = PodcastLocalShowsSection.hasMatches(findQuery, in: library, catalogAnswer: localFindAnswer)
        let subscriptionMatches = !PodcastShowsGrid.shows(matching: findQuery, in: store.shows).isEmpty
        let searchKey = EpisodeSearchKey(query: findText, catalogSignature: store.searchCatalogSignature)
        let episodeMatches = !matchedEpisodes.isEmpty
        let isWaitingForEpisodes = completedSearchKey != searchKey

        Group {
            if !subscriptionMatches && !localMatches && !episodeMatches && !isWaitingForEpisodes {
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
                        PodcastEpisodeSearchResultsSection(navigation: navigation, matches: matchedEpisodes)
                    }
                }
            }
        }
        .task(id: searchKey) {
            if PodcastEpisodeSearchPolicy.tokens(from: searchKey.query).isEmpty {
                matchedEpisodes = []
                completedSearchKey = searchKey
                return
            }
            do {
                try await Task.sleep(for: Self.debounceInterval)
            } catch {
                return
            }
            let snapshot = store.searchableSnapshot()
            let results = await PodcastEpisodeSearchEngine.shared.searchAll(
                episodesByShow: snapshot.episodesByShow,
                showTitles: snapshot.showTitles,
                query: searchKey.query,
                limit: PodcastEpisodeSearchResultsSection.defaultLimit
            )
            guard !Task.isCancelled else { return }
            matchedEpisodes = results
            completedSearchKey = searchKey
        }
    }
}
