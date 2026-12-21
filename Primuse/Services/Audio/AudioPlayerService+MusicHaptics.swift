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
        musicHapticsEngine.attach(to: audioEngine)
        musicHapticsEngine.updateConfiguration(playbackSettings.musicHapticsConfiguration)
        musicHapticsEngine.updateTrackGenre(currentSong?.genre)
        syncMusicHapticsState()
        observeMusicHapticsSettings()
        observeMusicHapticsTrack()
    }

    func syncMusicHapticsState() {
        musicHapticsEngine.updateTrackGenre(currentSong?.genre)
        musicHapticsEngine.setPlaybackEligible(canRunMusicHaptics)
    }

    func notifyMusicHapticsTrackChanged() {
        musicHapticsEngine.updateTrackGenre(currentSong?.genre)
        musicHapticsEngine.handleDiscontinuity()
        syncMusicHapticsState()
    }

    private func observeMusicHapticsSettings() {
        withObservationTracking {
            _ = playbackSettings.musicHapticsEnabled
            _ = playbackSettings.musicHapticsIntensity
            _ = playbackSettings.musicHapticsStyle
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
            _ = currentSong?.genre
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
