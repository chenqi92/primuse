import Foundation
import PrimuseKit

struct DeferredQueueTailContext: Sendable {
    let fullSnapshot: PlaybackSessionSnapshot
    let phase1Entries: [QueueEntry]
    let phase1OriginalSlots: [Int]
    let startupSourceIDs: Set<String>?
    let continuation: QueueContinuation?
    let reshapedLegacyQueue: Bool
}

struct PreparedSessionRestoreWithTail: Sendable {
    let prepared: PreparedPlaybackSessionRestore
    let tail: DeferredQueueTailContext?
}

@MainActor
private enum DeferredQueueRestoreState {
    struct ActiveTail {
        var task: Task<Void, Never>?
        let generation: Int
        let queueIdentity: UUID
        let canonicalSnapshot: PlaybackSessionSnapshot
        let phase1EntrySlots: [UUID: Int]
    }

    static var activeByPlayer: [ObjectIdentifier: ActiveTail] = [:]
}

private struct PreparedDeferredBackfill: Sendable {
    let plan: PlaybackSessionRestorationPlan
    let entries: [QueueEntry]
}

extension AudioPlayerService {
    private nonisolated static let deferredQueueThreshold = 40
    private nonisolated static let deferredWindowRadius = 20
    private nonisolated static let deferredTailLookupBatchSize = 64

    static func prepareSessionRestore(
        snapshot: PlaybackSessionSnapshot,
        continuation: QueueContinuation?,
        reshapedLegacyQueue: Bool,
        loadFinishedAt: TimeInterval,
        podcastSongs: [Song],
        appleMusicCatalogSongs: [Song],
        library: MusicLibrary?,
        startupSourceIDs: Set<String>?,
        unattempted: InteractionFlag
    ) async -> PreparedSessionRestoreWithTail? {
        if snapshot.queueSongIDs.count <= deferredQueueThreshold {
            let lookupIDs = Set(snapshot.queueSongIDs)
            var playableSongsByID = collectMemorySongs(
                ids: lookupIDs,
                snapshotPodcastQueue: snapshot.podcastQueue,
                podcastSongs: podcastSongs,
                appleMusicCatalogSongs: []
            )
            let missingIDs = lookupIDs.subtracting(playableSongsByID.keys)
            if let library, !missingIDs.isEmpty {
                let lookup = await restoreLookupSongs(ids: missingIDs, library: library, startupSourceIDs: startupSourceIDs)
                if lookup.catalogCouldNotAnswer { unattempted.set() }
                for song in lookup.songs { playableSongsByID[song.id] = song }
            }
            for (id, song) in collectMemorySongs(
                ids: lookupIDs,
                snapshotPodcastQueue: nil,
                podcastSongs: [],
                appleMusicCatalogSongs: appleMusicCatalogSongs
            ) where playableSongsByID[id] == nil {
                playableSongsByID[id] = song
            }
            guard let plan = PlaybackSessionRestorationPolicy.plan(
                snapshot: snapshot,
                availableSongIDs: Set(playableSongsByID.keys)
            ) else {
                plog("⚠️ Playback session ignored because its current track is unavailable or invalid")
                return nil
            }
            let planFinishedAt = ProcessInfo.processInfo.systemUptime
            let entries = plan.queueSongIDs.compactMap { songID in
                playableSongsByID[songID].map { QueueEntry(song: $0) }
            }
            guard entries.count == plan.queueSongIDs.count,
                  entries.indices.contains(plan.currentIndex) else { return nil }
            let prepared = PreparedPlaybackSessionRestore(
                plan: plan,
                entries: entries,
                continuation: continuation,
                reshapedLegacyQueue: reshapedLegacyQueue,
                loadFinishedAt: loadFinishedAt,
                planFinishedAt: planFinishedAt,
                lookupFinishedAt: ProcessInfo.processInfo.systemUptime
            )
            return PreparedSessionRestoreWithTail(prepared: prepared, tail: nil)
        }

        let priorityIndices = deferredPriorityIndices(in: snapshot)
        let priorityIDs = Set(priorityIndices.map { snapshot.queueSongIDs[$0] }).union([snapshot.currentSongID])
        var playableSongsByID = collectMemorySongs(
            ids: priorityIDs,
            snapshotPodcastQueue: snapshot.podcastQueue,
            podcastSongs: podcastSongs,
            appleMusicCatalogSongs: []
        )
        let missingPriorityIDs = priorityIDs.subtracting(playableSongsByID.keys)
        if let library, !missingPriorityIDs.isEmpty {
            let lookup = await restoreLookupSongs(ids: missingPriorityIDs, library: library, startupSourceIDs: startupSourceIDs)
            if lookup.catalogCouldNotAnswer { unattempted.set() }
            for song in lookup.songs { playableSongsByID[song.id] = song }
        }
        for (id, song) in collectMemorySongs(
            ids: priorityIDs,
            snapshotPodcastQueue: nil,
            podcastSongs: [],
            appleMusicCatalogSongs: appleMusicCatalogSongs
        ) where playableSongsByID[id] == nil {
            playableSongsByID[id] = song
        }

        // Current track missing from catalog cannot safely slice only ±20: fall back to full lookup.
        if playableSongsByID[snapshot.currentSongID] == nil {
            guard !unattempted.isSet else { return nil }
            let remainingIDs = Set(snapshot.queueSongIDs).subtracting(playableSongsByID.keys)
            if let library, !remainingIDs.isEmpty {
                let lookup = await restoreLookupSongs(ids: remainingIDs, library: library, startupSourceIDs: startupSourceIDs)
                if lookup.catalogCouldNotAnswer { unattempted.set() }
                for song in lookup.songs { playableSongsByID[song.id] = song }
            }
            for (id, song) in collectMemorySongs(
                ids: Set(snapshot.queueSongIDs),
                snapshotPodcastQueue: nil,
                podcastSongs: [],
                appleMusicCatalogSongs: appleMusicCatalogSongs
            ) where playableSongsByID[id] == nil {
                playableSongsByID[id] = song
            }
            guard let plan = PlaybackSessionRestorationPolicy.plan(
                snapshot: snapshot,
                availableSongIDs: Set(playableSongsByID.keys)
            ) else {
                plog("⚠️ Playback session ignored because its current track is unavailable or invalid")
                return nil
            }
            let planFinishedAt = ProcessInfo.processInfo.systemUptime
            let entries = plan.queueSongIDs.compactMap { songID in
                playableSongsByID[songID].map { QueueEntry(song: $0) }
            }
            guard entries.count == plan.queueSongIDs.count,
                  entries.indices.contains(plan.currentIndex) else { return nil }
            let prepared = PreparedPlaybackSessionRestore(
                plan: plan,
                entries: entries,
                continuation: continuation,
                reshapedLegacyQueue: reshapedLegacyQueue,
                loadFinishedAt: loadFinishedAt,
                planFinishedAt: planFinishedAt,
                lookupFinishedAt: ProcessInfo.processInfo.systemUptime
            )
            return PreparedSessionRestoreWithTail(prepared: prepared, tail: nil)
        }

        let compact = compactPrioritySnapshot(
            from: snapshot,
            sortedPriorityIndices: priorityIndices,
            playableSongsByID: playableSongsByID
        )
        guard let compact,
              let plan = PlaybackSessionRestorationPolicy.plan(
                snapshot: compact.snapshot,
                availableSongIDs: Set(playableSongsByID.keys)
              ) else {
            plog("⚠️ Playback session ignored because its current track is unavailable or invalid")
            return nil
        }
        let planFinishedAt = ProcessInfo.processInfo.systemUptime
        let entries = plan.queueSongIDs.compactMap { songID in
            playableSongsByID[songID].map { QueueEntry(song: $0) }
        }
        guard entries.count == plan.queueSongIDs.count,
              entries.indices.contains(plan.currentIndex) else { return nil }

        let phase1OriginalSlots = alignPlannedSlots(
            plannedIDs: plan.queueSongIDs,
            compactIDs: compact.snapshot.queueSongIDs,
            compactOriginalSlots: compact.originalSlots
        )
        let tail = DeferredQueueTailContext(
            fullSnapshot: snapshot,
            phase1Entries: entries,
            phase1OriginalSlots: phase1OriginalSlots,
            startupSourceIDs: startupSourceIDs,
            continuation: continuation,
            reshapedLegacyQueue: reshapedLegacyQueue
        )
        let prepared = PreparedPlaybackSessionRestore(
            plan: plan,
            entries: entries,
            continuation: continuation,
            reshapedLegacyQueue: reshapedLegacyQueue,
            loadFinishedAt: loadFinishedAt,
            planFinishedAt: planFinishedAt,
            lookupFinishedAt: ProcessInfo.processInfo.systemUptime
        )
        return PreparedSessionRestoreWithTail(prepared: prepared, tail: tail)
    }

    func registerAndScheduleDeferredQueueTail(
        _ tail: DeferredQueueTailContext,
        podcastSongs: [Song],
        appleMusicCatalogSongs: [Song],
        awaitsCompletion: Bool
    ) async {
        let playerKey = ObjectIdentifier(self)
        DeferredQueueRestoreState.activeByPlayer[playerKey]?.task?.cancel()

        let expectedGeneration = queueGeneration
        let expectedIdentity = queueIdentity
        var slotMap: [UUID: Int] = [:]
        slotMap.reserveCapacity(min(queueEntries.count, tail.phase1OriginalSlots.count))
        for (entry, origSlot) in zip(queueEntries, tail.phase1OriginalSlots) {
            slotMap[entry.id] = origSlot
        }
        DeferredQueueRestoreState.activeByPlayer[playerKey] = DeferredQueueRestoreState.ActiveTail(
            task: nil,
            generation: expectedGeneration,
            queueIdentity: expectedIdentity,
            canonicalSnapshot: tail.fullSnapshot,
            phase1EntrySlots: slotMap
        )

        if awaitsCompletion {
            await performDeferredQueueTailBackfill(
                tail,
                podcastSongs: podcastSongs,
                appleMusicCatalogSongs: appleMusicCatalogSongs,
                expectedGeneration: expectedGeneration,
                expectedIdentity: expectedIdentity,
                waitsForScrollSettle: false
            )
            return
        }

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.performDeferredQueueTailBackfill(
                tail,
                podcastSongs: podcastSongs,
                appleMusicCatalogSongs: appleMusicCatalogSongs,
                expectedGeneration: expectedGeneration,
                expectedIdentity: expectedIdentity,
                waitsForScrollSettle: true
            )
        }
        DeferredQueueRestoreState.activeByPlayer[playerKey]?.task = task
    }

    func cancelDeferredQueueRestoreIfStale() {
        let playerKey = ObjectIdentifier(self)
        guard let active = DeferredQueueRestoreState.activeByPlayer[playerKey] else { return }
        if active.generation != queueGeneration || active.queueIdentity != queueIdentity || isLiveRadio || currentSong == nil {
            active.task?.cancel()
            DeferredQueueRestoreState.activeByPlayer.removeValue(forKey: playerKey)
        }
    }

    func deferredPersistSessionSnapshotOverride(currentSong song: Song) -> PlaybackSessionSnapshot? {
        let playerKey = ObjectIdentifier(self)
        guard let active = DeferredQueueRestoreState.activeByPlayer[playerKey] else { return nil }
        guard active.generation == queueGeneration,
              active.queueIdentity == queueIdentity,
              !isLiveRadio else {
            active.task?.cancel()
            DeferredQueueRestoreState.activeByPlayer.removeValue(forKey: playerKey)
            return nil
        }

        var snapshot = active.canonicalSnapshot
        if queueEntries.indices.contains(currentIndex),
           let origIndex = active.phase1EntrySlots[queueEntries[currentIndex].id],
           snapshot.queueSongIDs.indices.contains(origIndex) {
            snapshot.currentIndex = origIndex
            snapshot.currentSongID = song.id
            if shuffleEnabled, let mappedPos = snapshot.shuffledIndices.firstIndex(of: origIndex) {
                snapshot.shufflePosition = mappedPos
            }
        }
        let progress = isPlaying ? interpolatedTime() : currentTime
        snapshot.currentTime = progress
        snapshot.duration = duration
        snapshot.wasPlaying = isPlaying
        snapshot.shuffleEnabled = shuffleEnabled
        snapshot.repeatMode = repeatMode
        snapshot.isAtTrackEnd = isAtTrackEnd
        snapshot.eachTrackStop = eachTrackStop
        snapshot.remembersMusicQueue = remembersMusicQueue
        snapshot.queueContinuationToken = queueContinuation?.token
        return snapshot
    }

    private func performDeferredQueueTailBackfill(
        _ tail: DeferredQueueTailContext,
        podcastSongs: [Song],
        appleMusicCatalogSongs: [Song],
        expectedGeneration: Int,
        expectedIdentity: UUID,
        waitsForScrollSettle: Bool
    ) async {
        let playerKey = ObjectIdentifier(self)
        let library = library
        let startedAt = ProcessInfo.processInfo.systemUptime
        let worker = Task<PreparedDeferredBackfill?, Never>.detached(priority: .utility) {
            var resolvedSongs: [String: Song] = [:]
            resolvedSongs.reserveCapacity(tail.fullSnapshot.queueSongIDs.count)
            for entry in tail.phase1Entries {
                resolvedSongs[entry.song.id] = entry.song
            }
            let allIDs = Set(tail.fullSnapshot.queueSongIDs)
            for (id, song) in Self.collectMemorySongs(
                ids: allIDs,
                snapshotPodcastQueue: tail.fullSnapshot.podcastQueue,
                podcastSongs: podcastSongs,
                appleMusicCatalogSongs: []
            ) where resolvedSongs[id] == nil {
                resolvedSongs[id] = song
            }
            let remaining = allIDs.subtracting(resolvedSongs.keys).sorted()
            if let library, !remaining.isEmpty {
                var offset = 0
                while offset < remaining.count {
                    guard !Task.isCancelled else { return nil }
                    let end = min(remaining.count, offset + Self.deferredTailLookupBatchSize)
                    let batch = Set(remaining[offset..<end])
                    let lookup = await Self.restoreLookupSongs(
                        ids: batch,
                        library: library,
                        startupSourceIDs: tail.startupSourceIDs
                    )
                    for song in lookup.songs { resolvedSongs[song.id] = song }
                    offset = end
                    await Task.yield()
                }
            }
            for (id, song) in Self.collectMemorySongs(
                ids: allIDs,
                snapshotPodcastQueue: nil,
                podcastSongs: [],
                appleMusicCatalogSongs: appleMusicCatalogSongs
            ) where resolvedSongs[id] == nil {
                resolvedSongs[id] = song
            }
            guard !Task.isCancelled,
                  let fullPlan = PlaybackSessionRestorationPolicy.plan(
                    snapshot: tail.fullSnapshot,
                    availableSongIDs: Set(resolvedSongs.keys)
                  ) else { return nil }
            let phase1BySlot: [Int: UUID] = Dictionary(
                zip(tail.phase1OriginalSlots, tail.phase1Entries.map(\.id)),
                uniquingKeysWith: { first, _ in first }
            )
            let originalSlotsInFullPlan = Self.alignPlannedSlots(
                plannedIDs: fullPlan.queueSongIDs,
                compactIDs: tail.fullSnapshot.queueSongIDs,
                compactOriginalSlots: Array(tail.fullSnapshot.queueSongIDs.indices)
            )
            var mergedEntries: [QueueEntry] = []
            mergedEntries.reserveCapacity(fullPlan.queueSongIDs.count)
            for (planOffset, songID) in fullPlan.queueSongIDs.enumerated() {
                guard let song = resolvedSongs[songID] else { return nil }
                if planOffset < originalSlotsInFullPlan.count,
                   let preservedID = phase1BySlot[originalSlotsInFullPlan[planOffset]] {
                    mergedEntries.append(QueueEntry(song: song, id: preservedID))
                } else {
                    mergedEntries.append(QueueEntry(song: song))
                }
            }
            guard mergedEntries.indices.contains(fullPlan.currentIndex) else { return nil }
            return PreparedDeferredBackfill(plan: fullPlan, entries: mergedEntries)
        }
        let result = await withTaskCancellationHandler {
            await worker.value
        } onCancel: {
            worker.cancel()
        }
        if waitsForScrollSettle {
            #if os(iOS) || os(macOS)
            await UserScrollActivityMonitor.shared.waitUntilSettled(maximumHold: 3)
            #endif
        }

        guard !Task.isCancelled,
              let result,
              queueGeneration == expectedGeneration,
              queueIdentity == expectedIdentity,
              !isLiveRadio,
              let active = DeferredQueueRestoreState.activeByPlayer[playerKey],
              active.generation == expectedGeneration else {
            if DeferredQueueRestoreState.activeByPlayer[playerKey]?.generation == expectedGeneration {
                DeferredQueueRestoreState.activeByPlayer.removeValue(forKey: playerKey)
            }
            return
        }

        let fullPlan = result.plan
        let mergedEntries = result.entries
        let liveEntryID = queueEntries.indices.contains(currentIndex) ? queueEntries[currentIndex].id : nil
        let resolvedCurrentIndex = liveEntryID.flatMap { id in
            mergedEntries.firstIndex(where: { $0.id == id })
        } ?? fullPlan.currentIndex
        let resolvedShufflePosition: Int
        if shuffleEnabled {
            resolvedShufflePosition = fullPlan.shuffledIndices.firstIndex(of: resolvedCurrentIndex)
                ?? min(fullPlan.shufflePosition, max(0, fullPlan.shuffledIndices.count - 1))
        } else {
            resolvedShufflePosition = fullPlan.shufflePosition
        }

        let wasRestoring = isRestoringPlaybackSession
        isRestoringPlaybackSession = true
        defer { isRestoringPlaybackSession = wasRestoring }

        queueEntries = mergedEntries
        installSongRadio(fullPlan.songRadio)
        currentIndex = resolvedCurrentIndex
        shuffledIndices = fullPlan.shuffledIndices
        shufflePosition = resolvedShufflePosition
        pendingNextShuffleIndices = fullPlan.pendingNextShuffleIndices
        remembersMusicQueue = (fullPlan.remembersMusicQueue ?? (fullPlan.queueSongIDs.count > 1))
            && listeningSpace(of: mergedEntries[resolvedCurrentIndex].song) == .music
        queueContinuation = tail.continuation
        if remembersMusicQueue {
            musicSessionMemoryStore.excludeActiveQueue(
                tail.continuation.map(QueueRequestedSongs.continuation) ?? .ids(fullPlan.queueSongIDs)
            )
        }
        DeferredQueueRestoreState.activeByPlayer.removeValue(forKey: playerKey)
        updateNowPlayingInfo()
        plog(String(
            format: "▶️ Backfilled deferred playback queue: count=%d currentIndex=%d total=%.0fms",
            mergedEntries.count,
            resolvedCurrentIndex,
            (ProcessInfo.processInfo.systemUptime - startedAt) * 1_000
        ))
    }

    private nonisolated static func deferredPriorityIndices(in snapshot: PlaybackSessionSnapshot) -> [Int] {
        let count = snapshot.queueSongIDs.count
        guard count > 0 else { return [] }
        let seedIndex: Int = {
            if snapshot.queueSongIDs.indices.contains(snapshot.currentIndex),
               snapshot.queueSongIDs[snapshot.currentIndex] == snapshot.currentSongID {
                return snapshot.currentIndex
            }
            return snapshot.queueSongIDs.firstIndex(of: snapshot.currentSongID)
                ?? max(0, min(snapshot.currentIndex, count - 1))
        }()
        var indices = Set<Int>()
        indices.reserveCapacity(deferredWindowRadius * 4 + 4)
        let lo = max(0, seedIndex - deferredWindowRadius)
        let hi = min(count - 1, seedIndex + deferredWindowRadius)
        for i in lo...hi { indices.insert(i) }

        if snapshot.shuffleEnabled, !snapshot.shuffledIndices.isEmpty {
            let shuffleCount = snapshot.shuffledIndices.count
            let center = snapshot.shuffledIndices.indices.contains(snapshot.shufflePosition)
                ? snapshot.shufflePosition
                : 0
            let sLo = max(0, center - deferredWindowRadius)
            let sHi = min(shuffleCount - 1, center + deferredWindowRadius)
            for s in sLo...sHi {
                let target = snapshot.shuffledIndices[s]
                if target >= 0, target < count { indices.insert(target) }
            }
            if let pending = snapshot.pendingNextShuffleIndices {
                for target in pending.prefix(deferredWindowRadius) where target >= 0 && target < count {
                    indices.insert(target)
                }
            }
        }
        indices.insert(seedIndex)
        return indices.sorted()
    }

    private nonisolated static func compactPrioritySnapshot(
        from snapshot: PlaybackSessionSnapshot,
        sortedPriorityIndices: [Int],
        playableSongsByID: [String: Song]
    ) -> (snapshot: PlaybackSessionSnapshot, originalSlots: [Int])? {
        let compactOriginalSlots = sortedPriorityIndices.filter {
            playableSongsByID[snapshot.queueSongIDs[$0]] != nil
        }
        guard !compactOriginalSlots.isEmpty else { return nil }
        var oldToCompact: [Int: Int] = [:]
        oldToCompact.reserveCapacity(compactOriginalSlots.count)
        for (compactIdx, oldIdx) in compactOriginalSlots.enumerated() {
            oldToCompact[oldIdx] = compactIdx
        }
        let compactQueueIDs = compactOriginalSlots.map { snapshot.queueSongIDs[$0] }
        let compactCurrentIndex: Int = {
            if let mapped = oldToCompact[snapshot.currentIndex],
               compactQueueIDs[mapped] == snapshot.currentSongID {
                return mapped
            }
            return compactQueueIDs.firstIndex(of: snapshot.currentSongID) ?? 0
        }()

        var seenShuffled = Set<Int>()
        var compactShuffled: [Int] = []
        if snapshot.shuffleEnabled {
            for oldIdx in snapshot.shuffledIndices {
                if let mapped = oldToCompact[oldIdx], seenShuffled.insert(mapped).inserted {
                    compactShuffled.append(mapped)
                }
            }
            if !seenShuffled.contains(compactCurrentIndex) {
                compactShuffled.insert(compactCurrentIndex, at: 0)
            }
        }
        let compactShufflePosition = snapshot.shuffleEnabled
            ? (compactShuffled.firstIndex(of: compactCurrentIndex) ?? 0)
            : 0
        let compactPending: [Int]?
        if snapshot.shuffleEnabled, let storedPending = snapshot.pendingNextShuffleIndices {
            let mapped = storedPending.compactMap { oldToCompact[$0] }
            compactPending = Set(mapped).count == compactQueueIDs.count ? mapped : nil
        } else {
            compactPending = nil
        }

        let compactSnapshot = PlaybackSessionSnapshot(
            queueSongIDs: compactQueueIDs,
            currentSongID: snapshot.currentSongID,
            currentIndex: compactCurrentIndex,
            currentTime: snapshot.currentTime,
            duration: snapshot.duration,
            wasPlaying: snapshot.wasPlaying,
            shuffleEnabled: snapshot.shuffleEnabled,
            shuffledIndices: compactShuffled,
            shufflePosition: compactShufflePosition,
            pendingNextShuffleIndices: compactPending,
            repeatMode: snapshot.repeatMode,
            isAtTrackEnd: snapshot.isAtTrackEnd,
            queueContinuationToken: snapshot.queueContinuationToken,
            radioStation: nil,
            radioStationOrderIDs: nil,
            podcastQueue: nil,
            eachTrackStop: snapshot.eachTrackStop,
            remembersMusicQueue: snapshot.remembersMusicQueue ?? (snapshot.queueSongIDs.count > 1),
            queueIdentity: snapshot.queueIdentity,
            songRadio: snapshot.songRadio?.remapped(oldToCompact)
        )
        return (compactSnapshot, compactOriginalSlots)
    }

    private nonisolated static func alignPlannedSlots(
        plannedIDs: [String],
        compactIDs: [String],
        compactOriginalSlots: [Int]
    ) -> [Int] {
        var result: [Int] = []
        result.reserveCapacity(plannedIDs.count)
        var cursor = 0
        for plannedID in plannedIDs {
            while cursor < compactIDs.count && compactIDs[cursor] != plannedID {
                cursor += 1
            }
            if cursor < compactOriginalSlots.count {
                result.append(compactOriginalSlots[cursor])
                cursor += 1
            }
        }
        return result
    }

    private nonisolated static func collectMemorySongs(
        ids: Set<String>,
        snapshotPodcastQueue: [Song]?,
        podcastSongs: [Song],
        appleMusicCatalogSongs: [Song]
    ) -> [String: Song] {
        var result: [String: Song] = [:]
        for song in snapshotPodcastQueue ?? podcastSongs
        where ids.contains(song.id) && PodcastPlaybackSong.isEpisode(song) {
            result[song.id] = song
        }
        for song in appleMusicCatalogSongs
        where ids.contains(song.id) && result[song.id] == nil {
            result[song.id] = song
        }
        return result
    }
}
