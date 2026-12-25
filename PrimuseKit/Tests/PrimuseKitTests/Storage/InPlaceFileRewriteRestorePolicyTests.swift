import Foundation
import Testing
@testable import PrimuseKit

@Suite("In-place file rewrite restore policy")
struct InPlaceFileRewriteRestorePolicyTests {
    private let baseDate = Date(timeIntervalSince1970: 1_700_000_000)

    @Test("Missing or unreadable target stats always keep the backup for retry")
    func missingStatsKeepBackup() {
        var hashed = false
        let recorded = InPlaceFileRewriteRestorePolicy.RecordedState(
            originalSHA256: "orig-sha",
            damagedSize: 1_000,
            damagedModified: baseDate
        )

        let decision = InPlaceFileRewriteRestorePolicy.decide(
            recorded: recorded,
            observed: nil,
            readTargetSHA256: {
                hashed = true
                return "unexpected"
            }
        )

        #expect(decision == .keepBackupForRetry)
        #expect(!hashed)
    }

    @Test("Transient nil modification date against recorded damaged date keeps the backup")
    func transientNilModifiedKeepsBackup() {
        let recorded = InPlaceFileRewriteRestorePolicy.RecordedState(
            originalSHA256: "orig-sha",
            damagedSize: 1_000,
            damagedModified: baseDate
        )

        let decision = InPlaceFileRewriteRestorePolicy.decide(
            recorded: recorded,
            observed: .init(size: 1_000, modified: nil),
            readTargetSHA256: { "other" }
        )

        #expect(decision == .keepBackupForRetry)
    }

    @Test("Unchanged recorded damaged snapshot restores immediately without hashing")
    func unchangedDamagedSnapshotRestores() {
        var hashed = false
        let recorded = InPlaceFileRewriteRestorePolicy.RecordedState(
            originalSHA256: "orig-sha",
            damagedSize: 1_000,
            damagedModified: baseDate
        )

        let decision = InPlaceFileRewriteRestorePolicy.decide(
            recorded: recorded,
            observed: .init(size: 1_000, modified: baseDate.addingTimeInterval(0.0005)),
            readTargetSHA256: {
                hashed = true
                return "orig-sha"
            }
        )

        #expect(decision == .restoreFromBackup)
        #expect(!hashed)
    }

    @Test("Changed target after recorded damaged snapshot drops the obsolete backup")
    func changedTargetAfterRecordedDamageDropsBackup() {
        let recorded = InPlaceFileRewriteRestorePolicy.RecordedState(
            originalSHA256: "orig-sha",
            damagedSize: 1_000,
            damagedModified: baseDate
        )

        #expect(InPlaceFileRewriteRestorePolicy.decide(
            recorded: recorded,
            observed: .init(size: 1_234, modified: baseDate),
            readTargetSHA256: { "other" }
        ) == .dropBackup)

        #expect(InPlaceFileRewriteRestorePolicy.decide(
            recorded: recorded,
            observed: .init(size: 1_000, modified: baseDate.addingTimeInterval(2)),
            readTargetSHA256: { "other" }
        ) == .dropBackup)
    }

    @Test("Offline failure with nil damagedSize drops backup only when target SHA matches original")
    func nilDamagedSizeDropsOnlyOnOriginalSHAMatch() {
        let recorded = InPlaceFileRewriteRestorePolicy.RecordedState(
            originalSHA256: "orig-sha",
            damagedSize: nil,
            damagedModified: nil
        )

        let decision = InPlaceFileRewriteRestorePolicy.decide(
            recorded: recorded,
            observed: .init(size: 2_000, modified: baseDate),
            readTargetSHA256: { "orig-sha" }
        )

        #expect(decision == .dropBackup)
    }

    @Test("Offline failure with nil damagedSize never deletes backup on SHA mismatch without proof")
    func nilDamagedSizeKeepsBackupWhenAmbiguous() {
        let recorded = InPlaceFileRewriteRestorePolicy.RecordedState(
            originalSHA256: "orig-sha",
            damagedSize: nil,
            damagedModified: nil
        )

        let decision = InPlaceFileRewriteRestorePolicy.decide(
            recorded: recorded,
            observed: .init(size: 2_000, modified: baseDate),
            readTargetSHA256: { "different-sha" }
        )

        #expect(decision == .keepBackupForRetry)
    }

    @Test("Offline failure with nil damagedSize keeps backup when hashing fails")
    func nilDamagedSizeKeepsBackupWhenHashFails() {
        let recorded = InPlaceFileRewriteRestorePolicy.RecordedState(
            originalSHA256: "orig-sha",
            damagedSize: nil,
            damagedModified: nil
        )

        let decision = InPlaceFileRewriteRestorePolicy.decide(
            recorded: recorded,
            observed: .init(size: 0, modified: baseDate),
            readTargetSHA256: { nil }
        )

        #expect(decision == .keepBackupForRetry)
    }

    @Test("Offline failure restores empty truncated target file")
    func nilDamagedSizeRestoresTruncatedEmptyTarget() {
        let recorded = InPlaceFileRewriteRestorePolicy.RecordedState(
            originalSHA256: "orig-sha",
            damagedSize: nil,
            damagedModified: nil
        )

        let decision = InPlaceFileRewriteRestorePolicy.decide(
            recorded: recorded,
            observed: .init(size: 0, modified: baseDate),
            readTargetSHA256: { "empty-sha" }
        )

        #expect(decision == .restoreFromBackup)
    }

    @Test("Offline failure restores target matching full attempted write SHA")
    func nilDamagedSizeRestoresFullAttemptedWrite() {
        let recorded = InPlaceFileRewriteRestorePolicy.RecordedState(
            originalSHA256: "orig-sha",
            damagedSize: nil,
            damagedModified: nil,
            attemptedWriteSHA256: "attempted-full-sha"
        )

        let decision = InPlaceFileRewriteRestorePolicy.decide(
            recorded: recorded,
            observed: .init(size: 3_000, modified: baseDate),
            readTargetSHA256: { "attempted-full-sha" }
        )

        #expect(decision == .restoreFromBackup)
    }

    @Test("Offline failure restores target matching attempted write prefix")
    func nilDamagedSizeRestoresProvenPartialWritePrefix() {
        let recorded = InPlaceFileRewriteRestorePolicy.RecordedState(
            originalSHA256: "orig-sha",
            damagedSize: nil,
            damagedModified: nil,
            attemptedWriteSHA256: "attempted-full-sha",
            attemptedWritePrefixSHA256: "attempted-prefix-sha",
            attemptedWritePrefixByteCount: 65_536
        )

        var requestedPrefixBytes: Int?
        let decision = InPlaceFileRewriteRestorePolicy.decide(
            recorded: recorded,
            observed: .init(size: 1_048_576, modified: baseDate),
            readTargetSHA256: { "partial-corrupt-sha" },
            readTargetPrefixSHA256: { count in
                requestedPrefixBytes = count
                return "attempted-prefix-sha"
            }
        )

        #expect(decision == .restoreFromBackup)
        #expect(requestedPrefixBytes == 65_536)
    }

    @Test("Offline failure keeps backup when target prefix does not match attempted write")
    func nilDamagedSizeKeepsBackupWhenPrefixDiffers() {
        let recorded = InPlaceFileRewriteRestorePolicy.RecordedState(
            originalSHA256: "orig-sha",
            damagedSize: nil,
            damagedModified: nil,
            attemptedWriteSHA256: "attempted-full-sha",
            attemptedWritePrefixSHA256: "attempted-prefix-sha",
            attemptedWritePrefixByteCount: 65_536
        )

        let decision = InPlaceFileRewriteRestorePolicy.decide(
            recorded: recorded,
            observed: .init(size: 1_048_576, modified: baseDate),
            readTargetSHA256: { "external-replacement-sha" },
            readTargetPrefixSHA256: { _ in "external-prefix-sha" }
        )

        #expect(decision == .keepBackupForRetry)
    }

    @Test("Incomplete damaged snapshot with nil damagedModified verifies SHA instead of dropping")
    func incompleteDamagedSnapshotFallsBackToSHA() {
        let recorded = InPlaceFileRewriteRestorePolicy.RecordedState(
            originalSHA256: "orig-sha",
            damagedSize: 1_000,
            damagedModified: nil
        )

        #expect(InPlaceFileRewriteRestorePolicy.decide(
            recorded: recorded,
            observed: .init(size: 1_000, modified: baseDate),
            readTargetSHA256: { "different-sha" }
        ) == .keepBackupForRetry)

        #expect(InPlaceFileRewriteRestorePolicy.decide(
            recorded: recorded,
            observed: .init(size: 1_000, modified: baseDate),
            readTargetSHA256: { "orig-sha" }
        ) == .dropBackup)
    }
}
