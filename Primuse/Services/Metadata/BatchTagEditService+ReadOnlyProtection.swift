import Foundation
import PrimuseKit

extension PendingTagWritebackStore {
    struct WriteBatchSummary: Equatable, Sendable {
        let written: Int
        let refused: Bool
        let refusedAsReadOnly: Bool
    }

    /// Writes these songs again and reports explicit refusal outcomes from
    /// `BatchTagEditService.retryLocalOnlyWrites`, distinguishing permission
    /// refusal, permanent read-only refusal, and non-refusal drops (conflicts,
    /// unsupported layouts, or transient network failures).
    func writeReporting(_ writes: [BatchTagEditService.LocalOnlyWrite], context: Context) async -> WriteBatchSummary {
        let attemptAt = Date()
        let outcome = await BatchTagEditService.retryLocalOnlyWrites(
            writes,
            sourceManager: context.sourceManager,
            library: context.library,
            player: context.player
        ) { _, _ in }
        let reached = Set(outcome.applied.map(\.id))
        let written = reached.subtracting(outcome.localOnlySongIDs).count
        // A song the retry did not reach still counts this attempt.
        let unreached = Set(writes.map(\.songID)).subtracting(reached)
        if !unreached.isEmpty {
            for index in entries.indices where unreached.contains(entries[index].songID) {
                entries[index].lastAttemptAt = attemptAt
            }
            schedulePersist()
        }
        rewrittenCount += written
        let refusedAsReadOnly = outcome.localOnlyWrites.contains(where: \.refusedAsReadOnly)
        let refused = refusedAsReadOnly || outcome.localOnlyWrites.contains(where: \.refused)
        return WriteBatchSummary(written: written, refused: refused, refusedAsReadOnly: refusedAsReadOnly)
    }

    /// Runs automatic pending tag write-back retries with bounded refusal caps
    /// and read-only source filtering. Exposed as internal so tests can drive
    /// clock-based convergence without waiting 24 hours.
    @discardableResult
    func runAutomaticRetry(
        now: Date = Date(),
        reachable overrideReachable: Set<String>? = nil,
        respectingEnvironment: Bool = true
    ) async -> Int {
        automaticTask = nil
        guard let context, !isRetrying, context.library.isReady, !ArtistMergeService.shared.isRunning else { return 0 }
        if respectingEnvironment, !Self.automaticWorkIsAllowed() { return 0 }
        await dropWritesTheSourceNeverTakes(context: context)
        guard !isRetrying, !ArtistMergeService.shared.isRunning else { return 0 }
        let reachable = overrideReachable ?? reachableSourceIDs
        if overrideReachable == nil { reachableSourceIDs.removeAll() }
        let readOnlySourceIDs = await context.sourceManager.readOnlySourceIDs()
        let byID = Dictionary(entries.map { ($0.songID, $0) }, uniquingKeysWith: { first, _ in first })
        let due = currentWrites(in: context.library).filter { write in
            guard let entry = byID[write.songID] else { return false }
            return PendingTagWritebackSchedule.isDue(
                lastAttemptAt: entry.lastAttemptAt,
                refused: entry.refused,
                refusedAutomaticAttempts: entry.refusedAutomaticAttempts,
                sourceIsReadOnly: readOnlySourceIDs.contains(entry.sourceID),
                sourceJustReachable: reachable.contains(entry.sourceID),
                now: now
            )
        }
        guard !due.isEmpty else { return 0 }
        isRetrying = true
        isRunningAutomaticRetry = true
        defer {
            isRunningAutomaticRetry = false
            finishRun()
        }
        var written = 0
        let bySource = Dictionary(grouping: due, by: \.sourceID)
        for sourceID in bySource.keys.sorted() {
            guard let writes = bySource[sourceID], let first = writes.first else { continue }
            if respectingEnvironment, !Self.automaticWorkIsAllowed() { break }
            let previousAttemptsBySongID = Dictionary(
                entries.filter { $0.sourceID == sourceID }.map { ($0.songID, $0.refusedAutomaticAttempts) },
                uniquingKeysWith: { first, _ in first }
            )
            // One song first: a source that is still away, or refuses, costs
            // one try instead of one per song.
            let firstSummary = await writeReporting([first], context: context)
            written += firstSummary.written
            if firstSummary.written == 0 {
                let sameSource = Set(writes.map(\.songID))
                if firstSummary.refusedAsReadOnly {
                    remove(songIDs: sameSource)
                } else {
                    for index in entries.indices where sameSource.contains(entries[index].songID) {
                        entries[index].lastAttemptAt = now
                        if firstSummary.refused {
                            entries[index].refused = true
                            let before = previousAttemptsBySongID[entries[index].songID] ?? entries[index].refusedAutomaticAttempts
                            if entries[index].refusedAutomaticAttempts <= before {
                                entries[index].refusedAutomaticAttempts = before + 1
                            }
                        }
                    }
                    schedulePersist()
                }
                continue
            }
            if writes.count > 1 {
                written += await write(Array(writes.dropFirst()), context: context)
            }
        }
        plog("Pending tag write-back automatic retry due=\(due.count) written=\(written) remaining=\(entries.count)")
        return written
    }
}
