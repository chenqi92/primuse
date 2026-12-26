#if os(tvOS)
import Foundation
import PrimuseKit

extension TVStore {
    /// Reloads the active item onto the freshly rebuilt audio pipeline after
    /// `AVAudioSession.mediaServicesWereResetNotification`.
    func handleMediaServicesReset(shouldResume: Bool, position: Double) {
        guard !hasPendingSnapshotRecovery else { return }
        if isMedleyActive {
            guard let id = currentSongID, let slice = medleySlices[id] else { return }
            startMedleySelection(slice, at: position, autoPlay: shouldResume)
            return
        }
        if currentPodcastEpisodeID != nil {
            reloadCurrentPodcastEpisode(at: position, autoPlay: shouldResume)
            return
        }
        guard shouldResume, let id = currentSongID, let selected = song(id) else { return }
        startPlaying(selected, resumeTime: position, autoPlay: true, isRecovery: true)
    }
}
#endif
