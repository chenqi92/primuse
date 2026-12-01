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

/// Window-scoped LIFO registry of macOS inline back/forward navigation handlers.
/// Detail screens (`MacNavigationBackButton`, `MacSheetBackButton`) register at `.detail`,
/// while overlays (`MacNowPlayingView`) register at `.overlay` so swiping back always dismisses
/// the topmost presented layer first.
@MainActor
final class MacSwipeNavigationRegistry {
    static let shared = MacSwipeNavigationRegistry()

    private struct Entry {
        let token: UUID
        let priority: MacSwipeBackPriority
        let sequence: UInt64
        let action: @MainActor () -> Void
    }

    private var backHandlers: [ObjectIdentifier: [Entry]] = [:]
    private var forwardHandlers: [ObjectIdentifier: [Entry]] = [:]
    private var nextSequence: UInt64 = 0

    func registerBack(
        token: UUID,
        for window: NSWindow,
        priority: MacSwipeBackPriority,
        action: @escaping @MainActor () -> Void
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

    func registerForward(
        token: UUID,
        for window: NSWindow,
        priority: MacSwipeBackPriority,
        action: @escaping @MainActor () -> Void
    ) {
        let key = ObjectIdentifier(window)
        var list = forwardHandlers[key] ?? []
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
        forwardHandlers[key] = list
    }

    func unregisterForward(token: UUID, from window: NSWindow?) {
        if let window {
            let key = ObjectIdentifier(window)
            forwardHandlers[key]?.removeAll { $0.token == token }
            if forwardHandlers[key]?.isEmpty == true {
                forwardHandlers.removeValue(forKey: key)
            }
            return
        }
        for key in Array(forwardHandlers.keys) {
            forwardHandlers[key]?.removeAll { $0.token == token }
            if forwardHandlers[key]?.isEmpty == true {
                forwardHandlers.removeValue(forKey: key)
            }
        }
    }

    func canGoBack(in window: NSWindow) -> Bool {
        !(backHandlers[ObjectIdentifier(window)]?.isEmpty ?? true)
    }

    func canGoForward(in window: NSWindow) -> Bool {
        !(forwardHandlers[ObjectIdentifier(window)]?.isEmpty ?? true)
    }

    @discardableResult
    func performBack(in window: NSWindow) -> Bool {
        guard let top = topEntry(in: backHandlers[ObjectIdentifier(window)]) else { return false }
        top.action()
        return true
    }

    @discardableResult
    func performForward(in window: NSWindow) -> Bool {
        guard let top = topEntry(in: forwardHandlers[ObjectIdentifier(window)]) else { return false }
        top.action()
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

extension View {
    func macSwipeBackHandler(
        priority: MacSwipeBackPriority = .detail,
        isEnabled: Bool = true,
        action: @escaping @MainActor () -> Void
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

    func macSwipeNavigationSurface(usesWindowBounds: Bool = false) -> some View {
        background {
            MacSwipeNavigationSurfaceBridge(usesWindowBounds: usesWindowBounds)
                .allowsHitTesting(false)
        }
    }

    func macImmersiveTrackSwipe(
        isEnabled: Bool,
        onSwipeNext: @escaping @MainActor () -> Void,
        onSwipePrevious: @escaping @MainActor () -> Void
    ) -> some View {
        background {
            MacImmersiveTrackSwipeBridge(
                isEnabled: isEnabled,
                onSwipeNext: onSwipeNext,
                onSwipePrevious: onSwipePrevious
            )
            .allowsHitTesting(false)
        }
    }
}

private struct MacSwipeBackRegistrationBridge: NSViewRepresentable {
    let priority: MacSwipeBackPriority
    let isEnabled: Bool
    let action: @MainActor () -> Void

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
    private var action: @MainActor () -> Void = {}

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func update(
        priority: MacSwipeBackPriority,
        isEnabled: Bool,
        action: @escaping @MainActor () -> Void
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
    private var recognizer = MacHorizontalSwipeRecognizer()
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
        recognizer.reset()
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
        guard let hostWindow = window,
              hostWindow.attachedSheet == nil,
              event.window === hostWindow else {
            return false
        }
        if !usesWindowBounds {
            let localPoint = convert(event.locationInWindow, from: nil)
            guard bounds.contains(localPoint) else { return false }
        }
        let isRTL = userInterfaceLayoutDirection == .rightToLeft

        switch event.type {
        case .otherMouseUp:
            guard let direction = MacNavigationPointerPolicy.direction(
                forOtherMouseButtonNumber: event.buttonNumber
            ) else { return false }
            return dispatch(direction, in: hostWindow)

        case .swipe:
            guard let direction = MacNavigationPointerPolicy.direction(
                forThreeFingerSwipeDeltaX: Double(event.deltaX),
                isRightToLeft: isRTL
            ) else { return false }
            return dispatch(direction, in: hostWindow)

        case .scrollWheel:
            guard NSEvent.isSwipeTrackingFromScrollEventsEnabled,
                  event.hasPreciseScrollingDeltas else {
                return false
            }
            guard let phase = mapPhase(event.phase) else { return false }
            let registry = MacSwipeNavigationRegistry.shared
            var canGoBack = registry.canGoBack(in: hostWindow)
            var canGoForward = registry.canGoForward(in: hostWindow)
            guard canGoBack || canGoForward else {
                recognizer.reset()
                return false
            }

            // Never steal horizontal swipes from a horizontal carousel or slider that can
            // still scroll/adjust in the swipe direction.
            if let hitView = hostWindow.contentView?.hitTest(event.locationInWindow) {
                if hitView is PMWindowSafeSlider || hitView is NSSlider {
                    recognizer.reset()
                    return false
                }
                let scrollEdges = horizontalScrollEdges(containing: hitView, isRTL: isRTL)
                if !scrollEdges.atBackEdge { canGoBack = false }
                if !scrollEdges.atForwardEdge { canGoForward = false }
            }

            let direction = recognizer.process(
                deltaX: Double(event.scrollingDeltaX),
                deltaY: Double(event.scrollingDeltaY),
                phase: phase,
                hasMomentum: !event.momentumPhase.isEmpty,
                isDirectionInverted: event.isDirectionInvertedFromDevice,
                isRightToLeft: isRTL,
                canTriggerBack: canGoBack,
                canTriggerForward: canGoForward
            )
            if let direction {
                return dispatch(direction, in: hostWindow)
            }
            return false

        default:
            return false
        }
    }

    private func dispatch(_ direction: MacHorizontalSwipeDirection, in window: NSWindow) -> Bool {
        switch direction {
        case .back:
            return MacSwipeNavigationRegistry.shared.performBack(in: window)
        case .forward:
            return MacSwipeNavigationRegistry.shared.performForward(in: window)
        }
    }

    private func mapPhase(_ phase: NSEvent.Phase) -> MacHorizontalSwipePhase? {
        if phase.contains(.cancelled) { return .cancelled }
        if phase.contains(.ended) { return .ended }
        if phase.contains(.began) { return .began }
        if phase.contains(.changed) { return .changed }
        return nil
    }

    private func horizontalScrollEdges(
        containing view: NSView,
        isRTL: Bool
    ) -> (atBackEdge: Bool, atForwardEdge: Bool) {
        var atBackEdge = true
        var atForwardEdge = true
        var current: NSView? = view
        while let candidate = current {
            if let scrollView = candidate as? NSScrollView,
               let documentView = scrollView.documentView {
                let docBounds = documentView.bounds
                let clipBounds = scrollView.contentView.bounds
                if docBounds.width > clipBounds.width + 1 {
                    let atLeftEdge = clipBounds.minX <= docBounds.minX + 1
                    let atRightEdge = clipBounds.maxX >= docBounds.maxX - 1
                    if isRTL {
                        if !atRightEdge { atBackEdge = false }
                        if !atLeftEdge { atForwardEdge = false }
                    } else {
                        if !atLeftEdge { atBackEdge = false }
                        if !atRightEdge { atForwardEdge = false }
                    }
                }
            }
            current = candidate.superview
        }
        return (atBackEdge, atForwardEdge)
    }
}

private struct MacImmersiveTrackSwipeBridge: NSViewRepresentable {
    let isEnabled: Bool
    let onSwipeNext: @MainActor () -> Void
    let onSwipePrevious: @MainActor () -> Void

    func makeNSView(context: Context) -> MacImmersiveTrackSwipeNSView {
        let view = MacImmersiveTrackSwipeNSView()
        view.update(isEnabled: isEnabled, onSwipeNext: onSwipeNext, onSwipePrevious: onSwipePrevious)
        return view
    }

    func updateNSView(_ nsView: MacImmersiveTrackSwipeNSView, context: Context) {
        nsView.update(isEnabled: isEnabled, onSwipeNext: onSwipeNext, onSwipePrevious: onSwipePrevious)
    }

    static func dismantleNSView(_ nsView: MacImmersiveTrackSwipeNSView, coordinator: ()) {
        nsView.removeMonitor()
    }
}

private final class MacImmersiveTrackSwipeNSView: NSView {
    private var isEnabled = false
    private var onSwipeNext: @MainActor () -> Void = {}
    private var onSwipePrevious: @MainActor () -> Void = {}
    private var recognizer = MacHorizontalSwipeRecognizer()
    nonisolated(unsafe) private var monitor: Any?

    deinit {
        if let monitor { NSEvent.removeMonitor(monitor) }
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func update(
        isEnabled: Bool,
        onSwipeNext: @escaping @MainActor () -> Void,
        onSwipePrevious: @escaping @MainActor () -> Void
    ) {
        self.isEnabled = isEnabled
        self.onSwipeNext = onSwipeNext
        self.onSwipePrevious = onSwipePrevious
        if isEnabled, window != nil {
            installMonitorIfNeeded()
        } else {
            removeMonitor()
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if isEnabled, window != nil {
            installMonitorIfNeeded()
        } else {
            removeMonitor()
        }
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil { removeMonitor() }
    }

    func removeMonitor() {
        recognizer.reset()
        if let monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
    }

    private func installMonitorIfNeeded() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            let box = MacGestureEventBox(event)
            let consumed = MainActor.assumeIsolated {
                self?.consume(box.event) ?? false
            }
            return consumed ? nil : event
        }
    }

    private func consume(_ event: NSEvent) -> Bool {
        guard isEnabled,
              let hostWindow = window,
              event.window === hostWindow,
              event.hasPreciseScrollingDeltas,
              bounds.contains(convert(event.locationInWindow, from: nil)) else {
            return false
        }
        let phase: MacHorizontalSwipePhase
        if event.phase.contains(.cancelled) {
            phase = .cancelled
        } else if event.phase.contains(.ended) {
            phase = .ended
        } else if event.phase.contains(.began) {
            phase = .began
        } else if event.phase.contains(.changed) {
            phase = .changed
        } else {
            return false
        }

        let direction = recognizer.process(
            deltaX: Double(event.scrollingDeltaX),
            deltaY: Double(event.scrollingDeltaY),
            phase: phase,
            hasMomentum: !event.momentumPhase.isEmpty,
            isDirectionInverted: event.isDirectionInvertedFromDevice,
            isRightToLeft: userInterfaceLayoutDirection == .rightToLeft,
            canTriggerBack: true,
            canTriggerForward: true
        )
        switch direction {
        case .forward:
            onSwipeNext()
            return true
        case .back:
            onSwipePrevious()
            return true
        case nil:
            return false
        }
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
