import Foundation
import Testing
@testable import PrimuseKit

@Suite("Automatic whole-library upload: when and from which stage (DL6, DL7)")
struct AutomaticLibraryUploadPolicyTests {
    typealias Policy = AutomaticLibraryUploadPolicy
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    @Test("nothing is owed when the library matches the last confirmed upload, kept stage or not")
    func nothingOwedAfterAConfirmedUpload() {
        #expect(Policy.decide(.init(matchesLastUpload: true), now: now) == .nothingOwed)
        for stage in Policy.KeptStage.allCases {
            #expect(Policy.decide(.init(matchesLastUpload: true, keptStage: stage, attemptsWithoutProgress: 1), now: now)
                    == .nothingOwed)
        }
    }

    @Test("a first export is due at once and then waits the hour, or fifteen minutes with reading progress")
    func exportsFollowTheShippedCadence() {
        #expect(Policy.decide(.init(matchesLastUpload: false), now: now) == .export(isOwedRetry: false))
        let tenMinutesAgo = now.addingTimeInterval(-600)
        #expect(Policy.decide(.init(matchesLastUpload: false, lastExportStartedAt: tenMinutesAgo), now: now)
                == .waitForExport(until: tenMinutesAgo.addingTimeInterval(3_600)))
        #expect(Policy.decide(.init(matchesLastUpload: false, lastExportStartedAt: tenMinutesAgo, readingProgressPending: true),
                              now: now) == .waitForExport(until: tenMinutesAgo.addingTimeInterval(900)))
        #expect(Policy.decide(.init(matchesLastUpload: false, lastExportStartedAt: now.addingTimeInterval(-900),
                                    readingProgressPending: true), now: now) == .export(isOwedRetry: false))
        #expect(Policy.decide(.init(matchesLastUpload: false, lastExportStartedAt: now.addingTimeInterval(-3_600)), now: now)
                == .export(isOwedRetry: false))
    }

    @Test("an attempt that saved nothing is owed once at the next opportunity; a second one waits the cadence")
    func anAttemptWithoutProgressIsRetriedOnce() {
        let justNow = now.addingTimeInterval(-5)
        #expect(Policy.decide(.init(matchesLastUpload: false, lastExportStartedAt: justNow, attemptsWithoutProgress: 1), now: now)
                == .export(isOwedRetry: true))
        #expect(Policy.decide(.init(matchesLastUpload: false, lastExportStartedAt: justNow, attemptsWithoutProgress: 2), now: now)
                == .waitForExport(until: justNow.addingTimeInterval(3_600)))
    }

    @Test("a matching kept stage is resumed at the next opportunity, whatever the export cadence says")
    func aKeptStageIsResumedAtOnce() {
        let recentExport = now.addingTimeInterval(-60)
        for stage in Policy.KeptStage.allCases {
            #expect(Policy.decide(.init(matchesLastUpload: false, keptStage: stage, lastExportStartedAt: recentExport), now: now)
                    == .resume(from: stage, isOwedRetry: false))
            #expect(Policy.decide(.init(matchesLastUpload: false, keptStage: stage, attemptsWithoutProgress: 1), now: now)
                    == .resume(from: stage, isOwedRetry: true))
        }
        #expect(Policy.KeptStage.export.nextStage == .preparation)
        #expect(Policy.KeptStage.preparation.nextStage == .preparation)
        #expect(Policy.KeptStage.snapshot.nextStage == .transfer)
        #expect(Policy.KeptStage.transferInSystem.nextStage == .transfer)
        #expect(Policy.KeptStage.deviceRecordSaved.nextStage == .transfer)
        // A kept stage made for another state of the library is not passed in: the export cadence decides.
        #expect(Policy.decide(.init(matchesLastUpload: false, keptStage: nil, lastExportStartedAt: recentExport), now: now)
                == .waitForExport(until: recentExport.addingTimeInterval(3_600)))
    }

    @Test("a kept stage waits the interval after a server failure or two attempts without progress")
    func aKeptStageWaitsWhenItShould() {
        let later = now.addingTimeInterval(1_200)
        #expect(Policy.decide(.init(matchesLastUpload: false, keptStage: .snapshot, retryNotBefore: later), now: now)
                == .waitForRetry(until: later))
        #expect(Policy.decide(.init(matchesLastUpload: false, keptStage: .snapshot, retryNotBefore: later), now: later)
                == .resume(from: .snapshot, isOwedRetry: false))
        // Recorded at the end of the failed attempt: a decision with a slightly earlier `now` still waits.
        let recordedAtTheEnd = now.addingTimeInterval(Policy.retryInterval + 2)
        #expect(Policy.decide(.init(matchesLastUpload: false, keptStage: .preparation, retryNotBefore: recordedAtTheEnd), now: now)
                == .waitForRetry(until: recordedAtTheEnd))
        // A clock moved back by more than two intervals does not park the retry.
        #expect(Policy.decide(.init(matchesLastUpload: false, keptStage: .export,
                                    retryNotBefore: now.addingTimeInterval(86_400)), now: now)
                == .resume(from: .export, isOwedRetry: false))
    }

    @Test("only a confirmed upload records it; a stop after a saved stage is progress; two without progress or a failure wait")
    func bookkeepingAfterEachEnd() {
        let interval = Policy.retryInterval
        func after(_ end: Policy.End, previous: Int = 0, kept: Bool) -> Policy.Bookkeeping {
            Policy.bookkeeping(after: end, attemptsWithoutProgress: previous, hasKeptStage: kept, interval: interval, now: now)
        }
        #expect(after(.succeeded, kept: true) == .init(recordsUpload: true))
        #expect(after(.succeeded, previous: 1, kept: false) == .init(recordsUpload: true))
        // Progress: an export kept, a checkpoint saved, a snapshot kept, a transfer handed to the system.
        #expect(after(.stopped(stage: .preparation, progress: true), previous: 1, kept: true) == .init())
        #expect(after(.stopped(stage: .transfer, progress: true), kept: true) == .init())
        #expect(after(.handedOver, previous: 1, kept: true) == .init())
        // No progress: owed once, then the interval.
        #expect(after(.stopped(stage: nil, progress: false), kept: false) == .init(attemptsWithoutProgress: 1))
        #expect(after(.stopped(stage: .export, progress: false), kept: false) == .init(attemptsWithoutProgress: 1))
        #expect(after(.stopped(stage: .preparation, progress: false), previous: 1, kept: false) == .init(attemptsWithoutProgress: 2))
        #expect(after(.stopped(stage: .transfer, progress: false), previous: 1, kept: true)
                == .init(attemptsWithoutProgress: 2, retryNotBefore: now.addingTimeInterval(interval)))
        // A server failure keeps the stages and waits; a local failure discards them and follows the export cadence.
        #expect(after(.failed(stage: .transfer, keepsStages: true), kept: true)
                == .init(retryNotBefore: now.addingTimeInterval(interval)))
        #expect(after(.failed(stage: .export, keepsStages: false), kept: false) == .init(discardsKeptStages: true))
        #expect(after(.failed(stage: .preparation, keepsStages: false), previous: 1, kept: true) == .init(discardsKeptStages: true))
        for end in [Policy.End.stopped(stage: .transfer, progress: false), .failed(stage: .transfer, keepsStages: true),
                    .stopped(stage: nil, progress: true), .handedOver] {
            #expect(!after(end, kept: true).recordsUpload)
            #expect(!after(end, previous: 1, kept: false).recordsUpload)
        }
    }

    @Test("the next stage starts only if it fits in the time left; unknown time or an unmeasured stage goes ahead")
    func timeBudget() {
        typealias Budget = AutomaticUploadTimeBudget
        #expect(Budget.verdict(estimate: 9_000, left: nil) == .go, "no deadline (foreground, macOS)")
        #expect(Budget.verdict(estimate: nil, left: 2_000) == .go, "never measured: try once")
        #expect(Budget.verdict(estimate: 4_000, left: 5_500) == .go)
        #expect(Budget.verdict(estimate: 4_000, left: 5_499) == .giveBack(needed: 5_500, left: 5_499))
        #expect(Budget.verdict(estimate: 0, left: 400) == .giveBack(needed: 500, left: 400))
        var measured = Budget.Measurements()
        #expect(measured.nextPageEstimate == nil)
        #expect(measured.transferEstimate(bytes: 49_000_000) == nil)
        measured.preparationPageMilliseconds = 700
        #expect(measured.nextPageEstimate == 700)
        measured.checkpointMilliseconds = 150
        #expect(measured.nextPageEstimate == 850)
        measured.transferBytesPerSecond = 1_000_000
        #expect(measured.transferEstimate(bytes: 49_000_000) == 49_000)
        measured.exportMilliseconds = 8_800
        #expect(measured.exportEstimate == 8_800)
        let data = try? JSONEncoder().encode(measured)
        #expect(data.flatMap { try? JSONDecoder().decode(Budget.Measurements.self, from: $0) } == measured)
        // The phone's figures (device run 8): the expiry came 3.4 s before the 30-s limit; the reserve leaves 1.6 s more.
        #expect(Budget.expiryReserve == 5)
    }

    @Test("two restarts in a row enter the normal cooldown while advancing kept stages does not; quiet libraries recover")
    func twoRestartsInARowEnterCooldownAndRecover() {
        let interval = Policy.retryInterval
        let t0 = now
        // Restart 1 (no kept stage at start, stopped after saving export/checkpoint): 1 restart, no cooldown yet.
        let first = Policy.bookkeeping(
            after: .stopped(stage: .preparation, progress: true), attemptsWithoutProgress: 0,
            consecutiveRestarts: 0, restarted: true, hasKeptStage: true, interval: interval, now: t0
        )
        #expect(first.consecutiveRestarts == 1)
        #expect(first.retryNotBefore == nil)
        #expect(Policy.decide(.init(
            matchesLastUpload: false, keptStage: .preparation, consecutiveRestarts: first.consecutiveRestarts,
            lastRestartAt: first.lastRestartAt
        ), now: t0.addingTimeInterval(60)) == .resume(from: .preparation, isOwedRetry: false))

        // Advancing a kept stage without discarding anything is not a restart: keeps count at 1, never cools down.
        let advanced = Policy.bookkeeping(
            after: .stopped(stage: .preparation, progress: true), attemptsWithoutProgress: 0,
            consecutiveRestarts: first.consecutiveRestarts, lastRestartAt: first.lastRestartAt,
            restarted: false, hasKeptStage: true, interval: interval, now: t0.addingTimeInterval(120)
        )
        #expect(advanced.consecutiveRestarts == 1)
        #expect(advanced.retryNotBefore == nil)

        // Restart 2 (discarded kept work and stopped before snapshot): enters 60-min (or 15-min) cooldown.
        let t2 = t0.addingTimeInterval(180)
        let second = Policy.bookkeeping(
            after: .stopped(stage: .preparation, progress: true), attemptsWithoutProgress: 0,
            consecutiveRestarts: advanced.consecutiveRestarts, lastRestartAt: advanced.lastRestartAt,
            restarted: true, hasKeptStage: true, interval: interval, now: t2
        )
        #expect(second.consecutiveRestarts == 2)
        #expect(second.retryNotBefore == t2.addingTimeInterval(interval))
        #expect(Policy.decide(.init(
            matchesLastUpload: false, keptStage: .preparation, retryNotBefore: second.retryNotBefore,
            consecutiveRestarts: 2, lastRestartAt: t2
        ), now: t2.addingTimeInterval(300)) == .waitForRetry(until: t2.addingTimeInterval(interval)))

        // With reading progress pending, the cooldown is 15 minutes.
        let readingSecond = Policy.bookkeeping(
            after: .stopped(stage: .preparation, progress: true), attemptsWithoutProgress: 0,
            consecutiveRestarts: 1, lastRestartAt: t0, restarted: true, hasKeptStage: true,
            interval: Policy.readingProgressRetryInterval, now: t2
        )
        #expect(readingSecond.retryNotBefore == t2.addingTimeInterval(Policy.readingProgressRetryInterval))

        // Once the cooldown has been served, a single restart gets a fresh window and handing over resets restarts to 0.
        let afterCooldown = t2.addingTimeInterval(interval + 10)
        let recoveredStart = Policy.bookkeeping(
            after: .stopped(stage: .preparation, progress: true), attemptsWithoutProgress: 0,
            consecutiveRestarts: 2, lastRestartAt: t2, restarted: true, cooldownServed: true,
            hasKeptStage: true, interval: interval, now: afterCooldown
        )
        #expect(recoveredStart.consecutiveRestarts == 1)
        #expect(recoveredStart.retryNotBefore == nil)
        let handed = Policy.bookkeeping(
            after: .handedOver, attemptsWithoutProgress: 0, consecutiveRestarts: 1,
            lastRestartAt: afterCooldown, restarted: false, hasKeptStage: true, interval: interval,
            now: afterCooldown.addingTimeInterval(60)
        )
        #expect(handed == .init())
    }

    @Test("a library whose measured export and preparation exceed a plausible daily grant sequence is skipped in background")
    func hugeInfeasibleLibrarySkipsBackgroundGrantsUntilPrepared() {
        typealias Budget = AutomaticUploadTimeBudget
        let normal = Budget.Measurements(
            exportMilliseconds: 8_800, preparationPageMilliseconds: 550, preparationFinishMilliseconds: 6_000,
            checkpointMilliseconds: 400, restoreMilliseconds: 80, totalSongs: 55_000, preparationPageSize: 1_000
        )
        #expect(normal.backgroundFeasibility() == .feasible)

        let huge = Budget.Measurements(
            exportMilliseconds: 20_000, preparationPageMilliseconds: 1_200, preparationFinishMilliseconds: 15_000,
            checkpointMilliseconds: 500, restoreMilliseconds: 100, totalSongs: 250_000, preparationPageSize: 1_000
        )
        guard case .infeasible(let reason) = huge.backgroundFeasibility() else {
            Issue.record("250k library at 1.2s/page needs >28 grants and must be infeasible in UIKit background")
            return
        }
        #expect(Policy.decide(.init(matchesLastUpload: false, keptStage: .preparation, backgroundInfeasibleReason: reason), now: now)
                == .infeasibleInBackground(reason: reason))
        // Once an idle BGProcessing wake has prepared the snapshot, ordinary background can hand it over.
        #expect(huge.backgroundFeasibility(hasPreparedSnapshot: true) == .feasible)
        #expect(Policy.decide(.init(matchesLastUpload: false, keptStage: .snapshot, backgroundInfeasibleReason: reason), now: now)
                == .resume(from: .snapshot, isOwedRetry: false))
    }
}
