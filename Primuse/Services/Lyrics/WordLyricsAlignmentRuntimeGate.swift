import Foundation
import os
#if canImport(UIKit)
import UIKit
#endif

/// Thread-safe foreground and thermal gate shared by `WordLyricsAlignmentService`,
/// `WordLyricsAlignmentPredictor`, `BundledLyricAlignerService`, and `StreamingLyricsAudioSnapshot`.
///
/// On iOS, running Core ML / Metal command buffers after `willResignActive` triggers a fatal
/// `SIGABRT` (`IOGPUMetalCommandBuffer` background GPU submission denial), and repeated streaming
/// prefix snapshots in the background cause watchdog CPU/disk-write kills.
final class WordLyricsAlignmentRuntimeGate: Sendable {
    static let shared = WordLyricsAlignmentRuntimeGate()

    private struct State: Sendable {
        var isObserving = false
        var isForegroundActive = true
        var isThermalConstrained = false
        var testingForegroundOverride: Bool?
        var testingThermalOverride: Bool?
        #if canImport(UIKit) && !os(tvOS)
        /// Captured on the main actor (`UIApplication.shared` is main-actor isolated); inference threads only call
        /// its nonisolated background-task methods. Stays nil under XCTest, which never takes the assertion.
        var application: UIApplication?
        #endif
    }

    private let lock: OSAllocatedUnfairLock<State>
    private let isRunningUnderXCTest: Bool

    private init() {
        let env = ProcessInfo.processInfo.environment
        let isTest = env["XCTestConfigurationFilePath"] != nil || env["XCTestBundlePath"] != nil
        self.isRunningUnderXCTest = isTest
        let thermal = ProcessInfo.processInfo.thermalState
        var initial = State()
        initial.isThermalConstrained = (thermal == .serious || thermal == .critical)
        self.lock = OSAllocatedUnfairLock(initialState: initial)
    }

    /// Remembers the app instance for `performCoreMLPrediction`. Every main-actor entry that leads to a
    /// Core ML prediction calls this (directly or through `ensureObservingLifecycle`).
    @MainActor
    func rememberApplication() {
        #if canImport(UIKit) && !os(tvOS)
        guard !isRunningUnderXCTest else { return }
        let application = UIApplication.shared
        lock.withLock { state in
            if state.application == nil { state.application = application }
        }
        #endif
    }

    @MainActor
    func ensureObservingLifecycle() {
        // `isObserving` only flips here, on the main actor: read UIKit state on this side of the lock.
        guard !lock.withLock({ $0.isObserving }) else { return }
        rememberApplication()
        #if canImport(UIKit) && !os(tvOS)
        let isForegroundActive: Bool? = isRunningUnderXCTest
            ? nil
            : UIApplication.shared.applicationState == .active
        #endif
        let shouldInstall = lock.withLock { state -> Bool in
            guard !state.isObserving else { return false }
            state.isObserving = true
            let thermal = ProcessInfo.processInfo.thermalState
            state.isThermalConstrained = (thermal == .serious || thermal == .critical)
            #if canImport(UIKit) && !os(tvOS)
            if let isForegroundActive {
                state.isForegroundActive = isForegroundActive
            }
            #endif
            return true
        }
        guard shouldInstall else { return }

        let center = NotificationCenter.default
        center.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            let thermal = ProcessInfo.processInfo.thermalState
            let constrained = (thermal == .serious || thermal == .critical)
            self?.lock.withLock { $0.isThermalConstrained = constrained }
        }

        #if canImport(UIKit) && !os(tvOS)
        for name in [UIApplication.willResignActiveNotification, UIApplication.didEnterBackgroundNotification] {
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.lock.withLock { $0.isForegroundActive = false }
                MainActor.assumeIsolated {
                    StreamingLyricsProgressRelay.shared.cancelPendingRefresh()
                    WordLyricsAlignmentService.shared.handleAppDidLeaveActiveForeground()
                }
            }
        }
        center.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.lock.withLock { $0.isForegroundActive = true }
            MainActor.assumeIsolated {
                WordLyricsAlignmentService.shared.handleAppDidBecomeActiveForeground()
            }
        }
        #endif
    }

    var isForegroundPermitted: Bool {
        lock.withLock { state in
            if let override = state.testingForegroundOverride {
                return override
            }
            #if canImport(UIKit) && !os(tvOS)
            // 还没人登记过生命周期时 `isForegroundActive` 是默认值;直接在后台启动的也得照实说不行。
            return state.isForegroundActive && !AppBackgroundFlag.state.isSet
            #else
            return true
            #endif
        }
    }

    var shouldPauseHeavyInference: Bool {
        lock.withLock { state in
            let foreground: Bool
            if let override = state.testingForegroundOverride {
                foreground = override
            } else {
                #if canImport(UIKit) && !os(tvOS)
                foreground = state.isForegroundActive && !AppBackgroundFlag.state.isSet
                #else
                foreground = true
                #endif
            }
            let thermal = state.testingThermalOverride ?? state.isThermalConstrained
            return !foreground || thermal
        }
    }

    func checkCanSubmitCoreMLPrediction() throws {
        guard isForegroundPermitted else {
            throw CancellationError()
        }
    }

    /// Guards a single synchronous `MLModel.prediction` call against iOS background GPU termination:
    /// aborts before submission if the app has resigned active, and wraps the in-flight call in a
    /// short background task assertion on iOS so an already-submitted command buffer can drain safely.
    func performCoreMLPrediction<T>(_ body: () throws -> T) throws -> T {
        try checkCanSubmitCoreMLPrediction()
        #if canImport(UIKit) && !os(tvOS)
        // `beginBackgroundTask` / `endBackgroundTask` are nonisolated; only `UIApplication.shared` is not.
        let application = lock.withLock { $0.application }
        // Expiration must hand the assertion back itself: the prediction may still be running.
        let assertion = OSAllocatedUnfairLock(initialState: UIBackgroundTaskIdentifier.invalid)
        let release: @Sendable () -> Void = {
            let held = assertion.withLock { held in
                defer { held = .invalid }
                return held
            }
            if held != .invalid { application?.endBackgroundTask(held) }
        }
        if let started = application?.beginBackgroundTask(withName: "PrimuseLyricCoreML", expirationHandler: release) {
            assertion.withLock { $0 = started }
        }
        defer { release() }
        #endif
        return try body()
    }

    func setTestingForegroundOverride(_ value: Bool?) {
        lock.withLock { $0.testingForegroundOverride = value }
    }

    func setTestingThermalOverride(_ value: Bool?) {
        lock.withLock { $0.testingThermalOverride = value }
    }
}
