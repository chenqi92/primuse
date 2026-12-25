import Foundation
import Testing
@testable import PrimuseKit

@Suite("Mac trackpad and mouse gestures")
struct MacTrackpadGesturePolicyTests {
    @Test("Two-finger horizontal swipe triggers back on left-to-right motion in LTR")
    func twoFingerSwipeBackNaturalAndClassic() {
        // Natural scrolling ON: fingers moving left->right yields positive deltaX.
        var natural = MacHorizontalSwipeRecognizer()
        #expect(natural.process(
            deltaX: 24, deltaY: 2, phase: .began, hasMomentum: false,
            isDirectionInverted: true, canTriggerBack: true, canTriggerForward: false
        ) == nil)
        #expect(natural.process(
            deltaX: 28, deltaY: 2, phase: .changed, hasMomentum: false,
            isDirectionInverted: true, canTriggerBack: true, canTriggerForward: false
        ) == nil)
        #expect(natural.process(
            deltaX: 20, deltaY: 1, phase: .changed, hasMomentum: false,
            isDirectionInverted: true, canTriggerBack: true, canTriggerForward: false
        ) == .back)
        // Further deltas in the same gesture do not fire a second time.
        #expect(natural.process(
            deltaX: 40, deltaY: 0, phase: .changed, hasMomentum: false,
            isDirectionInverted: true, canTriggerBack: true, canTriggerForward: false
        ) == nil)
        #expect(natural.process(
            deltaX: 0, deltaY: 0, phase: .ended, hasMomentum: false,
            isDirectionInverted: true, canTriggerBack: true, canTriggerForward: false
        ) == nil)

        // Natural scrolling OFF: fingers moving left->right yields negative deltaX.
        var classic = MacHorizontalSwipeRecognizer()
        _ = classic.process(
            deltaX: -20, deltaY: 0, phase: .began, hasMomentum: false,
            isDirectionInverted: false, canTriggerBack: true, canTriggerForward: false
        )
        #expect(classic.process(
            deltaX: -22, deltaY: 1, phase: .ended, hasMomentum: false,
            isDirectionInverted: false, canTriggerBack: true, canTriggerForward: false
        ) == .back)
    }

    @Test("Two-finger horizontal swipe triggers forward on right-to-left motion in LTR and respects availability")
    func twoFingerSwipeForwardNaturalClassicAndRTL() {
        // Natural scrolling ON: fingers moving right->left yields negative deltaX.
        var natural = MacHorizontalSwipeRecognizer()
        #expect(natural.process(
            deltaX: -24, deltaY: 1, phase: .began, hasMomentum: false,
            isDirectionInverted: true, canTriggerBack: false, canTriggerForward: true
        ) == nil)
        #expect(natural.process(
            deltaX: -48, deltaY: 1, phase: .changed, hasMomentum: false,
            isDirectionInverted: true, canTriggerBack: false, canTriggerForward: true
        ) == .forward)
        // Does not trigger twice in the same gesture.
        #expect(natural.process(
            deltaX: -40, deltaY: 0, phase: .changed, hasMomentum: false,
            isDirectionInverted: true, canTriggerBack: false, canTriggerForward: true
        ) == nil)

        // Natural scrolling OFF: fingers moving right->left yields positive deltaX.
        var classic = MacHorizontalSwipeRecognizer()
        _ = classic.process(
            deltaX: 20, deltaY: 0, phase: .began, hasMomentum: false,
            isDirectionInverted: false, canTriggerBack: false, canTriggerForward: true
        )
        #expect(classic.process(
            deltaX: 22, deltaY: 0, phase: .ended, hasMomentum: false,
            isDirectionInverted: false, canTriggerBack: false, canTriggerForward: true
        ) == .forward)

        // RTL: right-to-left physical fingers go back, left-to-right physical fingers go forward.
        var rtl = MacHorizontalSwipeRecognizer()
        _ = rtl.process(
            deltaX: 30, deltaY: 0, phase: .began, hasMomentum: false,
            isDirectionInverted: true, isRightToLeft: true,
            canTriggerBack: false, canTriggerForward: true
        )
        #expect(rtl.process(
            deltaX: 40, deltaY: 0, phase: .changed, hasMomentum: false,
            isDirectionInverted: true, isRightToLeft: true,
            canTriggerBack: false, canTriggerForward: true
        ) == .forward)

        // When forward is unavailable, swiping forward never fires.
        var blocked = MacHorizontalSwipeRecognizer()
        _ = blocked.process(
            deltaX: -30, deltaY: 0, phase: .began, hasMomentum: false,
            isDirectionInverted: true, canTriggerBack: true, canTriggerForward: false
        )
        #expect(blocked.process(
            deltaX: -50, deltaY: 0, phase: .ended, hasMomentum: false,
            isDirectionInverted: true, canTriggerBack: true, canTriggerForward: false
        ) == nil)
    }

    @Test("Vertical scrolling, momentum coasting, and edge-blocked gestures never trigger navigation")
    func rejectsVerticalMomentumAndEdgeBlockedSwipes() {
        var recognizer = MacHorizontalSwipeRecognizer()
        _ = recognizer.process(
            deltaX: 6, deltaY: 18, phase: .began, hasMomentum: false,
            isDirectionInverted: true, canTriggerBack: true, canTriggerForward: true
        )
        #expect(recognizer.process(
            deltaX: 80, deltaY: 5, phase: .changed, hasMomentum: false,
            isDirectionInverted: true, canTriggerBack: true, canTriggerForward: true
        ) == nil)

        // Inertial momentum after lifting fingers must be ignored completely.
        var momentum = MacHorizontalSwipeRecognizer()
        #expect(momentum.process(
            deltaX: 90, deltaY: 0, phase: .changed, hasMomentum: true,
            isDirectionInverted: true, canTriggerBack: true, canTriggerForward: true
        ) == nil)

        // Starting a swipe while a horizontal carousel is NOT at its leading edge locks out back for that gesture.
        var carousel = MacHorizontalSwipeRecognizer()
        _ = carousel.process(
            deltaX: 25, deltaY: 0, phase: .began, hasMomentum: false,
            isDirectionInverted: true, canTriggerBack: false, canTriggerForward: false
        )
        #expect(carousel.process(
            deltaX: 60, deltaY: 0, phase: .changed, hasMomentum: false,
            isDirectionInverted: true, canTriggerBack: true, canTriggerForward: false
        ) == nil)
    }

    @Test("Vertical rejection and triggered swipe short-circuit remaining changed events until gesture end")
    func verticalRejectionAndTriggerStateLifecycle() {
        var recognizer = MacHorizontalSwipeRecognizer()
        #expect(recognizer.process(
            deltaX: 0, deltaY: 0, phase: .began, hasMomentum: false,
            isDirectionInverted: true, canTriggerBack: true, canTriggerForward: false
        ) == nil)
        #expect(!recognizer.isRejectedAsVertical)

        #expect(recognizer.process(
            deltaX: 2, deltaY: 14, phase: .changed, hasMomentum: false,
            isDirectionInverted: true, canTriggerBack: true, canTriggerForward: false
        ) == nil)
        #expect(recognizer.isRejectedAsVertical)

        #expect(recognizer.process(
            deltaX: 120, deltaY: 0, phase: .changed, hasMomentum: false,
            isDirectionInverted: true, canTriggerBack: true, canTriggerForward: false
        ) == nil)
        #expect(recognizer.isRejectedAsVertical)

        #expect(recognizer.process(
            deltaX: 120, deltaY: 0, phase: .ended, hasMomentum: false,
            isDirectionInverted: true, canTriggerBack: true, canTriggerForward: false
        ) == nil)
        #expect(!recognizer.isRejectedAsVertical)
        #expect(!recognizer.hasTriggeredInGesture)
    }

    @Test("RTL layout flips horizontal swipe directions cleanly")
    func rtlSwipeDirections() {
        var rtl = MacHorizontalSwipeRecognizer()
        _ = rtl.process(
            deltaX: -30, deltaY: 0, phase: .began, hasMomentum: false,
            isDirectionInverted: true, isRightToLeft: true,
            canTriggerBack: true, canTriggerForward: true
        )
        #expect(rtl.process(
            deltaX: -40, deltaY: 0, phase: .changed, hasMomentum: false,
            isDirectionInverted: true, isRightToLeft: true,
            canTriggerBack: true, canTriggerForward: true
        ) == .back)
    }

    @Test("Mouse side buttons and three-finger swipe map to back and forward")
    func pointerNavigationMapping() {
        #expect(MacNavigationPointerPolicy.direction(forOtherMouseButtonNumber: 3) == .back)
        #expect(MacNavigationPointerPolicy.direction(forOtherMouseButtonNumber: 4) == .forward)
        #expect(MacNavigationPointerPolicy.direction(forOtherMouseButtonNumber: 2) == nil)
        #expect(MacNavigationPointerPolicy.direction(forThreeFingerSwipeDeltaX: 1) == .back)
        #expect(MacNavigationPointerPolicy.direction(forThreeFingerSwipeDeltaX: -1) == .forward)
        #expect(MacNavigationPointerPolicy.direction(forThreeFingerSwipeDeltaX: 1, isRightToLeft: true) == .forward)
    }

    @Test("Volume scroll policy adjusts smoothly for trackpad and steps cleanly for mouse wheel")
    func volumeScrollPolicy() {
        // Mouse wheel up (non-inverted, positive deltaY) steps up by 5%.
        let wheelUp = MacVolumeScrollGesturePolicy.adjustedValue(
            current: 0.5, range: 0...1, deltaX: 0, deltaY: 1,
            hasPreciseDeltas: false, isDirectionInverted: false
        )
        #expect(wheelUp == 0.55)

        // Trackpad natural scrolling up (negative deltaY) increases volume smoothly.
        let trackpadUp = MacVolumeScrollGesturePolicy.adjustedValue(
            current: 0.5, range: 0...1, deltaX: 0, deltaY: -10,
            hasPreciseDeltas: true, isDirectionInverted: true
        )
        #expect(trackpadUp != nil && trackpadUp! > 0.5 && trackpadUp! < 0.6)

        // Clamped at bounds returns nil when already at limit.
        let atMax = MacVolumeScrollGesturePolicy.adjustedValue(
            current: 1.0, range: 0...1, deltaX: 0, deltaY: 1,
            hasPreciseDeltas: false, isDirectionInverted: false
        )
        #expect(atMax == nil)
    }

    @Test("Title-bar double-click honors macOS AppleActionOnDoubleClick values")
    func titleBarDoubleClickPreference() {
        #expect(MacTitleBarDoubleClickAction.resolved(preferenceValue: "Minimize") == .minimize)
        #expect(MacTitleBarDoubleClickAction.resolved(preferenceValue: "None") == .none)
        #expect(MacTitleBarDoubleClickAction.resolved(preferenceValue: "Maximize") == .zoom)
        #expect(MacTitleBarDoubleClickAction.resolved(preferenceValue: "Fill") == .zoom)
        #expect(MacTitleBarDoubleClickAction.resolved(preferenceValue: nil) == .zoom)
    }

    @Test("Window swipe surface ledger ref-counts single monitor lifecycle and tracks stack top")
    func windowSwipeSurfaceLedgerRefCounting() {
        var ledger = MacWindowSwipeSurfaceLedger()
        let page1 = UUID()
        let page2 = UUID()
        let page3 = UUID()

        #expect(ledger.isEmpty)
        #expect(ledger.activeToken == nil)

        // 0 -> 1 installs monitor once.
        let installedFirst = ledger.register(token: page1)
        #expect(installedFirst)
        #expect(ledger.count == 1)
        #expect(ledger.activeToken == page1)

        // Duplicate register does not re-install or change count.
        let installedDuplicate = ledger.register(token: page1)
        #expect(!installedDuplicate)
        #expect(ledger.count == 1)

        // Stacked sheet pages increment ref count without installing additional monitors.
        let installedSecond = ledger.register(token: page2)
        let installedThird = ledger.register(token: page3)
        #expect(!installedSecond)
        #expect(!installedThird)
        #expect(ledger.count == 3)
        #expect(ledger.activeToken == page3)

        // Popping top page keeps monitor alive and reveals page2 as stack top.
        let tornDownAfterPage3 = ledger.unregister(token: page3)
        #expect(!tornDownAfterPage3)
        #expect(ledger.count == 2)
        #expect(ledger.activeToken == page2)

        // Out-of-order unregister still leaves page2 on top until it pops.
        let tornDownAfterPage1 = ledger.unregister(token: page1)
        #expect(!tornDownAfterPage1)
        #expect(ledger.count == 1)
        #expect(ledger.activeToken == page2)

        // 1 -> 0 tears down the single monitor.
        let tornDownAfterPage2 = ledger.unregister(token: page2)
        #expect(tornDownAfterPage2)
        #expect(ledger.isEmpty)
        #expect(ledger.activeToken == nil)
        let tornDownAgain = ledger.unregister(token: page2)
        #expect(!tornDownAgain)
    }
}
