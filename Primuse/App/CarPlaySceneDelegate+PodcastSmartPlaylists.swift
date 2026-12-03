#if os(iOS)
@preconcurrency import CarPlay
import PrimuseKit
import UIKit

extension CarPlaySceneDelegate {
    func makeSmartPlaylistChangesObserver(generation: Int) -> NSObjectProtocol {
        NotificationCenter.default.addObserver(
            forName: .primusePodcastSmartPlaylistsDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isConnected(generation: generation) else { return }
                self.refreshPodcastListsIfVisible()
            }
        }
    }

    func podcastSmartPlaylistSections(budget: inout Int) -> [CPListSection] {
        let playlists = PodcastSmartPlaylistStore.shared.playlists
        guard !playlists.isEmpty, budget > 0 else { return [] }
        let podcastStore = PodcastStore.shared
        let items = playlists.prefix(budget).map { playlist -> CPListItem in
            let episodes = PodcastSmartPlaylistStore.shared.episodes(for: playlist, in: podcastStore)
            let remaining = PodcastSmartPlaylistPolicy.totalRemainingSeconds(
                for: episodes,
                state: podcastStore.state(for:)
            )
            let countText = String(format: String(localized: "podcast_smart_episode_count_format"), episodes.count)
            let detail = PodcastFormat.duration(remaining).map { "\(countText) · \($0)" } ?? countText
            let item = CPListItem(
                text: playlist.name,
                detailText: detail,
                image: Self.symbolImage(playlist.symbol)
            )
            item.accessoryType = .disclosureIndicator
            item.handler = { [weak self] _, completion in
                self?.pushPodcastSmartPlaylist(playlist)
                completion()
            }
            return item
        }
        budget -= items.count
        return [CPListSection(
            items: Array(items),
            header: String(localized: "podcast_smart_playlists_title"),
            sectionIndexTitle: nil
        )]
    }

    func pushPodcastSmartPlaylist(_ playlist: PodcastSmartPlaylist) {
        let podcastStore = PodcastStore.shared
        let episodes = PodcastSmartPlaylistStore.shared.episodes(for: playlist, in: podcastStore)
        var sections: [CPListSection] = []
        let maxItems = CPListTemplate.maximumItemCount
        if !episodes.isEmpty {
            let playAll = CPListItem(
                text: String(localized: "carplay_play_all"),
                detailText: String(format: String(localized: "podcast_smart_episode_count_format"), episodes.count),
                image: Self.symbolImage("play.fill")
            )
            playAll.handler = { [weak self] _, completion in
                Task { @MainActor in
                    if let first = episodes.first {
                        let rest = Array(episodes.dropFirst().prefix(50))
                        await AppServices.shared.playerService.playPodcast(first, continuing: rest)
                        self?.pushNowPlayingIfNeeded()
                    }
                    completion()
                }
            }
            sections.append(CPListSection(items: [playAll]))

            let episodeBudget = max(0, maxItems - 1)
            let items = episodes.prefix(episodeBudget).enumerated().map { index, episode in
                podcastEpisodeItem(
                    episode,
                    show: podcastStore.show(id: episode.showID),
                    continuing: Array(episodes.dropFirst(index + 1).prefix(50)),
                    showsShowTitle: true,
                    loadsArtwork: CarPlayArtworkLoadPolicy.shouldLoad(index: index)
                )
            }
            sections.append(CPListSection(items: items))
        }
        let template = CPListTemplate(title: playlist.name, sections: sections)
        template.emptyViewTitleVariants = [String(localized: "podcast_no_matching_episodes")]
        safePush(template, label: "PodcastSmartPlaylist")
    }
}
#endif
