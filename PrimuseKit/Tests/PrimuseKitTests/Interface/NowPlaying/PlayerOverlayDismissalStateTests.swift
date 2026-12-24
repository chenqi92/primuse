import Testing
@testable import PrimuseKit

@Suite("Player overlay dismissal state")
struct PlayerOverlayDismissalStateTests {
    @Test("Current dismissal completion closes the overlay")
    func currentCompletionSucceeds() {
        var state = PlayerOverlayDismissalState()
        let generation = state.begin()

        #expect(state.isDismissing)
        let didComplete = state.complete(generation: generation)
        #expect(didComplete)
        #expect(!state.isDismissing)
    }

    @Test("System interruption invalidates an in-flight completion")
    func interruptionInvalidatesCompletion() {
        var state = PlayerOverlayDismissalState()
        let interruptedGeneration = state.begin()

        state.cancelForSystemInterruption()

        #expect(!state.isDismissing)
        let didComplete = state.complete(generation: interruptedGeneration)
        #expect(!didComplete)
    }

    @Test("A new dismissal rejects completion from the previous generation")
    func newerDismissalRejectsOldCompletion() {
        var state = PlayerOverlayDismissalState()
        let firstGeneration = state.begin()
        state.cancelForSystemInterruption()
        let secondGeneration = state.begin()

        let didCompleteFirst = state.complete(generation: firstGeneration)
        let didCompleteSecond = state.complete(generation: secondGeneration)
        #expect(!didCompleteFirst)
        #expect(didCompleteSecond)
    }
}

@Suite("Player overlay deferred content policy")
struct PlayerOverlayDeferredContentPolicyTests {
    @Test("Deferred work waits for a visible active presentation")
    func waitsForVisiblePresentation() {
        #expect(!allowsLoading(isVisible: false))
        #expect(!allowsLoading(isSceneActive: false))
        #expect(!allowsLoading(isPresented: false))
        #expect(allowsLoading())
    }

    @Test("Dismissal rejects a stale entrance completion")
    func dismissalRejectsCompletion() {
        #expect(!allowsLoading(isDismissing: true))
    }

    private func allowsLoading(
        isPresented: Bool = true,
        isSceneActive: Bool = true,
        isVisible: Bool = true,
        isDismissing: Bool = false
    ) -> Bool {
        PlayerOverlayDeferredContentPolicy.allowsLoading(
            isPresented: isPresented,
            isSceneActive: isSceneActive,
            isVisible: isVisible,
            isDismissing: isDismissing
        )
    }
}

@Suite("Now Playing dismiss gesture policy")
struct NowPlayingDismissGesturePolicyTests {
    @Test("Downward top swipe dismisses in portrait and landscape coordinates")
    func topSwipeDismisses() {
        #expect(
            NowPlayingDismissGesturePolicy.shouldDismissFromTop(
                startY: 76,
                translationX: 4,
                translationY: 420,
                predictedEndTranslationY: 520
            )
        )
        #expect(
            NowPlayingDismissGesturePolicy.shouldDismissFromTop(
                startY: 36,
                translationX: -3,
                translationY: 180,
                predictedEndTranslationY: 240
            )
        )
    }

    @Test("Top swipe rejects content scrolling and sideways movement")
    func topSwipeRejectsInvalidStartsAndDirections() {
        #expect(
            !NowPlayingDismissGesturePolicy.shouldDismissFromTop(
                startY: 220,
                translationX: 0,
                translationY: 300,
                predictedEndTranslationY: 420
            )
        )
        #expect(
            !NowPlayingDismissGesturePolicy.shouldDismissFromTop(
                startY: 70,
                translationX: 180,
                translationY: 80,
                predictedEndTranslationY: 400
            )
        )
        #expect(
            !NowPlayingDismissGesturePolicy.shouldDismissFromTop(
                startY: 70,
                translationX: 0,
                translationY: -180,
                predictedEndTranslationY: -260
            )
        )
    }

    @Test("Player artwork can extend the downward dismissal start region")
    func artworkRegionCanDismiss() {
        #expect(
            NowPlayingDismissGesturePolicy.shouldDismissFromTop(
                startY: 360,
                translationX: 4,
                translationY: 180,
                predictedEndTranslationY: 260,
                maximumStartY: 480
            )
        )
        #expect(
            !NowPlayingDismissGesturePolicy.shouldDismissFromTop(
                startY: 500,
                translationX: 4,
                translationY: 180,
                predictedEndTranslationY: 260,
                maximumStartY: 480
            )
        )
    }

    @Test("Pushing the card back up keeps the player open however far it was pulled", arguments: [140.0, 300, 620])
    func upwardReleaseStaysOpen(translation: Double) {
        func dismisses(projected: Double) -> Bool {
            NowPlayingDismissGesturePolicy.shouldDismissFromTop(
                startY: 200, translationX: 3, translationY: translation,
                predictedEndTranslationY: translation + projected, maximumStartY: 500
            )
        }
        #expect(!dismisses(projected: -400))
        #expect(!dismisses(projected: -60))
        // A finger that merely rests or trembles on the way down still lets go of the card.
        #expect(dismisses(projected: -20))
        #expect(dismisses(projected: 0))
        #expect(dismisses(projected: 250))
    }

    @Test("Leading-edge right swipe dismisses without accepting content drags")
    func leadingEdgeSwipeDismisses() {
        #expect(
            NowPlayingDismissGesturePolicy.shouldDismissFromLeadingEdge(
                startX: 12,
                translationX: 130,
                translationY: 8,
                predictedEndTranslationX: 180
            )
        )
        #expect(
            !NowPlayingDismissGesturePolicy.shouldDismissFromLeadingEdge(
                startX: 80,
                translationX: 180,
                translationY: 0,
                predictedEndTranslationX: 240
            )
        )
        #expect(
            !NowPlayingDismissGesturePolicy.shouldDismissFromLeadingEdge(
                startX: 12,
                translationX: 70,
                translationY: 140,
                predictedEndTranslationX: 360
            )
        )
    }

    @Test("Leading-edge translation follows the logical layout direction")
    func leadingEdgeTranslationSupportsRTL() {
        #expect(NowPlayingDismissGesturePolicy.translationTowardCenter(
            translationX: 120,
            layoutIsRightToLeft: false
        ) == 120)
        #expect(NowPlayingDismissGesturePolicy.translationTowardCenter(
            translationX: -120,
            layoutIsRightToLeft: true
        ) == 120)
        #expect(NowPlayingDismissGesturePolicy.distanceFromLeadingEdge(
            startX: 378,
            containerWidth: 390,
            layoutIsRightToLeft: true
        ) == 12)
    }

    @Test("Invalid drag samples do not request an interactive snap-back")
    func invalidInteractiveSamplesAreIgnored() {
        #expect(NowPlayingDismissGesturePolicy.topInteractiveTranslation(
            startY: 70,
            translationX: 90,
            translationY: 40
        ) == nil)
        #expect(NowPlayingDismissGesturePolicy.topInteractiveTranslation(
            startY: 139,
            translationX: 3,
            translationY: 40
        ) == 40)
        #expect(NowPlayingDismissGesturePolicy.leadingInteractiveTranslation(
            startDistanceFromLeadingEdge: 25,
            translationTowardCenter: 80,
            translationY: 2
        ) == nil)
    }

    @Test("A drag resolves to one dominant dismissal axis")
    func dragAxisUsesTheDominantEligibleDirection() {
        #expect(NowPlayingDismissGesturePolicy.recognizedAxis(
            startY: 60,
            startDistanceFromLeadingEdge: 120,
            translationTowardCenter: 8,
            translationY: 40
        ) == .vertical)
        #expect(NowPlayingDismissGesturePolicy.recognizedAxis(
            startY: 220,
            startDistanceFromLeadingEdge: 12,
            translationTowardCenter: 40,
            translationY: 8
        ) == .horizontal)
        #expect(NowPlayingDismissGesturePolicy.recognizedAxis(
            startY: 60,
            startDistanceFromLeadingEdge: 12,
            translationTowardCenter: 20,
            translationY: 20
        ) == nil)
    }

    @Test("A pull on the record rack turns records, wherever on the page it starts")
    func recordRackKeepsVerticalDrags() {
        // Duo inner display held sideways: the queue pane is inside the top 62 % that closes the player.
        let limit = 626 * 0.62
        for startY in [120.0, 250, 380] {
            func axis(_ startsOnRecordRack: Bool, x: Double, y: Double, edge: Double = 640) -> NowPlayingDismissGesturePolicy.Axis? {
                NowPlayingDismissGesturePolicy.recognizedAxis(
                    startY: startY, startDistanceFromLeadingEdge: edge, translationTowardCenter: x, translationY: y,
                    verticalStartMaximumY: limit, startsOnRecordRack: startsOnRecordRack
                )
            }
            #expect(axis(false, x: 2, y: 40) == .vertical)
            #expect(axis(true, x: 2, y: 40) == nil)
            #expect(axis(true, x: 2, y: 400) == nil)
            #expect(axis(true, x: 2, y: -40) == nil)
            #expect(axis(true, x: 40, y: 4, edge: 12) == .horizontal)
        }
    }
}

@Suite("Player overlay residency")
struct PlayerOverlayResidencyPolicyTests {
    @Test("Stays resident only while something non-video is loaded")
    func residencyRequiresAnItemAndNoMusicVideo() {
        #expect(PlayerOverlayResidencyPolicy.allowsResidency(hasCurrentItem: true, isMusicVideoActive: false))
        #expect(!PlayerOverlayResidencyPolicy.allowsResidency(hasCurrentItem: false, isMusicVideoActive: false))
        #expect(!PlayerOverlayResidencyPolicy.allowsResidency(hasCurrentItem: true, isMusicVideoActive: true))
        #expect(!PlayerOverlayResidencyPolicy.allowsResidency(hasCurrentItem: false, isMusicVideoActive: true))
    }

    @Test("A memory warning or the background takes a collapsed player away and keeps an open one")
    func memoryReliefKeepsOnlyAnOpenPlayer() {
        #expect(PlayerOverlayResidencyPolicy.survivesMemoryRelief(isPresented: true))
        #expect(!PlayerOverlayResidencyPolicy.survivesMemoryRelief(isPresented: false))
    }
}
