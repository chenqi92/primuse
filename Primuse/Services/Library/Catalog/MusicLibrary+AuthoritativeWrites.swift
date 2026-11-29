import Foundation
import PrimuseKit

// MARK: - Authoritative catalog state, upgrade lifecycle, and unloaded mutations

extension MusicLibrary {
    /// 目录此刻是否已是唯一权威歌曲真相且可读。
    var hasAuthoritativeCatalog: Bool {
        catalogHost?.isAuthoritativeReady == true
    }

    /// 同步门面查询优先使用的权威目录读法(待写覆盖层 → 行缓存 → 目录)。
    /// 首次发布前除非已放行(`mayAnswerOutsideTheModel`),仍返回 nil 以维持准备期契约。
    var authoritativeCatalogLookup: LibraryCatalogSongLookup? {
        guard hasAuthoritativeCatalog, mayAnswerOutsideTheModel || !isPreparing else { return nil }
        return catalogHost?.songLookup()
    }

    /// 衍生集合(专辑、艺人)同步门面查询能否优先走权威目录:
    /// 模型未装载时一律走目录;模型已装载时仅在覆盖层无在途歌曲写入时优先走目录。
    var prefersAuthoritativeCatalogForCollections: Bool {
        guard hasAuthoritativeCatalog, mayAnswerOutsideTheModel || !isPreparing,
              let host = catalogHost else { return false }
        return songModelIsUnloaded || host.pendingWrites.pendingCount == 0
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
            let knownSourceIDs = releasedSongSourceIDs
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

    /// 同步构造(`MusicLibrary(storageDirectory:)`)遇到首次升级迁移时:只装载小状态与歌单账本,
    /// 不把旧库里的整份歌曲读进内存,保持在 `.preparing` 直到后台迁移完成。
    func loadSmallStateForUpgradeMigration() {
        let fm = FileManager.default
        let hasSnapshot = fm.fileExists(atPath: snapshotURL.path)
        let fingerprint = hasSnapshot ? Self.snapshotFingerprint(at: snapshotURL) : nil
        var resolved: Snapshot?
        if hasSnapshot {
            if let data = try? Data(contentsOf: snapshotURL, options: .mappedIfSafe),
               let decoded = try? decodeSmallStateSnapshot(from: data) {
                resolved = decoded
            } else if let backupData = try? Data(contentsOf: backupSnapshotURL, options: .mappedIfSafe),
                      let backup = try? decodeSmallStateSnapshot(from: backupData) {
                resolved = backup
            }
        }
        guard var snapshot = resolved else {
            loadPlaylistDurabilityLedgerOnMain()
            return
        }
        if let updated = try? Self.applyingSnapshotDelta(to: snapshot, at: snapshotURL, fingerprint: fingerprint) {
            snapshot = updated
        }
        Self.restorePortableArtworkAssets(snapshot, assetStore: .shared)
        applySmallStateOnMain(snapshot)
    }

    /// 以不装歌曲模型的方式同步完成权威目录启动(无整库 `[Song]` 分配)。
    func completeSynchronousUnloadedInit(sourceIdentityPrefixes: [String: String]?) {
        loadSmallStateForUpgradeMigration()
        let classification = SpokenWordStore.shared.classificationSnapshot
        visibleContentClassification = classification
        songModelResidencyEnabled = true
        songModelReleased = true
        songModelLoadsOnDemand = true
        releasedSongSourceIDs = Set((sourceIdentityPrefixes ?? [:]).keys)
        startCatalogIfNeeded()
        catalogHost?.revisions.setReadable(true)
        catalogHost?.mirror.updateInputs(catalogInputs())
        if let catalog = catalogHost?.mirror.caughtUpCatalog {
            if let spoken = try? catalog.songIDSet(LibrarySongScope(kinds: [.spokenWord, .podcast])),
               spokenWordSongIDs != spoken {
                spokenWordSongIDs = spoken
            }
            if let ambient = try? catalog.songIDSet(LibrarySongScope(kinds: [.ambient])),
               ambientSongIDs != ambient {
                ambientSongIDs = ambient
            }
        }
        applyLaunchCountsFromTheCatalog()
        catalogDidChangeWhileTheModelIsOut()
        songModelResidencyRevision &+= 1
        songModelLaunch = "unloaded"
        reconcileDeviceLocalExclusionsWithoutTheModel()
        Task { @MainActor [weak self] in
            guard let self, self.songModelReleased else { return }
            _ = await self.cleanPlaylistAndHistoryEntriesWithoutTheModel()
        }
    }

    func catalogUpgradeDidFinish(needsSonglessSnapshotRewrite: Bool) {
        guard let host = catalogHost else { return }
        #if os(tvOS)
        Task { @MainActor [weak self] in
            await self?.reloadFromCatalogAfterUpgradeOnTV(needsSonglessRewrite: needsSonglessSnapshotRewrite)
        }
        #else
        guard isPreparing else {
            if needsSonglessSnapshotRewrite {
                portableSnapshotNeedsInitialWrite = true
                markPortableSnapshotDirty()
                persistNow()
            }
            return
        }
        songModelReleased = true
        songModelLoadsOnDemand = true
        startCatalogIfNeeded()
        host.ownerBecameReady()
        host.revisions.setReadable(true)
        host.mirror.updateInputs(catalogInputs())
        applyLaunchCountsFromTheCatalog()
        catalogDidChangeWhileTheModelIsOut()
        songModelResidencyRevision &+= 1
        songModelLaunch = "unloaded"
        Task { @MainActor [weak self] in
            guard let self else { return }
            if let classification = await Self.launchClassificationSets(host.mirror.caughtUpCatalog),
               self.songModelReleased {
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
            await self.finishUnloadedLaunch(cleaningUpPlaylists: true)
        }
        #endif
    }

    #if os(tvOS)
    private func reloadFromCatalogAfterUpgradeOnTV(needsSonglessRewrite: Bool) async {
        let directory = snapshotURL.deletingLastPathComponent()
        let prepared = await Self.prepareStartup(
            disabledSourceIDs: disabledSourceIDs,
            storageDirectory: directory,
            artistNameConfiguration: artistNameConfiguration,
            spokenWordClassification: SpokenWordStore.shared.classificationSnapshot
        )
        publish(prepared)
        if needsSonglessRewrite {
            markPortableSnapshotDirty()
            persistNow()
        }
    }
    #endif

    private func decodeSmallStateSnapshot(from data: Data) throws -> Snapshot {
        if Self.snapshotKeepsSongsSeparately(data) {
            return try decoder.decode(Snapshot.self, from: data)
        }
        var decoded = try decoder.decode(Snapshot.self, from: data)
        decoded.removeAllSongsKeepingSmallState()
        return decoded
    }

    private func applySmallStateOnMain(_ snapshot: Snapshot) {
        var temp = makeEmptyStartupStorageForSmallState()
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

    // MARK: - Family 4: remapSongIDs without the song model

    func remapSongIDsWithoutTheModel(_ replacements: [String: String]) -> Bool {
        guard !songModelAnswersFromMemory,
              let lookup = smallStateWritesWithoutTheModel,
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

        // 与 `songsByRemappingIDs` 同一套库内先后去重规则:
        // 目标 id 已存在且自己不被改走,或两个旧 id 映到同一个新 id 时,库内位置靠前的保留,靠后的删掉。
        var occupiedTargets = Set(
            filtered.values.filter { target in existingRowids[target] != nil && filtered[target] == nil }
        )
        let sortedOldIDs = filtered.keys
            .filter { existingRowids[$0] != nil }
            .sorted { (existingRowids[$0] ?? .max) < (existingRowids[$1] ?? .max) }

        var cleanRenames: [String: String] = [:]
        var collidedOldIDs = Set<String>()
        for oldID in sortedOldIDs {
            guard let newID = filtered[oldID] else { continue }
            if occupiedTargets.insert(newID).inserted {
                cleanRenames[oldID] = newID
            } else {
                collidedOldIDs.insert(oldID)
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

        if !cleanRenames.isEmpty || !collidedOldIDs.isEmpty {
            persistSongChanges(
                upserts: [],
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

    // MARK: - Family 7: Automatic artist artwork catalog without the song model

    func applyAutomaticArtistArtworkCatalogWithoutTheModel(
        _ incoming: SourceArtistArtworkCatalog,
        isCompleteListing: Bool
    ) -> Bool {
        guard !songModelAnswersFromMemory,
              let lookup = smallStateWritesWithoutTheModel,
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
        guard !songModelAnswersFromMemory, hasAuthoritativeCatalog else { return false }
        let merged = isCompleteListing ? incoming
            : automaticArtistArtworkCatalogsBySource[incoming.sourceID]?.merging(incoming) ?? incoming
        guard !merged.sourceID.isEmpty,
              automaticArtistArtworkCatalogsBySource[merged.sourceID] != merged else { return true }

        while !Task.isCancelled {
            guard !songModelAnswersFromMemory,
                  let token = await settledServerSyncRead(),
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
            guard !songModelAnswersFromMemory,
                  serverSyncReadToken() == token,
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
        carryPlaylistCleanupVerification(playlistCleanupWasVerified)
        lastReplacedSong = changedSongs.count == 1 ? changedSongs.first : nil
        lastReplacedSongIDs = Set(changedSongs.map(\.id))
        songReplacementToken = UUID()
        if !deferredDerivedIndexMaintenancePending {
            requestLibraryIndexMaintenance(maintenance, rebuildDerivedCollections: false)
        }
        persistSongChanges(upserts: changedSongs, withoutTheModel: true)
    }

    // MARK: - Family 8: Source removal without the song model

    func removeSongsForSourcesWithoutTheModel(_ sourceIDs: Set<String>) async -> Set<String>? {
        await whenUsable()
        guard !songModelAnswersFromMemory, hasAuthoritativeCatalog, let host = catalogHost else { return nil }
        await waitForSourceRemoval()
        guard !songModelAnswersFromMemory, hasAuthoritativeCatalog else { return nil }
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
        releasedSongSourceIDs.subtract(sourceIDs)
        for sourceID in sourceIDs { songCountBySourceID.removeValue(forKey: sourceID) }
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

        enqueueSearchIndexDeletionsOnly(removal.removedSongIDs)
        invalidateSearchCaches()
        reassignPlaylistMembers(
            ofRemoved: removal.referencedSongs, leavingPlaceholders: true, preparedReplacements: replacements
        )
        recordCarriedMarks(of: removal.referencedSongs, origin: .removedSource)
        dropRemovedSongsFromPlaylistsAndHistory(removal.removedSongIDs)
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

    // MARK: - Family 9: Artist name configuration & album artist folders without the model

    func updateArtistNameConfigurationWithoutTheModel(_ rawValue: ArtistNameConfiguration) -> Bool {
        guard songModelReleased, songModelLoadTask == nil, catalogAttached,
              let host = catalogHost else { return false }
        let value = rawValue.normalized()
        guard artistNameConfiguration != value else { return true }
        artistNameConfiguration = value
        invalidateArtistDisplayNameCache()
        host.mirror.updateInputs(catalogInputs())

        host.flushAuthoritativeWritesSync()
        if let catalog = host.mirror.caughtUpCatalog,
           let counts = try? catalog.songCountsBySource(.everything) {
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
        markPortableSnapshotDirty()
        persistSnapshot()
        invalidateSearchCaches()
        requestLibraryIndexMaintenance(.immediate, rebuildDerivedCollections: false)
        return true
    }

    func updateAlbumArtistFoldersWithoutTheModel(_ value: AlbumArtistFolderIndex) -> Bool {
        guard songModelReleased, songModelLoadTask == nil, catalogAttached else { return false }
        guard albumArtistFolders != value || startupFolderValidationSignature != nil else { return true }
        albumArtistFolders = value
        catalogAlbumArtistFoldersReceived = true
        startupFolderValidationSignature = nil
        startupFolderValidationGeneration &+= 1
        startupFolderValidationTask?.cancel()
        startupFolderValidationTask = nil
        catalogHost?.mirror.updateFolderParents(value)
        return true
    }
}
