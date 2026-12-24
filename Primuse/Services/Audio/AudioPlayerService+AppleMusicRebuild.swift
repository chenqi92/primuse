import Foundation
import PrimuseKit

extension AudioPlayerService {
    /// MusicKit can play something the queue does not hold: an entry it only gives a name for, or a
    /// song under an identifier no row has. The screen follows it while the queue stays at its row.
    /// Whatever saves the queue or starts it again goes by that row, from its beginning unless both
    /// are the same song. Nil while `song` is the queue's own.
    func queueRow(behind song: Song) -> (song: Song, isSameSong: Bool)? {
        guard song.sourceID == AppleMusicLibraryService.systemSourceID,
              song.id != appleMusicImportedFilePlaybackSongID,
              let row = queuedSong(at: currentIndex), row.id != song.id else { return nil }
        if !AppleMusicLibraryService.isNameOnly(song) {
            guard isPrimuseManagingAppleMusicQueue else { return nil }
            // Until a start has gone through, the flag still belongs to the song before it.
            if let requestID = activeAppleMusicRequestID,
               AppServices.shared.appleMusic.playbackPhase(for: requestID) == .pending { return nil }
        }
        let shown = AppleMusicQueueFollower.Entry(
            id: "", song: AppleMusicLibraryRowIndex.identity(song), title: song.title, subtitle: song.artistName
        )
        return (row, shown.names(AppleMusicLibraryRowIndex.identity(row)))
    }

    /// The song and position the queue is saved with while `song` is on screen.
    func queuePlace(for song: Song) -> (song: Song, time: TimeInterval, duration: TimeInterval) {
        let time = isPlaying ? interpolatedTime() : currentTime
        guard let row = queueRow(behind: song) else { return (song, time, duration) }
        return (row.song, row.isSameSong ? time : 0, row.song.duration)
    }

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
    /// the mirror reports that it started. A song the queue does not hold gives
    /// way to the queue's row: by itself it could not be looked up, or would
    /// take the place of the queue.
    func restartAppleMusicPlayback(of song: Song, at position: TimeInterval, caller: String) {
        let row = queueRow(behind: song)
        let target = row?.song ?? song
        if row != nil { plog("Apple Music restart returns to the queue index=\(currentIndex)") }
        pendingAppleMusicRestoredPosition = (target.id, row?.isSameSong == false ? 0 : position)
        let resumeGeneration = playbackAdvancePolicy.generation
        Task { @MainActor [weak self] in
            guard let self,
                  self.playbackAdvancePolicy.generation == resumeGeneration,
                  self.interruptionResumePolicy.playbackIsIntended,
                  self.currentSong?.id == song.id else { return }
            await self.play(song: target, caller: caller)
        }
    }
}
