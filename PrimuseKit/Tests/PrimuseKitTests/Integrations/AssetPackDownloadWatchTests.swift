import Foundation
import Testing
@testable import PrimuseKit

@Suite("Apple-hosted asset pack download watch")
struct AssetPackDownloadWatchTests {
    private struct Boom: Error, Equatable {}

    private final class Fractions: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [Double] = []
        var values: [Double] { lock.withLock { stored } }
        func append(_ value: Double) { lock.withLock { stored.append(value) } }
    }

    /// 不理会取消、过很久才返回的系统调用(TestFlight 139 上一直不返回的 `ensureLocalAvailability`)。
    private static func unresponsiveSystemCall() async {
        await Task.detached { try? await Task.sleep(for: .seconds(5)) }.value
    }

    @Test func stallIsJudgedFromTheLastProgress() {
        let start = ContinuousClock.now
        let timeout: Duration = .seconds(120)
        var state = AssetPackDownloadProgressState(startedAt: start)
        #expect(state.stall(at: start.advanced(by: .seconds(119)), stallTimeout: timeout) == nil)
        #expect(state.stall(at: start.advanced(by: .seconds(120)), stallTimeout: timeout)
            == AssetPackDownloadStalledError(didBegin: false, isPaused: false, lastFraction: nil))

        state.record(.progress(0.3), at: start.advanced(by: .seconds(100)))
        #expect(state.stall(at: start.advanced(by: .seconds(200)), stallTimeout: timeout) == nil)
        #expect(state.stall(at: start.advanced(by: .seconds(220)), stallTimeout: timeout)
            == AssetPackDownloadStalledError(didBegin: true, isPaused: false, lastFraction: 0.3))

        state.record(.paused, at: start.advanced(by: .seconds(230)))
        #expect(state.stall(at: start.advanced(by: .seconds(350)), stallTimeout: timeout)
            == AssetPackDownloadStalledError(didBegin: true, isPaused: true, lastFraction: 0.3))
        state.record(.progress(0.4), at: start.advanced(by: .seconds(360)))
        #expect(state.isPaused == false)
        #expect(state.lastFraction == 0.4)
    }

    @Test func duplicateNotificationsDoNotHideStalledTransfers() {
        let start = ContinuousClock.now
        let timeout: Duration = .seconds(120)
        var state = AssetPackDownloadProgressState(startedAt: start)
        state.record(.began, at: start)
        state.record(.progress(0), at: start + .seconds(30))
        state.record(.paused, at: start + .seconds(60))
        state.record(.began, at: start + .seconds(90))
        state.record(.progress(0), at: start + .seconds(119))
        #expect(state.stall(at: start + timeout, stallTimeout: timeout)?.lastFraction == 0)
        state.record(.progress(0.6), at: start + .seconds(121))
        state.record(.progress(0.4), at: start + .seconds(200))
        state.record(.progress(0.6), at: start + .seconds(230))
        state.record(.progress(.nan), at: start + .seconds(239))
        #expect(state.stall(at: start + .seconds(240), stallTimeout: timeout) == nil)
        #expect(state.stall(at: start + .seconds(241), stallTimeout: timeout)?.lastFraction == 0.6)
    }

    @Test func returnsWhenTheDownloadFinishesAndRelaysProgress() async throws {
        let (events, continuation) = AsyncStream.makeStream(of: AssetPackDownloadEvent.self)
        let fractions = Fractions()
        try await AssetPackDownloadWatch.run(events: events, stallTimeout: .seconds(30), progress: { fractions.append($0) }) {
            continuation.yield(.began)
            continuation.yield(.progress(0.5))
            continuation.yield(.progress(1))
            continuation.yield(.finished)
            while fractions.values.count < 2 { try await Task.sleep(for: .milliseconds(10)) }
        }
        #expect(fractions.values == [0.5, 1])
    }

    @Test func givesUpWhenNothingHappensEvenIfTheSystemCallIgnoresCancellation() async {
        let (events, continuation) = AsyncStream.makeStream(of: AssetPackDownloadEvent.self)
        let started = ContinuousClock.now
        await #expect(throws: AssetPackDownloadStalledError(didBegin: false, isPaused: false, lastFraction: nil)) {
            try await AssetPackDownloadWatch.run(events: events, stallTimeout: .milliseconds(200), progress: { _ in }) {
                await Self.unresponsiveSystemCall()
            }
        }
        #expect(ContinuousClock.now - started < .seconds(4))
        continuation.finish()
    }

    @Test func pausedDownloadThatNeverResumesIsReportedAsPaused() async {
        let (events, continuation) = AsyncStream.makeStream(of: AssetPackDownloadEvent.self)
        await #expect(throws: AssetPackDownloadStalledError(didBegin: true, isPaused: true, lastFraction: 0.1)) {
            try await AssetPackDownloadWatch.run(events: events, stallTimeout: .milliseconds(300), progress: { _ in }) {
                continuation.yield(.began)
                continuation.yield(.progress(0.1))
                continuation.yield(.paused)
                await Self.unresponsiveSystemCall()
            }
        }
    }

    @Test func systemFailureEndsTheWaitWithItsError() async {
        let (events, continuation) = AsyncStream.makeStream(of: AssetPackDownloadEvent.self)
        let started = ContinuousClock.now
        await #expect(throws: Boom()) {
            try await AssetPackDownloadWatch.run(events: events, stallTimeout: .seconds(30), progress: { _ in }) {
                continuation.yield(.began)
                continuation.yield(.failed(Boom()))
                await Self.unresponsiveSystemCall()
            }
        }
        #expect(ContinuousClock.now - started < .seconds(4))
    }

    @Test func errorsFromTheDownloadCallArePassedThrough() async {
        let (events, _) = AsyncStream.makeStream(of: AssetPackDownloadEvent.self)
        await #expect(throws: Boom()) {
            try await AssetPackDownloadWatch.run(events: events, stallTimeout: .seconds(30), progress: { _ in }) {
                throw Boom()
            }
        }
    }

    @Test func cancellingStopsWaitingRightAway() async {
        let (events, continuation) = AsyncStream.makeStream(of: AssetPackDownloadEvent.self)
        let started = ContinuousClock.now
        let task = Task {
            try await AssetPackDownloadWatch.run(events: events, stallTimeout: .seconds(30), progress: { _ in }) {
                await Self.unresponsiveSystemCall()
            }
        }
        try? await Task.sleep(for: .milliseconds(50))
        task.cancel()
        let result = await task.result
        #expect(throws: CancellationError.self) { try result.get() }
        #expect(ContinuousClock.now - started < .seconds(4))
        continuation.finish()
    }
}
