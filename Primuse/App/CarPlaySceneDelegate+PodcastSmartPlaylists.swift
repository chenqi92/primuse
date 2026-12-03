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
        let smartStore = PodcastSmartPlaylistStore.shared
        let playlists = smartStore.playlists
        guard !playlists.isEmpty, budget > 0 else { return [] }
        smartStore.refreshSummariesIfNeeded()
        let items = playlists.prefix(budget).map { playlist -> CPListItem in
            let summary = smartStore.summary(for: playlist.id)
            let countText = String(format: String(localized: "podcast_smart_episode_count_format"), summary.episodeCount)
            let detail = PodcastFormat.duration(summary.remainingSeconds).map { "\(countText) · \($0)" } ?? countText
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
        let smartStore = PodcastSmartPlaylistStore.shared
        smartStore.refreshSummariesIfNeeded()
        let entries = smartStore.resolvedEntries(for: playlist.id)
        let spokenWord = SpokenWordStore.shared
        let downloads = PodcastDownloadStore.shared
        var sections: [CPListSection] = []
        let maxItems = CPListTemplate.maximumItemCount
        if !entries.isEmpty {
            let episodes = entries.map(\.episode)
            let playAll = CPListItem(
                text: String(localized: "carplay_play_all"),
                detailText: String(format: String(localized: "podcast_smart_episode_count_format"), entries.count),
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
            let items = entries.prefix(episodeBudget).enumerated().map { index, entry in
                let finished = spokenWord.isFinished(songID: entry.episode.id)
                    || (entry.show?.isMarkedPlayed(entry.episode) ?? false)
                let state = PodcastEpisodeState(
                    position: finished ? nil : spokenWord.position(forSongID: entry.episode.id)?.position,
                    isFinished: finished,
                    isDownloaded: downloads.isDownloaded(entry.episode.id)
                )
                return podcastEpisodeItem(
                    entry.episode,
                    show: entry.show,
                    continuing: Array(episodes.dropFirst(index + 1).prefix(50)),
                    showsShowTitle: true,
                    loadsArtwork: CarPlayArtworkLoadPolicy.shouldLoad(index: index),
                    state: state
                )
            }
            sections.append(CPListSection(items: items))
        }
        let template = CPListTemplate(title: playlist.name, sections: sections)
        template.emptyViewTitleVariants = [String(localized: "podcast_no_matching_episodes")]
        safePush(template, label: "PodcastSmartPlaylist")
    }

    /// 一档节目的单集,按这档节目的顺序;点一集之后按收听顺序接着放。
    func pushPodcastShow(_ showID: String) {
        let store = PodcastStore.shared
        guard let show = store.show(id: showID) else { return }
        // 车上点开一档节目也算看过它的新单集,手机上的封面角标跟着清。
        store.markNewEpisodesSeen(showID: showID)
        let all = store.episodes(forShowID: showID)
        let spokenWord = SpokenWordStore.shared
        let downloads = PodcastDownloadStore.shared
        let stateFor: (PodcastEpisode) -> PodcastEpisodeState = { episode in
            let finished = spokenWord.isFinished(songID: episode.id) || show.isMarkedPlayed(episode)
            return PodcastEpisodeState(
                position: finished ? nil : spokenWord.position(forSongID: episode.id)?.position,
                isFinished: finished,
                isDownloaded: downloads.isDownloaded(episode.id)
            )
        }
        let ordered = Array(PodcastEpisodeListPolicy.ordered(all, order: show.effectiveEpisodeOrder)
            .prefix(CPListTemplate.maximumItemCount))
        let items = ordered.enumerated().map { index, episode -> CPListItem in
            let continuing = Array(
                PodcastEpisodeListPolicy.continuation(from: episode.id, in: all, state: stateFor).dropFirst()
            )
            return podcastEpisodeItem(
                episode, show: show, continuing: continuing, showsShowTitle: false,
                loadsArtwork: CarPlayArtworkLoadPolicy.shouldLoad(index: index),
                state: stateFor(episode)
            )
        }
        let template = CPListTemplate(title: show.title, sections: [CPListSection(items: items)])
        template.emptyViewTitleVariants = [String(localized: "podcast_no_episodes")]
        safePush(template, label: "PodcastShow")
    }
}
#endif
