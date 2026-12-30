import Testing
@testable import PrimuseKit

struct MacGestureLifecycleTests {
    @Test func terminalMomentumReleasesTracking() {
        for phase in [MacHorizontalSwipePhase.ended, .cancelled] {
            var gesture = MacHorizontalSwipeRecognizer()
            func move(_ x: Double, _ phase: MacHorizontalSwipePhase, momentum: Bool = false) -> MacHorizontalSwipeDirection? {
                gesture.process(deltaX: x, deltaY: 0, phase: phase, hasMomentum: momentum,
                                isDirectionInverted: true, canTriggerBack: true, canTriggerForward: true)
            }
            #expect(move(70, .began) == .back)
            #expect(move(100, .changed, momentum: true) == nil)
            #expect(move(-75, .changed) == nil)
            #expect(move(-75, phase, momentum: true) == nil)
            #expect(gesture == MacHorizontalSwipeRecognizer())
            #expect(move(-75, .changed) == .forward)
        }
    }

    @Test func invalidTravelCannotNavigateOrAffectTheNextGesture() {
        var gesture = MacHorizontalSwipeRecognizer()
        for (x, y) in [(Double.infinity, 0.0), (60.0, Double.nan), (Double.greatestFiniteMagnitude, Double.greatestFiniteMagnitude)] {
            let direction = gesture.process(deltaX: x, deltaY: y, phase: .began, hasMomentum: false,
                                            isDirectionInverted: true, canTriggerBack: true, canTriggerForward: true)
            #expect(direction == nil)
            #expect(gesture == MacHorizontalSwipeRecognizer())
        }
        #expect(MacNavigationPointerPolicy.direction(forThreeFingerSwipeDeltaX: .infinity) == nil)
    }

    @Test func invalidScrollDoesNotSnapVolumeToAnExtreme() {
        func adjust(_ dy: Double, current: Double = 0.5, range: ClosedRange<Double> = 0...1) -> Double? {
            MacVolumeScrollGesturePolicy.adjustedValue(current: current, range: range, deltaX: 0, deltaY: dy,
                                                       hasPreciseDeltas: true, isDirectionInverted: false)
        }
        #expect(adjust(.infinity) == nil)
        #expect(adjust(2, current: .nan) == nil)
        #expect(adjust(.greatestFiniteMagnitude, range: 0...1000) == nil)
        #expect(adjust(1, range: 0...Double.infinity) == nil)
        #expect(adjust(10) == 0.545)
    }
}
