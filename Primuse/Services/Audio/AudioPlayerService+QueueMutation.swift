import Foundation
import PrimuseKit

/// Rebase policy for removing one or more queue slots matching a song ID
/// without copying the whole queue or rebuilding a managed shuffle round.
enum QueueSongRemovalRebasePolicy {
    struct Plan: Equatable, Sendable {
        let currentIndex: Int
        let shuffledIndices: [Int]?
        let shufflePosition: Int?
        let pendingNextShuffleIndices: [Int]?
    }

    static func rebase(
        queueCount: Int,
        removingIndices: Set<Int>,
        currentIndex: Int,
        usesManagedShuffleOrder: Bool,
        shuffledIndices: [Int],
        shufflePosition: Int,
        pendingNextShuffleIndices: [Int]?
    ) -> Plan? {
        guard queueCount > 0, !removingIndices.isEmpty else { return nil }
        let validRemovals = removingIndices.filter { (0..<queueCount).contains($0) }
        guard !validRemovals.isEmpty else { return nil }
        let remainingCount = queueCount - validRemovals.count
        guard remainingCount > 0 else { return nil }

        var indexMap = Array(repeating: -1, count: queueCount)
        var nextNewIndex = 0
        for oldIndex in 0..<queueCount where !validRemovals.contains(oldIndex) {
            indexMap[oldIndex] = nextNewIndex
            nextNewIndex += 1
        }

        let rebasedShuffle: [Int]?
        let rebasedShufflePosition: Int?
        let rebasedPending: [Int]?

        if usesManagedShuffleOrder, !shuffledIndices.isEmpty {
            let clampedPos = min(max(shufflePosition, 0), shuffledIndices.count - 1)
            var keptShuffle: [Int] = []
            keptShuffle.reserveCapacity(remainingCount)
            var removedBeforeAnchor = 0
            for pos in shuffledIndices.indices {
                let oldQueueIndex = shuffledIndices[pos]
                guard (0..<queueCount).contains(oldQueueIndex) else {
                    if pos < clampedPos { removedBeforeAnchor += 1 }
                    continue
                }
                let mapped = indexMap[oldQueueIndex]
                if mapped >= 0 {
                    keptShuffle.append(mapped)
                } else if pos < clampedPos {
                    removedBeforeAnchor += 1
                }
            }
            if !keptShuffle.isEmpty {
                let pos = min(max(clampedPos - removedBeforeAnchor, 0), keptShuffle.count - 1)
                rebasedShuffle = keptShuffle
                rebasedShufflePosition = pos
            } else {
                rebasedShuffle = nil
                rebasedShufflePosition = nil
            }

            if let pendingNextShuffleIndices {
                let mappedPending = pendingNextShuffleIndices.compactMap { oldIndex -> Int? in
                    guard (0..<queueCount).contains(oldIndex) else { return nil }
                    let mapped = indexMap[oldIndex]
                    return mapped >= 0 ? mapped : nil
                }
                rebasedPending = mappedPending.isEmpty ? nil : mappedPending
            } else {
                rebasedPending = nil
            }
        } else {
            rebasedShuffle = nil
            rebasedShufflePosition = nil
            rebasedPending = nil
        }

        let rebasedCurrentIndex: Int
        if (0..<queueCount).contains(currentIndex), indexMap[currentIndex] >= 0 {
            rebasedCurrentIndex = indexMap[currentIndex]
        } else if let rebasedShuffle, let rebasedShufflePosition,
                  rebasedShuffle.indices.contains(rebasedShufflePosition) {
            rebasedCurrentIndex = rebasedShuffle[rebasedShufflePosition]
        } else {
            let clampedOld = min(max(currentIndex, 0), queueCount - 1)
            let removedBeforeCurrent = validRemovals.reduce(0) { $0 + ($1 < clampedOld ? 1 : 0) }
            rebasedCurrentIndex = min(max(clampedOld - removedBeforeCurrent, 0), remainingCount - 1)
        }

        return Plan(
            currentIndex: rebasedCurrentIndex,
            shuffledIndices: rebasedShuffle,
            shufflePosition: rebasedShufflePosition,
            pendingNextShuffleIndices: rebasedPending
        )
    }
}

extension AudioPlayerService {
    /// Bounded current-round upcoming presentation entries (`roundOffset == 0`).
    /// Stops once `limit` entries are collected without materializing the full
    /// `upcomingQueueEntries` array or preparing a repeat-all next shuffle round.
    func firstCurrentRoundUpcomingEntries(limit: Int) -> [QueuePresentationEntry] {
        guard limit > 0, !queueEntries.isEmpty else { return [] }
        return QueuePresentationPolicy.firstCurrentRoundUpcomingIndices(
            queueCount: queueEntries.count,
            currentIndex: currentIndex,
            shuffledIndices: usesManagedShuffleOrder ? shuffledIndices : nil,
            shufflePosition: shuffleAnchorPosition ?? shufflePosition,
            limit: limit
        ).map { index in
            QueuePresentationEntry(entry: queueEntries[index], roundOffset: 0)
        }
    }

    /// Ensures the player is no longer playing, decoding, or prefetching `songID`
    /// before its underlying source file is deleted from disk or a server.
    /// When the queue contains only `songID` (or no playable successor differs),
    /// playback stops immediately so deletion never races with an open file handle.
    func prepareForDeletingSong(withID songID: String) async {
        let hasOtherQueuedSongs = queueEntries.contains { $0.song.id != songID }
        if !hasOtherQueuedSongs {
            if currentSong?.id == songID || isPlaying || isLoading {
                stop()
            }
            return
        }

        if currentSong?.id == songID {
            if let direct = manualNextTraversalTarget(),
               queueEntries.indices.contains(direct.queueIndex),
               queueEntries[direct.queueIndex].song.id != songID {
                _ = await next()
            } else if let alternate = upcomingQueueTraversalTargets(
                maximumCount: queueEntries.count,
                respectsRepeatOne: false,
                wrapsAtEnd: true
            ).first(where: {
                queueEntries.indices.contains($0.queueIndex)
                    && queueEntries[$0.queueIndex].song.id != songID
            }) {
                await playFromQueue(at: alternate.queueIndex)
            } else {
                stop()
            }

            // If advancing could not leave the deleted song (e.g. end of a non-repeating
            // queue or all other tracks are unreachable), stop before unlinking the file.
            if currentSong?.id == songID {
                stop()
            }
        } else if nextQueueEntryInQueue()?.song.id == songID {
            cancelGaplessTasks()
            cancelCrossfadeAttempt()
            invalidatePreparedQueueSuccessor()
        }
    }

    /// Removes all queue slots whose song matches `songID` in place without
    /// materializing a `[Song]` copy or rebuilding a managed shuffle round.
    /// Returns the number of removed queue slots.
    @discardableResult
    func removeQueuedSongs(withID songID: String) -> Int {
        var removalIndices = Set<Int>()
        for index in queueEntries.indices where queueEntries[index].song.id == songID {
            removalIndices.insert(index)
        }
        guard !removalIndices.isEmpty else { return 0 }

        if removalIndices.count == queueEntries.count {
            if currentSong?.id == songID || isPlaying || isLoading {
                stop()
            }
            clearQueue()
            return removalIndices.count
        }

        if usesManagedShuffleOrder {
            normalizeShufflePosition()
        }

        let removedEntryIDs = Set(removalIndices.map { queueEntries[$0].id })
        let removedCurrentSlot = queueEntries.indices.contains(currentIndex)
            && removedEntryIDs.contains(queueEntries[currentIndex].id)
        let removedImmediateSuccessor = nextQueueEntryInQueue().map {
            removedEntryIDs.contains($0.id)
        } ?? false

        guard let plan = QueueSongRemovalRebasePolicy.rebase(
            queueCount: queueEntries.count,
            removingIndices: removalIndices,
            currentIndex: currentIndex,
            usesManagedShuffleOrder: usesManagedShuffleOrder,
            shuffledIndices: shuffledIndices,
            shufflePosition: shuffleAnchorPosition ?? shufflePosition,
            pendingNextShuffleIndices: pendingNextShuffleIndices
        ) else {
            return 0
        }

        if removedCurrentSlot {
            if currentSong?.id == songID, !isAppleMusicMode, !isLiveRadio {
                stop()
            } else {
                invalidateQueueTransitions(rebuildCurrentTransport: false)
            }
        } else if removedImmediateSuccessor {
            cancelGaplessTasks()
            cancelCrossfadeAttempt()
            invalidatePreparedQueueSuccessor()
        }

        queueEntries.removeAll { $0.song.id == songID }
        if !autoContinuationEntryIDs.isEmpty {
            autoContinuationEntryIDs.subtract(removedEntryIDs)
        }
        if let stopID = queueStopAfterEntryID, removedEntryIDs.contains(stopID) {
            queueStopAfterEntryID = nil
        }

        currentIndex = plan.currentIndex
        if usesManagedShuffleOrder {
            if let rebasedShuffle = plan.shuffledIndices,
               let rebasedPosition = plan.shufflePosition,
               !rebasedShuffle.isEmpty {
                shuffledIndices = rebasedShuffle
                shufflePosition = rebasedPosition
                pendingNextShuffleIndices = plan.pendingNextShuffleIndices
            } else {
                pendingNextShuffleIndices = nil
                rebuildShuffleOrder()
            }
        } else {
            pendingNextShuffleIndices = nil
        }

        persistPlaybackSession()
        if currentSong != nil {
            updateNowPlayingInfo()
            prefetchNextSong()
        } else {
            synchronizeAppleMusicQueue()
        }
        return removalIndices.count
    }
}
