#if os(macOS)
import AppKit
import PrimuseKit
import SwiftUI

enum MacSwipeBackPriority: Int, Comparable {
    case detail = 0
    case overlay = 1

    static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

/// Window-scoped LIFO registry of macOS inline back-navigation handlers.
/// Detail screens register at `.detail`, while overlays register at `.overlay`
/// (with `action: nil` acting as a barrier that blocks hidden `.detail` handlers underneath).
@MainActor
final class MacSwipeNavigationRegistry {
    static let shared = MacSwipeNavigationRegistry()

    private struct Entry {
        let token: UUID
        let priority: MacSwipeBackPriority
        let sequence: UInt64
        let action: (@MainActor () -> Void)?
    }

    private var backHandlers: [ObjectIdentifier: [Entry]] = [:]
    private var nextSequence: UInt64 = 0

    func registerBack(
        token: UUID,
        for window: NSWindow,
        priority: MacSwipeBackPriority,
        action: (@MainActor () -> Void)?
    ) {
        let key = ObjectIdentifier(window)
        var list = backHandlers[key] ?? []
        if let index = list.firstIndex(where: { $0.token == token }) {
            let existing = list[index]
            list[index] = Entry(
                token: token,
                priority: priority,
                sequence: existing.sequence,
                action: action
            )
        } else {
            nextSequence &+= 1
            list.append(Entry(token: token, priority: priority, sequence: nextSequence, action: action))
        }
        backHandlers[key] = list
    }

    func unregisterBack(token: UUID, from window: NSWindow?) {
        if let window {
            let key = ObjectIdentifier(window)
            backHandlers[key]?.removeAll { $0.token == token }
            if backHandlers[key]?.isEmpty == true {
                backHandlers.removeValue(forKey: key)
            }
            return
        }
        for key in Array(backHandlers.keys) {
            backHandlers[key]?.removeAll { $0.token == token }
            if backHandlers[key]?.isEmpty == true {
                backHandlers.removeValue(forKey: key)
            }
        }
    }

    func canGoBack(in window: NSWindow) -> Bool {
        topEntry(in: backHandlers[ObjectIdentifier(window)])?.action != nil
    }

    @discardableResult
    func performBack(in window: NSWindow) -> Bool {
        guard let action = topEntry(in: backHandlers[ObjectIdentifier(window)])?.action else {
            return false
        }
        action()
        return true
    }

    private func topEntry(in entries: [Entry]?) -> Entry? {
        entries?.max { lhs, rhs in
            if lhs.priority != rhs.priority {
                return lhs.priority < rhs.priority
            }
            return lhs.sequence < rhs.sequence
        }
    }
}

@MainActor
enum MacSwipeScrollTargetClassifier {
    static func allowsBackSwipe(from hitView: NSView?, isRTL: Bool) -> Bool {
        var current = hitView
        while let candidate = current {
            if isExemptTextOrSlider(candidate) {
                return false
            }
            if let clipView = candidate as? NSClipView,
               let documentView = clipView.documentView,
               isExemptTextOrSlider(documentView) {
                return false
            }
            if let scrollView = candidate as? NSScrollView,
               let documentView = scrollView.documentView {
                if isExemptTextOrSlider(documentView) {
                    return false
                }
                let docBounds = documentView.bounds
                let clipBounds = scrollView.contentView.bounds
                if docBounds.width > clipBounds.width + 1 {
                    let atBackEdge = isRTL
                        ? clipBounds.maxX >= docBounds.maxX - 1
                        : clipBounds.minX <= docBounds.minX + 1
                    if !atBackEdge {
                        return false
                    }
                }
            }
            current = candidate.superview
        }
        return true
    }

    private static func isExemptTextOrSlider(_ view: NSView) -> Bool {
        if view is NSSlider {
            return true
        }
        if let textField = view as? NSTextField,
           textField.isEditable || textField.isSelectable {
            return true
        }
        if let text = view as? NSText,
           text.isEditable || text.isSelectable || (text as? NSTextView)?.isFieldEditor == true {
            return true
        }
        return false
    }
}

@MainActor
struct MacSwipeScrollGestureSession {
    private enum State {
        case idle
        case ignored
        case tracking(isRTL: Bool)
    }

    private var state: State = .idle
    private var recognizer = MacHorizontalSwipeRecognizer()

    var isIgnoringCurrentGesture: Bool {
        if case .ignored = state { return true }
        return false
    }

    mutating func reset() {
        state = .idle
        recognizer.reset()
    }

    mutating func process(
        phase: MacHorizontalSwipePhase,
        deltaX: Double,
        deltaY: Double,
        hasMomentum: Bool,
        isDirectionInverted: Bool,
        isRTL: Bool,
        canGoBack: () -> Bool,
        isTargetEligible: () -> Bool
    ) -> MacHorizontalSwipeDirection? {
        guard !hasMomentum else { return nil }

        switch phase {
        case .cancelled:
            reset()
            return nil

        case .began:
            recognizer.reset()
            guard canGoBack(), isTargetEligible() else {
                state = .ignored
                return nil
            }
            state = .tracking(isRTL: isRTL)

        case .changed:
            guard case .tracking = state else { return nil }

        case .ended:
            guard case .tracking(let trackedIsRTL) = state else {
                reset()
                return nil
            }
            state = .idle
            return recognizer.process(
                deltaX: deltaX,
                deltaY: deltaY,
                phase: .ended,
                hasMomentum: false,
                isDirectionInverted: isDirectionInverted,
                isRightToLeft: trackedIsRTL,
                canTriggerBack: true,
                canTriggerForward: false
            )
        }

        guard case .tracking(let trackedIsRTL) = state else { return nil }
        let direction = recognizer.process(
            deltaX: deltaX,
            deltaY: deltaY,
            phase: phase,
            hasMomentum: false,
            isDirectionInverted: isDirectionInverted,
            isRightToLeft: trackedIsRTL,
            canTriggerBack: true,
            canTriggerForward: false
        )
        if recognizer.isRejectedAsVertical || recognizer.hasTriggeredInGesture {
            state = .ignored
        }
        return direction
    }
}

extension View {
    func macSwipeBackHandler(
        priority: MacSwipeBackPriority = .detail,
        isEnabled: Bool = true,
        action: (@MainActor () -> Void)?
    ) -> some View {
        background {
            MacSwipeBackRegistrationBridge(
                priority: priority,
                isEnabled: isEnabled,
                action: action
            )
            .allowsHitTesting(false)
            .frame(width: 0, height: 0)
        }
    }

    func macSwipeBackBlocker(
        priority: MacSwipeBackPriority = .overlay,
        isEnabled: Bool = true
    ) -> some View {
        macSwipeBackHandler(priority: priority, isEnabled: isEnabled, action: nil)
    }

    func macSwipeNavigationSurface(usesWindowBounds: Bool = false) -> some View {
        background {
            MacSwipeNavigationSurfaceBridge(usesWindowBounds: usesWindowBounds)
                .allowsHitTesting(false)
        }
    }
}

private struct MacSwipeBackRegistrationBridge: NSViewRepresentable {
    let priority: MacSwipeBackPriority
    let isEnabled: Bool
    let action: (@MainActor () -> Void)?

    func makeNSView(context: Context) -> MacSwipeBackRegistrationNSView {
        let view = MacSwipeBackRegistrationNSView()
        view.update(priority: priority, isEnabled: isEnabled, action: action)
        return view
    }

    func updateNSView(_ nsView: MacSwipeBackRegistrationNSView, context: Context) {
        nsView.update(priority: priority, isEnabled: isEnabled, action: action)
    }

    static func dismantleNSView(_ nsView: MacSwipeBackRegistrationNSView, coordinator: ()) {
        nsView.unregister()
    }
}

private final class MacSwipeBackRegistrationNSView: NSView {
    private let token = UUID()
    private weak var registeredWindow: NSWindow?
    private var priority: MacSwipeBackPriority = .detail
    private var isEnabled = true
    private var action: (@MainActor () -> Void)?

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func update(
        priority: MacSwipeBackPriority,
        isEnabled: Bool,
        action: (@MainActor () -> Void)?
    ) {
        self.priority = priority
        self.isEnabled = isEnabled
        self.action = action
        syncRegistration()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        syncRegistration()
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil {
            unregister()
        }
    }

    func unregister() {
        MacSwipeNavigationRegistry.shared.unregisterBack(token: token, from: registeredWindow)
        registeredWindow = nil
    }

    private func syncRegistration() {
        if let registeredWindow, registeredWindow !== window {
            MacSwipeNavigationRegistry.shared.unregisterBack(token: token, from: registeredWindow)
            self.registeredWindow = nil
        }
        guard isEnabled, let window else {
            if let registeredWindow {
                MacSwipeNavigationRegistry.shared.unregisterBack(token: token, from: registeredWindow)
                self.registeredWindow = nil
            }
            return
        }
        registeredWindow = window
        MacSwipeNavigationRegistry.shared.registerBack(
            token: token,
            for: window,
            priority: priority,
            action: action
        )
    }
}

private final class MacGestureEventBox: @unchecked Sendable {
    let event: NSEvent
    init(_ event: NSEvent) { self.event = event }
}

private struct MacSwipeNavigationSurfaceBridge: NSViewRepresentable {
    let usesWindowBounds: Bool

    func makeNSView(context: Context) -> MacSwipeNavigationSurfaceNSView {
        let view = MacSwipeNavigationSurfaceNSView()
        view.usesWindowBounds = usesWindowBounds
        return view
    }

    func updateNSView(_ nsView: MacSwipeNavigationSurfaceNSView, context: Context) {
        nsView.usesWindowBounds = usesWindowBounds
    }

    static func dismantleNSView(_ nsView: MacSwipeNavigationSurfaceNSView, coordinator: ()) {
        nsView.removeMonitor()
    }
}

private final class MacSwipeNavigationSurfaceNSView: NSView {
    var usesWindowBounds = false
    private var scrollSession = MacSwipeScrollGestureSession()
    nonisolated(unsafe) private var monitor: Any?

    deinit {
        if let monitor { NSEvent.removeMonitor(monitor) }
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            installMonitorIfNeeded()
        } else {
            removeMonitor()
        }
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil {
            removeMonitor()
        }
    }

    func removeMonitor() {
        scrollSession.reset()
        if let monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
    }

    private func installMonitorIfNeeded() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(
            matching: [.scrollWheel, .swipe, .otherMouseUp]
        ) { [weak self] event in
            let box = MacGestureEventBox(event)
            let consumed = MainActor.assumeIsolated {
                self?.handle(box.event) ?? false
            }
            return consumed ? nil : event
        }
    }

    private func handle(_ event: NSEvent) -> Bool {
        guard let hostWindow = window else {
            scrollSession.reset()
            return false
        }
        if hostWindow.attachedSheet != nil {
            scrollSession.reset()
            return false
        }
        guard event.window === hostWindow else {
            return false
        }
        let isRTL = userInterfaceLayoutDirection == .rightToLeft

        switch event.type {
        case .otherMouseUp:
            guard isPointInSurface(event.locationInWindow) else { return false }
            guard MacNavigationPointerPolicy.direction(
                forOtherMouseButtonNumber: event.buttonNumber
            ) == .back else { return false }
            return MacSwipeNavigationRegistry.shared.performBack(in: hostWindow)

        case .swipe:
            guard isPointInSurface(event.locationInWindow) else { return false }
            guard MacNavigationPointerPolicy.direction(
                forThreeFingerSwipeDeltaX: Double(event.deltaX),
                isRightToLeft: isRTL
            ) == .back else { return false }
            return MacSwipeNavigationRegistry.shared.performBack(in: hostWindow)

        case .scrollWheel:
            guard event.momentumPhase.isEmpty,
                  event.hasPreciseScrollingDeltas,
                  let phase = mapPhase(event.phase) else {
                return false
            }
            let direction = scrollSession.process(
                phase: phase,
                deltaX: Double(event.scrollingDeltaX),
                deltaY: Double(event.scrollingDeltaY),
                hasMomentum: false,
                isDirectionInverted: event.isDirectionInvertedFromDevice,
                isRTL: isRTL,
                canGoBack: {
                    NSEvent.isSwipeTrackingFromScrollEventsEnabled
                        && MacSwipeNavigationRegistry.shared.canGoBack(in: hostWindow)
                },
                isTargetEligible: { [self] in
                    isScrollTargetEligible(at: event.locationInWindow, in: hostWindow, isRTL: isRTL)
                }
            )
            if direction == .back {
                return MacSwipeNavigationRegistry.shared.performBack(in: hostWindow)
            }
            return false

        default:
            return false
        }
    }

    private func isPointInSurface(_ locationInWindow: NSPoint) -> Bool {
        guard !usesWindowBounds else { return true }
        let localPoint = convert(locationInWindow, from: nil)
        return bounds.contains(localPoint)
    }

    private func isScrollTargetEligible(
        at locationInWindow: NSPoint,
        in hostWindow: NSWindow,
        isRTL: Bool
    ) -> Bool {
        guard isPointInSurface(locationInWindow) else { return false }
        guard let contentView = hostWindow.contentView else { return true }
        let hitPoint = contentView.superview?.convert(locationInWindow, from: nil) ?? locationInWindow
        let hitView = contentView.hitTest(hitPoint)
        return MacSwipeScrollTargetClassifier.allowsBackSwipe(from: hitView, isRTL: isRTL)
    }

    private func mapPhase(_ phase: NSEvent.Phase) -> MacHorizontalSwipePhase? {
        if phase.contains(.cancelled) { return .cancelled }
        if phase.contains(.ended) { return .ended }
        if phase.contains(.began) { return .began }
        if phase.contains(.changed) { return .changed }
        return nil
    }
}

extension PMWindowZoomController {
    static func performTitleBarDoubleClick(on window: NSWindow) {
        let preference = UserDefaults.standard.persistentDomain(
            forName: UserDefaults.globalDomain
        )?["AppleActionOnDoubleClick"] as? String
        switch MacTitleBarDoubleClickAction.resolved(preferenceValue: preference) {
        case .zoom:
            toggle(window)
        case .minimize:
            window.miniaturize(nil)
        case .none:
            break
        }
    }
}
#endif
