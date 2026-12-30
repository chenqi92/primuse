import Testing
@testable import PrimuseKit

@Suite("Mini player swipe")
struct MiniPlayerSwipePolicyTests {
    @Test("Physical left and right swipes keep their playback meaning")
    func physicalDirections() {
        #expect(MiniPlayerSwipePolicy.action(for: sample(x: -70)) == .next)
        #expect(MiniPlayerSwipePolicy.action(for: sample(x: 70)) == .previous)
    }

    @Test("Vertical scrolling and small movement do not change tracks")
    func rejectsVerticalAndJitter() {
        #expect(MiniPlayerSwipePolicy.action(for: sample(x: 30, y: 60)) == nil)
        #expect(MiniPlayerSwipePolicy.action(for: sample(x: 11, velocityX: 1_200)) == nil)
    }

    @Test("A short horizontal flick must meet the velocity threshold")
    func velocityThreshold() {
        #expect(MiniPlayerSwipePolicy.action(for: sample(x: -24, velocityX: -800)) == .next)
        #expect(MiniPlayerSwipePolicy.action(for: sample(x: 24, velocityX: 800)) == .previous)
        #expect(MiniPlayerSwipePolicy.action(for: sample(x: -24, velocityX: -500)) == nil)
        #expect(MiniPlayerSwipePolicy.action(for: sample(x: -24, velocityX: 800)) == nil)
    }

    @Test("The system leading edge is excluded in both layout directions")
    func excludesSystemLeadingEdge() {
        #expect(MiniPlayerSwipePolicy.action(for: sample(x: 80, startX: 12)) == nil)
        #expect(MiniPlayerSwipePolicy.action(for: sample(
            x: -80,
            startX: 308,
            isRightToLeft: true
        )) == nil)
    }

    @Test("RTL does not reverse physical swipe playback meaning")
    func rtlKeepsPhysicalMeaning() {
        #expect(MiniPlayerSwipePolicy.action(for: sample(
            x: -70,
            startX: 160,
            isRightToLeft: true
        )) == .next)
        #expect(MiniPlayerSwipePolicy.action(for: sample(
            x: 70,
            startX: 160,
            isRightToLeft: true
        )) == .previous)
    }

    @Test("Feedback is damped, clamped, and disabled by Reduce Motion")
    func feedbackOffset() {
        let swipe = sample(x: -200)
        #expect(MiniPlayerSwipePolicy.feedbackOffset(for: swipe, reduceMotion: false) == -18)
        #expect(MiniPlayerSwipePolicy.feedbackOffset(for: swipe, reduceMotion: true) == 0)
        #expect(MiniPlayerSwipePolicy.feedbackOffset(
            for: sample(x: 30, y: 50),
            reduceMotion: false
        ) == 0)
    }

    @Test("A drag asks whether the item can swipe once and reports only visible changes")
    func trackerAsksOnceAndSkipsUnchangedFrames() {
        var tracker = MiniPlayerSwipeTracker()
        var asked = 0
        let allows: () -> Bool = { asked += 1; return true }
        let changed1 = tracker.track(sample(x: -6), reduceMotion: false, allowsSwipe: allows)
        #expect(!changed1)
        #expect(tracker.allowsSwipe == true)
        let changed2 = tracker.track(sample(x: -20), reduceMotion: false, allowsSwipe: allows)
        #expect(changed2)
        #expect(tracker.hint == .next)
        #expect(tracker.offset == -20 * 0.22)
        let changed3 = tracker.track(sample(x: -100), reduceMotion: false, allowsSwipe: allows)
        #expect(changed3)
        #expect(tracker.offset == -18)
        // 顶到上限以后手指再往前,画面不再变:不用再写可观察的状态。
        let changed4 = tracker.track(sample(x: -140), reduceMotion: false, allowsSwipe: allows)
        #expect(!changed4)
        let changed5 = tracker.track(sample(x: -200), reduceMotion: false, allowsSwipe: allows)
        #expect(!changed5)
        let action11 = tracker.finish(sample(x: -200), allowsSwipe: allows)
        #expect(action11 == .next)
        #expect(asked == 1)
        #expect(tracker == MiniPlayerSwipeTracker())
        // 下一次拖动重新问一次。
        let changed6 = tracker.track(sample(x: 30), reduceMotion: false, allowsSwipe: allows)
        #expect(changed6)
        #expect(asked == 2)
        #expect(tracker.hint == .previous)
        tracker.reset()
        #expect(tracker == MiniPlayerSwipeTracker())
    }

    @Test("Items that cannot swipe give no feedback and never change tracks")
    func trackerRespectsBlockedItems() {
        var tracker = MiniPlayerSwipeTracker()
        var asked = 0
        let blocked: () -> Bool = { asked += 1; return false }
        let changed7 = tracker.track(sample(x: -80), reduceMotion: false, allowsSwipe: blocked)
        #expect(!changed7)
        let changed8 = tracker.track(sample(x: -120), reduceMotion: false, allowsSwipe: blocked)
        #expect(!changed8)
        #expect(tracker.hint == nil && tracker.offset == 0)
        let action12 = tracker.finish(sample(x: -120), allowsSwipe: blocked)
        #expect(action12 == nil)
        #expect(asked == 1)
        // 一下都没动就松手(极快的轻扫):松手时再问。
        let action13 = tracker.finish(sample(x: -70), allowsSwipe: { true })
        #expect(action13 == .next)
    }

    @Test("Reduce Motion keeps the direction hint without moving the strip")
    func trackerWithReduceMotion() {
        var tracker = MiniPlayerSwipeTracker()
        let changed9 = tracker.track(sample(x: -60), reduceMotion: true, allowsSwipe: { true })
        #expect(changed9)
        #expect(tracker.hint == .next)
        #expect(tracker.offset == 0)
        let changed10 = tracker.track(sample(x: -90), reduceMotion: true, allowsSwipe: { true })
        #expect(!changed10)
    }

    @Test("The player artwork needs the immersive player's longer swipe and gives more follow")
    func playerArtworkMetrics() {
        let artwork = TrackSwipeMetrics.playerArtwork
        #expect(MiniPlayerSwipePolicy.action(for: sample(x: -60)) == .next)
        #expect(MiniPlayerSwipePolicy.action(for: sample(x: -60), metrics: artwork) == nil)
        #expect(MiniPlayerSwipePolicy.action(for: sample(x: -72), metrics: artwork) == .next)
        #expect(MiniPlayerSwipePolicy.action(for: sample(x: 72), metrics: artwork) == .previous)
        #expect(MiniPlayerSwipePolicy.action(for: sample(x: -24, velocityX: -900), metrics: artwork) == nil)
        #expect(MiniPlayerSwipePolicy.action(for: sample(x: -30, velocityX: -900), metrics: artwork) == .next)
        #expect(MiniPlayerSwipePolicy.action(for: sample(x: -90, y: 80), metrics: artwork) == nil)
        #expect(MiniPlayerSwipePolicy.action(for: sample(x: 90, startX: 10), metrics: artwork) == nil)
        #expect(MiniPlayerSwipePolicy.feedbackOffset(for: sample(x: -400), reduceMotion: false, metrics: artwork) == -28)
        #expect(MiniPlayerSwipePolicy.feedbackOffset(for: sample(x: -400), reduceMotion: true, metrics: artwork) == 0)
    }

    @Test("A tracker keeps its metrics across drags")
    func trackerKeepsMetrics() {
        var tracker = MiniPlayerSwipeTracker(metrics: .playerArtwork)
        tracker.track(sample(x: -400), reduceMotion: false, allowsSwipe: { true })
        #expect(tracker.offset == -28)
        #expect(tracker.finish(sample(x: -60), allowsSwipe: { true }) == nil)
        #expect(tracker == MiniPlayerSwipeTracker(metrics: .playerArtwork))
        tracker.track(sample(x: -400), reduceMotion: false, allowsSwipe: { true })
        tracker.reset()
        #expect(tracker.metrics == .playerArtwork)
        #expect(MiniPlayerSwipeTracker().metrics == .miniPlayer)
    }

    @Test func decisiveReversalCancelsLongDragsAndClearsTracker() {
        for metrics in [TrackSwipeMetrics.miniPlayer, .playerArtwork] {
            for sign in [-1.0, 1.0] {
                let dx = sign * metrics.distanceThreshold
                let reverse = -sign * metrics.velocityThreshold
                let drag = sample(x: dx, velocityX: reverse, velocityY: 520)
                var tracker = MiniPlayerSwipeTracker(metrics: metrics)
                tracker.track(drag, reduceMotion: false) { true }
                #expect(tracker.hint != nil)
                let cancelled = tracker.finish(drag) { true }
                #expect(cancelled == nil)
                #expect(tracker == MiniPlayerSwipeTracker(metrics: metrics))
                let slow = sample(x: dx, velocityX: reverse * 0.99)
                let diagonal = sample(x: dx, velocityX: reverse, velocityY: 521)
                let expected: MiniPlayerSwipeAction = dx < 0 ? .next : .previous
                #expect(MiniPlayerSwipePolicy.action(for: slow, metrics: metrics) == expected)
                #expect(MiniPlayerSwipePolicy.action(for: diagonal, metrics: metrics) == expected)
            }
        }
    }

    @Test func invalidSwipeSamplesNeverCommitOrDisplaceTheStrip() {
        for sample in [sample(x: .infinity), sample(x: 95, y: .nan), sample(x: -90, startX: .nan),
                       sample(x: 95, width: 0), sample(x: -85, width: .infinity)] {
            #expect(MiniPlayerSwipePolicy.action(for: sample) == nil)
            #expect(MiniPlayerSwipePolicy.feedbackOffset(for: sample, reduceMotion: false) == 0)
        }
        #expect(MiniPlayerSwipePolicy.action(for: sample(x: 95, velocityX: .nan)) == nil)
        #expect(MiniPlayerSwipePolicy.action(for: sample(x: -95, velocityY: .infinity)) == nil)
    }

    private func sample(
        x: Double,
        y: Double = 0,
        velocityX: Double = 0,
        velocityY: Double = 0,
        startX: Double = 160,
        width: Double = 320,
        isRightToLeft: Bool = false
    ) -> MiniPlayerSwipeSample {
        MiniPlayerSwipeSample(
            translationX: x,
            translationY: y,
            velocityX: velocityX,
            velocityY: velocityY,
            startX: startX,
            containerWidth: width,
            isRightToLeft: isRightToLeft
        )
    }
}
