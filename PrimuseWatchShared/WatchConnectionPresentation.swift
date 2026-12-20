import Foundation
import os

/// WCSession may clear hasContentPending before the main actor has applied the
/// message and the App Group write has finished.
struct WatchStateDelivery: Sendable {
    private let pending = OSAllocatedUnfairLock(initialState: 0)

    func begin() { pending.withLock { $0 += 1 } }
    func finish() { pending.withLock { $0 -= 1 } }
    var isIdle: Bool { pending.withLock { $0 == 0 } }
}

/// A failed activation leaves WCSession in the same state as an activation
/// still in flight. Only the latter can deliver content for this wake.
struct WatchSessionRefresh {
    private var activating = false

    mutating func beginActivation() -> Bool {
        guard !activating else { return false }
        activating = true
        return true
    }

    mutating func activationCompleted() {
        activating = false
    }

    func canFinish(activated: Bool, pending: Bool) -> Bool {
        !activating && (!activated || !pending)
    }
}

struct WatchConnectionPresentation {
    static let recoveryInterval: TimeInterval = 3
    private(set) var isActive = false
    private(set) var hasEnteredForeground = false
    private(set) var needsOfflineRefresh = true
    private(set) var isReachable = false
    private(set) var unreachableSince: Date?

    mutating func setActive(_ active: Bool, reachable: Bool, now: Date) {
        let resumed = active && !isActive
        if active { hasEnteredForeground = true }
        isActive = active
        if !active || resumed { unreachableSince = nil }
        update(reachable: reachable, now: now)
    }

    mutating func offlineFilesChanged() {
        needsOfflineRefresh = true
    }

    mutating func takeOfflineRefresh(playingOffline: Bool) -> Bool {
        guard needsOfflineRefresh, isActive || playingOffline else { return false }
        needsOfflineRefresh = false
        return true
    }

    mutating func update(reachable: Bool, now: Date) {
        isReachable = reachable
        if reachable || !isActive {
            unreachableSince = nil
        } else if unreachableSince == nil {
            unreachableSince = now
        }
    }

    func showsDisconnected(at now: Date) -> Bool {
        guard isActive, !isReachable, let unreachableSince else { return false }
        return now.timeIntervalSince(unreachableSince) >= Self.recoveryInterval
    }
}
