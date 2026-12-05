import Foundation
import Testing
@testable import PrimuseKit

@Suite("Apple TV cloud snapshot retry")
struct TVCloudSnapshotRetryPolicyTests {
    private let policy = TVCloudSnapshotRetryPolicy()
    private let start = Date(timeIntervalSinceReferenceDate: 1_000_000)

    private func failed(
        _ failure: TVCloudSnapshotFetchFailure,
        libraryIsEmpty: Bool = true,
        at date: Date? = nil
    ) -> TVCloudSnapshotRetryState {
        var state = TVCloudSnapshotRetryState()
        state.recordAttempt(at: date ?? start)
        state.recordFailure(failure, libraryIsEmpty: libraryIsEmpty)
        return state
    }

    @Test func nothingIsRetriedBeforeAnyFailure() {
        var state = TVCloudSnapshotRetryState()
        state.noteEvent()
        #expect(policy.nextAttemptDate(for: state) == nil)
        #expect(!state.hasPendingEvent)
        state.recordAttempt(at: start)
        #expect(policy.nextAttemptDate(for: state) == nil)
        #expect(state.retryAttempts == 0)
    }

    @Test func aMissingSnapshotIsRetriedOnABackoffTimer() throws {
        var state = failed(.snapshotMissing)
        var expected: [TimeInterval] = []
        var now = start
        for _ in 0..<policy.maximumTimerRetries {
            let next = try #require(policy.nextAttemptDate(for: state))
            expected.append(next.timeIntervalSince(now))
            #expect(!policy.shouldAttempt(state, now: next.addingTimeInterval(-1)))
            #expect(policy.shouldAttempt(state, now: next))
            now = next
            state.recordAttempt(at: now)
            state.recordFailure(.snapshotMissing, libraryIsEmpty: true)
        }
        #expect(expected == [60, 120, 240, 480, 960, 1_800])
        // 定时重试用完之后只剩事件触发。
        #expect(policy.nextAttemptDate(for: state) == nil)
        state.noteEvent()
        #expect(policy.nextAttemptDate(for: state) == now.addingTimeInterval(policy.minimumEventInterval))
    }

    @Test func backoffIsCapped() {
        #expect(policy.backoff(afterFailures: 1) == 60)
        #expect(policy.backoff(afterFailures: 50) == policy.maximumDelay)
        #expect(policy.backoff(afterFailures: 0) == 60)
    }

    @Test func aBurstOfRemoteChangesBecomesOneAttemptAfterTheMinimumInterval() throws {
        var state = failed(.snapshotMissing)
        for _ in 0..<4 { state.noteEvent() }
        let next = try #require(policy.nextAttemptDate(for: state))
        #expect(next == start.addingTimeInterval(policy.minimumEventInterval))
        #expect(!policy.shouldAttempt(state, now: start.addingTimeInterval(5)))

        // 隔了很久才来的变更:立刻可以试,试过之后这串变更就清掉了。
        let later = start.addingTimeInterval(3_600)
        #expect(policy.shouldAttempt(state, now: later))
        state.recordAttempt(at: later)
        #expect(!state.hasPendingEvent)
        #expect(state.retryAttempts == 1)
    }

    @Test func changesArrivingDuringAnAttemptAreKeptForTheNextOne() {
        var state = failed(.transient(retryAfter: nil))
        let retryAt = start.addingTimeInterval(60)
        state.recordAttempt(at: retryAt)
        state.noteEvent()
        state.recordFailure(.transient(retryAfter: nil), libraryIsEmpty: true)
        #expect(state.hasPendingEvent)
        #expect(policy.nextAttemptDate(for: state) == retryAt.addingTimeInterval(policy.minimumEventInterval))
    }

    @Test func serverRetryAfterIsHonoured() {
        var state = failed(.transient(retryAfter: 600))
        state.noteEvent()
        #expect(policy.nextAttemptDate(for: state) == start.addingTimeInterval(600))
    }

    @Test func accountAndUnusableFailuresWaitForAnEvent() {
        for failure in [TVCloudSnapshotFetchFailure.accountUnavailable, .unusable] {
            var state = failed(failure)
            #expect(policy.nextAttemptDate(for: state) == nil)
            state.noteEvent()
            #expect(policy.nextAttemptDate(for: state) == start.addingTimeInterval(policy.minimumEventInterval))
        }
    }

    @Test func aBuildWithoutCloudKitNeverRetries() {
        var state = failed(.disabled)
        state.noteEvent()
        #expect(policy.nextAttemptDate(for: state) == nil)
    }

    @Test func aMissingSnapshotIsLeftAloneWhenTheTVAlreadyHasALibrary() {
        var state = failed(.snapshotMissing, libraryIsEmpty: false)
        state.noteEvent()
        #expect(policy.nextAttemptDate(for: state) == nil)
        #expect(!state.needsUploadFromAnotherDevice)

        var emptied = failed(.snapshotMissing)
        #expect(emptied.needsUploadFromAnotherDevice)
        emptied.noteLibraryPresence(isEmpty: false)
        #expect(!emptied.needsUploadFromAnotherDevice)
        #expect(policy.nextAttemptDate(for: emptied) == nil)
    }

    @Test func aTransientFailureIsRetriedEvenWithALibrary() {
        let state = failed(.transient(retryAfter: nil), libraryIsEmpty: false)
        #expect(policy.nextAttemptDate(for: state) == start.addingTimeInterval(60))
        #expect(!state.needsUploadFromAnotherDevice)
    }

    @Test func retriesStopAtTheProcessCap() {
        let capped = TVCloudSnapshotRetryPolicy(maximumRetries: 3)
        var state = failed(.transient(retryAfter: nil))
        var now = start
        for _ in 0..<3 {
            state.noteEvent()
            now = now.addingTimeInterval(3_600)
            #expect(capped.shouldAttempt(state, now: now))
            state.recordAttempt(at: now)
            state.recordFailure(.transient(retryAfter: nil), libraryIsEmpty: true)
        }
        state.noteEvent()
        #expect(capped.nextAttemptDate(for: state) == nil)
    }

    @Test func successClearsEverything() {
        var state = failed(.snapshotMissing)
        state.noteEvent()
        state.recordAttempt(at: start.addingTimeInterval(120))
        state.recordSuccess()
        #expect(state == TVCloudSnapshotRetryState())
        #expect(policy.nextAttemptDate(for: state) == nil)
        #expect(!state.needsUploadFromAnotherDevice)
    }
}
