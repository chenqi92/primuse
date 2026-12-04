import Foundation
import Testing
@testable import PrimuseKit

struct LocalFileAddedDatePolicyTests {
    private let scanNow = Date(timeIntervalSince1970: 1_796_387_600.789)

    private func localSong(
        revision: String?,
        dateAdded: Date,
        fileSize: Int64 = 4_096,
        lastModified: Date? = Date(timeIntervalSince1970: 1_750_000_000)
    ) -> Song {
        Song(
            id: "local-track",
            title: "Track",
            fileFormat: .flac,
            filePath: "/Album/Track.flac",
            sourceID: "local-source",
            fileSize: fileSize,
            lastModified: lastModified,
            dateAdded: dateAdded,
            revision: revision
        )
    }

    @Test func prefersValidCreationDateOverOlderOrNewerModifiedDateAndNormalizesToWholeSeconds() {
        let created = Date(timeIntervalSince1970: 1_796_380_000.654)
        let olderModified = Date(timeIntervalSince1970: 1_520_000_000.123)
        let newerModified = Date(timeIntervalSince1970: 1_796_385_000.999)
        let expected = Date(timeIntervalSince1970: 1_796_380_000)

        #expect(LocalFileAddedDatePolicy.dateAddedForNewFile(
            creationDate: created,
            modifiedDate: olderModified,
            scanFallbackDate: scanNow
        ) == expected)
        #expect(LocalFileAddedDatePolicy.dateAddedForNewFile(
            creationDate: created,
            modifiedDate: newerModified,
            scanFallbackDate: scanNow
        ) == expected)
    }

    @Test func fallsBackToModifiedDateWhenCreationDateIsMissingSentinelOrFarFuture() {
        let validModified = Date(timeIntervalSince1970: 1_790_000_123.456)
        let expectedModified = Date(timeIntervalSince1970: 1_790_000_123)

        let invalidCreationDates: [Date?] = [
            nil,
            Date(timeIntervalSince1970: .nan),
            Date(timeIntervalSince1970: 0),           // Unix epoch 1970
            Date(timeIntervalSince1970: -2_082_844_800), // Mac HFS 1904
            Date(timeIntervalSince1970: 315_532_800), // FAT 1980
            Date(timeIntervalSince1970: 443_750_400), // Finder busy-copy 1984-01-24
            scanNow.addingTimeInterval(3_600),        // Corrupt far-future date
        ]

        for candidate in invalidCreationDates {
            #expect(LocalFileAddedDatePolicy.dateAddedForNewFile(
                creationDate: candidate,
                modifiedDate: validModified,
                scanFallbackDate: scanNow
            ) == expectedModified)
        }
    }

    @Test func acceptsMinorClockSkewAndUsesSharedScanFallbackWhenBothDatesUnusable() {
        let slightFuture = scanNow.addingTimeInterval(60)
        #expect(LocalFileAddedDatePolicy.dateAddedForNewFile(
            creationDate: slightFuture,
            modifiedDate: nil,
            scanFallbackDate: scanNow
        ) == ServerSongCatalogMergePolicy.normalizedAddedDate(slightFuture))

        let fallback = ServerSongCatalogMergePolicy.normalizedAddedDate(scanNow)
        let first = LocalFileAddedDatePolicy.dateAddedForNewFile(
            creationDate: nil,
            modifiedDate: Date(timeIntervalSince1970: 0),
            scanFallbackDate: scanNow
        )
        let second = LocalFileAddedDatePolicy.dateAddedForNewFile(
            creationDate: Date(timeIntervalSince1970: 443_750_400),
            modifiedDate: scanNow.addingTimeInterval(86_400),
            scanFallbackDate: scanNow
        )
        #expect(first == fallback)
        #expect(second == fallback)
    }

    @Test func reconciliationAdoptsEarlierValidFileDateAndNeverAdvancesOnAtomicRewrite() {
        let bulkScanTime = Date(timeIntervalSince1970: 1_796_387_599)
        let originalCreated = Date(timeIntervalSince1970: 1_796_000_000.4)
        let normalizedCreated = Date(timeIntervalSince1970: 1_796_000_000)

        // Previously scan-stamped row adopts earlier real creation date.
        let backfilled = LocalFileAddedDatePolicy.reconciledDateAdded(
            existing: bulkScanTime,
            creationDate: originalCreated,
            modifiedDate: bulkScanTime,
            referenceNow: scanNow
        )
        #expect(backfilled == normalizedCreated)

        // Steady-state rescan keeps the exact timestamp.
        let steady = LocalFileAddedDatePolicy.reconciledDateAdded(
            existing: normalizedCreated,
            creationDate: originalCreated,
            modifiedDate: bulkScanTime,
            referenceNow: scanNow
        )
        #expect(steady == normalizedCreated)

        // Atomic rewrite creates a newer inode creation date; existing dateAdded must stay put.
        let afterAtomicEdit = LocalFileAddedDatePolicy.reconciledDateAdded(
            existing: normalizedCreated,
            creationDate: scanNow,
            modifiedDate: scanNow,
            referenceNow: scanNow
        )
        #expect(afterAtomicEdit == normalizedCreated)

        // Unusable disk timestamps preserve existing dateAdded.
        let preserved = LocalFileAddedDatePolicy.reconciledDateAdded(
            existing: normalizedCreated,
            creationDate: Date(timeIntervalSince1970: 0),
            modifiedDate: nil,
            referenceNow: scanNow
        )
        #expect(preserved == normalizedCreated)

        // Reconciling a legacy unstamped row moves dateAdded earlier and upgrades its stamp.
        let legacyBase = "local:85de35c530ec04c7f84c765062763cac"
        let stamped = legacyBase + "|41c7000000000000"
        var legacyRow = localSong(revision: legacyBase, dateAdded: bulkScanTime)
        LocalFileAddedDatePolicy.reconcile(
            &legacyRow,
            creationDate: originalCreated,
            modifiedDate: bulkScanTime,
            referenceNow: scanNow,
            stampedRevision: stamped
        )
        #expect(legacyRow.dateAdded == normalizedCreated)
        #expect(legacyRow.revision == stamped)

        // When dateAdded does not change, reconcile is a no-op and leaves revision untouched.
        var unchangedRow = localSong(revision: legacyBase, dateAdded: normalizedCreated)
        LocalFileAddedDatePolicy.reconcile(
            &unchangedRow,
            creationDate: scanNow,
            modifiedDate: scanNow,
            referenceNow: scanNow,
            stampedRevision: stamped
        )
        #expect(unchangedRow.dateAdded == normalizedCreated)
        #expect(unchangedRow.revision == legacyBase)
    }

    @Test func unchangedLegacyLocalRevisionStampUpgradeIsNotContentChanged() {
        let scanTime = Date(timeIntervalSince1970: 1_796_387_599)
        let priorChange = Date(timeIntervalSince1970: 1_796_380_000.25)
        let laterChange = Date(timeIntervalSince1970: 1_796_387_605.25)
        let base = "local:85de35c530ec04c7f84c765062763cac"
        let priorStamp = base + "|" + String(priorChange.timeIntervalSinceReferenceDate.bitPattern, radix: 16)
        let laterStamp = base + "|" + String(laterChange.timeIntervalSinceReferenceDate.bitPattern, radix: 16)

        let existing = localSong(revision: base, dateAdded: scanTime)
        let upgraded = localSong(revision: priorStamp, dateAdded: Date(timeIntervalSince1970: 1_796_000_000))
        let overwritten = localSong(revision: laterStamp, dateAdded: scanTime)
        let differentBase = localSong(
            revision: "local:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa|" + String(priorChange.timeIntervalSinceReferenceDate.bitPattern, radix: 16),
            dateAdded: scanTime
        )
        let alreadyStamped = localSong(revision: priorStamp, dateAdded: scanTime)
        let remoteExisting = localSong(revision: "etag:abc", dateAdded: scanTime)
        let remoteIncoming = localSong(revision: "etag:abc|1234", dateAdded: scanTime)

        #expect(LocalFileAddedDatePolicy.isUnchangedRevisionStampUpgrade(existing: existing, incoming: upgraded))
        #expect(!ServerSongCatalogMergePolicy.contentChanged(existing: existing, incoming: upgraded))

        #expect(!LocalFileAddedDatePolicy.isUnchangedRevisionStampUpgrade(existing: existing, incoming: overwritten))
        #expect(ServerSongCatalogMergePolicy.contentChanged(existing: existing, incoming: overwritten))

        #expect(!LocalFileAddedDatePolicy.isUnchangedRevisionStampUpgrade(existing: existing, incoming: differentBase))
        #expect(ServerSongCatalogMergePolicy.contentChanged(existing: existing, incoming: differentBase))

        #expect(!LocalFileAddedDatePolicy.isUnchangedRevisionStampUpgrade(existing: alreadyStamped, incoming: overwritten))
        #expect(ServerSongCatalogMergePolicy.contentChanged(existing: alreadyStamped, incoming: overwritten))

        #expect(!LocalFileAddedDatePolicy.isUnchangedRevisionStampUpgrade(existing: remoteExisting, incoming: remoteIncoming))
        #expect(ServerSongCatalogMergePolicy.contentChanged(existing: remoteExisting, incoming: remoteIncoming))
    }
}
