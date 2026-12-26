#if os(iOS)
@preconcurrency import CarPlay
import Foundation
import PrimuseKit
import UIKit

/// CarPlay remembered podcast queue parity: lets drivers resume a saved podcast Up Next queue
/// after switching to music, audiobooks, or live radio.
extension CarPlaySceneDelegate {
    func activateListeningSpace(_ space: ListeningSpace) {
        guard let entry = CarPlayListeningShortcuts.entry(space) else {
            presentPlayFailureAlert(songTitle: space.title)
            return
        }
        let player = AppServices.shared.playerService
        nowPlayingPresentationTask?.cancel()
        switch entry.destination {
        case .current:
            if !player.isPlaying && !player.isLoading { player.resume() }
            guard layout.opensNowPlayingAfterSelection else { return }
            guard player.pendingRecoveryIsColdSessionRestore, let recovery = player.seekTask else {
                return pushNowPlayingIfNeeded()
            }
            // 冷启续播要重新打开音频并定位。播放页在此之前采样会停在上个会话的暂停位置。
            let playID = player.playID
            nowPlayingPresentationTask = Task { @MainActor [weak self] in
                await recovery.value
                guard !Task.isCancelled, let self, self.interfaceController != nil,
                      player.playID == playID, player.isPlaying, self.layout.opensNowPlayingAfterSelection else { return }
                self.pushNowPlayingIfNeeded()
            }
        case .music, .podcastQueue:
            presentPlayback(failureTitle: entry.detail ?? space.title) { [weak self] player in
                let started = space == .music ? await player.resumeCarPlayMusic() : await player.resumeRememberedPodcastQueue()
                guard !started, !Task.isCancelled else { return }
                self?.nowPlayingPresentationTask?.cancel()
                self?.browseListeningSpace(space)
            }
        case .shelf(let id, let podcast):
            playShelfEntry(id, podcast: podcast, title: entry.detail ?? space.title)
        case .episode(let episode):
            presentPlayback(failureTitle: episode.title) { await $0.playPodcast(episode) }
        case .station(let station):
            play(station: station, within: AppServices.shared.radioStationsStore.stations)
        case .browse: browseListeningSpace(space)
        }
    }

    func browseListeningSpace(_ space: ListeningSpace) {
        switch space {
        case .music: pushBrowse(.songs, title: space.title)
        case .spokenWord: pushBrowse(.spokenWord, title: space.title)
        case .podcast: pushPodcasts()
        case .radio: pushBrowse(.radio, title: space.title)
        case .ambient: break
        }
    }

    /// 列表只带书，不带章节。点了才读取这一本，播放前检查用户有没有改选别的内容。
    func playShelfEntry(_ id: String, podcast: Bool, title: String) {
        let library = AppServices.shared.musicLibrary
        performGuardedPlaybackLookup(
            lookup: {
                await SpokenWordCatalogShelf.resolveBookSongs(
                    id: id, preferred: podcast ? .localPodcasts : .books, in: library
                )
            },
            onResult: { delegate, found in
                if let found, podcast {
                    let queue = LocalPodcastPlayback.queue(
                        for: found.book, songs: found.songs,
                        settings: LocalPodcastShowSettingsStore.shared.settings(for: id)
                    )
                    if !queue.isEmpty { return delegate.play(queue: queue, startAt: 0) }
                } else if let found, let index = SpokenWordBookSupport.prepareStart(of: found.book, songs: found.songs, from: nil) {
                    return delegate.play(queue: found.songs, startAt: index)
                }
                delegate.presentPlayFailureAlert(songTitle: title)
            }
        )
    }

    func podcastRememberedQueueSections(budget: inout Int) -> [CPListSection] {
        let player = AppServices.shared.playerService
        guard budget > 0, let summary = player.rememberedPodcastQueueSummary else { return [] }
        let detail = "\(String(localized: "up_next")) · \(summary.remainingCount)"
        let item = CPListItem(
            text: summary.lead.title,
            detailText: detail,
            image: Self.symbolImage("text.line.first.and.arrowtriangle.forward")
        )
        item.handler = { [weak self] _, completion in
            Task { @MainActor in
                self?.presentPlaybackResult(failureTitle: summary.lead.title) { player in
                    await player.resumeRememberedPodcastQueue()
                }
                completion()
            }
        }
        budget -= 1
        return [CPListSection(
            items: [item],
            header: String(localized: "podcast_continue"),
            sectionIndexTitle: nil
        )]
    }
}
#endif
