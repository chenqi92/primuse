#if os(tvOS)
import Foundation
import PrimuseKit

@MainActor
private enum TVQueueAroundCoordinator {
    private struct Slot {
        var generation: UInt64 = 0
        var task: Task<Void, Never>?
    }

    private static var slots: [ObjectIdentifier: Slot] = [:]

    static func begin(for store: TVStore) -> UInt64 {
        let key = ObjectIdentifier(store)
        var slot = slots[key] ?? Slot()
        slot.task?.cancel()
        slot.task = nil
        slot.generation &+= 1
        slots[key] = slot
        return slot.generation
    }

    static func attach(_ task: Task<Void, Never>, generation: UInt64, for store: TVStore) {
        let key = ObjectIdentifier(store)
        guard var slot = slots[key], slot.generation == generation else {
            task.cancel()
            return
        }
        slot.task = task
        slots[key] = slot
    }

    static func isCurrent(_ generation: UInt64, for store: TVStore) -> Bool {
        slots[ObjectIdentifier(store)]?.generation == generation
    }

    static func cancel(for store: TVStore) {
        let key = ObjectIdentifier(store)
        guard var slot = slots[key] else { return }
        slot.task?.cancel()
        slot.task = nil
        slot.generation &+= 1
        slots[key] = slot
    }

    static func finish(generation: UInt64, for store: TVStore) {
        let key = ObjectIdentifier(store)
        guard var slot = slots[key], slot.generation == generation else { return }
        slot.task = nil
        slots[key] = slot
    }
}

extension TVStore {
    func cancelQueueAround() {
        TVQueueAroundCoordinator.cancel(for: self)
    }

    /// Resolves a bounded visible-music queue window (`<= QueueWindowPolicy.windowLimit`) around `song`
    /// off `@MainActor` using compact SQLite rowids, then upgrades the active single-track queue
    /// only if playback is still on that exact request and the user has not edited the queue.
    func scheduleQueueAround(_ song: TVSong) {
        let generation = TVQueueAroundCoordinator.begin(for: self)
        let targetSongID = song.id
        let requestID = activePlaybackRequestID
        let shuffled = shuffleEnabled
        let links = shuffled ? library.shuffleLinkGraph : .empty
        let reader = readableCatalogReader

        let task = Task { [weak self] in
            let installation: TVQueueInstallation?
            if let reader {
                installation = try? await reader.readCancellable(qos: .userInitiated) { catalog, cancellation in
                    try cancellation.check()
                    guard let window = try catalog.boundedQueueWindowAround(
                        songID: targetSongID,
                        shuffled: shuffled,
                        limit: QueueWindowPolicy.windowLimit
                    ) else {
                        return nil
                    }
                    try cancellation.check()
                    let plan = TVPlaybackQueuePolicy.plan(
                        count: window.songIDs.count,
                        selectedIndex: window.selectedIndex,
                        shuffled: shuffled,
                        weights: nil,
                        links: links,
                        songIDs: window.songIDs
                    )
                    return TVQueueInstallation.make(songIDs: window.songIDs, plan: plan)
                }
            } else {
                installation = await self?.fallbackBoundedQueueAround(
                    targetSongID: targetSongID,
                    shuffled: shuffled,
                    links: links
                )
            }
            guard let self else { return }
            self.finishQueueAround(
                installation: installation,
                generation: generation,
                requestID: requestID,
                targetSongID: targetSongID,
                shuffled: shuffled
            )
        }
        TVQueueAroundCoordinator.attach(task, generation: generation, for: self)
    }

    private func fallbackBoundedQueueAround(
        targetSongID: String,
        shuffled: Bool,
        links: ShuffleLinkGraph
    ) -> TVQueueInstallation? {
        let cap = QueueWindowPolicy.windowLimit
        let visible = library.catalogScopedSongs(.visibleMusic)
        guard let selectedPos = visible.firstIndex(where: { $0.id == targetSongID }) else { return nil }
        let ids: [String]
        let selectedIndex: Int
        if !shuffled {
            if visible.count > cap {
                let lead = min(QueueWindowPolicy.leadingHistory, max(0, cap - 1))
                let lower = max(0, min(selectedPos - lead, visible.count - cap))
                ids = visible[lower..<(lower + cap)].map(\.id)
                selectedIndex = selectedPos - lower
            } else {
                ids = visible.map(\.id)
                selectedIndex = selectedPos
            }
        } else {
            var pool = visible.map(\.id)
            pool.swapAt(0, selectedPos)
            let count = min(pool.count, cap)
            if count > 1 {
                var rng = SystemRandomNumberGenerator()
                for index in 1..<count {
                    let pick = Int.random(in: index..<pool.count, using: &rng)
                    if pick != index { pool.swapAt(index, pick) }
                }
            }
            ids = Array(pool.prefix(count))
            selectedIndex = 0
        }
        let plan = TVPlaybackQueuePolicy.plan(
            count: ids.count,
            selectedIndex: selectedIndex,
            shuffled: shuffled,
            weights: nil,
            links: links,
            songIDs: ids
        )
        return TVQueueInstallation.make(songIDs: ids, plan: plan)
    }

    private func finishQueueAround(
        installation: TVQueueInstallation?,
        generation: UInt64,
        requestID: UUID?,
        targetSongID: String,
        shuffled: Bool
    ) {
        defer { TVQueueAroundCoordinator.finish(generation: generation, for: self) }
        guard !Task.isCancelled,
              TVQueueAroundCoordinator.isCurrent(generation, for: self),
              let installation,
              installation.queue.count > 1,
              activePlaybackRequestID == requestID,
              !isLiveRadio,
              !isMedleyActive,
              currentPodcastEpisodeID == nil,
              queue == [targetSongID],
              queueIndex == 0,
              queueUpNextIDs.isEmpty else { return }

        canonicalQueue = installation.canonicalQueue
        queueCanonicalIndices = installation.queueCanonicalIndices
        queue = installation.queue
        queueIndex = installation.queueIndex
        setQueueContinuation(installation.continuation)
        syncTrackNavigationCommands()
        if shuffled {
            scheduleTVSmartShuffleArrangement(preservingLeadingCount: 1)
        }
        scheduleUpcomingPrefetch()
        persistPlaybackSession()
    }
}
#endif
