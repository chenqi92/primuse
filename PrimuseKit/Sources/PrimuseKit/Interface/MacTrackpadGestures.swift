import Foundation

public enum MacHorizontalSwipeDirection: Equatable, Sendable {
    case back
    case forward
}

public enum MacHorizontalSwipePhase: Equatable, Sendable {
    case began
    case changed
    case ended
    case cancelled
}

/// Pure state machine classifying trackpad two-finger horizontal swipes for macOS navigation
/// without conflicting with vertical or inertial scrolling.
public struct MacHorizontalSwipeRecognizer: Equatable, Sendable {
    private var isTracking = false
    public private(set) var hasTriggeredInGesture = false
    public private(set) var isRejectedAsVertical = false
    private var allowsBackForGesture = false
    private var allowsForwardForGesture = false
    private var accumulatedX: Double = 0
    private var accumulatedY: Double = 0

    public init() {}

    public mutating func reset() {
        isTracking = false
        hasTriggeredInGesture = false
        isRejectedAsVertical = false
        allowsBackForGesture = false
        allowsForwardForGesture = false
        accumulatedX = 0
        accumulatedY = 0
    }

    public mutating func process(
        deltaX: Double,
        deltaY: Double,
        phase: MacHorizontalSwipePhase,
        hasMomentum: Bool,
        isDirectionInverted: Bool,
        isRightToLeft: Bool = false,
        canTriggerBack: Bool,
        canTriggerForward: Bool
    ) -> MacHorizontalSwipeDirection? {
        if hasMomentum {
            if phase == .ended || phase == .cancelled { reset() }
            return nil
        }

        switch phase {
        case .cancelled:
            reset()
            return nil
        case .began:
            reset()
            isTracking = true
            allowsBackForGesture = canTriggerBack
            allowsForwardForGesture = canTriggerForward
        case .changed:
            if !isTracking {
                reset()
                isTracking = true
                allowsBackForGesture = canTriggerBack
                allowsForwardForGesture = canTriggerForward
            } else if isRejectedAsVertical || hasTriggeredInGesture {
                return nil
            }
        case .ended:
            guard isTracking, !isRejectedAsVertical, !hasTriggeredInGesture else {
                reset()
                return nil
            }
        }

        // Physical finger motion: positive means fingers moving left-to-right regardless of
        // macOS Natural Scrolling preference.
        let physicalDeltaX = isDirectionInverted ? deltaX : -deltaX
        let logicalDeltaX = isRightToLeft ? -physicalDeltaX : physicalDeltaX
        accumulatedX += logicalDeltaX
        accumulatedY += abs(deltaY)

        let totalTravel = abs(accumulatedX) + accumulatedY
        guard totalTravel.isFinite else {
            reset()
            return nil
        }
        if !isRejectedAsVertical {
            if totalTravel >= 10, accumulatedY > abs(accumulatedX) * 0.75 {
                isRejectedAsVertical = true
            }
        }

        var result: MacHorizontalSwipeDirection?
        if !hasTriggeredInGesture && !isRejectedAsVertical {
            let absX = abs(accumulatedX)
            let meetsThreshold: Bool
            if phase == .ended {
                meetsThreshold = absX >= 36 && absX >= accumulatedY * 1.5
            } else {
                meetsThreshold = absX >= 64 && absX >= accumulatedY * 1.8
            }
            if meetsThreshold {
                if accumulatedX > 0 && canTriggerBack && allowsBackForGesture {
                    hasTriggeredInGesture = true
                    result = .back
                } else if accumulatedX < 0 && canTriggerForward && allowsForwardForGesture {
                    hasTriggeredInGesture = true
                    result = .forward
                }
            }
        }

        if phase == .ended {
            reset()
        }
        return result
    }
}

/// Maps three-finger trackpad `.swipe` events and mouse Back/Forward side buttons.
public enum MacNavigationPointerPolicy {
    public static func direction(
        forThreeFingerSwipeDeltaX deltaX: Double,
        isRightToLeft: Bool = false
    ) -> MacHorizontalSwipeDirection? {
        guard deltaX.isFinite, abs(deltaX) > 0.01 else { return nil }
        let logical = isRightToLeft ? -deltaX : deltaX
        return logical > 0 ? .back : .forward
    }

    public static func direction(
        forOtherMouseButtonNumber buttonNumber: Int
    ) -> MacHorizontalSwipeDirection? {
        switch buttonNumber {
        case 3: return .back
        case 4: return .forward
        default: return nil
        }
    }
}

/// Computes volume slider adjustments from trackpad or mouse-wheel scroll events.
public enum MacVolumeScrollGesturePolicy {
    public static func adjustedValue(
        current: Double,
        range: ClosedRange<Double>,
        deltaX: Double,
        deltaY: Double,
        hasPreciseDeltas: Bool,
        isDirectionInverted: Bool
    ) -> Double? {
        let span = range.upperBound - range.lowerBound
        guard span.isFinite, span > 0, current.isFinite, deltaX.isFinite, deltaY.isFinite else { return nil }

        let useVertical = abs(deltaY) >= abs(deltaX)
        let rawDelta = useVertical ? deltaY : deltaX
        guard abs(rawDelta) > 0.0001 else { return nil }

        let signedDirection: Double
        if useVertical {
            // Upward physical finger/wheel movement increases volume.
            signedDirection = isDirectionInverted ? -rawDelta : rawDelta
        } else {
            // Rightward physical finger movement increases volume.
            signedDirection = isDirectionInverted ? rawDelta : -rawDelta
        }

        let step: Double
        if hasPreciseDeltas {
            step = signedDirection * 0.0045 * span
        } else {
            let notches = min(3, max(1, abs(signedDirection)))
            step = (signedDirection >= 0 ? 1 : -1) * 0.05 * span * notches
        }

        let candidate = current + step
        guard candidate.isFinite else { return nil }
        let clamped = min(range.upperBound, max(range.lowerBound, candidate))
        guard abs(clamped - current) > 0.0001 else { return nil }
        return clamped
    }
}

/// Honors macOS System Settings -> Desktop & Dock -> "Double-click a window's title bar to".
public enum MacTitleBarDoubleClickAction: Equatable, Sendable {
    case zoom
    case minimize
    case none

    public static func resolved(preferenceValue: String?) -> MacTitleBarDoubleClickAction {
        switch preferenceValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "minimize":
            return .minimize
        case "none":
            return .none
        default:
            return .zoom
        }
    }
}

/// Ref-counted LIFO ledger for swipe navigation surfaces attached to a single macOS window.
/// Ensures at most one event monitor and one gesture session exist per window even across
/// multi-level pushed sheet hierarchies.
public struct MacWindowSwipeSurfaceLedger: Equatable, Sendable {
    private struct Entry: Equatable, Sendable {
        let token: UUID
        let sequence: UInt64
    }

    private var entries: [Entry] = []
    private var nextSequence: UInt64 = 0

    public init() {}

    public var count: Int { entries.count }
    public var isEmpty: Bool { entries.isEmpty }
    public var activeToken: UUID? { entries.max(by: { $0.sequence < $1.sequence })?.token }

    /// Registers or refreshes `token`. Returns `true` only when transitioning from 0 to 1
    /// active surfaces (the window should install its single local event monitor).
    @discardableResult
    public mutating func register(token: UUID) -> Bool {
        let wasEmpty = entries.isEmpty
        if !entries.contains(where: { $0.token == token }) {
            nextSequence &+= 1
            entries.append(Entry(token: token, sequence: nextSequence))
        }
        return wasEmpty && !entries.isEmpty
    }

    /// Unregisters `token`. Returns `true` only when transitioning to 0 active surfaces
    /// (the window should remove its event monitor and reset its gesture session).
    @discardableResult
    public mutating func unregister(token: UUID) -> Bool {
        let hadEntries = !entries.isEmpty
        entries.removeAll { $0.token == token }
        return hadEntries && entries.isEmpty
    }
}
