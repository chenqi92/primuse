import AppKit
import PrimuseKit
import XCTest
@testable import Primuse

private final class StubWindowWithAttachedSheetForGestures: NSWindow {
    private let stubSheet: NSWindow

    init(sheet: NSWindow) {
        self.stubSheet = sheet
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        isReleasedWhenClosed = false
    }

    override var attachedSheet: NSWindow? { stubSheet }
}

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

        // Horizontal NSScrollView allows back swipe only at its back edge and forward swipe only at its forward edge.
        let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 200, height: 100))
        let documentView = NSView(frame: NSRect(x: 0, y: 0, width: 600, height: 100))
        let itemView = NSView(frame: NSRect(x: 0, y: 0, width: 100, height: 100))
        documentView.addSubview(itemView)
        scrollView.documentView = documentView

        XCTAssertTrue(MacSwipeScrollTargetClassifier.allowsBackSwipe(from: itemView, isRTL: false))
        XCTAssertFalse(MacSwipeScrollTargetClassifier.allowsForwardSwipe(from: itemView, isRTL: false))
        XCTAssertFalse(MacSwipeScrollTargetClassifier.allowsBackSwipe(from: itemView, isRTL: true))
        XCTAssertTrue(MacSwipeScrollTargetClassifier.allowsForwardSwipe(from: itemView, isRTL: true))

        scrollView.contentView.scroll(to: NSPoint(x: 120, y: 0))
        XCTAssertFalse(MacSwipeScrollTargetClassifier.allowsBackSwipe(from: itemView, isRTL: false))
        XCTAssertFalse(MacSwipeScrollTargetClassifier.allowsForwardSwipe(from: itemView, isRTL: false))

        scrollView.contentView.scroll(to: NSPoint(x: 400, y: 0))
        XCTAssertFalse(MacSwipeScrollTargetClassifier.allowsBackSwipe(from: itemView, isRTL: false))
        XCTAssertTrue(MacSwipeScrollTargetClassifier.allowsForwardSwipe(from: itemView, isRTL: false))
        XCTAssertTrue(MacSwipeScrollTargetClassifier.allowsBackSwipe(from: itemView, isRTL: true))
        XCTAssertFalse(MacSwipeScrollTargetClassifier.allowsForwardSwipe(from: itemView, isRTL: true))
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
            targetEligibility: { targetEligibilityCalls += 1; return .both }
        ))
        XCTAssertEqual(canGoBackCalls, 1)
        XCTAssertEqual(targetEligibilityCalls, 1)
        XCTAssertFalse(session.isIgnoringCurrentGesture)

        XCTAssertNil(session.process(
            phase: .changed, deltaX: 1, deltaY: 14, hasMomentum: false,
            isDirectionInverted: true, isRTL: false,
            canGoBack: { canGoBackCalls += 1; return true },
            targetEligibility: { targetEligibilityCalls += 1; return .both }
        ))
        XCTAssertTrue(session.isIgnoringCurrentGesture)

        for _ in 0..<20 {
            XCTAssertNil(session.process(
                phase: .changed, deltaX: 80, deltaY: 0, hasMomentum: false,
                isDirectionInverted: true, isRTL: false,
                canGoBack: { canGoBackCalls += 1; return true },
                targetEligibility: { targetEligibilityCalls += 1; return .both }
            ))
        }
        XCTAssertNil(session.process(
            phase: .ended, deltaX: 80, deltaY: 0, hasMomentum: false,
            isDirectionInverted: true, isRTL: false,
            canGoBack: { canGoBackCalls += 1; return true },
            targetEligibility: { targetEligibilityCalls += 1; return .both }
        ))
        XCTAssertEqual(canGoBackCalls, 1)
        XCTAssertEqual(targetEligibilityCalls, 1)

        // When neither back nor forward is available, target hit-test is skipped completely.
        XCTAssertNil(session.process(
            phase: .began, deltaX: 20, deltaY: 0, hasMomentum: false,
            isDirectionInverted: true, isRTL: false,
            canGoBack: { canGoBackCalls += 1; return false },
            canGoForward: { false },
            targetEligibility: { targetEligibilityCalls += 1; return .both }
        ))
        XCTAssertNil(session.process(
            phase: .changed, deltaX: 80, deltaY: 0, hasMomentum: false,
            isDirectionInverted: true, isRTL: false,
            canGoBack: { canGoBackCalls += 1; return true },
            canGoForward: { true },
            targetEligibility: { targetEligibilityCalls += 1; return .both }
        ))
        XCTAssertNil(session.process(
            phase: .ended, deltaX: 0, deltaY: 0, hasMomentum: false,
            isDirectionInverted: true, isRTL: false,
            canGoBack: { canGoBackCalls += 1; return true },
            canGoForward: { true },
            targetEligibility: { targetEligibilityCalls += 1; return .both }
        ))
        XCTAssertEqual(canGoBackCalls, 2)
        XCTAssertEqual(targetEligibilityCalls, 1)

        // Eligible horizontal swipe triggers once and still classifies only once at .began.
        XCTAssertNil(session.process(
            phase: .began, deltaX: 24, deltaY: 0, hasMomentum: false,
            isDirectionInverted: true, isRTL: false,
            canGoBack: { canGoBackCalls += 1; return true },
            targetEligibility: { targetEligibilityCalls += 1; return .both }
        ))
        XCTAssertEqual(session.process(
            phase: .changed, deltaX: 48, deltaY: 0, hasMomentum: false,
            isDirectionInverted: true, isRTL: false,
            canGoBack: { canGoBackCalls += 1; return true },
            targetEligibility: { targetEligibilityCalls += 1; return .both }
        ), .back)
        XCTAssertTrue(session.isIgnoringCurrentGesture)
        XCTAssertNil(session.process(
            phase: .changed, deltaX: 80, deltaY: 0, hasMomentum: false,
            isDirectionInverted: true, isRTL: false,
            canGoBack: { canGoBackCalls += 1; return true },
            targetEligibility: { targetEligibilityCalls += 1; return .both }
        ))
        XCTAssertNil(session.process(
            phase: .ended, deltaX: 0, deltaY: 0, hasMomentum: false,
            isDirectionInverted: true, isRTL: false,
            canGoBack: { canGoBackCalls += 1; return true },
            targetEligibility: { targetEligibilityCalls += 1; return .both }
        ))
        XCTAssertEqual(canGoBackCalls, 3)
        XCTAssertEqual(targetEligibilityCalls, 2)

        // Forward-only history over a carousel at its leading edge ignores forward swipe so the carousel scrolls.
        XCTAssertNil(session.process(
            phase: .began, deltaX: -24, deltaY: 0, hasMomentum: false,
            isDirectionInverted: true, isRTL: false,
            canGoBack: { false },
            canGoForward: { true },
            targetEligibility: { MacSwipeScrollTargetEligibility(allowsBack: true, allowsForward: false) }
        ))
        XCTAssertTrue(session.isIgnoringCurrentGesture)
        XCTAssertNil(session.process(
            phase: .ended, deltaX: -48, deltaY: 0, hasMomentum: false,
            isDirectionInverted: true, isRTL: false,
            canGoBack: { false },
            canGoForward: { true },
            targetEligibility: { .both }
        ))
    }

    private func performTwoFingerSwipe(
        on surface: MacSwipeNavigationSurfaceNSView,
        in window: NSWindow,
        direction: MacHorizontalSwipeDirection,
        at point: NSPoint = NSPoint(x: 320, y: 240),
        isRTL: Bool = false
    ) -> Bool {
        let sign: Double = (direction == .back ? 1 : -1) * (isRTL ? -1 : 1)
        let began = surface.handleScrollWheel(
            phase: .began,
            deltaX: 28 * sign,
            deltaY: 0,
            isDirectionInverted: true,
            isRTL: isRTL,
            locationInWindow: point,
            in: window
        )
        let changed = surface.handleScrollWheel(
            phase: .changed,
            deltaX: 48 * sign,
            deltaY: 0,
            isDirectionInverted: true,
            isRTL: isRTL,
            locationInWindow: point,
            in: window
        )
        let ended = surface.handleScrollWheel(
            phase: .ended,
            deltaX: 0,
            deltaY: 0,
            isDirectionInverted: true,
            isRTL: isRTL,
            locationInWindow: point,
            in: window
        )
        return began || changed || ended
    }

    private func makeMainWindowHarness() -> (
        window: NSWindow,
        surface: MacSwipeNavigationSurfaceNSView,
        routeSwitch: MacRouteSwitch,
        getOverlay: () -> MacMainWindowNavigation.OverlayState,
        setOverlay: (MacMainWindowNavigation.OverlayState) -> Void,
        navigateShortcutBack: () -> Bool,
        navigateShortcutForward: () -> Bool
    ) {
        let window = makeTestWindow()
        let surface = MacSwipeNavigationSurfaceNSView(frame: NSRect(x: 200, y: 0, width: 440, height: 480))
        surface.isSwipeTrackingFromScrollEventsEnabled = { true }
        window.contentView?.addSubview(surface)

        let routeSwitch = MacRouteSwitch()
        var overlay = MacMainWindowNavigation.OverlayState(
            isNowPlayingPresented: false,
            isWindowFullScreen: false,
            showsFullscreenEffectPicker: false
        )

        let closeNowPlaying: @MainActor () -> Void = {
            overlay = MacMainWindowNavigation.OverlayState(
                isNowPlayingPresented: false,
                isWindowFullScreen: overlay.isWindowFullScreen,
                showsFullscreenEffectPicker: overlay.showsFullscreenEffectPicker
            )
        }
        let navigateToRoute: @MainActor (MacRoute) -> Void = { destination in
            routeSwitch.requested = destination
            routeSwitch.shown = destination
            routeSwitch.resetDetailNavigation()
        }

        let handler = MacMainWindowNavigation.makeHandler(
            routeSwitch: routeSwitch,
            overlay: { overlay },
            closeNowPlaying: closeNowPlaying,
            navigateToRoute: navigateToRoute
        )
        surface.navigationHandler = handler

        return (
            window: window,
            surface: surface,
            routeSwitch: routeSwitch,
            getOverlay: { overlay },
            setOverlay: { overlay = $0 },
            navigateShortcutBack: { handler.performBack() },
            navigateShortcutForward: { handler.performForward() }
        )
    }

    func testMainWindowNavigationUnifiesSidebarHistoryAndDetailAcrossShortcutsMouseAndSwipes() {
        let harness = makeMainWindowHarness()
        let routeSwitch = harness.routeSwitch
        let surface = harness.surface
        let window = harness.window

        // Navigate Home -> Songs -> Albums via sidebar.
        routeSwitch.recordTransition(from: .home, to: .section(.songs))
        routeSwitch.requested = .section(.songs)
        routeSwitch.shown = .section(.songs)
        routeSwitch.recordTransition(from: .section(.songs), to: .section(.albums))
        routeSwitch.requested = .section(.albums)
        routeSwitch.shown = .section(.albums)

        // Open an inline detail inside Albums.
        let detailID = UUID()
        var detailPopCount = 0
        routeSwitch.registerDetailBackHandler(id: detailID) {
            detailPopCount += 1
            routeSwitch.unregisterDetailBackHandler(id: detailID)
        }

        // Two-finger swipe outside the detail surface (over sidebar) is ignored.
        XCTAssertFalse(performTwoFingerSwipe(
            on: surface, in: window, direction: .back, at: NSPoint(x: 80, y: 240)
        ))
        XCTAssertEqual(detailPopCount, 0)

        // Two-finger swipe inside detail pops the detail first without leaving Albums.
        XCTAssertTrue(performTwoFingerSwipe(on: surface, in: window, direction: .back))
        XCTAssertEqual(detailPopCount, 1)
        XCTAssertEqual(routeSwitch.requested, .section(.albums))

        // Mouse Back navigates sidebar history Albums -> Songs.
        XCTAssertTrue(surface.handleOtherMouseUp(buttonNumber: 3, in: window))
        XCTAssertEqual(routeSwitch.requested, .section(.songs))

        // Three-finger back swipe navigates sidebar history Songs -> Home.
        XCTAssertTrue(surface.handleThreeFingerSwipe(deltaX: 1, isRTL: false, in: window))
        XCTAssertEqual(routeSwitch.requested, .home)
        XCTAssertFalse(surface.handleOtherMouseUp(buttonNumber: 3, in: window))

        // Mouse Forward navigates forward Home -> Songs.
        XCTAssertTrue(surface.handleOtherMouseUp(buttonNumber: 4, in: window))
        XCTAssertEqual(routeSwitch.requested, .section(.songs))

        // Two-finger forward swipe navigates forward Songs -> Albums.
        XCTAssertTrue(performTwoFingerSwipe(on: surface, in: window, direction: .forward))
        XCTAssertEqual(routeSwitch.requested, .section(.albums))
        XCTAssertFalse(surface.handleOtherMouseUp(buttonNumber: 4, in: window))

        // Shortcut back/forward and three-finger forward swipe share the exact same stack.
        XCTAssertTrue(harness.navigateShortcutBack())
        XCTAssertEqual(routeSwitch.requested, .section(.songs))
        XCTAssertTrue(surface.handleThreeFingerSwipe(deltaX: -1, isRTL: false, in: window))
        XCTAssertEqual(routeSwitch.requested, .section(.albums))
        XCTAssertTrue(harness.navigateShortcutBack())
        XCTAssertEqual(routeSwitch.requested, .section(.songs))
        XCTAssertTrue(harness.navigateShortcutForward())
        XCTAssertEqual(routeSwitch.requested, .section(.albums))
    }

    func testWindowedNowPlayingClosesFirstOnBackAndBlocksForwardAcrossAllTriggers() {
        let harness = makeMainWindowHarness()
        let routeSwitch = harness.routeSwitch
        let surface = harness.surface
        let window = harness.window

        // Prepare both back and forward history plus an active detail back handler underneath Now Playing.
        routeSwitch.recordTransition(from: .home, to: .section(.songs))
        routeSwitch.recordTransition(from: .section(.songs), to: .section(.albums))
        routeSwitch.requested = .section(.albums)
        routeSwitch.shown = .section(.albums)
        XCTAssertEqual(routeSwitch.popBack(current: .section(.albums)), .section(.songs))
        routeSwitch.requested = .section(.songs)
        routeSwitch.shown = .section(.songs)
        XCTAssertTrue(routeSwitch.canGoBack)
        XCTAssertTrue(routeSwitch.canGoForward)

        let detailID = UUID()
        var detailPopCount = 0
        routeSwitch.registerDetailBackHandler(id: detailID) {
            detailPopCount += 1
            routeSwitch.unregisterDetailBackHandler(id: detailID)
        }

        let windowedNowPlaying = MacMainWindowNavigation.OverlayState(
            isNowPlayingPresented: true,
            isWindowFullScreen: false,
            showsFullscreenEffectPicker: false
        )
        harness.setOverlay(windowedNowPlaying)

        // All forward triggers are blocked while Now Playing covers the library.
        XCTAssertFalse(harness.navigateShortcutForward())
        XCTAssertFalse(surface.handleOtherMouseUp(buttonNumber: 4, in: window))
        XCTAssertFalse(surface.handleThreeFingerSwipe(deltaX: -1, isRTL: false, in: window))
        XCTAssertFalse(performTwoFingerSwipe(on: surface, in: window, direction: .forward))
        XCTAssertTrue(harness.getOverlay().isNowPlayingPresented)
        XCTAssertEqual(routeSwitch.requested, .section(.songs))
        XCTAssertEqual(detailPopCount, 0)

        // Every back trigger closes Now Playing first without touching hidden detail or sidebar history.
        let backTriggers: [() -> Bool] = [
            { harness.navigateShortcutBack() },
            { surface.handleOtherMouseUp(buttonNumber: 3, in: window) },
            { surface.handleThreeFingerSwipe(deltaX: 1, isRTL: false, in: window) },
            { self.performTwoFingerSwipe(on: surface, in: window, direction: .back) }
        ]
        for trigger in backTriggers {
            harness.setOverlay(windowedNowPlaying)
            XCTAssertTrue(trigger())
            XCTAssertFalse(harness.getOverlay().isNowPlayingPresented)
            XCTAssertEqual(detailPopCount, 0)
            XCTAssertEqual(routeSwitch.requested, .section(.songs))
        }

        // Once Now Playing is closed, back pops the detail first, then sidebar history, and forward works again.
        XCTAssertTrue(harness.navigateShortcutBack())
        XCTAssertEqual(detailPopCount, 1)
        XCTAssertEqual(routeSwitch.requested, .section(.songs))
        XCTAssertTrue(harness.navigateShortcutForward())
        XCTAssertEqual(routeSwitch.requested, .section(.albums))
    }

    func testFullScreenNowPlayingAndEffectPickerBlockBackAndForwardAcrossAllTriggers() {
        let harness = makeMainWindowHarness()
        let routeSwitch = harness.routeSwitch
        let surface = harness.surface
        let window = harness.window

        routeSwitch.recordTransition(from: .home, to: .section(.songs))
        routeSwitch.recordTransition(from: .section(.songs), to: .section(.albums))
        routeSwitch.requested = .section(.albums)
        routeSwitch.shown = .section(.albums)
        XCTAssertEqual(routeSwitch.popBack(current: .section(.albums)), .section(.songs))
        routeSwitch.requested = .section(.songs)
        routeSwitch.shown = .section(.songs)

        let detailID = UUID()
        var detailPopCount = 0
        routeSwitch.registerDetailBackHandler(id: detailID) {
            detailPopCount += 1
            routeSwitch.unregisterDetailBackHandler(id: detailID)
        }

        let blockedStates: [MacMainWindowNavigation.OverlayState] = [
            .init(isNowPlayingPresented: true, isWindowFullScreen: true, showsFullscreenEffectPicker: false),
            .init(isNowPlayingPresented: false, isWindowFullScreen: false, showsFullscreenEffectPicker: true),
            .init(isNowPlayingPresented: true, isWindowFullScreen: false, showsFullscreenEffectPicker: true)
        ]

        for blockedState in blockedStates {
            harness.setOverlay(blockedState)
            XCTAssertFalse(harness.navigateShortcutBack())
            XCTAssertFalse(harness.navigateShortcutForward())
            XCTAssertFalse(surface.handleOtherMouseUp(buttonNumber: 3, in: window))
            XCTAssertFalse(surface.handleOtherMouseUp(buttonNumber: 4, in: window))
            XCTAssertFalse(surface.handleThreeFingerSwipe(deltaX: 1, isRTL: false, in: window))
            XCTAssertFalse(surface.handleThreeFingerSwipe(deltaX: -1, isRTL: false, in: window))
            XCTAssertFalse(performTwoFingerSwipe(on: surface, in: window, direction: .back))
            XCTAssertFalse(performTwoFingerSwipe(on: surface, in: window, direction: .forward))
            XCTAssertEqual(harness.getOverlay(), blockedState)
            XCTAssertEqual(detailPopCount, 0)
            XCTAssertEqual(routeSwitch.requested, .section(.songs))
        }

        // Library full-screen (without Now Playing or effect picker) keeps back/forward active.
        harness.setOverlay(.init(
            isNowPlayingPresented: false,
            isWindowFullScreen: true,
            showsFullscreenEffectPicker: false
        ))
        XCTAssertTrue(surface.handleOtherMouseUp(buttonNumber: 3, in: window))
        XCTAssertEqual(detailPopCount, 1)
        XCTAssertTrue(surface.handleOtherMouseUp(buttonNumber: 4, in: window))
        XCTAssertEqual(routeSwitch.requested, .section(.albums))
    }

    func testSheetWindowDismissesViaRegistryWhileMainWindowIgnoresEventsWithAttachedSheet() {
        let sheetWindow = makeTestWindow()
        let sheetSurface = MacSwipeNavigationSurfaceNSView(frame: NSRect(x: 0, y: 0, width: 640, height: 480))
        sheetSurface.usesWindowBounds = true
        sheetSurface.isSwipeTrackingFromScrollEventsEnabled = { true }
        sheetWindow.contentView?.addSubview(sheetSurface)

        let token = UUID()
        defer { MacSwipeNavigationRegistry.shared.unregisterBack(token: token, from: sheetWindow) }
        var sheetBackCount = 0
        MacSwipeNavigationRegistry.shared.registerBack(token: token, for: sheetWindow, priority: .detail) {
            sheetBackCount += 1
        }

        // Sheet windows still route mouse Back, 3-finger back swipe, and 2-finger back swipe via the registry.
        XCTAssertTrue(sheetSurface.handleOtherMouseUp(buttonNumber: 3, in: sheetWindow))
        XCTAssertTrue(sheetSurface.handleThreeFingerSwipe(deltaX: 1, isRTL: false, in: sheetWindow))
        XCTAssertTrue(performTwoFingerSwipe(on: sheetSurface, in: sheetWindow, direction: .back))
        XCTAssertEqual(sheetBackCount, 3)

        // Forward is a no-op in sheet windows.
        XCTAssertFalse(sheetSurface.handleOtherMouseUp(buttonNumber: 4, in: sheetWindow))
        XCTAssertFalse(sheetSurface.handleThreeFingerSwipe(deltaX: -1, isRTL: false, in: sheetWindow))
        XCTAssertFalse(performTwoFingerSwipe(on: sheetSurface, in: sheetWindow, direction: .forward))
        XCTAssertEqual(sheetBackCount, 3)

        // Meanwhile the main window ignores all gestures while a sheet is attached.
        let mainWindow = StubWindowWithAttachedSheetForGestures(sheet: sheetWindow)
        let mainSurface = MacSwipeNavigationSurfaceNSView(frame: NSRect(x: 0, y: 0, width: 640, height: 480))
        mainSurface.isSwipeTrackingFromScrollEventsEnabled = { true }
        var mainBackCalls = 0
        var mainForwardCalls = 0
        mainSurface.navigationHandler = MacSwipeNavigationHandler(
            canGoBack: { true },
            canGoForward: { true },
            performBack: { mainBackCalls += 1; return true },
            performForward: { mainForwardCalls += 1; return true }
        )
        mainWindow.contentView?.addSubview(mainSurface)

        XCTAssertFalse(mainSurface.handleOtherMouseUp(buttonNumber: 3, in: mainWindow))
        XCTAssertFalse(mainSurface.handleOtherMouseUp(buttonNumber: 4, in: mainWindow))
        XCTAssertFalse(mainSurface.handleThreeFingerSwipe(deltaX: 1, isRTL: false, in: mainWindow))
        XCTAssertFalse(performTwoFingerSwipe(on: mainSurface, in: mainWindow, direction: .back))
        XCTAssertEqual(mainBackCalls, 0)
        XCTAssertEqual(mainForwardCalls, 0)
    }

    func testMultiLevelSheetSharesSingleWindowMonitorAndNeverDoublePopsOnOneSwipe() {
        let registry = MacSwipeNavigationRegistry.shared
        let sheetWindow = makeTestWindow()

        let page1Surface = MacSwipeNavigationSurfaceNSView(frame: NSRect(x: 0, y: 0, width: 640, height: 480))
        page1Surface.usesWindowBounds = true
        page1Surface.isSwipeTrackingFromScrollEventsEnabled = { true }

        let page2Surface = MacSwipeNavigationSurfaceNSView(frame: NSRect(x: 0, y: 0, width: 640, height: 480))
        page2Surface.usesWindowBounds = true
        page2Surface.isSwipeTrackingFromScrollEventsEnabled = { true }

        sheetWindow.contentView?.addSubview(page1Surface)
        sheetWindow.contentView?.addSubview(page2Surface)
        defer {
            page2Surface.removeFromSuperview()
            page1Surface.removeFromSuperview()
        }

        XCTAssertEqual(registry.registeredSurfaceCount(for: sheetWindow), 2)
        XCTAssertTrue(registry.hasActiveMonitor(for: sheetWindow))

        let token1 = UUID()
        let token2 = UUID()
        defer {
            registry.unregisterBack(token: token1, from: sheetWindow)
            registry.unregisterBack(token: token2, from: sheetWindow)
        }

        var popped: [String] = []
        registry.registerBack(token: token1, for: sheetWindow, priority: .detail) {
            popped.append("page1")
            registry.unregisterBack(token: token1, from: sheetWindow)
            page1Surface.removeFromSuperview()
        }
        registry.registerBack(token: token2, for: sheetWindow, priority: .detail) {
            popped.append("page2")
            registry.unregisterBack(token: token2, from: sheetWindow)
            page2Surface.removeFromSuperview()
        }

        let point = NSPoint(x: 320, y: 240)
        // One continuous two-finger swipe across threshold with extra changed/ended frames:
        // must pop ONLY page2, never spilling into page1.
        XCTAssertFalse(page2Surface.handleScrollWheel(
            phase: .began, deltaX: 28, deltaY: 0,
            isDirectionInverted: true, isRTL: false,
            locationInWindow: point, in: sheetWindow
        ))
        XCTAssertTrue(page2Surface.handleScrollWheel(
            phase: .changed, deltaX: 48, deltaY: 0,
            isDirectionInverted: true, isRTL: false,
            locationInWindow: point, in: sheetWindow
        ))
        XCTAssertEqual(popped, ["page2"])
        XCTAssertEqual(registry.registeredSurfaceCount(for: sheetWindow), 1)
        XCTAssertTrue(registry.hasActiveMonitor(for: sheetWindow))

        // Remaining frames of the same gesture delivered to the underlying surface are ignored.
        XCTAssertFalse(page1Surface.handleScrollWheel(
            phase: .changed, deltaX: 60, deltaY: 0,
            isDirectionInverted: true, isRTL: false,
            locationInWindow: point, in: sheetWindow
        ))
        XCTAssertFalse(page1Surface.handleScrollWheel(
            phase: .ended, deltaX: 40, deltaY: 0,
            isDirectionInverted: true, isRTL: false,
            locationInWindow: point, in: sheetWindow
        ))
        XCTAssertEqual(popped, ["page2"])

        // A distinct second swipe pops page1 and tears down the window's single monitor.
        XCTAssertTrue(performTwoFingerSwipe(on: page1Surface, in: sheetWindow, direction: .back))
        XCTAssertEqual(popped, ["page2", "page1"])
        XCTAssertEqual(registry.registeredSurfaceCount(for: sheetWindow), 0)
        XCTAssertFalse(registry.hasActiveMonitor(for: sheetWindow))
    }
}
