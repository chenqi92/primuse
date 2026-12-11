import Foundation

public enum ScanCheckpointPreparationPolicy {
    /// Use the last checkpoint write to measure the pause so a scan can keep making progress for days.
    public static func localImportDate(startingAt start: Date, resuming batch: Date?, lastCheckpointAt: Date?) -> Date {
        if let batch, let lastCheckpointAt, start.timeIntervalSince(lastCheckpointAt) < 24 * 60 * 60 {
            return ServerSongCatalogMergePolicy.normalizedAddedDate(batch)
        }
        return ServerSongCatalogMergePolicy.normalizedAddedDate(start)
    }

    /// Preserves real progress for the same directory scope. Otherwise creates
    /// a restartable intent whose root queue is known before network I/O.
    public static func preparingCheckpoint(
        existing: ScanCheckpoint?,
        directories: [String],
        mode: SourceSyncMode,
        scopeFingerprint: String? = nil,
        localImportDate: Date? = nil,
        priorAutomaticResumeFailureCount: Int = 0,
        now: Date = Date()
    ) -> ScanCheckpoint {
        if var existing,
           existing.isUsable,
           existing.directories == directories,
           scopeFingerprint == nil || existing.scopeFingerprint == scopeFingerprint {
            if let localImportDate {
                let batch = Self.localImportDate(startingAt: localImportDate, resuming: existing.localImportDate,
                                                 lastCheckpointAt: existing.updatedAt)
                if batch != existing.localImportDate {
                    existing.localImportDate = batch
                    existing.updatedAt = now
                }
            }
            return existing
        }

        let intent: ScanCheckpointIntent
        switch mode {
        case .automatic:
            intent = .automatic
        case .quick:
            intent = .quickOnly
        case .deep:
            intent = .fullScan
        }
        return ScanCheckpoint(
            phase: .initial,
            intent: intent,
            directories: directories,
            songs: [],
            totalCount: 0,
            currentFile: "",
            updatedAt: now,
            localImportDate: localImportDate.map(ServerSongCatalogMergePolicy.normalizedAddedDate),
            scopeFingerprint: scopeFingerprint,
            directoryState: SourceScanResumeState(pendingDirectories: directories),
            automaticResumeFailureCount: max(0, priorAutomaticResumeFailureCount)
        )
    }
}
