#if os(iOS)
@preconcurrency import CarPlay
import Foundation
import OSLog
import PrimuseKit

private let carplayGuardLog = Logger(subsystem: "com.welape.yuanyin", category: "CarPlay")

extension CarPlaySceneDelegate {
    /// Serializes `popTemplate` through the same `navigationTransitionInFlight` /
    /// `isNowPlayingTransitionInFlight` lock as `safePush` and `pushNowPlayingIfNeeded`.
    @discardableResult
    func safePop(
        animated: Bool = true,
        label: String,
        completion: (@MainActor (Bool) -> Void)? = nil
    ) -> Bool {
        safePop(
            animated: animated,
            label: label,
            isConnectedCheck: nil,
            performPop: nil,
            completion: completion
        )
    }

    @discardableResult
    func safePop(
        animated: Bool = true,
        label: String,
        isConnectedCheck: (@MainActor (CarPlaySceneDelegate, Int) -> Bool)?,
        performPop: (@MainActor (Bool, @escaping @Sendable (Bool, Error?) -> Void) -> Void)?,
        completion: (@MainActor (Bool) -> Void)? = nil
    ) -> Bool {
        let controller = interfaceController
        if performPop == nil, controller == nil { return false }
        guard !navigationTransitionInFlight, !isNowPlayingTransitionInFlight else {
            carplayGuardLog.notice("📱 popTemplate(\(label, privacy: .public)) ignored while another transition is active")
            return false
        }
        let generation = connectionGeneration
        navigationTransitionInFlight = true
        let finishPop: @Sendable (Bool, Error?) -> Void = { [weak self] success, error in
            Task { @MainActor in
                guard let self else { return }
                if performPop == nil, self.interfaceController !== controller { return }
                let connected = isConnectedCheck?(self, generation) ?? self.isConnected(generation: generation)
                guard connected else { return }
                self.finishNavigationTransition(label: label, error: error)
                completion?(success)
            }
        }
        if let performPop {
            performPop(animated, finishPop)
        } else {
            controller?.popTemplate(animated: animated, completion: finishPop)
        }
        return true
    }

    /// Runs an asynchronous CarPlay playback lookup guarded against:
    /// - task cancellation or a newer CarPlay playback request,
    /// - disconnect / reconnect (`connectionGeneration`), and
    /// - concurrent playback started elsewhere (`player.queueRequestToken`).
    func performGuardedPlaybackLookup<Result>(
        player: AudioPlayerService = AppServices.shared.playerService,
        isConnectedCheck: (@MainActor (CarPlaySceneDelegate, Int) -> Bool)? = nil,
        lookup: @escaping @MainActor () async -> Result,
        onResult: @escaping @MainActor (CarPlaySceneDelegate, Result) -> Void
    ) {
        let generation = connectionGeneration
        let queueRequest = player.queueRequestToken
        let requestID = UUID()
        nowPlayingPresentationTask?.cancel()
        nowPlayingPresentationRequestID = requestID
        nowPlayingPresentationTask = Task { @MainActor [weak self] in
            let result = await lookup()
            guard let self,
                  !Task.isCancelled,
                  (isConnectedCheck?(self, generation) ?? self.isConnected(generation: generation)),
                  self.nowPlayingPresentationRequestID == requestID,
                  player.queueRequestToken == queueRequest else { return }
            self.nowPlayingPresentationTask = nil
            self.nowPlayingPresentationRequestID = nil
            onResult(self, result)
        }
    }

    /// Starts podcast episode playback through `presentPlayback` so prior presentation
    /// waiters are cancelled, `layout.opensNowPlayingAfterSelection` is respected, and
    /// playback failures surface a CarPlay alert instead of silently opening an empty screen.
    func playPodcastEpisode(_ episode: PodcastEpisode, continuing: [PodcastEpisode]) {
        presentPlayback(failureTitle: episode.title) { player in
            await player.playPodcast(episode, continuing: continuing)
        }
    }

    /// Idempotent observer registration for Liked playlist mutations. Removes any prior
    /// observer before adding a new one (guarding repeated `didConnect` without prior
    /// `didDisconnect`) and ignores stale callbacks after disconnect/reconnect.
    func observeLikeChanges(
        generation: Int,
        notificationCenter: NotificationCenter = .default,
        isConnectedCheck: (@MainActor (CarPlaySceneDelegate, Int) -> Bool)? = nil,
        onRefresh: (@MainActor (CarPlaySceneDelegate) -> Void)? = nil
    ) {
        if let observer = likeChangesObserver {
            likeChangesNotificationCenter.removeObserver(observer)
            likeChangesObserver = nil
        }
        likeChangesNotificationCenter = notificationCenter
        likeChangesObserver = notificationCenter.addObserver(
            forName: .primusePlaylistsDidChange,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let ids = note.userInfo?["ids"] as? [String]
            guard ids?.contains(MusicLibrary.likedSongsPlaylistID) ?? true else { return }
            Task { @MainActor [weak self] in
                guard let self,
                      (isConnectedCheck?(self, generation) ?? self.isConnected(generation: generation)) else { return }
                if let onRefresh {
                    onRefresh(self)
                } else {
                    self.refreshNowPlayingButtons()
                }
            }
        }
    }

    func removeNotificationObservers() {
        if let observer = likeChangesObserver {
            likeChangesNotificationCenter.removeObserver(observer)
        }
        likeChangesObserver = nil
        if let observer = spokenWordChangesObserver { NotificationCenter.default.removeObserver(observer) }
        spokenWordChangesObserver = nil
        if let observer = podcastChangesObserver { NotificationCenter.default.removeObserver(observer) }
        podcastChangesObserver = nil
        if let observer = smartPlaylistChangesObserver { NotificationCenter.default.removeObserver(observer) }
        smartPlaylistChangesObserver = nil
        if let observer = radioControlLayoutObserver { NotificationCenter.default.removeObserver(observer) }
        radioControlLayoutObserver = nil
    }
}
#endif
