import Foundation
import PrimuseKit

extension SourceManager {
    private nonisolated static let assetCleanupCandidateBatchSize = 2_000

    func enqueueRemovedSongAssetCacheCleanup(
        sourceIDs: Set<String>,
        songs: [Song],
        songIDs: Set<String>,
        removedAt: Date
    ) {
        if catalogReaderProvider() == nil {
            guard librarySongsAreLoaded() else { return }
            let retainingSongs = songsProvider()
            SourceCacheReclamationQueue.enqueue { [songs, songIDs, retainingSongs, removedAt] in
                guard !Task.isCancelled else { return }
                await MetadataAssetStore.shared.invalidateRemovedSongCaches(
                    songs: songs,
                    songIDs: songIDs,
                    retainingSongs: retainingSongs,
                    lastWrittenBefore: removedAt
                )
            }
            return
        }
        SourceCacheReclamationQueue.enqueue { [weak self, sourceIDs, songs, songIDs, removedAt] in
            guard let self, !Task.isCancelled else { return }
            await self.purgeRemovedSongsMetadataAssets(
                sourceIDs: sourceIDs,
                songs: songs,
                songIDs: songIDs,
                removedAt: removedAt
            )
        }
    }

    func enqueueRemovedSourceArtworkCacheCleanup(
        sourceIDs: Set<String>,
        removedAt: Date
    ) {
        if catalogReaderProvider() == nil {
            guard librarySongsAreLoaded() else { return }
            let retainingSongs = songsProvider()
            SourceCacheReclamationQueue.enqueue { [sourceIDs, retainingSongs, removedAt] in
                guard !Task.isCancelled else { return }
                await MetadataAssetStore.shared.invalidateSourceArtworkCaches(
                    forSourceIDs: sourceIDs,
                    retainingSongs: retainingSongs,
                    lastWrittenBefore: removedAt
                )
            }
            return
        }
        SourceCacheReclamationQueue.enqueue { [weak self, sourceIDs, removedAt] in
            guard let self, !Task.isCancelled else { return }
            await self.purgeRemovedSourceArtworkAssets(
                sourceIDs: sourceIDs,
                removedAt: removedAt
            )
        }
    }

    nonisolated func purgeRemovedSongsMetadataAssets(
        sourceIDs: Set<String>,
        songs: [Song],
        songIDs: Set<String>,
        removedAt: Date,
        assetStore: MetadataAssetStore = .shared
    ) async {
        guard !Task.isCancelled,
              let reader = await MainActor.run(body: { self.catalogReaderProvider() }) else {
            return
        }
        let candidateIDs = songIDs.union(songs.map(\.id))
        var candidateCovers = Set<String>()
        var candidateLyrics = Set<String>()
        for id in candidateIDs {
            candidateCovers.insert(assetStore.expectedCoverFileName(for: id))
            candidateLyrics.insert(assetStore.expectedLyricsFileName(for: id))
        }
        for song in songs {
            if let cover = Self.localCacheAssetFileName(song.coverArtFileName, pathExtension: "jpg") {
                candidateCovers.insert(cover)
            }
            if let ref = song.coverArtFileName {
                for pixels in [480, 1536] {
                    if let key = SourceArtworkPolicy.cacheID(
                        sourceID: song.sourceID,
                        reference: ref,
                        maximumPixels: pixels
                    ) {
                        candidateCovers.insert(assetStore.expectedCoverFileName(for: key))
                    }
                }
            }
            if let lyrics = Self.localCacheAssetFileName(song.lyricsFileName, pathExtension: "json") {
                candidateLyrics.insert(lyrics)
            }
        }
        let coversToCheck = candidateCovers
        let lyricsToCheck = candidateLyrics
        guard let matches = try? await reader.read({ catalog in
            try catalog.retainedAssetMatches(
                candidateSongIDs: candidateIDs,
                candidateCoverNames: coversToCheck,
                candidateLyricsNames: lyricsToCheck,
                excludingSourceIDs: sourceIDs
            )
        }), !Task.isCancelled,
        await MainActor.run(body: { self.catalogReaderProvider() != nil }) else {
            return
        }
        let retaining = Self.syntheticRetainingSongs(from: matches)
        await assetStore.invalidateRemovedSongCaches(
            songs: songs,
            songIDs: songIDs,
            retainingSongs: retaining,
            lastWrittenBefore: removedAt
        )
    }

    nonisolated func purgeRemovedSourceArtworkAssets(
        sourceIDs: Set<String>,
        removedAt: Date,
        assetStore: MetadataAssetStore = .shared
    ) async {
        guard !sourceIDs.isEmpty,
              !Task.isCancelled,
              let reader = await MainActor.run(body: { self.catalogReaderProvider() }) else {
            return
        }
        let fm = FileManager.default
        let artworkDir = assetStore.artworkDirectoryURL
        let topLevelJPGs = ((try? fm.contentsOfDirectory(atPath: artworkDir.path)) ?? [])
            .filter { $0.hasSuffix(".jpg") }

        var retainedCovers = Set<String>()
        var orphanedAttributedCovers: [String] = []
        var index = 0
        while index < topLevelJPGs.count {
            guard !Task.isCancelled else { return }
            let end = min(index + Self.assetCleanupCandidateBatchSize, topLevelJPGs.count)
            let batch = Set(topLevelJPGs[index..<end])
            guard let match = try? await reader.read({ catalog in
                try catalog.retainedAssetMatches(
                    candidateCoverNames: batch,
                    excludingSourceIDs: sourceIDs
                )
            }) else {
                return
            }
            retainedCovers.formUnion(match.retainedCoverNames)
            for name in batch where !match.retainedCoverNames.contains(name) {
                if let origin = StoredArtworkOrigin.resolve(name), origin != .selected {
                    orphanedAttributedCovers.append(name)
                }
            }
            index = end
        }

        guard !Task.isCancelled,
              await MainActor.run(body: { self.catalogReaderProvider() != nil }) else {
            return
        }
        let retaining = retainedCovers.map {
            Song(id: "retained-cover-\($0)", title: "", fileFormat: .mp3, filePath: "", sourceID: "", coverArtFileName: $0)
        }
        if !orphanedAttributedCovers.isEmpty {
            let syntheticRemoved = orphanedAttributedCovers.map {
                Song(id: "orphaned-cover-\($0)", title: "", fileFormat: .mp3, filePath: "", sourceID: "", coverArtFileName: $0)
            }
            await assetStore.invalidateRemovedSongCaches(
                songs: syntheticRemoved,
                songIDs: [],
                retainingSongs: retaining,
                lastWrittenBefore: removedAt
            )
        }
        guard !Task.isCancelled,
              await MainActor.run(body: { self.catalogReaderProvider() != nil }) else {
            return
        }
        await assetStore.invalidateSourceArtworkCaches(
            forSourceIDs: sourceIDs,
            retainingSongs: retaining,
            lastWrittenBefore: removedAt
        )
    }

    private nonisolated static func localCacheAssetFileName(
        _ reference: String?,
        pathExtension: String
    ) -> String? {
        guard let reference,
              !reference.contains("/"),
              !reference.contains("\\"),
              (reference as NSString).pathExtension == pathExtension else {
            return nil
        }
        return reference
    }

    private nonisolated static func syntheticRetainingSongs(
        from matches: LibraryCatalogRetainedAssetMatch
    ) -> [Song] {
        var songs: [Song] = []
        songs.reserveCapacity(
            matches.survivingCandidateSongIDs.count
                + matches.retainedCoverNames.count
                + matches.retainedLyricsNames.count
        )
        for id in matches.survivingCandidateSongIDs {
            songs.append(Song(id: id, title: "", fileFormat: .mp3, filePath: "", sourceID: ""))
        }
        for cover in matches.retainedCoverNames {
            songs.append(Song(id: "cover-\(cover)", title: "", fileFormat: .mp3, filePath: "", sourceID: "", coverArtFileName: cover))
        }
        for lyrics in matches.retainedLyricsNames {
            songs.append(Song(id: "lyrics-\(lyrics)", title: "", fileFormat: .mp3, filePath: "", sourceID: "", lyricsFileName: lyrics))
        }
        return songs
    }
}
