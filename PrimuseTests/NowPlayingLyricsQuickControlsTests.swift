import Foundation
import PrimuseKit
import Testing
@testable import Primuse

@Suite("NowPlaying lyrics quick controls")
struct NowPlayingLyricsQuickControlsTests {
    @Test("Maps vertical drag delta, track position, and rubber-band overscroll to bounded vocal mix")
    func verticalDragAndTrackMapVocalMix() {
        let base = KaraokeSingAlongMix(vocal: 0.5, backing: 0.85)
        let lowered = NowPlayingLyricsQuickControlsPolicy.draggedVocalLevel(
            startingAt: 1.0,
            translationY: 76,
            trackHeight: 152
        )
        #expect(abs(lowered - 0.5) < 0.001)
        #expect(NowPlayingLyricsQuickControlsPolicy.shouldAutoEnableSingAlong(forNormalizedLevel: lowered))

        let mix = NowPlayingLyricsQuickControlsPolicy.vocalMix(forNormalizedLevel: lowered, currentMix: base)
        #expect(abs(mix.vocal - 0.5) < 0.001)
        #expect(abs(mix.backing - 0.85) < 0.001)

        let raisedFromZero = NowPlayingLyricsQuickControlsPolicy.draggedVocalLevel(
            startingAt: 0.0,
            translationY: -152,
            trackHeight: 152
        )
        #expect(abs(raisedFromZero - 1.0) < 0.001)

        let clampedBottom = NowPlayingLyricsQuickControlsPolicy.draggedVocalLevel(
            startingAt: 0.2,
            translationY: 400,
            trackHeight: 152
        )
        #expect(clampedBottom == 0)

        let clampedTop = NowPlayingLyricsQuickControlsPolicy.draggedVocalLevel(
            startingAt: 0.8,
            translationY: -400,
            trackHeight: 152
        )
        #expect(clampedTop == 1)
        #expect(!NowPlayingLyricsQuickControlsPolicy.shouldAutoEnableSingAlong(forNormalizedLevel: clampedTop))

        #expect(NowPlayingLyricsQuickControlsPolicy.normalizedTrackLevel(locationY: 0, trackHeight: 152) == 1)
        #expect(NowPlayingLyricsQuickControlsPolicy.normalizedTrackLevel(locationY: 152, trackHeight: 152) == 0)
        #expect(abs(NowPlayingLyricsQuickControlsPolicy.normalizedTrackLevel(locationY: 76, trackHeight: 152) - 0.5) < 0.001)
        #expect(NowPlayingLyricsQuickControlsPolicy.normalizedTrackLevel(locationY: -30, trackHeight: 152) == 1)
        #expect(NowPlayingLyricsQuickControlsPolicy.normalizedTrackLevel(locationY: 220, trackHeight: 152) == 0)

        #expect(NowPlayingLyricsQuickControlsPolicy.rubberBandOverscroll(unclampedLevel: 0.5) == 0)
        #expect(NowPlayingLyricsQuickControlsPolicy.rubberBandOverscroll(unclampedLevel: 0.0) == 0)
        #expect(NowPlayingLyricsQuickControlsPolicy.rubberBandOverscroll(unclampedLevel: 1.0) == 0)
        let topSmall = NowPlayingLyricsQuickControlsPolicy.rubberBandOverscroll(unclampedLevel: 1.2, maxStretch: 14)
        let topLarge = NowPlayingLyricsQuickControlsPolicy.rubberBandOverscroll(unclampedLevel: 2.0, maxStretch: 14)
        #expect(topSmall > 0 && topLarge > topSmall && topLarge < 14)
        let bottomSmall = NowPlayingLyricsQuickControlsPolicy.rubberBandOverscroll(unclampedLevel: -0.2, maxStretch: 14)
        let bottomLarge = NowPlayingLyricsQuickControlsPolicy.rubberBandOverscroll(unclampedLevel: -1.0, maxStretch: 14)
        #expect(bottomSmall < 0 && bottomLarge < bottomSmall && bottomLarge > -14)
    }

    @Test("Mic tap decision routes Quick-Sing finish, native model/Hi-Fi prompts, retry, and slider toggle")
    func micTapDecisionCoversQuickSingAndNativePrompts() {
        #expect(
            NowPlayingLyricsQuickControlsPolicy.tapDecision(
                isQuickSingActive: true,
                isSingAlongEnabled: false,
                isSliderExpanded: false,
                model: .notDownloaded,
                availability: .available,
                phase: .off
            ) == .finishQuickSing
        )

        #expect(
            NowPlayingLyricsQuickControlsPolicy.tapDecision(
                isQuickSingActive: false,
                isSingAlongEnabled: false,
                isSliderExpanded: false,
                model: .notDownloaded,
                availability: .available,
                phase: .off
            ) == .confirmModelDownload
        )

        #expect(
            NowPlayingLyricsQuickControlsPolicy.tapDecision(
                isQuickSingActive: false,
                isSingAlongEnabled: false,
                isSliderExpanded: false,
                model: .ready,
                availability: .highFidelityOutput,
                phase: .off
            ) == .promptEffectsOutput
        )

        #expect(
            NowPlayingLyricsQuickControlsPolicy.tapDecision(
                isQuickSingActive: false,
                isSingAlongEnabled: true,
                isSliderExpanded: false,
                model: .ready,
                availability: .available,
                phase: .songFailed
            ) == .retrySeparation
        )

        #expect(
            NowPlayingLyricsQuickControlsPolicy.tapDecision(
                isQuickSingActive: false,
                isSingAlongEnabled: false,
                isSliderExpanded: false,
                model: .ready,
                availability: .appleMusic,
                phase: .off
            ) == .presentUnavailable(.appleMusic)
        )

        #expect(
            NowPlayingLyricsQuickControlsPolicy.tapDecision(
                isQuickSingActive: false,
                isSingAlongEnabled: false,
                isSliderExpanded: false,
                model: .ready,
                availability: .available,
                phase: .off
            ) == .enableAndExpandSlider
        )

        #expect(
            NowPlayingLyricsQuickControlsPolicy.tapDecision(
                isQuickSingActive: false,
                isSingAlongEnabled: true,
                isSliderExpanded: false,
                model: .ready,
                availability: .available,
                phase: .active
            ) == .expandSlider
        )

        #expect(
            NowPlayingLyricsQuickControlsPolicy.tapDecision(
                isQuickSingActive: false,
                isSingAlongEnabled: true,
                isSliderExpanded: true,
                model: .ready,
                availability: .available,
                phase: .active
            ) == .collapseAndDisable
        )
    }

    @Test("Mic scrub start supports upward drag from off/zero, downward drag from full, and native model/Hi-Fi gates")
    func micScrubSupportsUpwardFromOffAndZeroAndDownwardFromFull() {
        let upwardFromOffWithZeroStored = NowPlayingLyricsQuickControlsPolicy.scrubStartDecision(
            isSingAlongEnabled: false,
            currentMix: KaraokeSingAlongMix(vocal: 0, backing: 1),
            initialTranslationY: -12,
            model: .ready,
            availability: .available
        )
        #expect(upwardFromOffWithZeroStored == .beginScrub(startLevel: 0, autoEnableImmediately: true))

        let upwardFromOffWithFullStored = NowPlayingLyricsQuickControlsPolicy.scrubStartDecision(
            isSingAlongEnabled: false,
            currentMix: KaraokeSingAlongMix(vocal: 1, backing: 1),
            initialTranslationY: -12,
            model: .ready,
            availability: .available
        )
        #expect(
            upwardFromOffWithFullStored
                == .beginScrub(startLevel: KaraokeSingAlongPreset.guide.mix.vocal, autoEnableImmediately: true)
        )

        let downwardFromOff = NowPlayingLyricsQuickControlsPolicy.scrubStartDecision(
            isSingAlongEnabled: false,
            currentMix: KaraokeSingAlongMix(vocal: 0, backing: 1),
            initialTranslationY: 16,
            model: .ready,
            availability: .available
        )
        #expect(downwardFromOff == .beginScrub(startLevel: 1.0, autoEnableImmediately: false))

        let upwardFromActiveZero = NowPlayingLyricsQuickControlsPolicy.scrubStartDecision(
            isSingAlongEnabled: true,
            currentMix: KaraokeSingAlongMix(vocal: 0, backing: 0.9),
            initialTranslationY: -20,
            model: .ready,
            availability: .available
        )
        #expect(upwardFromActiveZero == .beginScrub(startLevel: 0, autoEnableImmediately: false))

        let unconfirmedDownload = NowPlayingLyricsQuickControlsPolicy.scrubStartDecision(
            isSingAlongEnabled: false,
            currentMix: KaraokeSingAlongMix(vocal: 0, backing: 1),
            initialTranslationY: -12,
            model: .notDownloaded,
            availability: .available
        )
        #expect(unconfirmedDownload == .confirmModelDownload)

        let hiFiOutput = NowPlayingLyricsQuickControlsPolicy.scrubStartDecision(
            isSingAlongEnabled: false,
            currentMix: KaraokeSingAlongMix(vocal: 0, backing: 1),
            initialTranslationY: 14,
            model: .ready,
            availability: .highFidelityOutput
        )
        #expect(hiFiOutput == .promptEffectsOutput)
    }
}
