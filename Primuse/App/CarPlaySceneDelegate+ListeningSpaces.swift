#if os(iOS)
@preconcurrency import CarPlay
import PrimuseKit
import UIKit

/// CarPlay 有声空间扩展：播客队列记忆一键续播、播客智能列表（含一键播完）、
/// 直播电台一键人声增强以及有声内容「更多」里的音效与书签快捷项。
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

    /// 播客页顶部附加区块：跨空间记住的播客队列（一键恢复）与播客智能列表。
    func podcastQueueAndSmartPlaylistSections(budget: inout Int) -> [CPListSection] {
        var sections: [CPListSection] = []
        let player = AppServices.shared.playerService

        if budget > 0, let summary = player.rememberedPodcastQueueSummary {
            let detail = "\(String(localized: "up_next")) · \(summary.remainingCount)"
            let item = CPListItem(
                text: summary.lead.title,
                detailText: detail,
                image: Self.symbolImage("text.line.first.and.arrowtriangle.forward")
            )
            item.handler = { [weak self] _, completion in
                Task { @MainActor in
                    let resumed = await AppServices.shared.playerService.resumeRememberedPodcastQueue()
                    if resumed { self?.pushNowPlayingIfNeeded() }
                    completion()
                }
            }
            budget -= 1
            sections.append(CPListSection(
                items: [item],
                header: String(localized: "podcast_continue"),
                sectionIndexTitle: nil
            ))
        }

        let playlists = PodcastSmartPlaylistStore.shared.playlists
        if !playlists.isEmpty, budget > 0 {
            let podcastStore = PodcastStore.shared
            let items = playlists.prefix(budget).map { playlist -> CPListItem in
                let episodes = PodcastSmartPlaylistStore.shared.episodes(for: playlist, in: podcastStore)
                let remaining = PodcastSmartPlaylistPolicy.totalRemainingSeconds(
                    for: episodes,
                    state: podcastStore.state(for:)
                )
                let countText = String(format: String(localized: "podcast_smart_episode_count_format"), episodes.count)
                let detail = remaining > 0
                    ? "\(countText) · \(SpokenWordListeningStatsPolicy.formattedDuration(remaining))"
                    : countText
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
            sections.append(CPListSection(
                items: Array(items),
                header: String(localized: "podcast_smart_playlists_title"),
                sectionIndexTitle: nil
            ))
        }
        return sections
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

    /// 直播电台正在播放时的 CarPlay 一键人声增强按钮（支持非 HLS 电台流，与手机端共享按电台覆盖）。
    func liveRadioNowPlayingButtons(minimal: Bool) -> [CPNowPlayingButton] {
        let player = AppServices.shared.playerService
        guard !minimal, player.isLiveRadio, player.canToggleCurrentRadioVoiceBoost else { return [] }
        let active = player.currentEffectiveVoiceBoostEnabled
        let button = CPNowPlayingImageButton(image: Self.symbolImage(active ? "waveform.circle.fill" : "waveform")) { [weak self] _ in
            Task { @MainActor in
                AppServices.shared.playerService.toggleVoiceBoostForCurrentItem()
                self?.refreshNowPlayingButtons()
            }
        }
        button.isSelected = active
        button.accessibilityLabel = String(localized: "spoken_word_voice_boost") + ", "
            + String(localized: active ? "a11y_value_on" : "a11y_value_off")
        return [button]
    }

    /// 有声书与播客在 CarPlay「更多」页里的音效与书签快捷区：人声增强、智能速度档位循环与一键加书签。
    func nowPlayingListeningSpaceEffectsSections() -> [CPListSection] {
        let player = AppServices.shared.playerService
        guard player.currentItemIsSpokenWord, !player.isLiveRadio else { return [] }
        var items: [CPListItem] = []

        let voiceBoostOn = player.currentEffectiveVoiceBoostEnabled
        let voiceItem = CPListItem(
            text: String(localized: "spoken_word_voice_boost"),
            detailText: String(localized: voiceBoostOn ? "a11y_value_on" : "a11y_value_off"),
            image: Self.symbolImage(voiceBoostOn ? "waveform.circle.fill" : "waveform")
        )
        voiceItem.handler = { [weak self] _, completion in
            Task { @MainActor in
                AppServices.shared.playerService.toggleVoiceBoostForCurrentItem()
                self?.refreshNowPlayingButtons()
                completion()
            }
        }
        items.append(voiceItem)

        let smartLevel = player.currentEffectiveSmartSpeedLevel
        let smartItem = CPListItem(
            text: String(localized: "spoken_word_smart_speed"),
            detailText: NSLocalizedString(smartLevel.titleKey, comment: ""),
            image: Self.symbolImage(smartLevel.isEnabled ? "gauge.with.dots.needle.67percent" : "gauge.with.dots.needle.0percent")
        )
        smartItem.handler = { [weak self] _, completion in
            Task { @MainActor in
                _ = AppServices.shared.playerService.cycleSmartSpeedLevelForCurrentItem()
                self?.refreshNowPlayingButtons()
                completion()
            }
        }
        items.append(smartItem)

        let bookmarkItem = CPListItem(
            text: String(localized: "spoken_word_add_bookmark"),
            detailText: nil,
            image: Self.symbolImage("bookmark.fill")
        )
        bookmarkItem.handler = { [weak self] _, completion in
            Task { @MainActor in
                let added = AppServices.shared.playerService.addSpokenWordBookmark()
                self?.presentMessage(String(localized: added
                    ? "transcript_reader_bookmark_added"
                    : "transcript_reader_bookmark_exists"))
                completion()
            }
        }
        items.append(bookmarkItem)

        return [CPListSection(items: items)]
    }
}
#endif
