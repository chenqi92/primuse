import CoreSpotlight
import CryptoKit
import Foundation
import ImageIO
import PrimuseKit
import UniformTypeIdentifiers

extension SpotlightIndexService {
    /// Stable filename in `thumbnails-v1/` for a given cover content identity.
    nonisolated static func thumbnailFileName(for cover: CoverSource) -> String {
        let cacheKey = SHA256.hash(data: Data(cover.contentIdentifier.utf8))
            .prefix(20)
            .map { String(format: "%02x", $0) }
            .joined()
        return "\(cacheKey).jpg"
    }

    /// Spotlight renders results in its own process, which cannot open files
    /// in the app container, so the thumbnail travels as data. A thumbnailURL
    /// into Application Support showed only the generic icon.
    nonisolated static func attachThumbnail(
        _ cover: CoverSource?,
        to attrs: CSSearchableItemAttributeSet,
        pass: ThumbnailPass,
        directoryURL: URL
    ) -> ThumbnailOutcome {
        guard let cover else { return .none }
        let url = thumbnailURL(for: cover, directoryURL: directoryURL)
        if let data = try? Data(contentsOf: url), !data.isEmpty {
            attrs.thumbnailData = data
            return .attached
        }
        guard pass == .generating else { return .deferred }
        if let data = makeThumbnail(for: cover, at: url) {
            attrs.thumbnailData = data
        }
        return .generated
    }

    nonisolated static func thumbnailURL(
        for cover: CoverSource,
        directoryURL: URL
    ) -> URL {
        directoryURL.appendingPathComponent(thumbnailFileName(for: cover))
    }

    /// Writes a persistent 128 px JPEG keyed by the cover's content identity.
    nonisolated static func makeThumbnail(for cover: CoverSource, at url: URL) -> Data? {
        let encoded: Data? = autoreleasepool {
            guard let raw = MetadataAssetStore.shared.readCoverData(named: cover.fileName),
                  !ArtworkImageCompatibility.hasRedundantJPEGSampling(raw) else {
                return nil
            }
            let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
            guard let source = CGImageSourceCreateWithData(raw as CFData, sourceOptions) else {
                return nil
            }
            let thumbnailOptions = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: 128,
            ] as CFDictionary
            guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(
                source,
                0,
                thumbnailOptions
            ) else {
                return nil
            }
            let output = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(
                output,
                UTType.jpeg.identifier as CFString,
                1,
                nil
            ) else {
                return nil
            }
            CGImageDestinationAddImage(destination, thumbnail, [
                kCGImageDestinationLossyCompressionQuality: 0.7,
            ] as CFDictionary)
            guard CGImageDestinationFinalize(destination) else { return nil }
            return output as Data
        }
        guard let encoded else { return nil }
        do {
            try encoded.write(to: url, options: .atomic)
        } catch {
            spotlightError("thumbnail cache write", error)
        }
        return encoded
    }

    /// Resolves an album's local cover source consistently across both incremental (`readChanges`)
    /// and full snapshot (`prepareSnapshot`) paths without issuing network requests.
    nonisolated static func albumCoverSource(
        album: Album,
        representativeSongID: String?,
        representativeCoverRef: String?,
        showsArtwork: Bool,
        availableFileNames: Set<String>?,
        identities: inout [String: String?]
    ) -> CoverSource? {
        guard showsArtwork else { return nil }
        if let direct = coverSource(
            reference: album.coverArtPath,
            songID: nil,
            availableFileNames: availableFileNames,
            identities: &identities
        ) {
            return direct
        }
        let albumCacheName = "album/" + MetadataAssetStore.shared.expectedCoverFileName(for: "album_\(album.id)")
        if let cachedAlbum = coverSource(
            reference: albumCacheName,
            songID: nil,
            availableFileNames: availableFileNames,
            identities: &identities
        ) {
            return cachedAlbum
        }
        guard representativeCoverRef != nil || representativeSongID != nil else { return nil }
        return coverSource(
            reference: representativeCoverRef,
            songID: representativeSongID,
            availableFileNames: availableFileNames,
            identities: &identities
        )
    }

    nonisolated static func albumEntry(
        _ album: Album,
        representativeSongID: String? = nil,
        representativeCoverRef: String? = nil,
        showsArtwork: Bool,
        availableFileNames: Set<String>?,
        identities: inout [String: String?]
    ) -> IndexEntry {
        let cover = albumCoverSource(
            album: album,
            representativeSongID: representativeSongID,
            representativeCoverRef: representativeCoverRef,
            showsArtwork: showsArtwork,
            availableFileNames: availableFileNames,
            identities: &identities
        )
        let record = SpotlightIndexRecord(
            identifier: "album:" + album.id,
            signature: contentSignature([album.title, album.artistName, cover?.contentIdentifier])
        )
        return (record, .album(album, cover: cover))
    }

    /// Removes orphaned `.jpg` thumbnails from `thumbnails-v1/`.
    /// When `showsArtwork == false`, deletes every cached thumbnail; when `showsArtwork == true`,
    /// deletes files not in `liveFileNames` (when a complete live set was collected).
    @discardableResult
    nonisolated static func pruneOrphanedThumbnails(
        in directoryURL: URL,
        showsArtwork: Bool,
        keeping liveFileNames: Set<String>?
    ) -> Int {
        guard !showsArtwork || liveFileNames != nil else { return 0 }
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }
        let keep = showsArtwork ? (liveFileNames ?? []) : []
        var removed = 0
        for file in files where file.pathExtension.lowercased() == "jpg" {
            guard !keep.contains(file.lastPathComponent) else { continue }
            if (try? fm.removeItem(at: file)) != nil { removed += 1 }
        }
        if removed > 0 {
            spotlightDiagnostic("pruned orphaned thumbnails count=\(removed) showsArtwork=\(showsArtwork)")
        }
        return removed
    }

    /// Builds an on-demand per-batch payload resolver so full or large Spotlight builds
    /// hydrate only one batch (`<= maxItemsPerBatch` items) of `Song`/`Album`/`Artist`
    /// models at a time instead of retaining tens of thousands of models in RAM.
    nonisolated static func makeBatchPayloadResolver(
        request: ChangeRequest
    ) -> @Sendable ([String]) async throws -> [String: IndexPayload] {
        let content = request.content
        let reader = request.reader
        let playlistsByID = Dictionary(
            content.playlists.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let availableFileNames = content.showsArtwork ? availableCoverFileNames() : nil
        return { identifiers in
            var songIDs: [String] = []
            var albumIDs: [String] = []
            var artistIDs: [String] = []
            var payloads: [String: IndexPayload] = [:]
            payloads.reserveCapacity(identifiers.count)
            for identifier in identifiers {
                guard let parsed = parse(uniqueIdentifier: identifier) else { continue }
                switch parsed {
                case .song(let id): songIDs.append(id)
                case .album(let id): albumIDs.append(id)
                case .artist(let id): artistIDs.append(id)
                case .playlist(let id):
                    if let playlist = playlistsByID[id] {
                        payloads[identifier] = .playlist(playlist)
                    }
                }
            }
            guard !songIDs.isEmpty || !albumIDs.isEmpty || !artistIDs.isEmpty else {
                return payloads
            }
            let fetchSongIDs = songIDs
            let fetchAlbumIDs = albumIDs
            let fetchArtistIDs = artistIDs
            let hydrated: [String: IndexPayload] = try await reader.readCancellable(qos: .utility) { catalog, cancellation in
                try cancellation.check()
                return try autoreleasepool {
                    var resolved: [String: IndexPayload] = [:]
                    resolved.reserveCapacity(fetchSongIDs.count + fetchAlbumIDs.count + fetchArtistIDs.count)
                    var identities: [String: String?] = [:]
                    if !fetchSongIDs.isEmpty {
                        for song in try catalog.songs(ids: fetchSongIDs, scope: .visible) {
                            let entry = songEntry(
                                song,
                                content: content,
                                availableFileNames: availableFileNames,
                                identities: &identities
                            )
                            resolved[entry.record.identifier] = entry.payload
                        }
                    }
                    if !fetchAlbumIDs.isEmpty {
                        let albums = try catalog.albums(visibleIDs: fetchAlbumIDs)
                        let repCovers = content.showsArtwork
                            ? (try? catalog.albumRepresentativeCovers(albumIDs: albums.map(\.id))) ?? [:]
                            : [:]
                        for album in albums {
                            let rep = repCovers[album.id]
                            let entry = albumEntry(
                                album,
                                representativeSongID: rep?.songID,
                                representativeCoverRef: rep?.coverRef,
                                showsArtwork: content.showsArtwork,
                                availableFileNames: availableFileNames,
                                identities: &identities
                            )
                            resolved[entry.record.identifier] = entry.payload
                        }
                    }
                    if !fetchArtistIDs.isEmpty {
                        for artist in try catalog.artists(visibleIDs: fetchArtistIDs) {
                            resolved["artist:" + artist.id] = .artist(artist)
                        }
                    }
                    return resolved
                }
            }
            payloads.merge(hydrated) { _, new in new }
            return payloads
        }
    }

    /// Resolves one bounded batch of Spotlight payloads and returns the exclusive upper
    /// cursor bound so skipping recovery-only items never overruns the resolved slice.
    nonisolated static func resolveBatchPayloads(
        identifiers: [String],
        start: Int,
        batchLimit: Int,
        preloaded: [String: IndexPayload],
        resolver: (@Sendable ([String]) async throws -> [String: IndexPayload])?,
        skipID: (String) -> Bool
    ) async throws -> (payloads: [String: IndexPayload], batchEnd: Int) {
        guard preloaded.isEmpty, let resolver else {
            return (preloaded, identifiers.count)
        }
        let sliceEnd = min(identifiers.count, start + batchLimit)
        let idsToFetch = identifiers[start..<sliceEnd].filter { !skipID($0) }
        let fetched = idsToFetch.isEmpty ? [:] : try await resolver(idsToFetch)
        return (fetched, sliceEnd)
    }
}
