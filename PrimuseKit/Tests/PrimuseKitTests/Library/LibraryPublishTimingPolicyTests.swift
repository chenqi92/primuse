import Foundation
import Testing
@testable import PrimuseKit

@Suite("Library publish timing")
struct LibraryPublishTimingPolicyTests {
    private let now = Date(timeIntervalSinceReferenceDate: 800_000_000)

    private func activity(scrolling: Bool, endedSecondsAgo: TimeInterval?) -> LibraryPublishTimingPolicy.ScrollActivity {
        .init(isScrolling: scrolling, lastActivityAt: endedSecondsAgo.map { now.addingTimeInterval(-$0) })
    }

    @Test("Never scrolled and long-stopped scrolling are settled")
    func settledStates() {
        #expect(LibraryPublishTimingPolicy.isSettled(.idle, now: now))
        #expect(LibraryPublishTimingPolicy.isSettled(activity(scrolling: false, endedSecondsAgo: 1), now: now))
        #expect(LibraryPublishTimingPolicy.isSettled(activity(scrolling: false, endedSecondsAgo: 30), now: now))
    }

    @Test("Scrolling, or stopping less than a second ago, is not settled")
    func unsettledStates() {
        #expect(!LibraryPublishTimingPolicy.isSettled(activity(scrolling: true, endedSecondsAgo: 0), now: now))
        #expect(!LibraryPublishTimingPolicy.isSettled(activity(scrolling: true, endedSecondsAgo: nil), now: now))
        #expect(!LibraryPublishTimingPolicy.isSettled(activity(scrolling: false, endedSecondsAgo: 0.4), now: now))
    }

    @Test("A bounded wait never ends in the middle of a transition, and never waits much longer either")
    func boundedWaitSkipsRunningTransitions() {
        func stops(_ activity: LibraryPublishTimingPolicy.ScrollActivity, heldFor held: TimeInterval) -> Bool {
            LibraryPublishTimingPolicy.shouldStopWaiting(activity, heldFor: held, maximumHold: 1.6, now: now)
        }
        // A transition registers the moment it will end, so a negative age means it is still running.
        let running = activity(scrolling: false, endedSecondsAgo: -0.3)
        #expect(!stops(running, heldFor: 1))
        #expect(!stops(running, heldFor: 1.6))
        #expect(!stops(running, heldFor: 2.5))
        #expect(stops(running, heldFor: 1.6 + LibraryPublishTimingPolicy.transitionGrace))
        let landed = activity(scrolling: false, endedSecondsAgo: 0)
        #expect(!stops(landed, heldFor: 1.5))
        #expect(stops(landed, heldFor: 1.6))
        #expect(stops(activity(scrolling: true, endedSecondsAgo: 0), heldFor: 1.6))
        #expect(stops(activity(scrolling: false, endedSecondsAgo: 1), heldFor: 0))
        #expect(stops(.idle, heldFor: 0))
    }

    @Test("A due publish proceeds when nobody is scrolling")
    func proceedsWhenIdle() {
        let gate = LibraryPublishTimingPolicy.scrollGate(
            activity: .idle, holdingSince: nil, pendingCount: 64, batchSize: 64, now: now
        )
        #expect(gate == .proceed)
    }

    @Test("A due publish is held while scrolling and right after it stops")
    func holdsWhileScrolling() {
        let scrolling = LibraryPublishTimingPolicy.scrollGate(
            activity: activity(scrolling: true, endedSecondsAgo: nil),
            holdingSince: nil, pendingCount: 64, batchSize: 64, now: now
        )
        #expect(scrolling == .hold)
        let justStopped = LibraryPublishTimingPolicy.scrollGate(
            activity: activity(scrolling: false, endedSecondsAgo: 0.5),
            holdingSince: now.addingTimeInterval(-3), pendingCount: 90, batchSize: 64, now: now
        )
        #expect(justStopped == .hold)
    }

    @Test("Held results go out once scrolling has settled")
    func proceedsAfterSettle() {
        let gate = LibraryPublishTimingPolicy.scrollGate(
            activity: activity(scrolling: false, endedSecondsAgo: 1.2),
            holdingSince: now.addingTimeInterval(-6), pendingCount: 120, batchSize: 64, now: now
        )
        #expect(gate == .proceed)
    }

    @Test("Continuous scrolling cannot hold results forever")
    func holdIsBoundedByTime() {
        let early = LibraryPublishTimingPolicy.scrollGate(
            activity: activity(scrolling: true, endedSecondsAgo: 0),
            holdingSince: now.addingTimeInterval(-14), pendingCount: 64, batchSize: 64, now: now
        )
        #expect(early == .hold)
        let capped = LibraryPublishTimingPolicy.scrollGate(
            activity: activity(scrolling: true, endedSecondsAgo: 0),
            holdingSince: now.addingTimeInterval(-15), pendingCount: 64, batchSize: 64, now: now
        )
        #expect(capped == .proceedDespiteScrolling)
    }

    @Test("Continuous scrolling cannot pile up more than eight batches")
    func holdIsBoundedByCount() {
        let below = LibraryPublishTimingPolicy.scrollGate(
            activity: activity(scrolling: true, endedSecondsAgo: 0),
            holdingSince: now, pendingCount: 511, batchSize: 64, now: now
        )
        #expect(below == .hold)
        let capped = LibraryPublishTimingPolicy.scrollGate(
            activity: activity(scrolling: true, endedSecondsAgo: 0),
            holdingSince: now, pendingCount: 512, batchSize: 64, now: now
        )
        #expect(capped == .proceedDespiteScrolling)
    }

    @Test("Small libraries also space derived-content updates")
    func smallLibrariesHaveMinimumSpacing() {
        #expect(LibraryPublishTimingPolicy.minimumBackfillPublishSpacing(librarySongCount: 0) == 10)
        #expect(LibraryPublishTimingPolicy.minimumBackfillPublishSpacing(librarySongCount: 9_999) == 10)
    }

    @Test("Large libraries space publishes by one second per thousand songs, capped at a minute")
    func largeLibrarySpacing() {
        #expect(LibraryPublishTimingPolicy.minimumBackfillPublishSpacing(librarySongCount: 10_000) == 10)
        #expect(LibraryPublishTimingPolicy.minimumBackfillPublishSpacing(librarySongCount: 43_000) == 43)
        #expect(LibraryPublishTimingPolicy.minimumBackfillPublishSpacing(librarySongCount: 60_000) == 60)
        #expect(LibraryPublishTimingPolicy.minimumBackfillPublishSpacing(librarySongCount: 250_000) == 60)
    }

    @Test("A small library coalesces full batches while slow reads still publish by time")
    func smallLibraryBatchGate() {
        let early = LibraryPublishTimingPolicy.isBackfillPublishDue(
            pendingCount: 64, batchSize: 64, flushInterval: 30, sinceLastPublish: 3, librarySongCount: 2_000
        )
        #expect(!early)
        let due = LibraryPublishTimingPolicy.isBackfillPublishDue(
            pendingCount: 100, batchSize: 64, flushInterval: 30, sinceLastPublish: 10, librarySongCount: 2_000
        )
        #expect(due)
        let notYet = LibraryPublishTimingPolicy.isBackfillPublishDue(
            pendingCount: 63, batchSize: 64, flushInterval: 30, sinceLastPublish: 3, librarySongCount: 2_000
        )
        #expect(!notYet)
        let byTime = LibraryPublishTimingPolicy.isBackfillPublishDue(
            pendingCount: 5, batchSize: 64, flushInterval: 30, sinceLastPublish: 30, librarySongCount: 2_000
        )
        #expect(byTime)
    }

    @Test("Fast import batches cannot repeatedly refresh a small library within ten seconds")
    func fastImportCoalescesUpdatesWithoutLosingResults() {
        var pending = 0
        var published = 0
        var lastPublish = -Double.infinity
        var publishTimes: [Double] = []
        for index in 1...694 {
            pending += 1
            let now = Double(index) / 10
            if LibraryPublishTimingPolicy.isBackfillPublishDue(
                pendingCount: pending, batchSize: 64, flushInterval: 30,
                sinceLastPublish: now - lastPublish, librarySongCount: 694
            ) {
                published += pending
                pending = 0
                lastPublish = now
                publishTimes.append(now)
            }
        }
        #expect(publishTimes.count < 694 / 64)
        #expect(zip(publishTimes, publishTimes.dropFirst()).allSatisfy { pair in
            pair.1 - pair.0 >= 10
        })
        #expect(published + pending == 694)
        #expect(pending < 100)
    }

    @Test("A large library waits out its spacing even with a full batch")
    func largeLibraryBatchWaitsForSpacing() {
        let early = LibraryPublishTimingPolicy.isBackfillPublishDue(
            pendingCount: 400, batchSize: 64, flushInterval: 20, sinceLastPublish: 21, librarySongCount: 43_000
        )
        #expect(!early)
        let spaced = LibraryPublishTimingPolicy.isBackfillPublishDue(
            pendingCount: 130, batchSize: 64, flushInterval: 30, sinceLastPublish: 43, librarySongCount: 43_000
        )
        #expect(spaced)
    }

    @Test("Spacing never makes a not-yet-due publish due")
    func spacingOnlyDelays() {
        let due = LibraryPublishTimingPolicy.isBackfillPublishDue(
            pendingCount: 10, batchSize: 64, flushInterval: 60, sinceLastPublish: 50, librarySongCount: 43_000
        )
        #expect(!due)
    }
}
