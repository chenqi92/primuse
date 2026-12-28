import Foundation
import PrimuseKit

extension ScanService {
    func statefulRefreshInfo(
        connector: any MusicSourceConnector,
        state: SourceSyncState?,
        checkpoint: ScanCheckpoint?,
        directories: [String]
    ) -> (supportsStatefulRefresh: Bool, requiresMandatoryCursor: Bool, hasUsableCursors: Bool) {
        let supports = connector is any IncrementalMusicSourceConnector
            || connector is any ResumableSnapshotMusicSourceConnector
        let mandatory = (connector as? any IncrementalMusicSourceConnector)?.requiresMandatoryChangeCursor
            ?? (connector is any ResumableSnapshotMusicSourceConnector)
        let usable: Bool
        if let state {
            if let incremental = connector as? any IncrementalMusicSourceConnector {
                usable = incremental.hasUsableChangeCursors(state.cursors, roots: directories)
            } else {
                usable = connector is any ResumableSnapshotMusicSourceConnector
                    && (!state.index.isEmpty || checkpoint?.baiduSnapshotState != nil)
            }
        } else {
            usable = false
        }
        return (supports, mandatory, usable)
    }

    func reconcileFolderRescanSubtree(
        roots: Set<String>,
        directories: [String],
        source: MusicSource,
        generation: Int,
        state: SourceSyncState,
        scanner: ConnectorScanner,
        existingCatalog: ScanExistingSongsFromCatalog,
        sourceStore: SourcesStore,
        nextScanEpoch: Int64
    ) async throws -> (upserts: [Song], removedIDs: Set<String>, index: SourceSyncIndex, listed: Set<String>, changedCount: Int) {
        var upsertsByID: [String: Song] = [:]
        var removedIDs: Set<String> = []
        var index = state.index
        var listed: Set<String> = []
        var frontier = roots
        var changedCount = 0
        var connected = false

        while !frontier.isEmpty {
            try Task.checkCancellation()
            try checkSourceStillEnabled(source.id, sourceStore: sourceStore)
            guard isCurrentScan(source.id, generation: generation) else {
                throw CancellationError()
            }
            let result = try await scanner.reconcileChangedDirectories(
                frontier,
                deletedStableKeys: [],
                existingCatalog: existingCatalog,
                previouslyRemovedSongIDs: removedIDs,
                existingIndex: index,
                scanEpoch: nextScanEpoch,
                allowedArtworkParents: listed,
                skipConnect: connected
            )
            connected = true
            removedIDs = result.removedSongIDs
            for id in removedIDs { upsertsByID[id] = nil }
            for song in result.upserts { upsertsByID[song.id] = song }
            index = result.index
            changedCount += result.changedCount
            listed.formUnion(frontier)
            let justListed = frontier
            frontier = Set(index.directoryItems.compactMap { directory in
                guard let parent = directory.parentPath,
                      justListed.contains(SourceSyncSubtreePolicy.scanDirectory(parent, sourceType: source.type)) else { return nil }
                let child = SourceSyncSubtreePolicy.scanDirectory(directory.path, sourceType: source.type)
                return listed.contains(child) ? nil : child
            })
        }
        try await scanner.reconcileFolderMoves(
            upserts: &upsertsByID, index: &index, existing: existingCatalog, removedIDs: removedIDs,
            sourceType: source.type, selectedRoots: directories, epoch: nextScanEpoch
        )
        return (Array(upsertsByID.values), removedIDs, index, listed, changedCount)
    }

    /// Returns true when the upcoming scan will enter a stateful cursor refresh
    /// (or explicit `.quick` sync) so `SourceManager.diagnose` can verify auth/TLS
    /// via `connect()` without wasting up to 3 discarded root `listFiles` calls.
    func canSkipPreflightRootListing(
        source: MusicSource,
        directories: [String],
        mode: SourceSyncMode,
        checkpoint: ScanCheckpoint?,
        sourceManager: SourceManager
    ) -> Bool {
        if mode == .quick || checkpoint?.isQuickOnly == true {
            return true
        }
        guard mode == .automatic,
              checkpoint?.permitsStatefulRefresh != false else {
            return false
        }
        let scopeFingerprint = Self.scopeFingerprint(for: source, directories: directories)
        guard let state = syncStates[source.id],
              state.isUsable(sourceID: source.id, scopeFingerprint: scopeFingerprint),
              !SourceSyncFolderTopologyPolicy.requiresRebuild(sourceType: source.type, state: state) else {
            return false
        }
        let connector = connectorProvider?(source) ?? sourceManager.connector(for: source)
        if connector is any ResumableSnapshotMusicSourceConnector {
            return !state.index.isEmpty || checkpoint?.baiduSnapshotState != nil
        }
        if let incremental = connector as? any IncrementalMusicSourceConnector {
            return incremental.hasUsableChangeCursors(state.cursors, roots: directories)
        }
        return false
    }

    /// Reconciles `changedParentPaths` and then walks any newly-created or
    /// moved-in `changedSubtreeRoots` layer-by-layer (bounded to
    /// `CloudIncrementalChangeLimits.maximumSubtreeDirectories`). Returns `nil`
    /// when the subtree walk exceeds the safety cap so `performQuickSync` cleanly
    /// falls back to a full scan.
    func reconcileQuickSyncChanges(
        _ changes: IncrementalSourceChanges,
        source: MusicSource,
        generation: Int,
        state: SourceSyncState,
        scanner: ConnectorScanner,
        existingCatalog: ScanExistingSongsFromCatalog,
        sourceStore: SourcesStore,
        nextScanEpoch: Int64,
        retainedMissingKeys: Set<String>
    ) async throws -> ConnectorScanner.IncrementalResult? {
        var index = changes.reconciledIndex ?? state.index
        var upsertsByID: [String: Song] = [:]
        var removedIDs: Set<String> = []
        var changedCount = 0
        var listedDirectories: Set<String> = []

        var connected = false
        let normalizedParents = Set(changes.changedParentPaths.map {
            SourceSyncSubtreePolicy.scanDirectory($0, sourceType: source.type)
        })
        let normalizedSubtreeRoots = Set(changes.changedSubtreeRoots.map {
            SourceSyncSubtreePolicy.scanDirectory($0, sourceType: source.type)
        })
        if !normalizedParents.isEmpty || !changes.deletedStableKeys.isEmpty {
            let initial = try await scanner.reconcileChangedDirectories(
                normalizedParents,
                deletedStableKeys: changes.deletedStableKeys,
                retainedMissingKeys: retainedMissingKeys,
                existingCatalog: existingCatalog,
                existingIndex: index,
                scanEpoch: nextScanEpoch,
                requiresCompleteListings: false
            )
            connected = true
            removedIDs = initial.removedSongIDs
            for song in initial.upserts { upsertsByID[song.id] = song }
            index = initial.index
            changedCount += initial.changedCount
            listedDirectories.formUnion(normalizedParents)
        }

        let alreadyListedSubtreeRoots = normalizedSubtreeRoots.intersection(listedDirectories)
        var frontier = normalizedSubtreeRoots.subtracting(listedDirectories)
        if !alreadyListedSubtreeRoots.isEmpty {
            for directory in index.directoryItems {
                guard let parent = directory.parentPath,
                      alreadyListedSubtreeRoots.contains(
                          SourceSyncSubtreePolicy.scanDirectory(parent, sourceType: source.type)
                      ) else {
                    continue
                }
                let child = SourceSyncSubtreePolicy.scanDirectory(directory.path, sourceType: source.type)
                if !listedDirectories.contains(child) {
                    frontier.insert(child)
                }
            }
        }
        while !frontier.isEmpty {
            try Task.checkCancellation()
            try checkSourceStillEnabled(source.id, sourceStore: sourceStore)
            guard isCurrentScan(source.id, generation: generation) else {
                throw CancellationError()
            }
            if listedDirectories.count + frontier.count > CloudIncrementalChangeLimits.maximumSubtreeDirectories {
                plog("↻ Quick sync subtree exceeded \(CloudIncrementalChangeLimits.maximumSubtreeDirectories) directories for \(source.name); falling back to full scan")
                return nil
            }
            let step = try await scanner.reconcileChangedDirectories(
                frontier,
                deletedStableKeys: [],
                retainedMissingKeys: retainedMissingKeys,
                existingCatalog: existingCatalog,
                previouslyRemovedSongIDs: removedIDs,
                existingIndex: index,
                scanEpoch: nextScanEpoch,
                requiresCompleteListings: false,
                allowedArtworkParents: listedDirectories,
                skipConnect: connected
            )
            connected = true
            removedIDs = step.removedSongIDs
            for id in removedIDs { upsertsByID[id] = nil }
            for song in step.upserts { upsertsByID[song.id] = song }
            index = step.index
            changedCount += step.changedCount
            listedDirectories.formUnion(frontier)
            let justListed = frontier
            frontier = Set(index.directoryItems.compactMap { directory in
                guard let parent = directory.parentPath,
                      justListed.contains(SourceSyncSubtreePolicy.scanDirectory(parent, sourceType: source.type)) else {
                    return nil
                }
                let child = SourceSyncSubtreePolicy.scanDirectory(directory.path, sourceType: source.type)
                return listedDirectories.contains(child) ? nil : child
            })
        }

        let sortedUpserts = Self.sortedQuickSyncUpserts(
            Array(upsertsByID.values),
            existingPosition: { existingCatalog.start.position(of: $0) }
        )
        return ConnectorScanner.IncrementalResult(
            songs: [],
            upserts: sortedUpserts,
            removedSongIDs: removedIDs,
            index: index,
            changedCount: changedCount
        )
    }

    nonisolated static func sortedQuickSyncUpserts(
        _ songs: [Song],
        existingPosition: (String) -> Int?
    ) -> [Song] {
        songs.sorted {
            switch (existingPosition($0.id), existingPosition($1.id)) {
            case (let a?, let b?): return a < b
            case (_?, nil): return true
            case (nil, _?): return false
            case (nil, nil): break
            }
            if $0.filePath == $1.filePath { return $0.id < $1.id }
            return $0.filePath < $1.filePath
        }
    }
}
