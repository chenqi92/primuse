import Foundation
import Testing
@testable import PrimuseKit

struct NowPlayingInteractionPolicyTests {
    @Test func lyricSeekingRequiresTheToggleAndSynchronizedTiming() {
        #expect(NowPlayingInteractionPolicy.shouldSeekFromLyricTap(
            settingEnabled: true,
            lineIsSynchronized: true
        ))
        #expect(!NowPlayingInteractionPolicy.shouldSeekFromLyricTap(
            settingEnabled: false,
            lineIsSynchronized: true
        ))
        #expect(!NowPlayingInteractionPolicy.shouldSeekFromLyricTap(
            settingEnabled: true,
            lineIsSynchronized: false
        ))
    }

    @Test func scrubPreviewClampsToTheTrackAndRejectsInvalidGeometry() {
        #expect(NowPlayingInteractionPolicy.scrubValue(
            location: 25,
            trackWidth: 100,
            duration: 200
        ) == 50)
        #expect(NowPlayingInteractionPolicy.scrubValue(
            location: -20,
            trackWidth: 100,
            duration: 200
        ) == 0)
        #expect(NowPlayingInteractionPolicy.scrubValue(
            location: 120,
            trackWidth: 100,
            duration: 200
        ) == 200)
        #expect(NowPlayingInteractionPolicy.scrubValue(
            location: 20,
            trackWidth: 0,
            duration: 200
        ) == nil)
    }

    @Test func onlyAnIntentionalHorizontalDragBeginsScrubbing() {
        #expect(NowPlayingInteractionPolicy.scrubGestureIntent(
            currentIntent: .undecided,
            horizontalTranslation: 0,
            verticalTranslation: 0
        ) == .undecided)
        #expect(NowPlayingInteractionPolicy.scrubGestureIntent(
            currentIntent: .undecided,
            horizontalTranslation: 6,
            verticalTranslation: 0
        ) == .undecided)
        #expect(NowPlayingInteractionPolicy.scrubGestureIntent(
            currentIntent: .undecided,
            horizontalTranslation: 10,
            verticalTranslation: 24
        ) == .vertical)
        #expect(NowPlayingInteractionPolicy.scrubGestureIntent(
            currentIntent: .undecided,
            horizontalTranslation: 24,
            verticalTranslation: 10
        ) == .horizontal)
        #expect(NowPlayingInteractionPolicy.scrubGestureIntent(
            currentIntent: .undecided,
            horizontalTranslation: 10,
            verticalTranslation: 9
        ) == .vertical)
    }

    @Test func scrubGestureDirectionLocksForTheWholeGesture() {
        #expect(NowPlayingInteractionPolicy.scrubGestureIntent(
            currentIntent: .vertical,
            horizontalTranslation: 80,
            verticalTranslation: 1
        ) == .vertical)
        #expect(NowPlayingInteractionPolicy.scrubGestureIntent(
            currentIntent: .horizontal,
            horizontalTranslation: 1,
            verticalTranslation: 80
        ) == .horizontal)
    }

    @Test func scrubCommitsOnlyToTheTrackWhereTheDragStarted() {
        #expect(NowPlayingInteractionPolicy.shouldCommitScrub(
            intent: .horizontal,
            startedInteractionID: "song-a",
            currentInteractionID: "song-a"
        ))
        #expect(!NowPlayingInteractionPolicy.shouldCommitScrub(
            intent: .horizontal,
            startedInteractionID: "song-a",
            currentInteractionID: "song-b"
        ))
        #expect(!NowPlayingInteractionPolicy.shouldCommitScrub(
            intent: .vertical,
            startedInteractionID: "song-a",
            currentInteractionID: "song-a"
        ))
        #expect(NowPlayingInteractionPolicy.minimumScrubHitTargetSize >= 44)
    }

    @Test func persistentScrubSessionCommitsTheFinalDragPosition() {
        var session = ProgressScrubSession(interactionID: "song-a")
        session.update(
            horizontalTranslation: 40,
            verticalTranslation: 2,
            location: 40,
            trackWidth: 100,
            duration: 200
        )

        #expect(session.intent == .horizontal)
        #expect(session.preview == 80)
        #expect(session.committedValue(
            currentInteractionID: "song-a",
            horizontalTranslation: 70,
            verticalTranslation: 3,
            location: 70,
            trackWidth: 100,
            duration: 200
        ) == 140)
    }

    @Test func scrubPositionStaysAnchoredWhenThePlayerMoves() {
        var session = ProgressScrubSession(interactionID: "song-a")
        session.update(horizontalTranslation: 0, verticalTranslation: 0,
                       location: 65, trackWidth: 100, duration: 200)
        session.update(horizontalTranslation: 10, verticalTranslation: 1,
                       location: 0, trackWidth: 100, duration: 200)
        #expect(session.preview == 150)
        #expect(session.committedValue(currentInteractionID: "song-a",
            horizontalTranslation: 20, verticalTranslation: 2,
            location: -30, trackWidth: 100, duration: 200) == 170)
    }

    @Test func swipeFromTheLeadingEdgeAcrossTheTrackNeverSeeks() {
        var session = ProgressScrubSession(interactionID: "song-a", startsAtLeadingEdge: true)
        session.update(horizontalTranslation: 0, verticalTranslation: 0,
                       location: 4, trackWidth: 300, duration: 200)
        session.update(horizontalTranslation: 120, verticalTranslation: 3,
                       location: 124, trackWidth: 300, duration: 200)
        #expect(session.preview == nil)
        #expect(session.committedValue(currentInteractionID: "song-a",
            horizontalTranslation: 200, verticalTranslation: 4,
            location: 204, trackWidth: 300, duration: 200) == nil)
    }

    /// iPhone 竖屏:播放页 402 点宽,进度条从 26 点到 376 点。歌刚开始时播放头落在左边沿防误触那一条里。
    @Test func dragThatStartsOnThePlayheadNearTheLeadingEdgeMovesFromThePlayhead() throws {
        let trackMinX = 26.0, trackWidth = 350.0, duration = 270.0, playhead = 3.0
        let startX = 34.0
        #expect(NowPlayingInteractionPolicy.startsAtLeadingEdge(startX: startX, containerWidth: 402, layoutIsRightToLeft: false))
        #expect(NowPlayingInteractionPolicy.startsOnPlayhead(
            touchX: startX - trackMinX, trackWidth: trackWidth, value: playhead, duration: duration))

        var session = ProgressScrubSession(interactionID: "song-a", startsAtLeadingEdge: true, playheadAnchor: playhead)
        session.update(horizontalTranslation: 0, verticalTranslation: 0,
                       location: startX - trackMinX, trackWidth: trackWidth, duration: duration)
        session.update(horizontalTranslation: 10, verticalTranslation: 1,
                       location: startX - trackMinX + 10, trackWidth: trackWidth, duration: duration)
        let expected = playhead + 10 / trackWidth * duration
        let preview = try #require(session.preview)
        #expect(abs(preview - expected) < 0.000_1)
        let committed = try #require(session.committedValue(currentInteractionID: "song-a",
            horizontalTranslation: 10, verticalTranslation: 1,
            location: startX - trackMinX + 10, trackWidth: trackWidth, duration: duration))
        #expect(abs(committed - expected) < 0.000_1)
    }

    @Test func swipeFromTheLeadingEdgeAwayFromThePlayheadStillNeverSeeks() {
        #expect(!NowPlayingInteractionPolicy.startsOnPlayhead(touchX: 4, trackWidth: 350, value: 135, duration: 270))
        var session = ProgressScrubSession(interactionID: "song-a", startsAtLeadingEdge: true, playheadAnchor: nil)
        session.update(horizontalTranslation: 0, verticalTranslation: 0, location: 4, trackWidth: 350, duration: 270)
        session.update(horizontalTranslation: 120, verticalTranslation: 3, location: 124, trackWidth: 350, duration: 270)
        #expect(session.preview == nil)
        #expect(session.committedValue(currentInteractionID: "song-a", horizontalTranslation: 200,
            verticalTranslation: 4, location: 204, trackWidth: 350, duration: 270) == nil)
    }

    @Test func playheadHitAreaIsHalfTheMinimumTargetAndRelativeScrubStaysInTheSong() {
        // 播放头在 175 点(整首一半)。
        #expect(NowPlayingInteractionPolicy.startsOnPlayhead(touchX: 197, trackWidth: 350, value: 135, duration: 270))
        #expect(!NowPlayingInteractionPolicy.startsOnPlayhead(touchX: 197.5, trackWidth: 350, value: 135, duration: 270))
        #expect(!NowPlayingInteractionPolicy.startsOnPlayhead(touchX: 10, trackWidth: 350, value: 3, duration: 0))
        #expect(NowPlayingInteractionPolicy.relativeScrubValue(
            from: 3, horizontalTranslation: -80, trackWidth: 350, duration: 270) == 0)
        #expect(NowPlayingInteractionPolicy.relativeScrubValue(
            from: 260, horizontalTranslation: 80, trackWidth: 350, duration: 270) == 270)

        // 按住播放头稍微一拖只挪一点,不先跳到手指底下。
        var session = ProgressScrubSession(interactionID: "song-a", playheadAnchor: 135)
        session.update(horizontalTranslation: 0, verticalTranslation: 0, location: 190, trackWidth: 350, duration: 270)
        session.update(horizontalTranslation: 9, verticalTranslation: 0, location: 199, trackWidth: 350, duration: 270)
        #expect(session.preview.map { abs($0 - (135 + 9.0 / 350 * 270)) < 0.000_1 } == true)
    }

    @Test func leadingEdgeGuardFollowsLayoutDirection() {
        #expect(NowPlayingInteractionPolicy.startsAtLeadingEdge(startX: 30, containerWidth: 390, layoutIsRightToLeft: false))
        #expect(!NowPlayingInteractionPolicy.startsAtLeadingEdge(startX: 60, containerWidth: 390, layoutIsRightToLeft: false))
        #expect(NowPlayingInteractionPolicy.startsAtLeadingEdge(startX: 370, containerWidth: 390, layoutIsRightToLeft: true))
        #expect(!NowPlayingInteractionPolicy.startsAtLeadingEdge(startX: 30, containerWidth: 390, layoutIsRightToLeft: true))
        #expect(!NowPlayingInteractionPolicy.startsAtLeadingEdge(startX: 10, containerWidth: 0, layoutIsRightToLeft: false))
    }

    @Test func downwardSwipeCannotSeekEvenWhenTheTrackMovesUnderTheTouch() {
        var session = ProgressScrubSession(interactionID: "song-a")
        session.update(horizontalTranslation: 0, verticalTranslation: 0,
                       location: 5, trackWidth: 100, duration: 200)
        session.update(horizontalTranslation: 2, verticalTranslation: 20,
                       location: 0, trackWidth: 100, duration: 200)
        session.update(horizontalTranslation: 40, verticalTranslation: 60,
                       location: -10, trackWidth: 100, duration: 200)
        #expect(session.preview == nil)
        #expect(session.committedValue(currentInteractionID: "song-a",
            horizontalTranslation: 50, verticalTranslation: 60,
            location: 0, trackWidth: 100, duration: 200) == nil)
    }

    @Test func touchAndSmallJitterDoNotSeek() {
        var session = ProgressScrubSession(interactionID: "song-a")
        session.update(horizontalTranslation: 0, verticalTranslation: 0,
                       location: 0, trackWidth: 100, duration: 200)
        #expect(session.preview == nil)
        #expect(session.committedValue(currentInteractionID: "song-a",
            horizontalTranslation: 3, verticalTranslation: 2,
            location: 3, trackWidth: 100, duration: 200) == nil)
    }

    @Test func downwardDismissalCancelsAnInitialSidewaysMovement() {
        var session = ProgressScrubSession(interactionID: "song-a")
        session.update(horizontalTranslation: 10, verticalTranslation: 1,
                       location: 10, trackWidth: 100, duration: 200)
        #expect(session.preview == 20)
        #expect(session.committedValue(currentInteractionID: "song-a",
            horizontalTranslation: 10, verticalTranslation: 60,
            location: 0, trackWidth: 100, duration: 200) == nil)
        session.update(horizontalTranslation: 10, verticalTranslation: 60,
                       location: 0, trackWidth: 100, duration: 200)
        #expect(session.preview == nil)
        session.update(horizontalTranslation: 80, verticalTranslation: 60,
                       location: 80, trackWidth: 100, duration: 200)
        #expect(session.preview == nil)
        #expect(session.committedValue(currentInteractionID: "song-a",
            horizontalTranslation: 80, verticalTranslation: 60,
            location: 80, trackWidth: 100, duration: 200) == nil)
    }

    /// Mac:鼠标点进度条就跳到那里,点在播放头旁边也按点的位置算;手机上点一下仍然不跳。
    @Test func aMouseClickSeeksWhereAFingerTapDoesNot() {
        func click(_ session: ProgressScrubSession, at location: Double, dx: Double = 0, dy: Double = 0,
                   track: String? = "song-a") -> TimeInterval? {
            var session = session
            session.update(horizontalTranslation: dx, verticalTranslation: dy,
                           location: location, trackWidth: 100, duration: 200)
            #expect(session.preview == nil, "Nothing moves until the button is released")
            return session.committedValue(currentInteractionID: track, horizontalTranslation: dx, verticalTranslation: dy,
                                          location: location, trackWidth: 100, duration: 200)
        }
        let mouse = ProgressScrubSession(interactionID: "song-a", seeksOnClick: true)
        #expect(click(mouse, at: 65) == 130)
        #expect(click(mouse, at: 63, dx: 3, dy: 2) == 126, "A slightly shaky click is still a click")
        #expect(click(ProgressScrubSession(interactionID: "song-a", playheadAnchor: 100, seeksOnClick: true), at: 60) == 120)
        #expect(click(mouse, at: 65, track: "song-b") == nil, "The track changed under the pointer")
        #expect(click(mouse, at: 65, dy: 30) == nil, "Dragged away from the bar")
        #expect(click(ProgressScrubSession(interactionID: "song-a"), at: 65) == nil)
    }

    @Test func persistentScrubSessionRejectsAReplacementTrack() {
        var session = ProgressScrubSession(interactionID: "song-a")
        session.update(
            horizontalTranslation: 40,
            verticalTranslation: 2,
            location: 40,
            trackWidth: 100,
            duration: 200
        )

        session.update(
            horizontalTranslation: 70,
            verticalTranslation: 3,
            location: 70,
            trackWidth: 100,
            duration: 200
        )
        #expect(session.interactionID == "song-a")
        #expect(session.committedValue(
            currentInteractionID: "song-b",
            horizontalTranslation: 70,
            verticalTranslation: 3,
            location: 70,
            trackWidth: 100,
            duration: 200
        ) == nil)
    }

    @Test func accessibilityAdjustmentUsesBoundedStepsAndClampsOnce() {
        #expect(NowPlayingInteractionPolicy.accessibilityStep(for: 60) == 5)
        #expect(NowPlayingInteractionPolicy.accessibilityStep(for: 400) == 20)
        #expect(NowPlayingInteractionPolicy.accessibilityStep(for: 4_000) == 30)
        #expect(NowPlayingInteractionPolicy.adjustedPlaybackTime(
            currentTime: 98,
            duration: 100,
            incrementing: true
        ) == 100)
        #expect(NowPlayingInteractionPolicy.adjustedPlaybackTime(
            currentTime: 2,
            duration: 100,
            incrementing: false
        ) == 0)
    }

    @Test func rtlTrackCoordinatesAndTranslationAdvanceWhenDraggingLeft() {
        // Track spans physical X = 20...220 (width 200). In RTL, 0:00 sits at maxX (220) and 100% at minX (20).
        let rightEdgeLocal = NowPlayingInteractionPolicy.localTrackPosition(
            globalX: 220, trackMinX: 20, trackMaxX: 220, isRightToLeft: true
        )
        #expect(rightEdgeLocal == 0)
        #expect(NowPlayingInteractionPolicy.startsOnPlayhead(
            touchX: rightEdgeLocal, trackWidth: 200, value: 0, duration: 200
        ))

        let logicalLeftDrag = NowPlayingInteractionPolicy.logicalHorizontalTranslation(-50, isRightToLeft: true)
        #expect(logicalLeftDrag == 50)

        var session = ProgressScrubSession(interactionID: "rtl-track", startsAtLeadingEdge: true, playheadAnchor: 0)
        session.update(
            horizontalTranslation: logicalLeftDrag,
            verticalTranslation: 1,
            location: NowPlayingInteractionPolicy.localTrackPosition(
                globalX: 170, trackMinX: 20, trackMaxX: 220, isRightToLeft: true
            ),
            trackWidth: 200,
            duration: 200
        )
        #expect(session.preview == 50)
    }

    @Test func volumePercentClampsOutOfRangeAndNonFiniteValues() {
        #expect(NowPlayingInteractionPolicy.clampedVolumePercent(0) == 0)
        #expect(NowPlayingInteractionPolicy.clampedVolumePercent(0.5) == 50)
        #expect(NowPlayingInteractionPolicy.clampedVolumePercent(1) == 100)
        #expect(NowPlayingInteractionPolicy.clampedVolumePercent(-0.4) == 0)
        #expect(NowPlayingInteractionPolicy.clampedVolumePercent(2.5) == 100)
        #expect(NowPlayingInteractionPolicy.clampedVolumePercent(.nan) == 0)
        #expect(NowPlayingInteractionPolicy.clampedVolumePercent(.infinity) == 0)
        #expect(NowPlayingInteractionPolicy.clampedVolumePercent(-.infinity) == 0)
    }
}

struct SliderScrubFeedbackPolicyTests {
    @Test func edgesAreTheTwoEndsOnly() {
        #expect(SliderScrubFeedbackPolicy.edge(fraction: 0) == .lower)
        #expect(SliderScrubFeedbackPolicy.edge(fraction: -0.2) == .lower)
        #expect(SliderScrubFeedbackPolicy.edge(fraction: 0.5) == .none)
        #expect(SliderScrubFeedbackPolicy.edge(fraction: 1) == .upper)
        #expect(SliderScrubFeedbackPolicy.edge(fraction: 1.4) == .upper)
        #expect(SliderScrubFeedbackPolicy.edge(fraction: .nan) == .none)
    }

    @Test func edgeFeedbackPlaysOncePerArrival() {
        #expect(SliderScrubFeedbackPolicy.playsEdgeFeedback(from: .none, to: .upper))
        #expect(!SliderScrubFeedbackPolicy.playsEdgeFeedback(from: .upper, to: .upper))
        #expect(!SliderScrubFeedbackPolicy.playsEdgeFeedback(from: .upper, to: .none))
        #expect(SliderScrubFeedbackPolicy.playsEdgeFeedback(from: .lower, to: .upper))
        #expect(!SliderScrubFeedbackPolicy.playsEdgeFeedback(from: .none, to: .none))
    }

    @Test func reduceMotionKeepsOnlyASlightGrowth() {
        #expect(SliderScrubFeedbackPolicy.activeHeight(resting: 5, active: 10, reduceMotion: false) == 10)
        #expect(SliderScrubFeedbackPolicy.activeHeight(resting: 5, active: 10, reduceMotion: true) == 6.5)
        // 按住时也不会比平时细。
        #expect(SliderScrubFeedbackPolicy.activeHeight(resting: 5, active: 3, reduceMotion: false) == 5)
        #expect(SliderScrubFeedbackPolicy.activeHeight(resting: 5, active: 6, reduceMotion: true) == 6)
    }
}
