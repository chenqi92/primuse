import Foundation
import PrimuseKit

extension MetadataAssetStore {
    /// Catalog-backed variant of `invalidateRemovedSongCaches` that checks surviving rows
    /// via indexed SQLite lookups (`LibraryCatalog.retainedAssetMatches`) instead of
    /// materializing whole-library `[Song]` arrays in memory.
    func invalidateRemovedSongCaches(
        songs: [Song],
        songIDs: Set<String>,
        reader: LibraryCatalogReader?,
        lastWrittenBefore cutoff: Date
    ) async {
        guard !songIDs.isEmpty || !songs.isEmpty, let reader else { return }
        var pacer = CacheCleanupPacer()
        do {
            try await pacer.checkpoint()
            let fm = FileManager.default
            let hasCovers = ((try? fm.contentsOfDirectory(atPath: artworkDirectory.path)) ?? []).contains { $0.hasSuffix(".jpg") }
            let hasLyrics = ((try? fm.contentsOfDirectory(atPath: lyricsDirectory.path)) ?? []).contains {
                $0.hasSuffix(".json") || $0.hasSuffix(".recheck")
            }
            guard hasCovers || hasLyrics else { return }

            var allCandidateIDs = songIDs
            var candidateCovers = Set<String>()
            var candidateLyrics = Set<String>()
            var lyricOwners: [String: Set<String>] = [:]
            var sourceReferences: [String: Set<String>] = [:]

            for id in songIDs {
                let base = hashedBaseName(for: id)
                candidateCovers.insert(base + ".jpg")
                candidateLyrics.insert(base + ".json")
            }
            for song in songs {
                allCandidateIDs.insert(song.id)
                let base = hashedBaseName(for: song.id)
                candidateCovers.insert(base + ".jpg")
                candidateLyrics.insert(base + ".json")
                if let name = Self.localAssetName(song.coverArtFileName, extension: "jpg"),
                   StoredArtworkOrigin.resolve(name) != .selected {
                    candidateCovers.insert(name)
                }
                if hasCovers, let reference = song.coverArtFileName,
                   sourceReferences[song.sourceID, default: []].insert(reference).inserted {
                    for pixels in [480, 1536] {
                        if let key = SourceArtworkPolicy.cacheID(
                            sourceID: song.sourceID,
                            reference: reference,
                            maximumPixels: pixels
                        ) {
                            candidateCovers.insert(expectedCoverFileName(for: key))
                        }
                    }
                }
                if let name = Self.localAssetName(song.lyricsFileName, extension: "json") {
                    candidateLyrics.insert(name)
                    lyricOwners[name, default: []].insert(song.id)
                }
            }

            let checkIDs = allCandidateIDs
            let checkCovers = candidateCovers
            let checkLyrics = candidateLyrics
            let matches = try await reader.readCancellable(qos: .utility) { catalog, cancellation in
                try cancellation.check()
                return try catalog.retainedAssetMatches(
                    checkingSongIDs: checkIDs,
                    coverNames: checkCovers,
                    lyricsNames: checkLyrics
                )
            }
            var protectedCovers = matches.protectedCoverNames
            var protectedLyrics = matches.protectedLyricsNames
            for retainedID in matches.retainedSongIDs {
                let base = hashedBaseName(for: retainedID)
                protectedCovers.insert(base + ".jpg")
                protectedLyrics.insert(base + ".json")
            }

            let removableIDs = Array(allCandidateIDs.subtracting(matches.retainedSongIDs))
            await invalidateCaches(
                forSongIDs: removableIDs,
                lastWrittenBefore: cutoff,
                preservingCoverNames: protectedCovers,
                preservingLyricsNames: protectedLyrics
            )

            for name in candidateCovers.subtracting(protectedCovers) {
                try await pacer.checkpoint()
                removeCacheAsset(artworkDirectory.appendingPathComponent(name), lastWrittenBefore: cutoff)
            }
            for (name, owners) in lyricOwners where !protectedLyrics.contains(name) {
                try await pacer.checkpoint()
                let unretainedOwners = owners.subtracting(matches.retainedSongIDs)
                guard !unretainedOwners.isEmpty,
                      unretainedOwners.allSatisfy({ lyricsMutationReservations[$0] == nil }) else { continue }
                removeCacheAsset(lyricsDirectory.appendingPathComponent(name), lastWrittenBefore: cutoff)
            }
            try await collectUnreferencedArtwork(lastWrittenBefore: cutoff, pacer: &pacer)
        } catch is CancellationError { return }
        catch { plog("Catalog-backed removed metadata cleanup deferred: \(error.localizedDescription)") }
    }

    /// Catalog-backed variant of `invalidateSourceArtworkCaches` that protects only cover names
    /// still referenced in SQLite without loading `[Song]`.
    func invalidateSourceArtworkCaches(
        forSourceIDs sourceIDs: Set<String>,
        reader: LibraryCatalogReader?,
        lastWrittenBefore cutoff: Date
    ) async {
        guard !sourceIDs.isEmpty else { return }
        let fm = FileManager.default
        var pacer = CacheCleanupPacer()
        do {
            try await pacer.checkpoint()
            let receipts = (try? fm.contentsOfDirectory(
                at: artworkDirectory.appendingPathComponent("receipts"),
                includingPropertiesForKeys: [.contentModificationDateKey]
            )) ?? []

            var matchedReceipts: [(url: URL, names: [String])] = []
            var candidateCoverNames = Set<String>()
            for url in receipts where url.pathExtension == "json" {
                try await pacer.checkpoint()
                guard let modified = Self.modificationDate(of: url),
                      modified.timeIntervalSinceReferenceDate <= cutoff.timeIntervalSinceReferenceDate,
                      let data = try? Data(contentsOf: url),
                      let mirror = try? decoder.decode(ArtworkMirror.self, from: data),
                      let sourceID = mirror.sourceID, sourceIDs.contains(sourceID) else { continue }
                let names = [expectedCoverFileName(for: mirror.cacheID), url.deletingPathExtension().lastPathComponent]
                matchedReceipts.append((url, names))
                candidateCoverNames.formUnion(names)
            }

            let protectedCovers: Set<String>
            if !candidateCoverNames.isEmpty, let reader {
                let checkNames = candidateCoverNames
                protectedCovers = try await reader.readCancellable(qos: .utility) { catalog, cancellation in
                    try cancellation.check()
                    return try catalog.retainedLocalCoverNames(among: checkNames)
                }
            } else {
                protectedCovers = []
            }

            for entry in matchedReceipts {
                try await pacer.checkpoint()
                for name in entry.names where !protectedCovers.contains(name) {
                    removeCacheAsset(artworkDirectory.appendingPathComponent(name), lastWrittenBefore: cutoff)
                }
                removeCacheAsset(entry.url, lastWrittenBefore: cutoff)
            }
            try await collectUnreferencedArtwork(lastWrittenBefore: cutoff, pacer: &pacer)
        } catch is CancellationError { return }
        catch { plog("Catalog-backed source artwork cleanup deferred: \(error.localizedDescription)") }
    }
}
