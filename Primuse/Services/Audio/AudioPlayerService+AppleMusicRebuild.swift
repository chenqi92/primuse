import Foundation
import PrimuseKit

extension AudioPlayerService {
    /// MusicKit lost the queue of this request: replacing it after a native
    /// transition, or resuming it, failed inside the system player, and every
    /// later `play()` fails the same way. Start the song again from Primuse's
    /// own queue at the position, the path a relaunch takes. Whether to do it
    /// now or on the next Play is `AppleMusicQueueRebuildPolicy`'s call.
    func rebuildLostAppleMusicQueue(requestID: UUID, position: TimeInterval) {
        guard isAppleMusicMode,
              activeAppleMusicRequestID == requestID,
              interruptionResumePolicy.playbackIsIntended,
              let song = currentSong else { return }
        plog("Apple Music queue rebuild song=\(song.id.prefix(8)) at \(String(format: "%.1f", position))s")
        restartAppleMusicPlayback(of: song, at: position, caller: "AppleMusicQueueRebuild")
    }

    /// Recreate Apple Music playback first, then apply the saved position when
    /// the mirror reports that it started.
    func restartAppleMusicPlayback(of song: Song, at position: TimeInterval, caller: String) {
        pendingAppleMusicRestoredPosition = (song.id, position)
        let resumeGeneration = playbackAdvancePolicy.generation
        Task { @MainActor [weak self] in
            guard let self,
                  self.playbackAdvancePolicy.generation == resumeGeneration,
                  self.interruptionResumePolicy.playbackIsIntended,
                  self.currentSong?.id == song.id else { return }
            await self.play(song: song, caller: caller)
        }
    }
}
