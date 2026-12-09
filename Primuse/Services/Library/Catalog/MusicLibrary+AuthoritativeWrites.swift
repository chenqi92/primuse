import Foundation
import PrimuseKit

// MARK: - Authoritative catalog state, upgrade lifecycle, and catalog-backed mutations

extension MusicLibrary {
    /// 目录此刻是否已是唯一权威歌曲真相且可读。
    var hasAuthoritativeCatalog: Bool {
        catalogHost?.isAuthoritativeReady == true
    }

    /// 同步门面查询使用的权威目录读法(待写覆盖层 → 行缓存 → 目录)。
    /// 首次发布前除非已放行(`mayAnswerOutsideTheModel`),仍返回 nil 以维持准备期契约。
    var authoritativeCatalogLookup: LibraryCatalogSongLookup? {
        guard hasAuthoritativeCatalog, mayAnswerOutsideTheModel || !isPreparing else { return nil }
        return catalogHost?.songLookup()
    }

    /// 衍生集合(专辑、艺人)同步门面查询能否直接走权威目录。
    var prefersAuthoritativeCatalogForCollections: Bool {
        hasAuthoritativeCatalog && (mayAnswerOutsideTheModel || !isPreparing)
    }

    nonisolated static func loadAllSongsFromCatalog(_ catalog: LibraryCatalog) throws -> [Song] {
        var loaded: [Song] = []
        loaded.reserveCapacity(try catalog.songCount(.everything))
        try catalog.forEachSong(.everything) { _, row in
            loaded.append(row)
            return true
        }
        return loaded
    }

    // MARK: - Upgrade migration startup & completion

    func startUpgradeMigrationIfNeeded(sourceIdentityPrefixes: [String: String]?) {
        guard let host = catalogHost, host.isUpgradeMigrating else { return }
        let classification = SpokenWordStore.shared.classificationSnapshot
        visibleContentClassification = classification
        let inputs = LibraryCatalogMirrorInputs(
            grouping: catalogGroupingInputs(classification: classification),
            disabledSourceIDs: disabledSourceIDs,
            sourceNames: nil
        )
        let tombstones = deletedSongIdentities
        let exclusions = deviceLocalExcludedSongIdentities
        var prefixes = sourceIdentityPrefixes ?? [:]
        if let resolver = sourceIdentityResolver {
            let knownSourceIDs = Set(songCountsBySourceID().keys)
                .union(locallyRemovedSourceIDs)
                .union(deviceLocalExcludedSongsByID.values.map(\.sourceID))
            for sourceID in knownSourceIDs where prefixes[sourceID] == nil {
                prefixes[sourceID] = resolver(sourceID)
            }
        }
        let immutablePrefixes = prefixes
        let hasFilters = LibrarySongAdmissionPolicy.hasAdmissionFilters(
            tombstones: tombstones, deviceExclusions: exclusions
        )
        let excludingSong: (@Sendable (Song) -> Bool)?
        if hasFilters {
            excludingSong = { @Sendable song in
                let prefix = immutablePrefixes[song.sourceID]
                return LibrarySongAdmissionPolicy.verdict(
                    for: song, prefix: prefix, tombstones: tombstones, deviceExclusions: exclusions
                ) != .admitted
            }
        } else {
            excludingSong = nil
        }
        host.beginUpgradeMigrationIfNeeded(inputs: inputs, excludingSong: excludingSong)
    }

    /// 同步构造(`MusicLibrary(storageDirectory:)`)加载小状态与歌单账本(不分配整库 `[Song]`)。
    func loadSmallStateForUpgradeMigration() {
        let fm = FileManager.default
        let hasSnapshot = fm.fileExists(atPath: snapshotURL.path)
        if !hasSnapshot {
            persistenceBlockedByCorruption = false
            loadPlaylistDurabilityLedgerOnMain()
            return
        }
        let fingerprint = Self.snapshotFingerprint(at: snapshotURL)
        guard let data = try? Data(contentsOf: snapshotURL, options: .mappedIfSafe) else {
            persistenceBlockedByCorruption = true
            plog("⛔ Library snapshot exists but cannot be read; persistence disabled to protect it")
            return
        }
        let catalogPath = snapshotURL.deletingLastPathComponent()
            .appendingPathComponent("library-catalog.sqlite").path
        let authoritativeRevision = LibraryCatalog.authoritativeSongsContentRevision(atCatalogPath: catalogPath)
        var resolved: Snapshot?
        var canUsePersistenceBase = false
        if let decoded = try? decodeSmallStateSnapshot(from: data) {
            resolved = decoded
            canUsePersistenceBase = true
            persistenceBlockedByCorruption = false
        } else {
            let archiveURL = snapshotURL.deletingLastPathComponent()
                .appendingPathComponent("library-cache.corrupt-\(Int(Date().timeIntervalSince1970)).json")
            try? fm.copyItem(at: snapshotURL, to: archiveURL)
            if let backupData = try? Data(contentsOf: backupSnapshotURL, options: .mappedIfSafe),
               let backup = try? decodeSmallStateSnapshot(from: backupData) {
                resolved = backup
                persistenceBlockedByCorruption = false
            } else {
                persistenceBlockedByCorruption = true
                plog("⛔ Library snapshot is corrupt and no valid backup exists; persistence disabled")
                return
            }
        }
        guard var snapshot = resolved else { return }
        var base: SnapshotPersistenceBase?
        if canUsePersistenceBase, snapshot.separateSongStore == true, let fingerprint {
            base = SnapshotPersistenceBase(
                snapshot: snapshot,
                fingerprint: fingerprint,
                songStoreRevision: authoritativeRevision
            )
        }
        do {
            snapshot = try Self.applyingSnapshotDelta(to: snapshot, at: snapshotURL, fingerprint: fingerprint)
        } catch {
            persistenceBlockedByCorruption = true
            plog("⛔ Library snapshot delta is unreadable; keeping the base and delta untouched")
        }
        Self.restorePortableArtworkAssets(snapshot, assetStore: .shared)
        applySmallStateOnMain(snapshot, persistenceBase: base)
    }

    /// 同步完成权威目录启动(无整库 `[Song]` 分配),并立即进入 `.ready`。
    func completeSynchronousUnloadedInit(sourceIdentityPrefixes: [String: String]?) {
        loadSmallStateForUpgradeMigration()
        let classification = SpokenWordStore.shared.classificationSnapshot
        visibleContentClassification = classification
        startCatalogIfNeeded()
        catalogHost?.ownerBecameReady()
        catalogHost?.revisions.setReadable(true)
        catalogHost?.mirror.updateInputs(catalogInputs())
        applyLaunchCountsFromTheCatalog()
        refreshSourceIDsWithPlayableSongs()
        markReadyBeforeDurableWrites()
        catalogDidChangeWhileTheModelIsOut()
        PlayHistoryStore.shared.refreshClassification(library: self)
        reconcileDeviceLocalExclusionsWithoutTheModel()
        schedulePendingIdentityFlush()
        reconcilePreparingConfiguration()
        replayDeferredMutations()
        flushDeferredPersistenceAfterReadiness()
        notifyReadinessObservers()
        Task { @MainActor [weak self] in
            _ = await self?.cleanPlaylistAndHistoryEntriesWithoutTheModel()
        }
    }

    func catalogUpgradeDidFinish(needsSonglessSnapshotRewrite: Bool) {
        guard let host = catalogHost else { return }
        guard isPreparing else {
            if needsSonglessSnapshotRewrite {
                portableSnapshotNeedsInitialWrite = true
                markPortableSnapshotDirty()
                persistNow()
            }
            return
        }
        startCatalogIfNeeded()
        host.ownerBecameReady()
        host.revisions.setReadable(true)
        host.mirror.updateInputs(catalogInputs())
        catalogCollectionLookups = CatalogCollectionLookups()
        visibleSongCollectionRevision &+= 1
        visibleAlbumsRevision &+= 1
        albumArtworkLookupRevision &+= 1
        releaseCategoryRevision &+= 1
        releaseCategoryMembershipRevision &+= 1
        applyLaunchCountsFromTheCatalog()
        refreshSourceIDsWithPlayableSongs()
        catalogDidChangeWhileTheModelIsOut()
        Task { @MainActor [weak self] in
            guard let self else { return }
            if let classification = await Self.launchClassificationSets(host.mirror.caughtUpCatalog) {
                if self.spokenWordSongIDs != classification.spokenWord {
                    self.spokenWordSongIDs = classification.spokenWord
                }
                if self.ambientSongIDs != classification.ambient {
                    self.ambientSongIDs = classification.ambient
                }
            }
            if let reconciling = self.preparingDisabledSourceIDs, reconciling != self.disabledSourceIDs {
                self.disabledSourceIDs = reconciling
                self.preparingDisabledSourceIDs = nil
                host.mirror.updateDisabledSourceIDs(reconciling)
            }
            if let pendingNames = self.takePreparingArtistNameConfiguration() {
                self.updateArtistNameConfiguration(pendingNames)
            }
            if let pendingFolders = self.takePreparingAlbumArtistFolders() {
                self.updateAlbumArtistFolders(pendingFolders)
            }
            if needsSonglessSnapshotRewrite {
                self.portableSnapshotNeedsInitialWrite = true
                self.markPortableSnapshotDirty()
                self.persistNow()
            }
            await self.finishCatalogLaunch(cleaningUpPlaylists: true)
        }
    }

    func decodeSmallStateSnapshot(from data: Data) throws -> Snapshot {
        if Self.snapshotKeepsSongsSeparately(data) {
            return try decoder.decode(Snapshot.self, from: data)
        }
        if let reader = try? TopLevelJSONArrayReader(data: data, key: "songs") {
            return try decoder.decode(Snapshot.self, from: reader.objectWithEmptyArray())
        }
        var decoded = try decoder.decode(Snapshot.self, from: data)
        decoded.removeAllSongsKeepingSmallState()
        return decoded
    }

    private func applySmallStateOnMain(_ snapshot: Snapshot, persistenceBase: SnapshotPersistenceBase? = nil) {
        var temp = makeEmptyStartupStorageForSmallState()
        temp.persistenceBase = persistenceBase
        temp.applySnapshotSmallState(snapshot)
        copySmallStateFromStorage(temp)
    }

    private func loadPlaylistDurabilityLedgerOnMain() {
        var temp = makeEmptyStartupStorageForSmallState()
        temp.loadPlaylistDurabilityLedger()
        allPlaylists = temp.allPlaylists
        mirrorPlaylistSuppressions = temp.mirrorPlaylistSuppressions
        artworkOverridesByOwner = temp.artworkOverridesByOwner
        if temp.shouldPersistPlaylistDurabilityLedger {
            _ = persistPlaylistDurabilityLedger()
        }
    }

    // MARK: - Family 3 helper: unbounded sibling lookup fallback on delete

    func siblingReplacementsFromFlushedCatalog(
        for removed: [Song],
        excluding removedIDs: Set<String>,
        lookup: LibraryCatalogSongLookup
    ) -> [String: String]? {
        guard hasAuthoritativeCatalog, let host = catalogHost else { return nil }
        host.flushAuthoritativeWritesSync()
        let coarseKeys = Set(removed.map { Self.coarseTitleKey($0.title) }.filter { !$0.isEmpty })
        guard !coarseKeys.isEmpty else { return [:] }
        let disabled = preparingDisabledSourceIDs ?? disabledSourceIDs
        let subjects = removed.map { PlaylistEntryMatcher.subject(of: $0) }
        do {
            guard let candidatesWithRowid = try lookup.catalog.readingOneVersion({ version in
                try version.siblingCandidates(
                    for: subjects,
                    coarseTitleKey: Self.coarseTitleKey,
                    excludingIDs: removedIDs,
                    limit: .max
                )
            }).value else { return nil }
            let candidates = candidatesWithRowid.map(\.song).filter {
                !removedIDs.contains($0.id) && !disabled.contains($0.sourceID) && admittedOutsideTheModel($0) != nil
            }
            guard !candidates.isEmpty else { return [:] }
            let matcher = PlaylistEntryMatcher(songs: candidates)
            var result: [String: String] = [:]
            for song in removed {
                if let best = matcher.match(PlaylistEntryMatcher.subject(of: song)).best {
                    result[song.id] = best.id
                }
            }
            return result
        } catch {
            noteCatalogByIDReadFailure(error)
            return nil
        }
    }

    // MARK: - Family 4: remapSongIDs via catalog

    func remapSongIDsWithoutTheModel(_ replacements: [String: String]) -> Bool {
        guard let lookup = smallStateWritesWithoutTheModel,
              let host = catalogHost else { return false }
        let filtered = replacements.filter { $0.key != $0.value }
        guard !filtered.isEmpty else { return true }

        host.flushAuthoritativeWritesSync()
        guard host.pendingWrites.pendingCount == 0, host.pendingWrites.answersLikeMemory else { return false }

        let allTouchedIDs = Array(Set(filtered.keys).union(filtered.values))
        var existingRowids: [String: Int32] = [:]
        do {
            let chunkSize = LibraryScale.maxMaterializedRows / 2
            var start = 0
            while start < allTouchedIDs.count {
                let chunk = Array(allTouchedIDs[start..<min(allTouchedIDs.count, start + chunkSize)])
                for (id, rowid) in zip(chunk, try lookup.catalog.rowids(forIDs: chunk)) {
                    if let rowid { existingRowids[id] = rowid }
                }
                start += chunk.count
            }
        } catch {
            noteCatalogByIDReadFailure(error)
            return false
        }

        let sortedTouchedIDs = existingRowids.keys.sorted {
            (existingRowids[$0] ?? .max) < (existingRowids[$1] ?? .max)
        }
        var seenFinalIDs = Set<String>()
        var cleanRenames: [String: String] = [:]
        var collidedOldIDs = Set<String>()
        var collidedWinnerUpserts: [Song] = []
        for id in sortedTouchedIDs {
            let targetID = filtered[id] ?? id
            if seenFinalIDs.insert(targetID).inserted {
                guard targetID != id else { continue }
                if existingRowids[targetID] != nil {
                    guard var winner = try? lookup.song(id: id) else { return false }
                    winner.id = targetID
                    collidedWinnerUpserts.append(winner)
                    collidedOldIDs.insert(id)
                } else {
                    cleanRenames[id] = targetID
                }
            } else {
                collidedOldIDs.insert(id)
            }
        }

        var remappedReviews: [String: LibraryReview] = [:]
        for review in libraryReviewsBySubject.values {
            let subject = review.subject.kind == .song
                ? LibraryReviewSubject.song(replacements[review.subject.entityID] ?? review.subject.entityID)
                : review.subject
            let remapped = LibraryReview(
                subject: subject, rating: review.rating, comment: review.comment,
                updatedAt: review.updatedAt, deletedAt: review.deletedAt,
                ratingModifiedAt: review.ratingModifiedAt, commentModifiedAt: review.commentModifiedAt,
                serverRatingTarget: review.serverRatingTarget, ratingFromServer: review.ratingFromServer
            )
            remappedReviews[subject.storageKey] = remappedReviews[subject.storageKey].map {
                LibraryReviewReconciliationPolicy.winner(local: $0, remote: remapped)
            } ?? remapped
        }
        let movedReviewKeys = remappedReviews.keys.filter { libraryReviewsBySubject[$0] == nil }
        libraryReviewsBySubject = remappedReviews
        libraryReviewRevision &+= 1
        notifyLibraryReviewsChanged(movedReviewKeys)
        userMetadataEditRemapHandler?(replacements)

        for playlistID in playlistSongIDs.keys {
            var included = Set<String>()
            playlistSongIDs[playlistID] = playlistSongIDs[playlistID]?.compactMap { old in
                let id = replacements[old] ?? old
                return included.insert(id).inserted ? id : nil
            }
        }
        var recent = Set<String>()
        recentPlaybackSongIDs = recentPlaybackSongIDs.compactMap { old in
            let id = replacements[old] ?? old
            return recent.insert(id).inserted ? id : nil
        }

        if !cleanRenames.isEmpty || !collidedOldIDs.isEmpty || !collidedWinnerUpserts.isEmpty {
            persistSongChanges(
                upserts: collidedWinnerUpserts,
                deletingIDs: collidedOldIDs,
                renaming: cleanRenames,
                withoutTheModel: true
            )
        }
        invalidateSearchCaches()
        _ = persistPlaylistDurabilityLedger()
        persistNow()
        playlistCollectionRevision &+= 1
        return true
    }

    // MARK: - Family 7: Automatic artist artwork catalog via catalog

    func applyAutomaticArtistArtworkCatalogWithoutTheModel(
        _ incoming: SourceArtistArtworkCatalog,
        isCompleteListing: Bool
    ) -> Bool {
        guard let lookup = smallStateWritesWithoutTheModel,
              let host = catalogHost else { return false }
        let merged = isCompleteListing ? incoming
            : automaticArtistArtworkCatalogsBySource[incoming.sourceID]?.merging(incoming) ?? incoming
        guard !merged.sourceID.isEmpty,
              automaticArtistArtworkCatalogsBySource[merged.sourceID] != merged else {
            return true
        }
        host.flushAuthoritativeWritesSync()
        var catalogs = automaticArtistArtworkCatalogsBySource
        catalogs[merged.sourceID] = merged
        let configuration = artistNameConfiguration
        var memo = AutomaticArtistArtworkMemo()
        var changedSongs: [Song] = []
        do {
            try lookup.catalog.forEachSongBatchInSource(merged.sourceID, batchSize: 1_000) { batch in
                for var song in batch {
                    guard admittedOutsideTheModel(song) != nil else { continue }
                    let previous = song.artistArtworkFileName
                    Self.applyAutomaticArtistArtwork(
                        to: &song,
                        catalogsBySource: catalogs,
                        artistNameConfiguration: configuration,
                        memo: &memo
                    )
                    if song.artistArtworkFileName != previous {
                        changedSongs.append(song)
                    }
                }
                return true
            }
        } catch {
            noteCatalogByIDReadFailure(error)
            return false
        }
        automaticArtistArtworkCatalogsBySource[merged.sourceID] = merged
        automaticArtistArtworkCatalogRevision &+= 1
        commitAutomaticArtistArtworkChangesWithoutTheModel(changedSongs, maintenance: .immediate)
        return true
    }

    func updateAutomaticArtistArtworkCatalogOffMainWithoutTheModel(
        _ incoming: SourceArtistArtworkCatalog,
        isCompleteListing: Bool,
        applyFence: @MainActor () -> Bool
    ) async -> Bool {
        await whenUsable()
        guard !Task.isCancelled, applyFence() else { return true }
        guard hasAuthoritativeCatalog else { return false }
        let merged = isCompleteListing ? incoming
            : automaticArtistArtworkCatalogsBySource[incoming.sourceID]?.merging(incoming) ?? incoming
        guard !merged.sourceID.isEmpty,
              automaticArtistArtworkCatalogsBySource[merged.sourceID] != merged else { return true }

        while !Task.isCancelled {
            guard let token = await settledServerSyncRead(),
                  let lookup = smallStateWritesWithoutTheModel else { return false }
            let previousCatalogs = automaticArtistArtworkCatalogsBySource
            var catalogs = previousCatalogs
            catalogs[merged.sourceID] = merged
            let configuration = artistNameConfiguration
            let sourceID = merged.sourceID
            let catalog = lookup.catalog
            let exclusions = deviceLocalExcludedSongIdentities
            let prefix = sourceIdentityResolver?(sourceID)

            let computed = await Task.detached(priority: .utility) { () -> [Song]? in
                var memo = AutomaticArtistArtworkMemo()
                var changes: [Song] = []
                do {
                    try catalog.forEachSongBatchInSource(sourceID, batchSize: 1_000) { batch in
                        if Task.isCancelled { return false }
                        for var song in batch {
                            if !exclusions.isEmpty,
                               LibrarySongAdmissionPolicy.verdict(
                                   for: song, prefix: prefix, tombstones: [], deviceExclusions: exclusions
                               ) == .blockedByDeviceExclusion {
                                continue
                            }
                            let previous = song.artistArtworkFileName
                            Self.applyAutomaticArtistArtwork(
                                to: &song,
                                catalogsBySource: catalogs,
                                artistNameConfiguration: configuration,
                                memo: &memo
                            )
                            if song.artistArtworkFileName != previous {
                                changes.append(song)
                            }
                        }
                        return true
                    }
                    return changes
                } catch {
                    return nil
                }
            }.value

            await waitForSourceRemoval()
            guard !Task.isCancelled, applyFence() else { return true }
            guard let changedSongs = computed else { return false }
            guard serverSyncReadToken() == token,
                  previousCatalogs == automaticArtistArtworkCatalogsBySource,
                  configuration == artistNameConfiguration else { continue }

            automaticArtistArtworkCatalogsBySource[merged.sourceID] = merged
            automaticArtistArtworkCatalogRevision &+= 1
            commitAutomaticArtistArtworkChangesWithoutTheModel(changedSongs, maintenance: .deferred)
            return true
        }
        return true
    }

    private func commitAutomaticArtistArtworkChangesWithoutTheModel(
        _ changedSongs: [Song],
        maintenance: LibraryMaintenanceDisposition
    ) {
        let playlistCleanupWasVerified = playlistCleanupIsVerified
        guard !changedSongs.isEmpty else {
            persistSnapshot()
            return
        }
        lastReplacedSong = changedSongs.count == 1 ? changedSongs.first : nil
        lastReplacedSongIDs = Set(changedSongs.map(\.id))
        songReplacementToken = UUID()
        if !deferredDerivedIndexMaintenancePending {
            requestLibraryIndexMaintenance(maintenance, rebuildDerivedCollections: false)
        }
        persistSongChanges(upserts: changedSongs, withoutTheModel: true)
        carryPlaylistCleanupVerification(playlistCleanupWasVerified)
    }

    /// 退出前把已入队、还没落进目录文件的写同步交给磁盘。写入本来排在后台队列里马上就做, 但进程在队列做完之前
    /// 退出(macOS ⌘Q)时没做完的会丢, 而快照已经写着「存好了」。只在退出路径用: 会等队列里这一批做完。
    func commitQueuedCatalogWritesBeforeExit() {
        catalogHost?.flushAuthoritativeWritesSync()
    }

    /// 退后台时异步等已入队的写落盘(不占主线程); 调用方要先向系统要后台时间, 到期就放弃等。
    /// 目录没起来(没有可写的)时没有要等的, 返回 true。
    func commitQueuedCatalogWrites() async -> Bool {
        guard let host = catalogHost else { return true }
        return await host.waitUntilAuthoritativeWritesCommitted()
    }

    // MARK: - Family 8: Source removal via catalog

    /// 与 `removeSongsForSources` 相同, 但「没能删」(目录不可用或写失败, 歌还在目录里)返回 nil 而不是空集:
    /// 空集会被当成「这个源本来就没有歌」, 调用方随后清缓存、删导入文件, 歌却还在库里。
    func removeSongsForSourcesReportingFailure(_ sourceIDs: Set<String>) async -> Set<String>? {
        guard !sourceIDs.isEmpty else { return [] }
        return await removeSongsForSourcesWithoutTheModel(sourceIDs)
    }

    func removeSongsForSourcesWithoutTheModel(_ sourceIDs: Set<String>) async -> Set<String>? {
        await whenUsable()
        guard hasAuthoritativeCatalog, let host = catalogHost else { return nil }
        await waitForSourceRemoval()
        guard hasAuthoritativeCatalog else { return nil }
        flushPendingAssetReferencePatches()
        _ = await host.waitUntilAuthoritativeWritesCommitted()

        sourceRemovalInProgress = true
        defer { finishSourceRemoval() }

        let manualPlaylistIDs = Set(allPlaylists.filter {
            !$0.isDeleted && $0.allowsManualSongMembership
        }.map(\.id))
        let playlistReferencedIDs = Set(manualPlaylistIDs.flatMap { playlistSongIDs[$0] ?? [] })
        let reviewedIDs = Set(libraryReviewsBySubject.values.compactMap {
            $0.subject.kind == .song && !$0.isDeleted ? $0.subject.entityID : nil
        })
        let referencedIDs = playlistReferencedIDs.union(reviewedIDs)

        if let delay = sourceSongRemovalPreparationDelayForTesting {
            try? await Task.sleep(for: delay)
        }

        let removal: LibraryCatalogSourceRemovalResult
        do {
            removal = try await host.removeSongsInSources(sourceIDs, referencingIDs: referencedIDs)
        } catch {
            noteCatalogByIDReadFailure(error)
            return nil
        }

        let removedArtworkCatalog = sourceIDs.reduce(into: false) { flag, sourceID in
            if automaticArtistArtworkCatalogsBySource.removeValue(forKey: sourceID) != nil { flag = true }
        }
        if removedArtworkCatalog { automaticArtistArtworkCatalogRevision &+= 1 }
        disabledSourceIDs.subtract(sourceIDs)
        for sourceID in sourceIDs { songCountBySourceID.removeValue(forKey: sourceID) }
        invalidateSourceCountLedger()
        if !disabledSourceIDs.isEmpty {
            host.mirror.updateDisabledSourceIDs(disabledSourceIDs)
        }
        let removedRetainedIDs = Set(deviceLocalExcludedSongsByID.values
            .filter { sourceIDs.contains($0.sourceID) }.map(\.id))
        discardRetainedSongs { sourceIDs.contains($0.sourceID) }

        guard !removal.removedSongIDs.isEmpty else {
            if !removedRetainedIDs.isEmpty { dropRemovedSongsFromPlaylistsAndHistory(removedRetainedIDs) }
            if removedArtworkCatalog || !removedRetainedIDs.isEmpty { persistSnapshot() }
            return []
        }

        let playlistReferencedSongs = removal.referencedSongs.filter { playlistReferencedIDs.contains($0.id) }
        var replacements: [String: String] = [:]
        if !playlistReferencedSongs.isEmpty, let catalog = host.mirror.caughtUpCatalog {
            let disabled = disabledSourceIDs
            let subjects = playlistReferencedSongs.map { PlaylistEntryMatcher.subject(of: $0) }
            if let found = try? catalog.readingOneVersion({ version in
                try version.siblingCandidates(
                    for: subjects, coarseTitleKey: Self.coarseTitleKey,
                    excludingIDs: removal.removedSongIDs, limit: .max
                )
            }).value {
                let candidates = found.map(\.song).filter {
                    !removal.removedSongIDs.contains($0.id) && !disabled.contains($0.sourceID)
                        && admittedOutsideTheModel($0) != nil
                }
                if !candidates.isEmpty {
                    let matcher = PlaylistEntryMatcher(songs: candidates)
                    for song in playlistReferencedSongs {
                        if let best = matcher.match(PlaylistEntryMatcher.subject(of: song)).best {
                            replacements[song.id] = best.id
                        }
                    }
                }
            }
        }

        for song in removal.referencedSongs {
            noteDirtyAlbumInferenceTitle(song.albumTitle)
        }
        songMutationGeneration &+= 1
        musicSongsRevision &+= 1
        visibleCacheGeneration &+= 1
        visibleLookupGeneration &+= 1
        visibleSongIndexGeneration &+= 1
        visibleSongCollectionRevision &+= 1
        visibleAlbumsRevision &+= 1
        albumArtistCreditsRevision &+= 1
        releaseCategoryRevision &+= 1
        releaseCategoryMembershipRevision &+= 1
        albumArtworkLookupRevision &+= 1
        smartPlaylistCatalogMatchRevision &+= 1
        resetDisabledSourceCaches()
        catalogCollectionLookups = CatalogCollectionLookups()
        for sourceID in sourceIDs {
            sourceSongListStates[sourceID]?.publish(replacedIDs: nil, invalidatesSort: true)
        }
        enqueueSearchIndexDeletionsOnly(removal.removedSongIDs)
        invalidateSearchCaches()
        reassignPlaylistMembers(
            ofRemoved: removal.referencedSongs, leavingPlaceholders: true, preparedReplacements: replacements
        )
        recordCarriedMarks(of: removal.referencedSongs, origin: .removedSource)
        dropRemovedSongsFromPlaylistsAndHistory(removal.removedSongIDs)
        cleanPlaylistEntries()
        cleanPlaybackHistoryEntries()
        catalogDidChangeWhileTheModelIsOut()
        requestLibraryIndexMaintenance(.immediate, rebuildDerivedCollections: false)
        persistSnapshot(after: 2)
        NotificationCenter.default.post(
            name: .primuseSongsRemoved,
            object: self,
            userInfo: [
                "songs": removal.referencedSongs,
                "songIDs": removal.removedSongIDs,
                "sourceIDs": Array(sourceIDs),
            ]
        )
        return removal.removedSongIDs
    }

    // MARK: - Family 9: Artist name configuration & album artist folders via catalog

    /// 返回 false:目录还没接上或此刻读不了,什么都没改;调用方留着这一份,目录可读时再做(`catalogBecameReadable`)。
    func updateArtistNameConfigurationWithoutTheModel(_ rawValue: ArtistNameConfiguration) -> Bool {
        guard !isPreparing, catalogAttached, hasAuthoritativeCatalog, let host = catalogHost else { return false }
        let value = rawValue.normalized()
        let previous = artistNameConfiguration
        guard previous != value else { return true }
        let artistParsingRulesChanged = previous.separators != value.separators
            || previous.protectedNames != value.protectedNames
        var parsingCatalog: LibraryCatalog?
        if artistParsingRulesChanged {
            // 拆分规则变了要逐首重写派生 id:冲洗之后目录读不了就先不改设置,免得只换了设置、歌没重写。
            host.flushAuthoritativeWritesSync()
            guard let catalog = host.mirror.caughtUpCatalog else { return false }
            parsingCatalog = catalog
        }
        artistNameConfiguration = value
        invalidateArtistDisplayNameCache()

        if let catalog = parsingCatalog {
            if let counts = try? catalog.songCountsBySource(.everything) {
                let derivedIDMemo = DerivedIDMemo()
                var artworkMemo = AutomaticArtistArtworkMemo()
                let catalogs = automaticArtistArtworkCatalogsBySource
                for sourceID in counts.keys.sorted() {
                    var batchChanges: [Song] = []
                    try? catalog.forEachSongBatchInSource(sourceID, batchSize: 1_000) { batch in
                        for var song in batch {
                            let prevArtistID = song.artistID
                            let prevAlbumID = song.albumID
                            let prevArtwork = song.artistArtworkFileName
                            Self.fillDerivedIDs(&song, configuration: value, memo: derivedIDMemo)
                            Self.applyAutomaticArtistArtwork(
                                to: &song, catalogsBySource: catalogs,
                                artistNameConfiguration: value, memo: &artworkMemo
                            )
                            if song.artistID != prevArtistID
                                || song.albumID != prevAlbumID
                                || song.artistArtworkFileName != prevArtwork {
                                batchChanges.append(song)
                            }
                        }
                        return true
                    }
                    if !batchChanges.isEmpty {
                        persistSongChanges(upserts: batchChanges, withoutTheModel: true)
                    }
                }
            }
        }
        host.mirror.updateInputs(catalogInputs())
        host.flushAuthoritativeWritesSync()
        catalogCollectionLookups = CatalogCollectionLookups()
        visibleAlbumsRevision &+= 1
        albumArtistCreditsRevision &+= 1
        markPortableSnapshotDirty()
        persistSnapshot()
        invalidateSearchCaches()
        requestLibraryIndexMaintenance(.immediate, rebuildDerivedCollections: false)
        return true
    }

    func updateAlbumArtistFoldersWithoutTheModel(_ value: AlbumArtistFolderIndex) -> Bool {
        guard !isPreparing, catalogAttached else { return false }
        guard albumArtistFolders != value || startupFolderValidationSignature != nil else { return true }
        albumArtistFolders = value
        catalogAlbumArtistFoldersReceived = true
        startupFolderValidationSignature = nil
        startupFolderValidationGeneration &+= 1
        startupFolderValidationTask?.cancel()
        startupFolderValidationTask = nil
        catalogHost?.mirror.updateFolderParents(value)
        catalogCollectionLookups = CatalogCollectionLookups()
        return true
    }

    // MARK: - Catalog classification & counts synchronization

    nonisolated static func songIDSetDigest(_ ids: Set<String>) -> UInt64 {
        var xorAcc: UInt64 = 0
        for id in ids {
            var h: UInt64 = 0xcbf2_9ce4_8422_2325
            for byte in id.utf8 {
                h ^= UInt64(byte)
                h &*= 0x0000_0100_0000_01b3
            }
            xorAcc ^= h
        }
        return xorAcc &+ (UInt64(ids.count) &<< 32)
    }

    func applyLaunchCountsFromTheCatalog() {
        guard let catalog = catalogHost?.mirror.readableCatalog else { return }
        let isSmall = ((try? catalog.songCount(.everything)) ?? .max) <= LibraryScale.maxMaterializedRows
        if let spokenWord = try? catalog.songCount(LibrarySongScope(kinds: [.spokenWord])) {
            if !hasCountedCatalogSpokenWord { hasCountedCatalogSpokenWord = true }
            if hasSpokenWordContent != (spokenWord > 0) { hasSpokenWordContent = spokenWord > 0 }
            if spokenWordSongCount != spokenWord { spokenWordSongCount = spokenWord }
        }
        if isSmall {
            if let spokenAll = try? catalog.songIDSet(LibrarySongScope(kinds: [.spokenWord, .podcast])) {
                if spokenWordSongIDs != spokenAll { spokenWordSongIDs = spokenAll }
            }
            if let spokenOnly = try? catalog.songIDSet(LibrarySongScope(kinds: [.spokenWord])) {
                lastCatalogSpokenDigest = Self.songIDSetDigest(spokenOnly)
            }
            if let podcastOnly = try? catalog.songIDSet(LibrarySongScope(kinds: [.podcast])) {
                lastCatalogPodcastDigest = Self.songIDSetDigest(podcastOnly)
            }
            if let ambientIDs = try? catalog.songIDSet(LibrarySongScope(kinds: [.ambient])) {
                if ambientSongIDs != ambientIDs { ambientSongIDs = ambientIDs }
            }
            if let totals = try? catalog.spokenWordTotals() {
                if cachedSpokenWordBookCount != totals.books { cachedSpokenWordBookCount = totals.books }
                if cachedSpokenWordChapterCount != totals.chapters { cachedSpokenWordChapterCount = totals.chapters }
            }
        }
        if let shows = try? catalog.podcastShowCount(), cachedLocalPodcastShowCount != shows {
            cachedLocalPodcastShowCount = shows
        }
        if let ambient = try? catalog.songCount(LibrarySongScope(kinds: [.ambient])),
           hasAmbientContent != (ambient > 0) {
            hasAmbientContent = ambient > 0
        }
        // MV 计数先走部分索引(按 id 读专用的连接,一页);索引还没建好时只有小库当场数,大库不在主线程上整表读一遍(真机
        // 启动时 3.5 s):紧接着排上的目录跟随刷新(`refreshClassificationAndCountsFromTheCatalog`,在主线程外)会算这一项,
        // 算出来之前 MV 入口照旧不显示。
        var musicVideos = try? catalog.musicVideoSongCountIfIndexed()
        if musicVideos == nil, isSmall { musicVideos = try? catalog.musicVideoSongCount() }
        if let musicVideos {
            lastCatalogMusicVideoCount = musicVideos
            if hasMusicVideoContent != (musicVideos > 0) { hasMusicVideoContent = musicVideos > 0 }
        }
        if let lookup = lookupOutsideTheModel, let counts = try? lookup.songCountsBySource() {
            songCountBySourceID = counts
        }
    }

    func reclassifyInTheCatalogWithoutTheModel() {
        guard catalogAttached, let catalogHost else { return }
        let snapshot = SpokenWordStore.shared.classificationSnapshot
        guard snapshot != visibleContentClassification else { return }
        let previousCollectionOnly = visibleContentClassification.collectionOnlySongIDs
        visibleContentClassification = snapshot
        likedPodcastIDsOutsideTheModelMemo = nil
        if snapshot.collectionOnlySongIDs != previousCollectionOnly {
            visibleCacheGeneration &+= 1
            visibleLookupGeneration &+= 1
            visibleSongIndexGeneration &+= 1
            visibleSongCollectionRevision &+= 1
        }
        musicSongsRevision &+= 1
        spokenWordClassificationRevision &+= 1
        catalogFollowRefreshedAt = nil
        catalogHost.mirror.updateInputs(catalogInputs())
        if let count = try? catalogHost.mirror.caughtUpCatalog?.songCount(.everything),
           count <= LibraryScale.maxMaterializedRows {
            catalogHost.flushAuthoritativeWritesSync()
            catalogCollectionLookups = CatalogCollectionLookups()
            catalogDidChangeWhileTheModelIsOut()
            PlayHistoryStore.shared.refreshClassification(library: self)
        } else {
            catalogDidChangeWhileTheModelIsOut()
        }
    }

    func catalogDidChangeWhileTheModelIsOut(_ change: LibraryCatalogChange? = nil) {
        releasedChapterTitles.removeAll(keepingCapacity: true)
        catalogCollectionLookups = CatalogCollectionLookups()
        // 大库(账本里的总数过了物化上限)每个目录事件都在主线程上整表读两遍,扫描时两条读连接又常被占着:
        // 请求一次主线程外的重数,也不再为判断库的大小读 `count(*)`;小库照旧同步读。
        let isLarge = sourceCountLedgerIsLarge
        if isLarge { requestSourceCountRecount() } else { refreshSourceIDsWithPlayableSongs() }
        if !isLarge, let catalog = catalogHost?.mirror.caughtUpCatalog,
           catalogHost?.pendingWrites.pendingCount == 0,
           let total = try? catalog.songCount(.everything),
           total <= LibraryScale.maxMaterializedRows {
            applySmallCatalogClassificationAndCountsSync(
                catalog: catalog,
                structuralChange: change?.changesMembership ?? true
            )
            catalogFollowDirty = false
            catalogFollowRefreshedAt = ContinuousClock.now
            return
        }
        catalogFollowDirty = true
        guard catalogFollowTask == nil else { return }
        catalogFollowTask = Task { @MainActor [weak self] in
            defer { self?.catalogFollowTask = nil }
            while let self, self.catalogFollowDirty {
                if let last = self.catalogFollowRefreshedAt {
                    let next = last + .seconds(2)
                    let now = ContinuousClock.now
                    if now < next { try? await Task.sleep(for: next - now) }
                }
                guard !Task.isCancelled else { return }
                self.catalogFollowDirty = false
                self.catalogFollowRefreshedAt = ContinuousClock.now
                await self.refreshClassificationAndCountsFromTheCatalog()
            }
        }
    }

    func applySmallCatalogClassificationAndCountsSync(catalog: LibraryCatalog, structuralChange: Bool) {
        guard let spokenAll = try? catalog.songIDSet(LibrarySongScope(kinds: [.spokenWord, .podcast])),
              let spokenOnly = try? catalog.songIDSet(LibrarySongScope(kinds: [.spokenWord])),
              let podcastOnly = try? catalog.songIDSet(LibrarySongScope(kinds: [.podcast])),
              let ambient = try? catalog.songIDSet(LibrarySongScope(kinds: [.ambient])),
              let totals = try? catalog.spokenWordTotals(),
              let shows = try? catalog.podcastShowCount(),
              let musicVideos = try? catalog.musicVideoSongCount() else { return }
        let spokenDigest = Self.songIDSetDigest(spokenOnly)
        let podcastDigest = Self.songIDSetDigest(podcastOnly)
        let spokenCount = spokenOnly.count
        let classificationSetsChanged = spokenWordSongIDs != spokenAll || ambientSongIDs != ambient

        if !hasCountedCatalogSpokenWord { hasCountedCatalogSpokenWord = true }
        if spokenWordSongIDs != spokenAll { spokenWordSongIDs = spokenAll }
        if lastCatalogSpokenDigest != spokenDigest
            || spokenWordSongCount != spokenCount
            || cachedSpokenWordBookCount != totals.books
            || cachedSpokenWordChapterCount != totals.chapters
            || hasSpokenWordContent != (spokenCount > 0) {
            lastCatalogSpokenDigest = spokenDigest
            if hasSpokenWordContent != (spokenCount > 0) { hasSpokenWordContent = spokenCount > 0 }
            if spokenWordSongCount != spokenCount { spokenWordSongCount = spokenCount }
            if cachedSpokenWordBookCount != totals.books { cachedSpokenWordBookCount = totals.books }
            if cachedSpokenWordChapterCount != totals.chapters { cachedSpokenWordChapterCount = totals.chapters }
            spokenWordContentRevision &+= 1
        }
        if lastCatalogPodcastDigest != podcastDigest || cachedLocalPodcastShowCount != shows {
            lastCatalogPodcastDigest = podcastDigest
            if cachedLocalPodcastShowCount != shows { cachedLocalPodcastShowCount = shows }
            localPodcastContentRevision &+= 1
        }
        if ambientSongIDs != ambient || hasAmbientContent != !ambient.isEmpty {
            if ambientSongIDs != ambient { ambientSongIDs = ambient }
            if hasAmbientContent != !ambient.isEmpty { hasAmbientContent = !ambient.isEmpty }
            ambientContentRevision &+= 1
        }
        if lastCatalogMusicVideoCount != musicVideos || hasMusicVideoContent != (musicVideos > 0) {
            lastCatalogMusicVideoCount = musicVideos
            if hasMusicVideoContent != (musicVideos > 0) { hasMusicVideoContent = musicVideos > 0 }
            musicVideoContentRevision &+= 1
        }
        refreshSourceCounts(publishing: .lookupOutsideTheModel)
        if structuralChange || classificationSetsChanged {
            PlayHistoryStore.shared.refreshClassification(library: self)
        }
    }

    func refreshClassificationAndCountsFromTheCatalog() async {
        guard let catalogHost, catalogHost.revisions.isReadable else { return }
        struct FollowedState: Sendable {
            // crash-pattern: allow song-id-collection-property 后台目录分类刷新临时集合
            var spokenAll: Set<String>
            // crash-pattern: allow song-id-collection-property 后台目录环境音刷新临时集合
            var ambient: Set<String>
            var spokenDigest: UInt64
            var podcastDigest: UInt64
            var spokenCount: Int
            var ambientCount: Int
            var musicVideoCount: Int
            var books: Int
            var chapters: Int
            var podcastShows: Int
        }
        let state: FollowedState
        do {
            state = try await catalogHost.reader.read { catalog in
                let spokenOnly = try catalog.songIDSet(LibrarySongScope(kinds: [.spokenWord]))
                let podcastOnly = try catalog.songIDSet(LibrarySongScope(kinds: [.podcast]))
                let ambient = try catalog.songIDSet(LibrarySongScope(kinds: [.ambient]))
                let totals = try catalog.spokenWordTotals()
                return FollowedState(
                    spokenAll: spokenOnly.union(podcastOnly),
                    ambient: ambient,
                    spokenDigest: Self.songIDSetDigest(spokenOnly),
                    podcastDigest: Self.songIDSetDigest(podcastOnly),
                    spokenCount: spokenOnly.count,
                    ambientCount: ambient.count,
                    musicVideoCount: try catalog.musicVideoSongCount(),
                    books: totals.books,
                    chapters: totals.chapters,
                    podcastShows: try catalog.podcastShowCount()
                )
            }
        } catch {
            plog("🧠 catalog follow: classification and counts could not be read from the catalog (\(error))")
            return
        }
        let classificationSetsChanged = spokenWordSongIDs != state.spokenAll || ambientSongIDs != state.ambient
        if !hasCountedCatalogSpokenWord { hasCountedCatalogSpokenWord = true }
        if spokenWordSongIDs != state.spokenAll { spokenWordSongIDs = state.spokenAll }
        if lastCatalogSpokenDigest != state.spokenDigest
            || spokenWordSongCount != state.spokenCount
            || cachedSpokenWordBookCount != state.books
            || cachedSpokenWordChapterCount != state.chapters
            || hasSpokenWordContent != (state.spokenCount > 0) {
            lastCatalogSpokenDigest = state.spokenDigest
            if hasSpokenWordContent != (state.spokenCount > 0) { hasSpokenWordContent = state.spokenCount > 0 }
            if spokenWordSongCount != state.spokenCount { spokenWordSongCount = state.spokenCount }
            if cachedSpokenWordBookCount != state.books { cachedSpokenWordBookCount = state.books }
            if cachedSpokenWordChapterCount != state.chapters { cachedSpokenWordChapterCount = state.chapters }
            spokenWordContentRevision &+= 1
        }
        if lastCatalogPodcastDigest != state.podcastDigest || cachedLocalPodcastShowCount != state.podcastShows {
            lastCatalogPodcastDigest = state.podcastDigest
            if cachedLocalPodcastShowCount != state.podcastShows { cachedLocalPodcastShowCount = state.podcastShows }
            localPodcastContentRevision &+= 1
        }
        if ambientSongIDs != state.ambient || hasAmbientContent != (state.ambientCount > 0) {
            if ambientSongIDs != state.ambient { ambientSongIDs = state.ambient }
            if hasAmbientContent != (state.ambientCount > 0) { hasAmbientContent = state.ambientCount > 0 }
            ambientContentRevision &+= 1
        }
        if lastCatalogMusicVideoCount != state.musicVideoCount || hasMusicVideoContent != (state.musicVideoCount > 0) {
            lastCatalogMusicVideoCount = state.musicVideoCount
            if hasMusicVideoContent != (state.musicVideoCount > 0) { hasMusicVideoContent = state.musicVideoCount > 0 }
            musicVideoContentRevision &+= 1
        }
        refreshPlayableSourcesFollowingTheCatalog()
        if classificationSetsChanged {
            PlayHistoryStore.shared.refreshClassification(library: self)
        }
    }
}
