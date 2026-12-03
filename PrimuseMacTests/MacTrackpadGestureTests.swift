import AppKit
import PrimuseKit
import XCTest
@testable import Primuse

private final class RecordingScrollSuperview: NSView {
    var forwardedScrollEventCount = 0

    override func scrollWheel(with event: NSEvent) {
        forwardedScrollEventCount += 1
    }
}

@MainActor
final class MacTrackpadGestureTests: XCTestCase {
    private func makeTestWindow() -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        return window
    }

    private func makeScrollEvent(
        deltaY: Int32,
        phase: UInt32 = 0,
        momentumPhase: UInt32 = 0,
        precise: Bool = false
    ) throws -> NSEvent {
        let cgEvent = try XCTUnwrap(CGEvent(
            scrollWheelEvent2Source: nil,
            units: precise ? .pixel : .line,
            wheelCount: 1,
            wheel1: deltaY,
            wheel2: 0,
            wheel3: 0
        ))
        cgEvent.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(phase))
        cgEvent.setIntegerValueField(.scrollWheelEventMomentumPhase, value: Int64(momentumPhase))
        return try XCTUnwrap(NSEvent(cgEvent: cgEvent))
    }

    func testSwipeNavigationRegistryPrioritizesOverlayOverDetailAndIsolatesWindows() {
        let registry = MacSwipeNavigationRegistry.shared
        let windowA = makeTestWindow()
        let windowB = makeTestWindow()

        let detailToken1 = UUID()
        let detailToken2 = UUID()
        let overlayToken = UUID()
        let otherWindowToken = UUID()
        defer {
            registry.unregisterBack(token: detailToken1, from: windowA)
            registry.unregisterBack(token: detailToken2, from: windowA)
            registry.unregisterBack(token: overlayToken, from: windowA)
            registry.unregisterBack(token: otherWindowToken, from: windowB)
        }

        var log: [String] = []
        registry.registerBack(token: detailToken1, for: windowA, priority: .detail) {
            log.append("album")
            registry.unregisterBack(token: detailToken1, from: windowA)
        }
        registry.registerBack(token: detailToken2, for: windowA, priority: .detail) {
            log.append("artist")
            registry.unregisterBack(token: detailToken2, from: windowA)
        }
        registry.registerBack(token: overlayToken, for: windowA, priority: .overlay) {
            log.append("nowPlaying")
            registry.unregisterBack(token: overlayToken, from: windowA)
        }
        registry.registerBack(token: otherWindowToken, for: windowB, priority: .detail) {
            log.append("windowB")
        }

        XCTAssertTrue(registry.performBack(in: windowA))
        XCTAssertTrue(registry.performBack(in: windowA))
        XCTAssertTrue(registry.performBack(in: windowA))
        XCTAssertFalse(registry.performBack(in: windowA))
        XCTAssertEqual(log, ["nowPlaying", "artist", "album"])

        XCTAssertTrue(registry.canGoBack(in: windowB))
        XCTAssertTrue(registry.performBack(in: windowB))
        XCTAssertEqual(log, ["nowPlaying", "artist", "album", "windowB"])
    }

    func testFullscreenOverlayBlockerSuppressesHiddenDetailHandlers() {
        let registry = MacSwipeNavigationRegistry.shared
        let window = makeTestWindow()

        let detailToken = UUID()
        let laterDetailToken = UUID()
        let overlayToken = UUID()
        defer {
            registry.unregisterBack(token: detailToken, from: window)
            registry.unregisterBack(token: laterDetailToken, from: window)
            registry.unregisterBack(token: overlayToken, from: window)
        }

        var log: [String] = []
        registry.registerBack(token: detailToken, for: window, priority: .detail) {
            log.append("detail")
        }
        // Full-screen Now Playing registers an overlay barrier (action: nil).
        registry.registerBack(token: overlayToken, for: window, priority: .overlay, action: nil)
        // Even a detail view updating after the overlay appears must remain blocked.
        registry.registerBack(token: laterDetailToken, for: window, priority: .detail) {
            log.append("laterDetail")
        }

        XCTAssertFalse(registry.canGoBack(in: window))
        XCTAssertFalse(registry.performBack(in: window))
        XCTAssertEqual(log, [])

        // Exiting full-screen restores the dismissible overlay handler without popping detail.
        registry.registerBack(token: overlayToken, for: window, priority: .overlay) {
            log.append("dismissNowPlaying")
            registry.unregisterBack(token: overlayToken, from: window)
        }
        XCTAssertTrue(registry.canGoBack(in: window))
        XCTAssertTrue(registry.performBack(in: window))
        XCTAssertEqual(log, ["dismissNowPlaying"])

        // Once the overlay is dismissed, the topmost detail handler resumes working.
        XCTAssertTrue(registry.canGoBack(in: window))
        XCTAssertTrue(registry.performBack(in: window))
        XCTAssertEqual(log, ["dismissNowPlaying", "laterDetail"])
    }

    func testProgressSliderIgnoresScrollWheelAndForwardsToSuperview() throws {
        var committedValue = 0.5
        var editingStates: [Bool] = []
        let container = RecordingScrollSuperview(frame: NSRect(x: 0, y: 0, width: 200, height: 40))
        let slider = PMWindowSafeSlider(value: 0.5, minValue: 0, maxValue: 1, target: nil, action: nil)
        let coordinator = PMVolumeSlider.Coordinator(value: .init(
            get: { committedValue },
            set: { committedValue = $0 }
        ))
        slider.target = coordinator
        slider.action = #selector(PMVolumeSlider.Coordinator.valueChanged(_:))
        slider.onEditingChanged = { editingStates.append($0) }
        container.addSubview(slider)

        // Default PMWindowSafeSlider (used by mini-player and menu-bar progress scrubbers) opts out.
        XCTAssertFalse(slider.allowsScrollWheelAdjustment)
        let event = try makeScrollEvent(deltaY: 2)
        slider.scrollWheel(with: event)

        XCTAssertEqual(slider.doubleValue, 0.5, accuracy: 0.001)
        XCTAssertEqual(committedValue, 0.5, accuracy: 0.001)
        XCTAssertEqual(editingStates, [])
        XCTAssertEqual(container.forwardedScrollEventCount, 1)
    }

    func testVolumeSliderScrollWheelLifecycleAndMomentumPassthrough() throws {
        var committedValue = 0.5
        var editingStates: [Bool] = []
        var persistedWrites = 0
        var isEditing = false

        let container = RecordingScrollSuperview(frame: NSRect(x: 0, y: 0, width: 200, height: 40))
        let slider = PMWindowSafeSlider(value: 0.5, minValue: 0, maxValue: 1, target: nil, action: nil)
        slider.allowsScrollWheelAdjustment = true
        let coordinator = PMVolumeSlider.Coordinator(value: .init(
            get: { committedValue },
            set: {
                committedValue = $0
                if !isEditing { persistedWrites += 1 }
            }
        ))
        slider.target = coordinator
        slider.action = #selector(PMVolumeSlider.Coordinator.valueChanged(_:))
        slider.onEditingChanged = { editing in
            editingStates.append(editing)
            isEditing = editing
            if !editing { persistedWrites += 1 }
        }
        container.addSubview(slider)

        // .mayBegin does not start editing.
        XCTAssertFalse(slider.handleScrollWheel(
            deltaX: 0, deltaY: 0, phase: .mayBegin, momentumPhase: [],
            hasPreciseDeltas: true, isDirectionInverted: true
        ))
        XCTAssertEqual(editingStates, [])

        // Trackpad gesture: .began starts editing once, .changed updates without persisting, .ended commits once.
        XCTAssertTrue(slider.handleScrollWheel(
            deltaX: 0, deltaY: 0, phase: .began, momentumPhase: [],
            hasPreciseDeltas: true, isDirectionInverted: true
        ))
        XCTAssertEqual(editingStates, [true])
        XCTAssertEqual(persistedWrites, 0)

        XCTAssertTrue(slider.handleScrollWheel(
            deltaX: 0, deltaY: -10, phase: .changed, momentumPhase: [],
            hasPreciseDeltas: true, isDirectionInverted: true
        ))
        XCTAssertTrue(slider.handleScrollWheel(
            deltaX: 0, deltaY: -10, phase: .changed, momentumPhase: [],
            hasPreciseDeltas: true, isDirectionInverted: true
        ))
        XCTAssertEqual(editingStates, [true])
        XCTAssertEqual(persistedWrites, 0)
        XCTAssertGreaterThan(committedValue, 0.55)

        XCTAssertTrue(slider.handleScrollWheel(
            deltaX: 0, deltaY: 0, phase: .ended, momentumPhase: [],
            hasPreciseDeltas: true, isDirectionInverted: true
        ))
        XCTAssertEqual(editingStates, [true, false])
        XCTAssertEqual(persistedWrites, 1)

        // Momentum events pass straight through to superview without altering volume or editing state.
        let valueBeforeMomentum = committedValue
        let momentumEvent = try makeScrollEvent(deltaY: -12, phase: 0, momentumPhase: 2, precise: true)
        slider.scrollWheel(with: momentumEvent)
        XCTAssertEqual(committedValue, valueBeforeMomentum, accuracy: 0.001)
        XCTAssertEqual(editingStates, [true, false])
        XCTAssertEqual(container.forwardedScrollEventCount, 1)

        // Discrete notched mouse wheel begins, updates, and ends editing cleanly once.
        XCTAssertTrue(slider.handleScrollWheel(
            deltaX: 0, deltaY: 1, phase: [], momentumPhase: [],
            hasPreciseDeltas: false, isDirectionInverted: false
        ))
        XCTAssertEqual(editingStates, [true, false, true, false])
        XCTAssertEqual(persistedWrites, 2)

        // Disabled slider forwards scroll events untouched.
        slider.isEnabled = false
        XCTAssertFalse(slider.handleScrollWheel(
            deltaX: 0, deltaY: -1, phase: [], momentumPhase: [],
            hasPreciseDeltas: false, isDirectionInverted: false
        ))
    }

    func testScrollTargetClassifierExemptsTextFieldsFieldEditorsSlidersAndActiveCarousels() {
        // Editable single-line text field (e.g. URL input in a sheet).
        let textField = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        XCTAssertFalse(MacSwipeScrollTargetClassifier.allowsBackSwipe(from: textField, isRTL: false))

        // Selectable read-only text field.
        let selectableField = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        selectableField.isEditable = false
        selectableField.isSelectable = true
        XCTAssertFalse(MacSwipeScrollTargetClassifier.allowsBackSwipe(from: selectableField, isRTL: false))

        // Single-line field editor (NSTextView inside NSClipView inside NSTextField, no NSScrollView).
        let clipView = NSClipView(frame: textField.bounds)
        let fieldEditor = NSTextView(frame: textField.bounds)
        fieldEditor.isFieldEditor = true
        clipView.documentView = fieldEditor
        textField.addSubview(clipView)
        XCTAssertFalse(MacSwipeScrollTargetClassifier.allowsBackSwipe(from: fieldEditor, isRTL: false))
        XCTAssertFalse(MacSwipeScrollTargetClassifier.allowsBackSwipe(from: clipView, isRTL: false))

        // Static non-editable, non-selectable label still allows swipe-back.
        let staticLabel = NSTextField(labelWithString: "Album Title")
        XCTAssertTrue(MacSwipeScrollTargetClassifier.allowsBackSwipe(from: staticLabel, isRTL: false))

        // Sliders are exempt.
        let slider = PMWindowSafeSlider(value: 0.5, minValue: 0, maxValue: 1, target: nil, action: nil)
        XCTAssertFalse(MacSwipeScrollTargetClassifier.allowsBackSwipe(from: slider, isRTL: false))

        // Horizontal NSScrollView allows back swipe only at its back edge.
        let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 200, height: 100))
        let documentView = NSView(frame: NSRect(x: 0, y: 0, width: 600, height: 100))
        let itemView = NSView(frame: NSRect(x: 0, y: 0, width: 100, height: 100))
        documentView.addSubview(itemView)
        scrollView.documentView = documentView

        XCTAssertTrue(MacSwipeScrollTargetClassifier.allowsBackSwipe(from: itemView, isRTL: false))
        XCTAssertFalse(MacSwipeScrollTargetClassifier.allowsBackSwipe(from: itemView, isRTL: true))

        scrollView.contentView.scroll(to: NSPoint(x: 120, y: 0))
        XCTAssertFalse(MacSwipeScrollTargetClassifier.allowsBackSwipe(from: itemView, isRTL: false))
    }

    func testScrollGestureSessionClassifiesTargetOnceAtBeganAndShortCircuitsAfterVerticalRejection() {
        var session = MacSwipeScrollGestureSession()
        var canGoBackCalls = 0
        var targetEligibilityCalls = 0

        // Vertical scroll: target classification runs once at .began, then stops after vertical rejection.
        XCTAssertNil(session.process(
            phase: .began, deltaX: 0, deltaY: 0, hasMomentum: false,
            isDirectionInverted: true, isRTL: false,
            canGoBack: { canGoBackCalls += 1; return true },
            isTargetEligible: { targetEligibilityCalls += 1; return true }
        ))
        XCTAssertEqual(canGoBackCalls, 1)
        XCTAssertEqual(targetEligibilityCalls, 1)
        XCTAssertFalse(session.isIgnoringCurrentGesture)

        XCTAssertNil(session.process(
            phase: .changed, deltaX: 1, deltaY: 14, hasMomentum: false,
            isDirectionInverted: true, isRTL: false,
            canGoBack: { canGoBackCalls += 1; return true },
            isTargetEligible: { targetEligibilityCalls += 1; return true }
        ))
        XCTAssertTrue(session.isIgnoringCurrentGesture)

        for _ in 0..<20 {
            XCTAssertNil(session.process(
                phase: .changed, deltaX: 80, deltaY: 0, hasMomentum: false,
                isDirectionInverted: true, isRTL: false,
                canGoBack: { canGoBackCalls += 1; return true },
                isTargetEligible: { targetEligibilityCalls += 1; return true }
            ))
        }
        XCTAssertNil(session.process(
            phase: .ended, deltaX: 80, deltaY: 0, hasMomentum: false,
            isDirectionInverted: true, isRTL: false,
            canGoBack: { canGoBackCalls += 1; return true },
            isTargetEligible: { targetEligibilityCalls += 1; return true }
        ))
        XCTAssertEqual(canGoBackCalls, 1)
        XCTAssertEqual(targetEligibilityCalls, 1)

        // When no back handler is active (or blocked by full-screen overlay), target hit-test is skipped completely.
        XCTAssertNil(session.process(
            phase: .began, deltaX: 20, deltaY: 0, hasMomentum: false,
            isDirectionInverted: true, isRTL: false,
            canGoBack: { canGoBackCalls += 1; return false },
            isTargetEligible: { targetEligibilityCalls += 1; return true }
        ))
        XCTAssertNil(session.process(
            phase: .changed, deltaX: 80, deltaY: 0, hasMomentum: false,
            isDirectionInverted: true, isRTL: false,
            canGoBack: { canGoBackCalls += 1; return true },
            isTargetEligible: { targetEligibilityCalls += 1; return true }
        ))
        XCTAssertNil(session.process(
            phase: .ended, deltaX: 0, deltaY: 0, hasMomentum: false,
            isDirectionInverted: true, isRTL: false,
            canGoBack: { canGoBackCalls += 1; return true },
            isTargetEligible: { targetEligibilityCalls += 1; return true }
        ))
        XCTAssertEqual(canGoBackCalls, 2)
        XCTAssertEqual(targetEligibilityCalls, 1)

        // Eligible horizontal swipe triggers once and still classifies only once at .began.
        XCTAssertNil(session.process(
            phase: .began, deltaX: 24, deltaY: 0, hasMomentum: false,
            isDirectionInverted: true, isRTL: false,
            canGoBack: { canGoBackCalls += 1; return true },
            isTargetEligible: { targetEligibilityCalls += 1; return true }
        ))
        XCTAssertEqual(session.process(
            phase: .changed, deltaX: 48, deltaY: 0, hasMomentum: false,
            isDirectionInverted: true, isRTL: false,
            canGoBack: { canGoBackCalls += 1; return true },
            isTargetEligible: { targetEligibilityCalls += 1; return true }
        ), .back)
        XCTAssertTrue(session.isIgnoringCurrentGesture)
        XCTAssertNil(session.process(
            phase: .changed, deltaX: 80, deltaY: 0, hasMomentum: false,
            isDirectionInverted: true, isRTL: false,
            canGoBack: { canGoBackCalls += 1; return true },
            isTargetEligible: { targetEligibilityCalls += 1; return true }
        ))
        XCTAssertEqual(canGoBackCalls, 3)
        XCTAssertEqual(targetEligibilityCalls, 2)
    }
}
