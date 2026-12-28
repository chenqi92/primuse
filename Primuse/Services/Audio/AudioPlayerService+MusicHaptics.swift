import Foundation
import Observation
import PrimuseKit

extension AudioPlayerService {
    /// True when current playback runs through the local PCM effects graph and can drive Music Haptics.
    /// Audiobooks and podcasts never do: the spoken-word flag covers books and podcasts from the
    /// library, and a subscribed podcast episode stays excluded even if its classification says music.
    /// Ambient sounds (rain, white noise) don't either: they have no beat to follow, only a steady buzz.
    var canRunMusicHaptics: Bool {
        #if os(iOS)
        isPlaying
            && !isLoading
            && !currentItemIsSpokenWord
            && !currentItemIsAmbient
            && !PodcastPlaybackSong.isEpisode(currentSong)
            && !isAppleMusicMode
            && !isCastingMode
            && !isLiveRadio
            && !isSystemMediaPlaybackActive
            && !audioEngine.usesDSDCarrier
            && audioEngine.outputMode == .effects
        #else
        false
        #endif
    }

    func configureMusicHaptics() {
        musicHapticsEngine.attach(to: audioEngine, playerClock: { [weak self] in self?.currentTime ?? 0 })
        musicHapticsEngine.updateConfiguration(playbackSettings.musicHapticsConfiguration)
        syncMusicHapticsState()
        observeMusicHapticsSettings()
        observeMusicHapticsTrack()
    }

    func syncMusicHapticsState() {
        musicHapticsEngine.updateTrack(musicHapticsTrackInfo)
        musicHapticsEngine.setPlaybackEligible(canRunMusicHaptics)
    }

    func notifyMusicHapticsTrackChanged() {
        musicHapticsEngine.updateTrack(musicHapticsTrackInfo)
        musicHapticsEngine.startSong(id: currentSong?.id)
        syncMusicHapticsState()
    }

    /// Music Haptics tells quiet from loud by the song's own loud parts. A ReplayGain tag says from the
    /// first note how loud those are. ReplayGain and the equalizer turn the whole song up or down before it
    /// is analyzed, which must not make it pass for a quiet one, and a crossfade mixes the song before into
    /// it, which must not count at all.
    private var musicHapticsTrackInfo: MusicHapticsTrackInfo {
        let replayGainDB: Double = replayGainPlaybackInfo.appliedGainDB ?? 0
        return MusicHapticsTrackInfo(
            genreHint: MusicHapticsGenreHint.classify(genreTag: currentSong?.genre),
            trackGainDB: currentSong?.replayGainTrackGain,
            programGainDB: replayGainDB + equalizerService.songLevelChangeDB,
            isBlending: isCrossfading
        )
    }

    private func observeMusicHapticsSettings() {
        withObservationTracking {
            _ = playbackSettings.musicHapticsEnabled
            _ = playbackSettings.musicHapticsIntensity
            _ = playbackSettings.musicHapticsStyle
            _ = playbackSettings.musicHapticsCustomProfile
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.musicHapticsEngine.updateConfiguration(self.playbackSettings.musicHapticsConfiguration)
                self.syncMusicHapticsState()
                self.syncEffectsGraphExtras()
                self.reconcileAirPlaySampleBufferBackend()
                self.observeMusicHapticsSettings()
            }
        }
    }

    private func observeMusicHapticsTrack() {
        withObservationTracking {
            _ = musicHapticsTrackInfo
            // Changing the classification need not change the track or its genre.
            _ = currentItemIsSpokenWord
            _ = currentItemIsAmbient
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.syncMusicHapticsState()
                self.observeMusicHapticsTrack()
            }
        }
    }
}
