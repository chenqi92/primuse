import Foundation

/// Resolves and reconciles `Song.dateAdded` for local filesystem sources.
///
/// Local files expose their creation date (`URLResourceKey.creationDateKey`,
/// matching Finder's Date Created), with modification date and a single
/// scan-level fallback date when a volume omits or reports sentinel dates.
/// Timestamps are normalized to whole seconds so in-memory and ISO-8601
/// persisted ordering never diverge across restarts.
public enum LocalFileAddedDatePolicy {
    /// Rejects common OS/filesystem sentinel dates (NTFS 1601, HFS 1904,
    /// Unix 1970, FAT 1980, Finder's 1984-01-24 busy-copy placeholder) while
    /// preserving legitimate 1990s digital audio files.
    public static let earliestValidTimestamp: TimeInterval = 631_152_000
    /// Allows minor clock skew or files created while an enumeration is running
    /// without letting corrupt far-future timestamps pin items to the top.
    public static let futureTolerance: TimeInterval = 300

    public static func usableFileDate(_ date: Date?, referenceNow: Date) -> Date? {
        guard let date else { return nil }
        let seconds = date.timeIntervalSince1970
        let nowSeconds = referenceNow.timeIntervalSince1970
        guard seconds.isFinite, nowSeconds.isFinite else { return nil }
        guard seconds >= earliestValidTimestamp, seconds <= nowSeconds + futureTolerance else {
            return nil
        }
        return ServerSongCatalogMergePolicy.normalizedAddedDate(date)
    }

    public static func fileDate(
        creationDate: Date?,
        modifiedDate: Date?,
        referenceNow: Date
    ) -> Date? {
        usableFileDate(creationDate, referenceNow: referenceNow)
            ?? usableFileDate(modifiedDate, referenceNow: referenceNow)
    }

    public static func dateAddedForNewFile(
        creationDate: Date?,
        modifiedDate: Date?,
        scanFallbackDate: Date
    ) -> Date {
        if let resolved = fileDate(
            creationDate: creationDate,
            modifiedDate: modifiedDate,
            referenceNow: scanFallbackDate
        ) {
            return resolved
        }
        guard scanFallbackDate.timeIntervalSince1970.isFinite else {
            return Date(timeIntervalSince1970: 0)
        }
        return ServerSongCatalogMergePolicy.normalizedAddedDate(scanFallbackDate)
    }

    /// Reconciles an already-indexed local song's `dateAdded` against disk
    /// timestamps: adopts an earlier valid file date (backfilling rows stamped
    /// with scan wall-clock time) while never advancing `dateAdded` when an
    /// in-place or atomic edit creates a newer inode timestamp.
    public static func reconciledDateAdded(
        existing: Date,
        creationDate: Date?,
        modifiedDate: Date?,
        referenceNow: Date
    ) -> Date {
        guard let resolved = fileDate(
            creationDate: creationDate,
            modifiedDate: modifiedDate,
            referenceNow: referenceNow
        ) else {
            return existing
        }
        guard existing.timeIntervalSince1970.isFinite else { return resolved }
        return resolved < existing ? resolved : existing
    }

    /// Applies `reconciledDateAdded` to an unchanged existing local song. When
    /// `dateAdded` moves earlier on a legacy unstamped `local:<digest>` row,
    /// also stamps `stampedRevision` so `revisionMatches` no longer relies on
    /// `ctime <= dateAdded`.
    public static func reconcile(
        _ song: inout Song,
        creationDate: Date?,
        modifiedDate: Date?,
        referenceNow: Date,
        stampedRevision: String? = nil
    ) {
        let reconciled = reconciledDateAdded(
            existing: song.dateAdded,
            creationDate: creationDate,
            modifiedDate: modifiedDate,
            referenceNow: referenceNow
        )
        guard reconciled != song.dateAdded else { return }
        song.dateAdded = reconciled
        if let stampedRevision, song.revision?.contains("|") != true {
            song.revision = stampedRevision
        }
    }

    /// Returns true when `incoming` only appends the `|<ctime-hex>` stamp onto
    /// a matching legacy unstamped `local:<digest>` revision whose attribute
    /// change time predates `existing.dateAdded`. Upgrading such an unchanged
    /// row must not trigger content-change cache invalidation.
    public static func isUnchangedRevisionStampUpgrade(
        existing: Song,
        incoming: Song
    ) -> Bool {
        guard let existingRevision = existing.revision,
              existingRevision.hasPrefix("local:"),
              !existingRevision.contains("|"),
              let incomingRevision = incoming.revision,
              incomingRevision.hasPrefix("local:"),
              let separator = incomingRevision.firstIndex(of: "|"),
              incomingRevision[..<separator] == existingRevision[...],
              let bits = UInt64(incomingRevision[incomingRevision.index(after: separator)...], radix: 16)
        else {
            return false
        }
        let changeTime = Double(bitPattern: bits)
        guard changeTime.isFinite else { return false }
        return changeTime <= existing.dateAdded.timeIntervalSinceReferenceDate
    }
}
