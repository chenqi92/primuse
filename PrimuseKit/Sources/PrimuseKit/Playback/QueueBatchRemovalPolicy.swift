import Foundation

public struct QueueBatchRemovalPlan: Equatable, Sendable {
    public enum Action: Equatable, Sendable {
        case unchanged
        case replaceQueue(startAt: Int)
        case playReplacement(startAt: Int)
        case stopAndClearQueue
    }

    /// Indices in the original queue that survive the removal, in queue order.
    public let retainedIndices: [Int]
    public let action: Action

    public init(retainedIndices: [Int], action: Action) {
        self.retainedIndices = retainedIndices
        self.action = action
    }
}

/// Plans a queue mutation before songs are removed from the library or source.
/// The active decoder must never be left on a song whose record or source file
/// is about to disappear, and deleting consecutive queue rows must skip the
/// whole removed run rather than advancing only once.
public enum QueueBatchRemovalPolicy {
    public static func plan(
        queueSongIDs: [String],
        currentIndex: Int,
        currentSongID: String?,
        removingSongIDs: Set<String>
    ) -> QueueBatchRemovalPlan {
        guard !removingSongIDs.isEmpty else {
            return QueueBatchRemovalPlan(
                retainedIndices: Array(queueSongIDs.indices),
                action: .unchanged
            )
        }

        let retainedIndices = queueSongIDs.indices.filter {
            !removingSongIDs.contains(queueSongIDs[$0])
        }
        let currentRemoved = currentSongID.map(removingSongIDs.contains) ?? false
        guard retainedIndices.count != queueSongIDs.count || currentRemoved else {
            return QueueBatchRemovalPlan(
                retainedIndices: retainedIndices,
                action: .unchanged
            )
        }

        if let currentSongID, removingSongIDs.contains(currentSongID) {
            guard !retainedIndices.isEmpty else {
                return QueueBatchRemovalPlan(
                    retainedIndices: [],
                    action: .stopAndClearQueue
                )
            }

            let replacementOriginalIndex = retainedIndices.first(where: { $0 > currentIndex })
                ?? retainedIndices[0]
            let replacementIndex = retainedIndices.firstIndex(of: replacementOriginalIndex) ?? 0
            return QueueBatchRemovalPlan(
                retainedIndices: retainedIndices,
                action: .playReplacement(startAt: replacementIndex)
            )
        }

        guard !retainedIndices.isEmpty else {
            // The active song is outside the canonical queue. Clear only the
            // removed queue rows and let that independent playback continue.
            return QueueBatchRemovalPlan(
                retainedIndices: [],
                action: .replaceQueue(startAt: 0)
            )
        }

        let currentOriginalIndex: Int? = {
            guard let currentSongID else { return nil }
            if queueSongIDs.indices.contains(currentIndex),
               queueSongIDs[currentIndex] == currentSongID,
               retainedIndices.contains(currentIndex) {
                return currentIndex
            }
            return retainedIndices.first(where: { queueSongIDs[$0] == currentSongID })
        }()

        let retainedCurrentIndex: Int
        if let currentOriginalIndex,
           let resolved = retainedIndices.firstIndex(of: currentOriginalIndex) {
            retainedCurrentIndex = resolved
        } else {
            retainedCurrentIndex = min(
                retainedIndices.filter { $0 < currentIndex }.count,
                retainedIndices.count - 1
            )
        }

        return QueueBatchRemovalPlan(
            retainedIndices: retainedIndices,
            action: .replaceQueue(startAt: retainedCurrentIndex)
        )
    }
}

extension PlaybackSessionSnapshot {
    /// 上次停着的那首已经问清楚接不上了(不是曲库一时答不上来):改停在它后面最近一首能放的歌的开头。
    ///
    /// 随机开着就按随机的先后往后找,找到末尾再从头找。停着的那首还在、整条队列一首都接不上,
    /// 或者快照自己就对不上时原样返回,由 `PlaybackSessionRestorationPolicy.plan` 去判断。
    public func movingOffMissingCurrentSong(availableSongIDs: Set<String>) -> PlaybackSessionSnapshot {
        guard queueSongIDs.indices.contains(currentIndex),
              queueSongIDs[currentIndex] == currentSongID,
              !availableSongIDs.contains(currentSongID) else { return self }

        let order = shuffleEnabled && !shuffledIndices.isEmpty ? shuffledIndices : Array(queueSongIDs.indices)
        let following = order.firstIndex(of: currentIndex).map { $0 + 1 } ?? 0
        var candidates = Array(order.dropFirst(following))
        candidates.append(contentsOf: order.prefix(following))
        // 一轮随机可能只剩后来续上的歌:这一轮里都接不上时,再按队列的先后找。
        candidates.append(contentsOf: queueSongIDs.indices)
        guard let index = candidates.first(where: { candidate in
            queueSongIDs.indices.contains(candidate) && availableSongIDs.contains(queueSongIDs[candidate])
        }) else { return self }

        var moved = self
        moved.currentIndex = index
        moved.currentSongID = queueSongIDs[index]
        moved.currentTime = 0
        moved.duration = 0
        moved.isAtTrackEnd = false
        moved.shufflePosition = shuffledIndices.firstIndex(of: index) ?? 0
        return moved
    }
}
