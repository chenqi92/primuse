import Foundation
import Testing
@testable import PrimuseKit

@Suite("Automatic whole-library upload: when and what (DL6)")
struct AutomaticLibraryUploadPolicyTests {
    typealias Policy = AutomaticLibraryUploadPolicy
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    @Test("nothing is owed when the library matches the last confirmed upload, kept payload or not")
    func nothingOwedAfterAConfirmedUpload() {
        #expect(Policy.decide(.init(matchesLastUpload: true), now: now) == .nothingOwed)
        #expect(Policy.decide(.init(matchesLastUpload: true, hasMatchingKeptPayload: true, keptPayloadRetryIsOwed: true,
                                    exportRetryIsOwed: true), now: now) == .nothingOwed)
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

    @Test("an export cut short is owed once at the next opportunity, whatever the cadence says")
    func aCutShortExportIsRetriedAtOnce() {
        let state = Policy.State(matchesLastUpload: false, lastExportStartedAt: now.addingTimeInterval(-5), exportRetryIsOwed: true)
        #expect(Policy.decide(state, now: now) == .export(isOwedRetry: true))
    }

    @Test("a matching kept payload is uploaded without an export; after a server failure it waits the interval")
    func aKeptPayloadIsUploadedWithoutAnExport() {
        let recentExport = now.addingTimeInterval(-60)
        #expect(Policy.decide(.init(matchesLastUpload: false, hasMatchingKeptPayload: true, lastExportStartedAt: recentExport),
                              now: now) == .uploadKeptPayload(isOwedRetry: false))
        #expect(Policy.decide(.init(matchesLastUpload: false, hasMatchingKeptPayload: true, keptPayloadRetryIsOwed: true),
                              now: now) == .uploadKeptPayload(isOwedRetry: true))
        let later = now.addingTimeInterval(1_200)
        #expect(Policy.decide(.init(matchesLastUpload: false, hasMatchingKeptPayload: true, keptPayloadRetryNotBefore: later),
                              now: now) == .waitForKeptPayloadRetry(until: later))
        #expect(Policy.decide(.init(matchesLastUpload: false, hasMatchingKeptPayload: true, keptPayloadRetryNotBefore: later),
                              now: later) == .uploadKeptPayload(isOwedRetry: false))
        // Recorded at the end of the failed attempt: a decision with a slightly earlier `now` still waits.
        let recordedAtTheEnd = now.addingTimeInterval(Policy.retryInterval + 2)
        #expect(Policy.decide(.init(matchesLastUpload: false, hasMatchingKeptPayload: true,
                                    keptPayloadRetryNotBefore: recordedAtTheEnd), now: now)
                == .waitForKeptPayloadRetry(until: recordedAtTheEnd))
        // A clock moved back by more than two intervals does not park the retry.
        #expect(Policy.decide(.init(matchesLastUpload: false, hasMatchingKeptPayload: true,
                                    keptPayloadRetryNotBefore: now.addingTimeInterval(86_400)), now: now)
                == .uploadKeptPayload(isOwedRetry: false))
        // A kept payload made for another state of the library is not used: the export cadence decides.
        #expect(Policy.decide(.init(matchesLastUpload: false, hasMatchingKeptPayload: false, lastExportStartedAt: recentExport),
                              now: now) == .waitForExport(until: recentExport.addingTimeInterval(3_600)))
    }

    @Test("only a confirmed upload records the upload; a first cut-short is owed at once, a second or a failure waits")
    func bookkeepingAfterEachEnd() {
        let interval = Policy.retryInterval
        func after(_ end: Policy.End, owed: Bool = false, kept: Bool) -> Policy.Bookkeeping {
            Policy.bookkeeping(after: end, wasOwedRetry: owed, hasKeptPayload: kept, interval: interval, now: now)
        }
        #expect(after(.succeeded, kept: true) == .init(recordsUpload: true))
        #expect(after(.succeeded, owed: true, kept: false) == .init(recordsUpload: true))
        // Cut short by the scene, by expiry or by the system.
        #expect(after(.cancelled(stage: nil), kept: false) == .init(exportRetryIsOwed: true))
        #expect(after(.cancelled(stage: .export), kept: false) == .init(exportRetryIsOwed: true))
        #expect(after(.cancelled(stage: .preparation), kept: false) == .init(exportRetryIsOwed: true))
        #expect(after(.cancelled(stage: .transfer), kept: true) == .init(keptPayloadRetryIsOwed: true))
        // The owed retry cut short again: the interval applies.
        #expect(after(.cancelled(stage: .preparation), owed: true, kept: false) == .init())
        #expect(after(.cancelled(stage: .transfer), owed: true, kept: true)
                == .init(keptPayloadRetryNotBefore: now.addingTimeInterval(interval)))
        // Failures never record the upload.
        #expect(after(.failed(stage: .export), kept: false) == .init())
        #expect(after(.failed(stage: .preparation), kept: false) == .init())
        #expect(after(.failed(stage: .transfer), kept: true) == .init(keptPayloadRetryNotBefore: now.addingTimeInterval(interval)))
        for end in [Policy.End.cancelled(stage: .transfer), .failed(stage: .transfer), .cancelled(stage: nil)] {
            #expect(!after(end, kept: true).recordsUpload)
            #expect(!after(end, owed: true, kept: false).recordsUpload)
        }
    }
}
