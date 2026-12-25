import Foundation
import PrimuseKit

/// 同一首歌可以手动再加一次。播放时按队列项识别，存盘才换成队列位置。
struct InstalledSongRadio {
    let source: SongRadioSource
    var origins: [UUID: SongRadioOrigin]
    /// 见 `SongRadioContext.run`。重新打开 App 后接着放的那一台没有编号。
    let run: UUID?
    /// 这一台还在等服务器的什么；换了队列就跟着没了。
    let serverLink: SongRadioServerLink
}

extension SongRadioSnapshot {
    init(context: SongRadioContext, songs: [Song]) {
        var origins: [Int: SongRadioOrigin] = [:]
        for (index, song) in songs.enumerated() {
            if let origin = context.origins[song.id] { origins[index] = origin }
        }
        self.init(source: context.source, origins: origins, run: context.run)
    }

    func retaining(_ indices: [Int]) -> Self {
        var remapped: [Int: SongRadioOrigin] = [:]
        for (index, previous) in indices.enumerated() {
            if let origin = origins[previous] { remapped[index] = origin }
        }
        return Self(source: source, origins: remapped, run: run)
    }
}

extension AudioPlayerService {
    func songRadioOrigin(for entry: QueueEntry) -> SongRadioOrigin? {
        installedSongRadio?.origins[entry.id]
    }

    func installSongRadio(_ snapshot: SongRadioSnapshot?) {
        let previous = installedSongRadio
        installedSongRadio = snapshot.map { radio in
            var origins: [UUID: SongRadioOrigin] = [:]
            for (index, origin) in radio.origins where queueEntries.indices.contains(index) {
                origins[queueEntries[index].id] = origin
            }
            // 曲库里删了几首、队列跟着收紧时还是同一台，接着等服务器。
            let kept = radio.run != nil && radio.run == previous?.run ? previous?.serverLink : nil
            let link = kept ?? SongRadioServerLink()
            link.noteQueued(queueEntries)
            return InstalledSongRadio(source: radio.source, origins: origins, run: radio.run, serverLink: link)
        }
    }

    var songRadioSnapshot: SongRadioSnapshot? {
        guard let installedSongRadio else { return nil }
        var origins: [Int: SongRadioOrigin] = [:]
        for (index, entry) in queueEntries.enumerated() {
            if let origin = installedSongRadio.origins[entry.id] { origins[index] = origin }
        }
        return SongRadioSnapshot(source: installedSongRadio.source, origins: origins, run: installedSongRadio.run)
    }
}

/// "Keep playing similar songs" (#166). Once the song that is playing is the
/// last one of a music queue, songs like the queue's last few are worked out
/// off the main actor and appended, so they already sit in Up Next — and in
/// CarPlay's list — while that song plays, and the hand-over keeps gapless and
/// crossfade. A Siri or search request for one song therefore becomes "that
/// song, then similar ones" as soon as it starts. An Apple Music song picked
/// from search is usually not in the library, so its similar songs come from
/// the Apple Music catalog first (`similarCatalogSongs`). Shuffle keeps its own
/// library continuation (`extendExhaustedShuffleFromLibrary`); books, radio,
/// medleys and repeat never continue.
extension AudioPlayerService {
    func isAutoContinuationEntry(_ entry: QueueEntry) -> Bool {
        autoContinuationEntryIDs.contains(entry.id)
    }

    /// What the end of the queue calls for right now. Reads the selected
    /// queue entry rather than `currentSong`, which lags behind a queue that
    /// was just installed and whose first song is still loading.
    var autoContinuationDecision: QueueContinuationPolicy.Decision {
        guard installedSongRadio?.source != .serverOnly, queueEntries.indices.contains(currentIndex) else { return .none }
        let song = queueEntries[currentIndex].song
        guard !isDLNACast(song) else { return .none }
        return QueueContinuationPolicy.decision(
            isEnabled: playbackSettings.autoContinueSimilarEnabled,
            repeatMode: repeatMode,
            shuffleEnabled: shuffleEnabled,
            space: listeningSpace(of: song),
            isMedley: isMedleyActive || isInstallingMedleyQueue,
            isLiveRadio: isLiveRadio,
            hasUpcomingSongs: nextSongInQueue() != nil,
            hasPendingRequestSongs: queueContinuation != nil
        )
    }

    /// Starts working out the next similar songs when the queue is on its
    /// last song. Cheap to call often: it returns at once while a top-up is
    /// running, when the queue still has songs, or at a known dead end.
    /// A radio that takes the server's songs also asks the server, one song
    /// earlier (`askServerToContinueRadioIfNeeded`).
    func scheduleAutoContinuationIfNeeded() {
        askServerToContinueRadioIfNeeded()
        guard autoContinuationTask == nil,
              let library,
              let lastEntryID = queueEntries.last?.id,
              autoContinuationDeadEndEntryID != lastEntryID,
              autoContinuationDecision == .similarSongs else { return }

        let queueIDs = queueEntries.map(\.song.id)
        let seedIDs = QueueContinuationPolicy.seedIDs(queueIDs: queueIDs, currentIndex: currentIndex)
        let seeds: [Song] = seedIDs.compactMap { id in
            queueEntries[...currentIndex].last(where: { $0.song.id == id })?.song
        }
        guard !seeds.isEmpty else { return }
        // 不喜欢的歌(#193)不会被续播挑中。
        let excluded = Set(queueIDs)
            .union(library.recentPlaybackSongIDsForSync)
            .union(library.dislikedSongIDs)
        // 在 Apple Music 里搜来、不在曲库里的歌,先从 Apple Music 目录里找相似的;
        // 目录找不到再照常从曲库里挑。
        let catalogSeeds = appleMusicCatalogContinuationSeeds(seeds)
        let queuedSongKeys = Set(queueEntries.compactMap { Self.autoContinuationSongKey(for: $0.song) })
        let recentIDs = Set(PlayHistoryStore.shared.entries(in: .month).map(\.songID))
        let token = queueRequestToken
        let startedAt = ProcessInfo.processInfo.systemUptime

        autoContinuationTask = Task { @MainActor [weak self] in
            if !catalogSeeds.isEmpty {
                let catalogSongs = await AppServices.shared.appleMusicLibrary.similarCatalogSongs(
                    seeds: catalogSeeds,
                    excludedIDs: excluded,
                    excludedSongKeys: queuedSongKeys
                )
                guard let self, !Task.isCancelled else { return }
                guard self.queueRequestToken == token,
                      self.queueEntries.last?.id == lastEntryID,
                      self.autoContinuationDecision == .similarSongs else {
                    self.autoContinuationTask = nil
                    return
                }
                if self.appendAutoContinuation(songs: catalogSongs) {
                    self.autoContinuationTask = nil
                    let elapsed = Int((ProcessInfo.processInfo.systemUptime - startedAt) * 1000)
                    plog("♾️ Auto continuation appended \(catalogSongs.count) Apple Music catalog songs (\(elapsed)ms)")
                    return
                }
            }
            guard !Task.isCancelled else { return }
            guard let catalog = await MusicDiscoveryEngine.settledDiscoveryCatalog(library) else {
                self?.autoContinuationTask = nil
                return
            }
            let fromCatalog = await MusicDiscoveryEngine.continuationSongIDsAnswer(
                seeds: seeds, catalog: catalog, recentIDs: recentIDs, excluding: excluded,
                limit: QueueContinuationPolicy.batchSize
            )
            guard let self, !Task.isCancelled else { return }
            guard let ids = fromCatalog else {
                self.autoContinuationTask = nil
                return
            }
            self.finishAutoContinuation(
                ids, token: token, lastEntryID: lastEntryID, seedCount: seeds.count, startedAt: startedAt,
                origin: "from the catalog"
            )
        }
    }

    /// The worker's result lands: unless the queue moved on while it ran (a
    /// new request, songs the listener added, a setting), append the songs or
    /// remember the dead end.
    private func finishAutoContinuation(
        _ ids: [String], token: UInt64, lastEntryID: UUID, seedCount: Int, startedAt: TimeInterval, origin: String
    ) {
        autoContinuationTask = nil
        guard queueRequestToken == token,
              queueEntries.last?.id == lastEntryID,
              autoContinuationDecision == .similarSongs else { return }
        let elapsed = Int((ProcessInfo.processInfo.systemUptime - startedAt) * 1000)
        let suffix = origin.isEmpty ? "" : " " + origin
        if !appendAutoContinuation(ids) {
            autoContinuationDeadEndEntryID = lastEntryID
            plog("♾️ Auto continuation found nothing after \(seedCount) seeds (\(elapsed)ms)\(suffix)")
        } else {
            plog("♾️ Auto continuation appended \(ids.count) similar songs seeds=\(seedCount) (\(elapsed)ms)\(suffix)")
        }
    }

    /// Track end found nothing after the current song: give a top-up that is
    /// still being worked out (or one never started, for a very short song)
    /// the chance to land before the queue is declared finished.
    func awaitAutoContinuationAtQueueEnd() async {
        scheduleAutoContinuationIfNeeded()
        guard let task = autoContinuationTask else { return }
        await task.value
    }

    /// Appends the songs and marks them as autoplay. False when none of the
    /// IDs still names a playable song.
    @discardableResult
    func appendAutoContinuation(_ ids: [String]) -> Bool {
        guard let library else { return false }
        return appendAutoContinuation(songs: ids.compactMap { library.unobservedVisibleSong(id: $0) })
    }

    nonisolated static func autoContinuationSongKey(for song: Song) -> String? {
        let trimmedTitle = song.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTitle.isEmpty else { return nil }
        return AppleMusicCatalogContinuationPolicy.songKey(title: trimmedTitle, artist: song.artistName ?? "")
    }

    /// Songs the Apple Music catalog continuation found are not library rows,
    /// so they arrive as values. Ones already queued — by ID or by normalized
    /// title + artist (multi-source / multi-edition duplicates) — are left out.
    @discardableResult
    func appendAutoContinuation(songs: [Song]) -> Bool {
        guard installedSongRadio?.source != .serverOnly else { return false }
        let queuedIDs = Set(queueEntries.map(\.song.id))
        var seenSongKeys = Set(queueEntries.compactMap { Self.autoContinuationSongKey(for: $0.song) })
        var seenIDs = Set<String>()
        let additions = songs.filter { song in
            guard song.isPlayable,
                  !queuedIDs.contains(song.id),
                  seenIDs.insert(song.id).inserted else {
                return false
            }
            if let songKey = Self.autoContinuationSongKey(for: song) {
                guard seenSongKeys.insert(songKey).inserted else { return false }
            }
            return true
        }
        guard !additions.isEmpty else { return false }
        let entries = additions.map { QueueEntry(song: $0) }
        // The prepared successor was "none"; there is one now.
        invalidatePreparedQueueSuccessor()
        queueEntries.append(contentsOf: entries)
        installedSongRadio?.serverLink.noteQueued(entries)
        autoContinuationEntryIDs.formUnion(entries.map(\.id))
        pendingNextShuffleIndices = nil
        if isAppleMusicMode {
            isPrimuseManagingAppleMusicQueue = true
            AppServices.shared.appleMusic.prepareForPrimuseManagedQueue()
        }
        persistPlaybackSession()
        if isPlaybackActuallyActive {
            prefetchNextSong()
        } else {
            synchronizeAppleMusicQueue()
        }
        return true
    }

    /// The seeds for an Apple Music catalog top-up: the song playing is an
    /// Apple Music song that is not in the library (picked from search, or
    /// itself added by a catalog top-up). Empty otherwise.
    private func appleMusicCatalogContinuationSeeds(_ seeds: [Song]) -> [Song] {
        let sourceID = AppleMusicLibraryService.systemSourceID
        guard let current = seeds.first,
              current.sourceID == sourceID,
              library?.unobservedVisibleSong(id: current.id) == nil,
              AppServices.shared.appleMusicLibrary.catalogPlaybackIsAvailable else { return [] }
        return seeds.filter { $0.sourceID == sourceID }
    }

    /// A new queue replaces the old one, autoplay songs included.
    func resetAutoContinuation() {
        autoContinuationTask?.cancel()
        autoContinuationTask = nil
        autoContinuationDeadEndEntryID = nil
        if !autoContinuationEntryIDs.isEmpty { autoContinuationEntryIDs = [] }
    }

    /// Where songs the listener adds to the end of the queue go: before the
    /// autoplay songs, so their own choices play first.
    func queueInsertionIndexBeforeAutoContinuation() -> Int? {
        guard !shuffleEnabled, !autoContinuationEntryIDs.isEmpty else { return nil }
        return QueueContinuationPolicy.insertionIndexBeforeAutoplay(
            queueCount: queueEntries.count,
            currentIndex: currentIndex,
            isAutoplay: { autoContinuationEntryIDs.contains(queueEntries[$0].id) }
        )
    }
}
