import Foundation
import os
#if os(iOS) || os(tvOS)
import UIKit
#endif

/// Tracks whether the app is currently allowed to submit GPU/Metal work on iOS/tvOS.
///
/// iOS and tvOS terminate apps that submit Metal command buffers or GPU-backed CoreImage
/// renders after entering the background (`kIOGPUCommandBufferCallbackErrorBackgroundExecutionNotPermitted`).
/// Detached render tasks read `allowsGPURendering` synchronously via an unfair lock so they can
/// route to CPU rendering or defer work without hopping onto `@MainActor`.
final class BackgroundGPURenderGate: Sendable {
    static let shared = BackgroundGPURenderGate()

    private struct State: Sendable {
        var isForegroundActive: Bool
        var testingOverride: Bool?
    }

    private let state: OSAllocatedUnfairLock<State>
    private let backgroundState: AppBackgroundState
    @MainActor private var observers: [NSObjectProtocol] = []
    @MainActor private var isObserving = false

    init(backgroundState: AppBackgroundState = AppBackgroundFlag.state) {
        self.backgroundState = backgroundState
        #if os(iOS) || os(tvOS)
        let initialActive: Bool
        if Thread.isMainThread {
            initialActive = MainActor.assumeIsolated {
                UIApplication.shared.applicationState != .background
            }
        } else {
            // Fail closed if touched off-main before launch wiring; MainActor sync runs immediately.
            initialActive = false
        }
        state = OSAllocatedUnfairLock(initialState: State(isForegroundActive: initialActive))
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                startObserving()
            }
        } else {
            Task { @MainActor [weak self] in
                self?.startObserving()
            }
        }
        #else
        state = OSAllocatedUnfairLock(initialState: State(isForegroundActive: true))
        #endif
    }

    /// True when GPU/Metal work may be submitted safely.
    var allowsGPURendering: Bool {
        let decision = state.withLock { current -> Bool? in
            if let override = current.testingOverride {
                return override
            }
            return current.isForegroundActive ? nil : false
        }
        if let decision { return decision }
        return !backgroundState.isSet
    }

    /// Installs lifecycle observers eagerly at launch and syncs initial foreground state.
    @MainActor
    func startObserving() {
        #if os(iOS) || os(tvOS)
        AppBackgroundFlag.startObserving()
        setForegroundActive(UIApplication.shared.applicationState != .background)
        guard !isObserving else { return }
        isObserving = true
        let center = NotificationCenter.default
        let inactive = [
            UIApplication.willResignActiveNotification,
            UIApplication.didEnterBackgroundNotification,
        ]
        for name in inactive {
            observers.append(center.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                self?.setForegroundActive(false)
            })
        }
        observers.append(center.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.setForegroundActive(true)
        })
        #endif
    }

    /// Updates foreground state from lifecycle notifications or tests.
    func setForegroundActive(_ active: Bool) {
        state.withLock { $0.isForegroundActive = active }
    }

    /// Test hook to force background/foreground behavior deterministically across platforms.
    func setTestingOverride(_ override: Bool?) {
        state.withLock { $0.testingOverride = override }
    }
}
