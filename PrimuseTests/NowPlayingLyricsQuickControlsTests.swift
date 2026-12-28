import Foundation
import PrimuseKit
import Testing
@testable import Primuse

@Suite("NowPlaying lyrics quick controls")
struct NowPlayingLyricsQuickControlsTests {
    @Test("Maps vertical drag delta to bounded vocal mix preserving backing level")
    func verticalDragMapsVocalMix() {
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
    }

    @Test("Toggles lyrics translation bubble cleanly with and without bundled translations")
    func togglesTranslationBubble() {
        let enableWithoutBundled = NowPlayingLyricsQuickControlsPolicy.nextTranslationState(
            isEnabled: false,
            showsBundled: true,
            hasBundledTranslation: false
        )
        #expect(enableWithoutBundled.isEnabled)
        #expect(enableWithoutBundled.showsBundled)
        #expect(enableWithoutBundled.requestsSystemPreparation)

        let disableActiveMachine = NowPlayingLyricsQuickControlsPolicy.nextTranslationState(
            isEnabled: true,
            showsBundled: true,
            hasBundledTranslation: false
        )
        #expect(!disableActiveMachine.isEnabled)
        #expect(!disableActiveMachine.requestsSystemPreparation)

        let disableBundledOnly = NowPlayingLyricsQuickControlsPolicy.nextTranslationState(
            isEnabled: false,
            showsBundled: true,
            hasBundledTranslation: true
        )
        #expect(!disableBundledOnly.isEnabled)
        #expect(!disableBundledOnly.showsBundled)
        #expect(!disableBundledOnly.requestsSystemPreparation)
    }
}
