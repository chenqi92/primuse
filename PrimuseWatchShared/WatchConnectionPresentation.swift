import Foundation
import os

/// WCSession may clear hasContentPending before the main actor has applied the
/// message and the App Group write has finished.
///
/// A transfer can also reach the delegate after the refresh task was completed,
/// while the app is still briefly running in the background. watchOS may then
/// suspend it between the hand-off and the App Group write, and the widget keeps
/// the previous state until an unrelated later wake. A held delivery keeps a
/// finish-work assertion until the write is done. Realtime messages arrive while
/// the app is reachable, usually in the foreground, and are not held.
struct WatchStateDelivery: Sendable {
    typealias Hold = @Sendable (_ body: @escaping @Sendable (_ expired: Bool) -> Void) -> Void

    private struct State {
        var count = 0
        var releases: [DispatchSemaphore] = []
        var heldUntilNanos: UInt64 = 0
    }

    private let pending = OSAllocatedUnfairLock(initialState: State())
    private let hold: Hold

    init(hold: @escaping Hold = WatchStateDelivery.expiringActivity) {
        self.hold = hold
    }

    func begin(holdingProcess: Bool = false, timeout: DispatchTimeInterval = .milliseconds(400)) {
        let deadline = DispatchTime.now() + timeout
        let release: DispatchSemaphore? = pending.withLock { state in
            state.count += 1
            guard holdingProcess else { return nil }
            guard state.releases.isEmpty || deadline.uptimeNanoseconds > state.heldUntilNanos else { return nil }
            let semaphore = DispatchSemaphore(value: 0)
            state.releases.append(semaphore)
            state.heldUntilNanos = max(state.heldUntilNanos, deadline.uptimeNanoseconds)
            return semaphore
        }
        guard let release else { return }
        // A delayed App Group write or background RPC must not hold a worker until the system watchdog fires.
        hold { expired in
            if expired { release.signal() } else { _ = release.wait(timeout: deadline) }
        }
    }

    func finish() {
        let releases: [DispatchSemaphore] = pending.withLock { state in
            guard state.count > 0 else { return [] }
            state.count -= 1
            guard state.count == 0 else { return [] }
            state.heldUntilNanos = 0
            let active = state.releases
            state.releases.removeAll()
            return active
        }
        for release in releases { release.signal() }
    }

    var isIdle: Bool { pending.withLock { $0.count == 0 } }

    static let expiringActivity: Hold = { body in
        #if os(watchOS)
        ProcessInfo.processInfo.performExpiringActivity(withReason: "Apply iPhone playback state", using: body)
        #endif
    }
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
