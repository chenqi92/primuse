#if os(tvOS)
import Foundation
import PrimuseKit

extension TVStore {
    /// Drops all rebuildable browse walls, layouts, liked/MV/artist-shelf/preview caches,
    /// recommendation candidates, artwork miss memos, and backdrop directory listings under
    /// memory pressure or background trim (`TV-38`).
    func releaseRebuildableCachesForMemoryPressure(keepingActivePlayback: Bool) {
        catalogBrowseListsCache = nil
        catalogAlbumWall = nil
        catalogArtistWall = nil
        catalogSongPage = nil
        albumBrowseLayoutCache = nil
        artistBrowseLayoutCache = nil
        recentlyAddedAlbumIDsCache = nil
        likedAlbumsCache = nil
        likedArtistsCache = nil
        artistAlbumShelvesCache = nil
        resetRatingPlaylistCache()
        serverSearchPreviewSongs.removeAll(keepingCapacity: false)
        if !keepingActivePlayback {
            transientServerSongs.removeAll(keepingCapacity: false)
        }
        musicVideoBrowse.releaseCaches()
        TVRecommendationCandidatesCache.shared.clear()
        TVArtworkMissMemo.invalidateAll()
        TVAlbumBackArtwork.clearMemoryCaches()
        TVAlbumFolderPictures.clearMemoryCaches()
        TVAlbumDiscArtwork.clearMemoryCaches()
        TVPlayerBackdropResolver.shared.releaseMemoryCaches(keepingActiveFrame: keepingActivePlayback)
        Task { [folderTopologyStore] in
            await folderTopologyStore.closeHandle()
        }
    }

    /// Cleans up disk/memory artwork and lyrics caches belonging to removed songs (`TV-34`).
    func handleRemovedSongsAssetCleanup(songs: [Song], songIDs: Set<String>) {
        guard !songIDs.isEmpty || !songs.isEmpty else { return }
        for id in songIDs {
            artworkPalettes.removeValue(forKey: "song:\(id)")
        }
        TVArtworkMissMemo.invalidateAll()
        let cutoff = Date()
        Task(priority: .utility) { [weak self] in
            guard let reader = await self?.library.catalogHost?.readerForCacheCleanup() else { return }
            await MetadataAssetStore.shared.invalidateRemovedSongCaches(
                songs: songs,
                songIDs: songIDs,
                reader: reader,
                lastWrittenBefore: cutoff
            )
        }
    }

    /// Cleans up source-scoped sessions, backdrop listings, scan checkpoints, deletion holds,
    /// cloud-drive folder topologies, metadata inspection records, and cached artwork (`TV-34`).
    func cleanupSourceState(sourceIDs: Set<String>, removesPersistedArtifacts: Bool) {
        guard !sourceIDs.isEmpty else { return }
        for id in sourceIDs {
            scanner.invalidateFnMusicClient(sourceID: id)
            sourceAuthenticationFailures.remove(id)
            pendingServerCatalogRefreshes.removeValue(forKey: id)
            TVServerCatalogMarker.forgetProbe(id, in: defaults)
            if catalogDeletionHolds[id] != nil {
                setCatalogDeletionHold(nil, for: id)
            }
        }
        var markers = serverCatalogMarkers ?? TVServerCatalogMarker.load(from: defaults)
        var markersChanged = false
        for id in sourceIDs where markers.removeValue(forKey: id) != nil {
            markersChanged = true
        }
        if markersChanged {
            serverCatalogMarkers = markers
            TVServerCatalogMarker.persist(markers, to: defaults)
        }

        TVAlbumBackArtwork.invalidate(sourceIDs: sourceIDs)
        TVAlbumFolderPictures.invalidate(sourceIDs: sourceIDs)
        TVAlbumDiscArtwork.invalidate(sourceIDs: sourceIDs)
        TVPlayerBackdropResolver.shared.invalidateForSources(sourceIDs)
        TVArtworkMissMemo.invalidateAll()

        let cutoff = Date()
        let checkpointsDir = sessionStore.url.deletingLastPathComponent()
            .appendingPathComponent("scan-checkpoints", isDirectory: true)

        if removesPersistedArtifacts {
            // 「立即移除」是用户给这个源选的,源彻底没了才跟着清:换服务器、放进回收站都还要用它。
            let purged = immediateCatalogRemovalSourceIDs.intersection(sourceIDs)
                .filter { sourcesStore.hasCompleteSnapshot && sourcesStore.source(id: $0) == nil }
            if !purged.isEmpty {
                immediateCatalogRemovalSourceIDs.subtract(purged)
                defaults.set(Array(immediateCatalogRemovalSourceIDs), forKey: Self.immediateCatalogRemovalKey)
            }
            let hadScanned = !locallyScannedSourceIDs.isDisjoint(with: sourceIDs)
            if hadScanned {
                locallyScannedSourceIDs.subtract(sourceIDs)
                defaults.set(Array(locallyScannedSourceIDs), forKey: "tv.scannedSourceIDs")
            }
        }

        // 换了连接多半接着就重扫。清理排着队的这一会儿又扫起来的源不动:它的续扫进度、目录名、读标签记录已经是新的了。
        let generations = maintenanceGenerations.filter { sourceIDs.contains($0.key) }
        Task(priority: .utility) { [weak self] in
            await TVSourceAssetReader.shared.invalidate(sourceIDs: sourceIDs)
            guard removesPersistedArtifacts, let self else { return }
            let idle = sourceIDs.filter { self.maintenanceGenerations[$0] == generations[$0] }
            if !idle.isEmpty {
                for id in idle {
                    let hash = TVScanPipelinePolicy.hash32(id)
                    for suffix in [".json", "-incremental.json", "-missing.json"] {
                        try? FileManager.default.removeItem(at: checkpointsDir.appendingPathComponent(hash + suffix))
                    }
                }
                await self.removeCloudFolderTopologies(forSourceIDs: idle)
                await TVMetadataInspectionStore.shared.removeEntries(forSourceIDs: idle)
            }
            await TVAlbumBackdropCache.shared.clearCollections(forSourceIDs: sourceIDs)
            guard let reader = await self.library.catalogHost?.readerForCacheCleanup() else { return }
            await MetadataAssetStore.shared.invalidateSourceArtworkCaches(
                forSourceIDs: sourceIDs,
                reader: reader,
                lastWrittenBefore: cutoff
            )
        }
    }
}
#endif
