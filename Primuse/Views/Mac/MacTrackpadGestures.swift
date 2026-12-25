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

/// Window-scoped LIFO registry of macOS inline back-navigation handlers for sheet and
/// auxiliary windows. Main-window navigation routes directly through `MacSwipeNavigationHandler`.
@MainActor
final class MacSwipeNavigationRegistry {
    static let shared = MacSwipeNavigationRegistry()

    private struct Entry {
        let token: UUID
        let priority: MacSwipeBackPriority
        let sequence: UInt64
        let action: (@MainActor () -> Void)?
    }

    @MainActor
    private struct WeakSurfaceBox {
        weak var view: MacSwipeNavigationSurfaceNSView?
    }

    @MainActor
    private final class WindowSurfaceHost {
        let windowID: ObjectIdentifier
        weak var window: NSWindow?
        var ledger = MacWindowSwipeSurfaceLedger()
        var viewsByToken: [UUID: WeakSurfaceBox] = [:]
        var scrollSession = MacSwipeScrollGestureSession()
        nonisolated(unsafe) var monitor: Any?

        init(window: NSWindow) {
            self.windowID = ObjectIdentifier(window)
            self.window = window
        }

        deinit {
            if let monitor {
                NSEvent.removeMonitor(monitor)
            }
        }
    }

    private var backHandlers: [ObjectIdentifier: [Entry]] = [:]
    private var surfaceHosts: [ObjectIdentifier: WindowSurfaceHost] = [:]
    private var nextSequence: UInt64 = 0
    nonisolated(unsafe) private var windowCloseObserver: NSObjectProtocol?

    init() {
        windowCloseObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let closingWindow = note.object as? NSWindow
            MainActor.assumeIsolated {
                guard let self, let closingWindow else { return }
                self.tearDownSurfaceHost(for: ObjectIdentifier(closingWindow))
            }
        }
    }

    deinit {
        if let windowCloseObserver {
            NotificationCenter.default.removeObserver(windowCloseObserver)
        }
    }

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

    // MARK: - Window-scoped swipe navigation surfaces (1 monitor + 1 session per NSWindow)

    func registerSurface(
        token: UUID,
        view: MacSwipeNavigationSurfaceNSView,
        for window: NSWindow
    ) {
        pruneDeadSurfaceHosts()
        let key = ObjectIdentifier(window)
        let host = surfaceHosts[key] ?? {
            let created = WindowSurfaceHost(window: window)
            surfaceHosts[key] = created
            return created
        }()
        host.window = window
        host.viewsByToken[token] = WeakSurfaceBox(view: view)
        let shouldInstall = host.ledger.register(token: token)
        if shouldInstall || host.monitor == nil {
            installMonitor(for: host)
        }
    }

    func unregisterSurface(token: UUID, from window: NSWindow?) {
        if let window {
            let key = ObjectIdentifier(window)
            unregisterSurface(token: token, fromHostKey: key)
            return
        }
        for key in Array(surfaceHosts.keys) {
            unregisterSurface(token: token, fromHostKey: key)
        }
    }

    func registeredSurfaceCount(for window: NSWindow) -> Int {
        pruneDeadSurfaceHosts()
        guard let host = surfaceHosts[ObjectIdentifier(window)] else { return 0 }
        pruneDeadViews(in: host)
        return host.ledger.count
    }

    func hasActiveMonitor(for window: NSWindow) -> Bool {
        pruneDeadSurfaceHosts()
        return surfaceHosts[ObjectIdentifier(window)]?.monitor != nil
    }

    func handle(
        _ event: NSEvent,
        in hostWindow: NSWindow,
        fallbackSurface: MacSwipeNavigationSurfaceNSView
    ) -> Bool {
        let host = surfaceHost(for: hostWindow)
        let surface = activeSurface(in: host, for: hostWindow) ?? fallbackSurface
        return handleEvent(event, in: hostWindow, host: host, surface: surface)
    }

    func handleOtherMouseUp(
        buttonNumber: Int,
        in hostWindow: NSWindow,
        fallbackSurface: MacSwipeNavigationSurfaceNSView
    ) -> Bool {
        let host = surfaceHost(for: hostWindow)
        guard hostWindow.attachedSheet == nil else {
            host.scrollSession.reset()
            return false
        }
        guard let direction = MacNavigationPointerPolicy.direction(
            forOtherMouseButtonNumber: buttonNumber
        ) else {
            return false
        }
        let surface = activeSurface(in: host, for: hostWindow) ?? fallbackSurface
        return surface.performNavigation(direction, in: hostWindow)
    }

    func handleThreeFingerSwipe(
        deltaX: Double,
        isRTL: Bool,
        in hostWindow: NSWindow,
        fallbackSurface: MacSwipeNavigationSurfaceNSView
    ) -> Bool {
        let host = surfaceHost(for: hostWindow)
        guard hostWindow.attachedSheet == nil else {
            host.scrollSession.reset()
            return false
        }
        guard let direction = MacNavigationPointerPolicy.direction(
            forThreeFingerSwipeDeltaX: deltaX,
            isRightToLeft: isRTL
        ) else {
            return false
        }
        let surface = activeSurface(in: host, for: hostWindow) ?? fallbackSurface
        return surface.performNavigation(direction, in: hostWindow)
    }

    func handleScrollWheel(
        phase: MacHorizontalSwipePhase,
        deltaX: Double,
        deltaY: Double,
        isDirectionInverted: Bool,
        isRTL: Bool,
        locationInWindow: NSPoint,
        in hostWindow: NSWindow,
        fallbackSurface: MacSwipeNavigationSurfaceNSView
    ) -> Bool {
        let host = surfaceHost(for: hostWindow)
        guard hostWindow.attachedSheet == nil else {
            host.scrollSession.reset()
            return false
        }
        let surface = activeSurface(in: host, for: hostWindow) ?? fallbackSurface
        let direction = host.scrollSession.process(
            phase: phase,
            deltaX: deltaX,
            deltaY: deltaY,
            hasMomentum: false,
            isDirectionInverted: isDirectionInverted,
            isRTL: isRTL,
            canGoBack: {
                surface.isSwipeTrackingFromScrollEventsEnabled() && surface.canNavigate(.back, in: hostWindow)
            },
            canGoForward: {
                surface.isSwipeTrackingFromScrollEventsEnabled() && surface.canNavigate(.forward, in: hostWindow)
            },
            targetEligibility: {
                surface.scrollTargetEligibility(at: locationInWindow, in: hostWindow, isRTL: isRTL)
            }
        )
        guard let direction else { return false }
        return surface.performNavigation(direction, in: hostWindow)
    }

    private func surfaceHost(for window: NSWindow) -> WindowSurfaceHost {
        let key = ObjectIdentifier(window)
        if let existing = surfaceHosts[key] {
            existing.window = window
            return existing
        }
        let created = WindowSurfaceHost(window: window)
        surfaceHosts[key] = created
        return created
    }

    private func installMonitor(for host: WindowSurfaceHost) {
        guard host.monitor == nil else { return }
        let windowID = host.windowID
        host.monitor = NSEvent.addLocalMonitorForEvents(
            matching: [.scrollWheel, .swipe, .otherMouseUp]
        ) { [weak self] event in
            let box = MacGestureEventBox(event)
            let consumed = MainActor.assumeIsolated {
                guard let self, let host = self.surfaceHosts[windowID] else { return false }
                return self.handleMonitorEvent(box.event, host: host)
            }
            return consumed ? nil : event
        }
    }

    private func handleMonitorEvent(_ event: NSEvent, host: WindowSurfaceHost) -> Bool {
        guard let hostWindow = host.window else {
            tearDownSurfaceHost(for: host.windowID)
            return false
        }
        guard let surface = activeSurface(in: host, for: hostWindow) else {
            tearDownSurfaceHost(for: host.windowID)
            return false
        }
        return handleEvent(event, in: hostWindow, host: host, surface: surface)
    }

    private func handleEvent(
        _ event: NSEvent,
        in hostWindow: NSWindow,
        host: WindowSurfaceHost,
        surface: MacSwipeNavigationSurfaceNSView
    ) -> Bool {
        if hostWindow.attachedSheet != nil {
            host.scrollSession.reset()
            return false
        }
        guard event.window === hostWindow else {
            return false
        }
        let isRTL = surface.userInterfaceLayoutDirection == .rightToLeft

        switch event.type {
        case .otherMouseUp:
            return handleOtherMouseUp(
                buttonNumber: event.buttonNumber,
                in: hostWindow,
                fallbackSurface: surface
            )

        case .swipe:
            return handleThreeFingerSwipe(
                deltaX: Double(event.deltaX),
                isRTL: isRTL,
                in: hostWindow,
                fallbackSurface: surface
            )

        case .scrollWheel:
            guard event.momentumPhase.isEmpty,
                  event.hasPreciseScrollingDeltas,
                  let phase = surface.mapPhase(event.phase) else {
                return false
            }
            return handleScrollWheel(
                phase: phase,
                deltaX: Double(event.scrollingDeltaX),
                deltaY: Double(event.scrollingDeltaY),
                isDirectionInverted: event.isDirectionInvertedFromDevice,
                isRTL: isRTL,
                locationInWindow: event.locationInWindow,
                in: hostWindow,
                fallbackSurface: surface
            )

        default:
            return false
        }
    }

    private func activeSurface(
        in host: WindowSurfaceHost,
        for hostWindow: NSWindow
    ) -> MacSwipeNavigationSurfaceNSView? {
        pruneDeadViews(in: host)
        guard let topToken = host.ledger.activeToken,
              let view = host.viewsByToken[topToken]?.view,
              view.window === hostWindow else {
            return nil
        }
        return view
    }

    private func unregisterSurface(token: UUID, fromHostKey key: ObjectIdentifier) {
        guard let host = surfaceHosts[key] else { return }
        host.viewsByToken.removeValue(forKey: token)
        let shouldTearDown = host.ledger.unregister(token: token)
        pruneDeadViews(in: host)
        if shouldTearDown || host.ledger.isEmpty {
            tearDownSurfaceHost(for: key)
        }
    }

    private func pruneDeadViews(in host: WindowSurfaceHost) {
        for (token, box) in host.viewsByToken where box.view == nil {
            host.viewsByToken.removeValue(forKey: token)
            host.ledger.unregister(token: token)
        }
    }

    private func pruneDeadSurfaceHosts() {
        for (key, host) in surfaceHosts {
            pruneDeadViews(in: host)
            if host.window == nil || host.ledger.isEmpty {
                tearDownSurfaceHost(for: key)
            }
        }
    }

    private func tearDownSurfaceHost(for key: ObjectIdentifier) {
        guard let host = surfaceHosts.removeValue(forKey: key) else { return }
        host.scrollSession.reset()
        if let monitor = host.monitor {
            NSEvent.removeMonitor(monitor)
            host.monitor = nil
        }
    }
}

struct MacSwipeNavigationHandler {
    let canGoBack: @MainActor () -> Bool
    let canGoForward: @MainActor () -> Bool
    let performBack: @MainActor () -> Bool
    let performForward: @MainActor () -> Bool
}

struct MacSwipeScrollTargetEligibility: Equatable {
    let allowsBack: Bool
    let allowsForward: Bool

    static let none = MacSwipeScrollTargetEligibility(allowsBack: false, allowsForward: false)
    static let both = MacSwipeScrollTargetEligibility(allowsBack: true, allowsForward: true)
}

@MainActor
enum MacSwipeScrollTargetClassifier {
    static func eligibility(from hitView: NSView?, isRTL: Bool) -> MacSwipeScrollTargetEligibility {
        var allowsBack = true
        var allowsForward = true
        var current = hitView
        while let candidate = current {
            if isExemptTextOrSlider(candidate) {
                return .none
            }
            if let clipView = candidate as? NSClipView,
               let documentView = clipView.documentView,
               isExemptTextOrSlider(documentView) {
                return .none
            }
            if let scrollView = candidate as? NSScrollView,
               let documentView = scrollView.documentView {
                if isExemptTextOrSlider(documentView) {
                    return .none
                }
                let docBounds = documentView.bounds
                let clipBounds = scrollView.contentView.bounds
                if docBounds.width > clipBounds.width + 1 {
                    let atBackEdge = isRTL
                        ? clipBounds.maxX >= docBounds.maxX - 1
                        : clipBounds.minX <= docBounds.minX + 1
                    let atForwardEdge = isRTL
                        ? clipBounds.minX <= docBounds.minX + 1
                        : clipBounds.maxX >= docBounds.maxX - 1
                    if !atBackEdge {
                        allowsBack = false
                    }
                    if !atForwardEdge {
                        allowsForward = false
                    }
                    if !allowsBack && !allowsForward {
                        return .none
                    }
                }
            }
            current = candidate.superview
        }
        return MacSwipeScrollTargetEligibility(allowsBack: allowsBack, allowsForward: allowsForward)
    }

    static func allowsBackSwipe(from hitView: NSView?, isRTL: Bool) -> Bool {
        eligibility(from: hitView, isRTL: isRTL).allowsBack
    }

    static func allowsForwardSwipe(from hitView: NSView?, isRTL: Bool) -> Bool {
        eligibility(from: hitView, isRTL: isRTL).allowsForward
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
        case tracking(isRTL: Bool, allowsBack: Bool, allowsForward: Bool)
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
        canGoForward: () -> Bool = { false },
        targetEligibility: () -> MacSwipeScrollTargetEligibility
    ) -> MacHorizontalSwipeDirection? {
        guard !hasMomentum else { return nil }

        switch phase {
        case .cancelled:
            reset()
            return nil

        case .began:
            recognizer.reset()
            let backAvailable = canGoBack()
            let forwardAvailable = canGoForward()
            guard backAvailable || forwardAvailable else {
                state = .ignored
                return nil
            }
            let eligibility = targetEligibility()
            let allowsBack = backAvailable && eligibility.allowsBack
            let allowsForward = forwardAvailable && eligibility.allowsForward
            guard allowsBack || allowsForward else {
                state = .ignored
                return nil
            }
            state = .tracking(isRTL: isRTL, allowsBack: allowsBack, allowsForward: allowsForward)

        case .changed:
            guard case .tracking = state else { return nil }

        case .ended:
            guard case .tracking(let trackedIsRTL, let allowsBack, let allowsForward) = state else {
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
                canTriggerBack: allowsBack,
                canTriggerForward: allowsForward
            )
        }

        guard case .tracking(let trackedIsRTL, let allowsBack, let allowsForward) = state else { return nil }
        let direction = recognizer.process(
            deltaX: deltaX,
            deltaY: deltaY,
            phase: phase,
            hasMomentum: false,
            isDirectionInverted: isDirectionInverted,
            isRightToLeft: trackedIsRTL,
            canTriggerBack: allowsBack,
            canTriggerForward: allowsForward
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

    func macSwipeNavigationSurface(
        usesWindowBounds: Bool = false,
        handler: MacSwipeNavigationHandler? = nil
    ) -> some View {
        background {
            MacSwipeNavigationSurfaceBridge(
                usesWindowBounds: usesWindowBounds,
                navigationHandler: handler
            )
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
    let navigationHandler: MacSwipeNavigationHandler?

    func makeNSView(context: Context) -> MacSwipeNavigationSurfaceNSView {
        let view = MacSwipeNavigationSurfaceNSView()
        view.usesWindowBounds = usesWindowBounds
        view.navigationHandler = navigationHandler
        return view
    }

    func updateNSView(_ nsView: MacSwipeNavigationSurfaceNSView, context: Context) {
        nsView.usesWindowBounds = usesWindowBounds
        nsView.navigationHandler = navigationHandler
    }

    static func dismantleNSView(_ nsView: MacSwipeNavigationSurfaceNSView, coordinator: ()) {
        nsView.navigationHandler = nil
        nsView.removeMonitor()
    }
}

final class MacSwipeNavigationSurfaceNSView: NSView {
    var usesWindowBounds = false
    var navigationHandler: MacSwipeNavigationHandler?
    var isSwipeTrackingFromScrollEventsEnabled: () -> Bool = {
        NSEvent.isSwipeTrackingFromScrollEventsEnabled
    }
    private let surfaceToken = UUID()
    private weak var registeredWindow: NSWindow?

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let window {
            if let registeredWindow, registeredWindow !== window {
                MacSwipeNavigationRegistry.shared.unregisterSurface(
                    token: surfaceToken,
                    from: registeredWindow
                )
            }
            registeredWindow = window
            MacSwipeNavigationRegistry.shared.registerSurface(
                token: surfaceToken,
                view: self,
                for: window
            )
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
        MacSwipeNavigationRegistry.shared.unregisterSurface(
            token: surfaceToken,
            from: registeredWindow
        )
        registeredWindow = nil
    }

    func handle(_ event: NSEvent) -> Bool {
        guard let hostWindow = window else { return false }
        return MacSwipeNavigationRegistry.shared.handle(
            event,
            in: hostWindow,
            fallbackSurface: self
        )
    }

    func handleOtherMouseUp(buttonNumber: Int, in hostWindow: NSWindow) -> Bool {
        MacSwipeNavigationRegistry.shared.handleOtherMouseUp(
            buttonNumber: buttonNumber,
            in: hostWindow,
            fallbackSurface: self
        )
    }

    func handleThreeFingerSwipe(
        deltaX: Double,
        isRTL: Bool,
        in hostWindow: NSWindow
    ) -> Bool {
        MacSwipeNavigationRegistry.shared.handleThreeFingerSwipe(
            deltaX: deltaX,
            isRTL: isRTL,
            in: hostWindow,
            fallbackSurface: self
        )
    }

    func handleScrollWheel(
        phase: MacHorizontalSwipePhase,
        deltaX: Double,
        deltaY: Double,
        isDirectionInverted: Bool,
        isRTL: Bool,
        locationInWindow: NSPoint,
        in hostWindow: NSWindow
    ) -> Bool {
        MacSwipeNavigationRegistry.shared.handleScrollWheel(
            phase: phase,
            deltaX: deltaX,
            deltaY: deltaY,
            isDirectionInverted: isDirectionInverted,
            isRTL: isRTL,
            locationInWindow: locationInWindow,
            in: hostWindow,
            fallbackSurface: self
        )
    }

    func canNavigate(
        _ direction: MacHorizontalSwipeDirection,
        in hostWindow: NSWindow
    ) -> Bool {
        if let navigationHandler {
            switch direction {
            case .back: return navigationHandler.canGoBack()
            case .forward: return navigationHandler.canGoForward()
            }
        }
        switch direction {
        case .back: return MacSwipeNavigationRegistry.shared.canGoBack(in: hostWindow)
        case .forward: return false
        }
    }

    func performNavigation(
        _ direction: MacHorizontalSwipeDirection,
        in hostWindow: NSWindow
    ) -> Bool {
        if let navigationHandler {
            switch direction {
            case .back: return navigationHandler.performBack()
            case .forward: return navigationHandler.performForward()
            }
        }
        switch direction {
        case .back: return MacSwipeNavigationRegistry.shared.performBack(in: hostWindow)
        case .forward: return false
        }
    }

    private func isPointInSurface(_ locationInWindow: NSPoint) -> Bool {
        guard !usesWindowBounds else { return true }
        let localPoint = convert(locationInWindow, from: nil)
        return bounds.contains(localPoint)
    }

    func scrollTargetEligibility(
        at locationInWindow: NSPoint,
        in hostWindow: NSWindow,
        isRTL: Bool
    ) -> MacSwipeScrollTargetEligibility {
        guard isPointInSurface(locationInWindow) else { return .none }
        guard let contentView = hostWindow.contentView else { return .both }
        let hitPoint = contentView.superview?.convert(locationInWindow, from: nil) ?? locationInWindow
        let hitView = contentView.hitTest(hitPoint)
        return MacSwipeScrollTargetClassifier.eligibility(from: hitView, isRTL: isRTL)
    }

    func mapPhase(_ phase: NSEvent.Phase) -> MacHorizontalSwipePhase? {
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
