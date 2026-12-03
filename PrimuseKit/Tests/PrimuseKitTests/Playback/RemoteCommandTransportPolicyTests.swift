import PrimuseKit
import Testing

@Suite("MediaRemote shuffle, repeat, and playback rate policy")
struct RemoteCommandTransportPolicyTests {
    @Test("Shuffle and repeat availability excludes live radio and spoken-word shuffle")
    func shuffleAndRepeatAvailability() {
        #expect(RemoteCommandTransportPolicy.canChangeShuffleMode(hasCurrentItem: true, isLiveRadio: false, isSpokenWord: false))
        #expect(!RemoteCommandTransportPolicy.canChangeShuffleMode(hasCurrentItem: false, isLiveRadio: false, isSpokenWord: false))
        #expect(!RemoteCommandTransportPolicy.canChangeShuffleMode(hasCurrentItem: true, isLiveRadio: true, isSpokenWord: false))
        #expect(!RemoteCommandTransportPolicy.canChangeShuffleMode(hasCurrentItem: true, isLiveRadio: false, isSpokenWord: true))

        #expect(RemoteCommandTransportPolicy.canChangeRepeatMode(hasCurrentItem: true, isLiveRadio: false))
        #expect(!RemoteCommandTransportPolicy.canChangeRepeatMode(hasCurrentItem: false, isLiveRadio: false))
        #expect(!RemoteCommandTransportPolicy.canChangeRepeatMode(hasCurrentItem: true, isLiveRadio: true))
    }

    @Test("Shuffle and repeat conversions round-trip accurately")
    func shuffleAndRepeatConversions() {
        #expect(RemoteCommandTransportPolicy.remoteShuffleType(shuffleEnabled: false) == .off)
        #expect(RemoteCommandTransportPolicy.remoteShuffleType(shuffleEnabled: true) == .items)
        #expect(!RemoteCommandTransportPolicy.shuffleEnabled(for: .off))
        #expect(RemoteCommandTransportPolicy.shuffleEnabled(for: .items))
        #expect(RemoteCommandTransportPolicy.shuffleEnabled(for: .collections))

        for mode in [RepeatMode.off, .one, .all] {
            let remote = RemoteCommandTransportPolicy.remoteRepeatType(for: mode)
            #expect(RemoteCommandTransportPolicy.repeatMode(for: remote) == mode)
        }
    }

    @Test("Playback rate command is limited to spoken word outside system audio, radio, Apple Music, and casting")
    func playbackRateAvailability() {
        #expect(RemoteCommandTransportPolicy.canChangePlaybackRate(
            hasCurrentItem: true,
            isLiveRadio: false,
            isAppleMusicMode: false,
            isCastingMode: false,
            isSystemAudioPlaybackActive: false,
            isSpokenWord: true
        ))
        #expect(!RemoteCommandTransportPolicy.canChangePlaybackRate(
            hasCurrentItem: false,
            isLiveRadio: false,
            isAppleMusicMode: false,
            isCastingMode: false,
            isSystemAudioPlaybackActive: false,
            isSpokenWord: true
        ))
        #expect(!RemoteCommandTransportPolicy.canChangePlaybackRate(
            hasCurrentItem: true,
            isLiveRadio: false,
            isAppleMusicMode: false,
            isCastingMode: false,
            isSystemAudioPlaybackActive: false,
            isSpokenWord: false
        ))
        #expect(!RemoteCommandTransportPolicy.canChangePlaybackRate(
            hasCurrentItem: true,
            isLiveRadio: false,
            isAppleMusicMode: false,
            isCastingMode: false,
            isSystemAudioPlaybackActive: true,
            isSpokenWord: true
        ))
        #expect(!RemoteCommandTransportPolicy.canChangePlaybackRate(
            hasCurrentItem: true,
            isLiveRadio: true,
            isAppleMusicMode: false,
            isCastingMode: false,
            isSystemAudioPlaybackActive: false,
            isSpokenWord: true
        ))
        #expect(!RemoteCommandTransportPolicy.canChangePlaybackRate(
            hasCurrentItem: true,
            isLiveRadio: false,
            isAppleMusicMode: true,
            isCastingMode: false,
            isSystemAudioPlaybackActive: false,
            isSpokenWord: true
        ))
        #expect(!RemoteCommandTransportPolicy.canChangePlaybackRate(
            hasCurrentItem: true,
            isLiveRadio: false,
            isAppleMusicMode: false,
            isCastingMode: true,
            isSystemAudioPlaybackActive: false,
            isSpokenWord: true
        ))
    }

    @Test("Playback rate sanitization rejects invalid values and clamps within supported bounds")
    func playbackRateSanitization() {
        #expect(RemoteCommandTransportPolicy.supportedPlaybackRates == [0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0, 2.5, 3.0])
        #expect(RemoteCommandTransportPolicy.supportedPlaybackRates.last == SpokenWordPlaybackRatePolicy.maximumRate)
        #expect(RemoteCommandTransportPolicy.sanitizedPlaybackRate(0) == nil)
        #expect(RemoteCommandTransportPolicy.sanitizedPlaybackRate(-1.0) == nil)
        #expect(RemoteCommandTransportPolicy.sanitizedPlaybackRate(.nan) == nil)
        #expect(RemoteCommandTransportPolicy.sanitizedPlaybackRate(.infinity) == nil)
        #expect(RemoteCommandTransportPolicy.sanitizedPlaybackRate(0.25) == 0.5)
        #expect(RemoteCommandTransportPolicy.sanitizedPlaybackRate(3.0) == 3.0)
        #expect(RemoteCommandTransportPolicy.sanitizedPlaybackRate(3.5) == 3.0)
        #expect(RemoteCommandTransportPolicy.sanitizedPlaybackRate(1.5) == 1.5)
    }
}
