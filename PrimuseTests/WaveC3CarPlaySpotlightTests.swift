#if os(iOS)
import CoreSpotlight
import Foundation
import PrimuseKit
import UIKit
import XCTest
@testable import Primuse

@MainActor
final class WaveC3CarPlaySpotlightTests: LibraryReleasedTwinTestCase {
    // MARK: - CP-01: Bounded CarPlay folder loading & anti-hijack coordinator

    func testCarPlayFolderCatalogSongIDsAndBoundedLimit() async throws {
        let songs = (1...25).map { idx in
            Song(
                id: String(format: "cp-%02d", idx),
                title: String(format: "Track %02d", idx),
                albumTitle: "Road Trip",
                artistName: "Driver",
                trackNumber: 26 - idx,
                discNumber: 1,
                duration: 180,
                fileFormat: .flac,
                filePath: "/Music/Road/\(idx).flac",
                sourceID: Self.sourceA
            )
        }
        let (library, _) = try makeTwin("cp01", songs: songs)
        await library.waitForPendingIndex()
        await library.waitForCatalogMirror()
        let reader = try XCTUnwrap(library.readableCatalogReader)
        let index = try await LibraryHubPinsReleasedTests.catalogFolderIndex(library)
        let folderNodeID = try XCTUnwrap(index.nodeID(containingSongID: "cp-01"))

        let allIDs = try await CarPlayFolderLibrary.catalogSongIDs(
            in: folderNodeID, scope: .descendants, index: index, reader: reader
        )
        XCTAssertEqual(allIDs.count, 25)
        XCTAssertEqual(allIDs.first, "cp-25", "track 1 comes first")
        XCTAssertEqual(allIDs.last, "cp-01", "track 25 comes last")

        let bounded = try await CarPlayFolderLibrary.catalogSongs(
            in: folderNodeID, scope: .descendants, index: index, reader: reader, limit: 7
        )
        XCTAssertEqual(bounded.count, 7)
        XCTAssertEqual(bounded.map(\.id), Array(allIDs.prefix(7)))
    }

    func testCarPlayFolderPlaybackCoordinatorCancelsSupersededRequest() async {
        let coordinator = CarPlayFolderPlaybackCoordinator()
        let firstGen = coordinator.beginRequest()
        let started = expectation(description: "first task started")
        let cancelled = expectation(description: "first task cancelled")
        let firstTask = Task {
            started.fulfill()
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(10))
            }
            cancelled.fulfill()
        }
        coordinator.attach(firstTask, generation: firstGen)
        await fulfillment(of: [started], timeout: 1.0)
        XCTAssertTrue(coordinator.isCurrent(firstGen))

        let secondGen = coordinator.beginRequest()
        XCTAssertFalse(coordinator.isCurrent(firstGen))
        XCTAssertTrue(coordinator.isCurrent(secondGen))
        await fulfillment(of: [cancelled], timeout: 1.0)

        coordinator.cancel()
        XCTAssertFalse(coordinator.isCurrent(secondGen))
    }

    // MARK: - SR-04: Spotlight album covers, orphan thumbnail pruning & bounded payload omission

    func testSpotlightIncrementalChangesPreserveAlbumCoverAndSupportsDeferredPayloads() async throws {
        var coverSong1 = Song(
            id: "sr04-s1", title: "Opening", albumTitle: "Starlight", artistName: "Composer",
            trackNumber: 1, duration: 200, fileFormat: .flac, filePath: "/Starlight/01.flac", sourceID: Self.sourceA
        )
        var coverSong2 = Song(
            id: "sr04-s2", title: "Finale", albumTitle: "Starlight", artistName: "Composer",
            trackNumber: 2, duration: 200, fileFormat: .flac, filePath: "/Starlight/02.flac", sourceID: Self.sourceA
        )
        let coverData = try XCTUnwrap(Self.makePNGData(size: 64, color: .systemBlue))
        let storedName = MetadataAssetStore.shared.expectedCoverFileName(for: coverSong1.id)
        MetadataAssetStore.shared.storeCoverSync(coverData, for: coverSong1.id)
        defer { MetadataAssetStore.shared.invalidateCoverCacheSync(forSongID: coverSong1.id) }
        coverSong1.coverArtFileName = storedName
        coverSong2.coverArtFileName = storedName

        let (library, _) = try makeTwin("sr04", songs: [coverSong1, coverSong2])
        await library.waitForPendingIndex()
        await library.waitForCatalogMirror()

        let service = SpotlightIndexService(directory: directory.appendingPathComponent("sr04-spot", isDirectory: true))
        let maybeRequest = await service.changeRequest(library: library)
        let request = try XCTUnwrap(maybeRequest)

        let fullWithPayloads = try await SpotlightIndexService.readChanges(
            request, contents: [:], since: nil, payloadRetention: .all
        )
        let albumRecord = try XCTUnwrap(fullWithPayloads.prepared.records.first { $0.identifier.hasPrefix("album:") })
        let albumPayload = try XCTUnwrap(fullWithPayloads.prepared.payloadsByIdentifier[albumRecord.identifier])
        guard case .album(_, let cover) = albumPayload else {
            return XCTFail("Expected album payload")
        }
        XCTAssertNotNil(cover, "Incremental/change reader must preserve album cover instead of dropping to nil")
        XCTAssertFalse(fullWithPayloads.prepared.referencedThumbnailFileNames?.isEmpty ?? true)

        let fullDeferred = try await SpotlightIndexService.readChanges(
            request, contents: [:], since: nil, payloadRetention: .none
        )
        XCTAssertTrue(fullDeferred.prepared.payloadsByIdentifier.isEmpty, "Deferred mode avoids retaining whole-library payloads")
        XCTAssertEqual(
            Dictionary(uniqueKeysWithValues: fullDeferred.prepared.records.map { ($0.identifier, $0.signature) }),
            Dictionary(uniqueKeysWithValues: fullWithPayloads.prepared.records.map { ($0.identifier, $0.signature) })
        )

        // When cursor is nil or expired (touched == nil), .incrementalOnly must also omit whole-library payloads.
        let expiredCursor = LibraryCatalogChangeCursor(epoch: "stale-epoch", seq: 0)
        let incrementalFallback = try await SpotlightIndexService.readChanges(
            request, contents: [:], since: expiredCursor, payloadRetention: .incrementalOnly
        )
        XCTAssertTrue(incrementalFallback.readEverySong)
        XCTAssertTrue(
            incrementalFallback.prepared.payloadsByIdentifier.isEmpty,
            "Expired cursor fallback must omit whole-library payloads so write() streams via payloadResolver"
        )

        let resolver = SpotlightIndexService.makeBatchPayloadResolver(request: request)
        let hydrated = try await resolver([albumRecord.identifier])
        if case .album(_, let hydratedCover)? = hydrated[albumRecord.identifier] {
            XCTAssertEqual(hydratedCover?.contentIdentifier, cover?.contentIdentifier)
        } else {
            XCTFail("Batch payload resolver should hydrate album with its cover")
        }
    }

    func testSpotlightRecoveryWriteWithPayloadResolverDoesNotOverrunSlice() async throws {
        // 265 items (> maxItemsPerBatch == 250) mixing 20 text-only recovery items and 245 unconfirmed items.
        let total = 265
        let textOnlyCount = 20
        var identifiers: [String] = []
        var nextSignatures: [String: String] = [:]
        var previousSignatures: [String: String] = [:]
        var artistsByID: [String: Artist] = [:]

        for idx in 0..<total {
            let artistID = String(format: "rec-art-%03d", idx)
            let identifier = "artist:" + artistID
            let artist = Artist(id: artistID, name: "Recovery Artist \(idx)")
            let entry = SpotlightIndexService.artistEntry(artist, subtitle: "Artist")
            identifiers.append(identifier)
            nextSignatures[identifier] = entry.record.signature
            artistsByID[identifier] = artist
            if idx < textOnlyCount {
                previousSignatures[identifier] = entry.record.signature + SpotlightIndexCheckpoint.textOnlySignatureSuffix
            } else {
                previousSignatures[identifier] = SpotlightIndexCheckpoint.unconfirmedSignature
            }
        }

        let plan = SpotlightIndexPlan(
            identifiersToUpsert: identifiers,
            identifiersToDelete: [],
            requiresFullRebuild: false,
            nextManifest: SpotlightIndexManifest(
                schemaVersion: SpotlightIndexService.schemaVersion,
                signaturesByIdentifier: nextSignatures
            )
        )
        let previousManifest = SpotlightIndexManifest(
            schemaVersion: SpotlightIndexService.schemaVersion,
            signaturesByIdentifier: previousSignatures
        )

        let spotDir = directory.appendingPathComponent("sr04-recovery", isDirectory: true)
        try FileManager.default.createDirectory(at: spotDir, withIntermediateDirectories: true)
        let manifestURL = spotDir.appendingPathComponent("manifest.json")
        let thumbDir = spotDir.appendingPathComponent("thumbnails-v1", isDirectory: true)
        try FileManager.default.createDirectory(at: thumbDir, withIntermediateDirectories: true)

        let domain = "com.primuse.tests.wavec3.recovery." + UUID().uuidString
        let index = CSSearchableIndex(name: domain)
        defer { Task { try? await index.deleteAllSearchableItems() } }

        actor BatchRecorder {
            var batchSizes: [Int] = []
            func record(_ count: Int) { batchSizes.append(count) }
        }
        let recorder = BatchRecorder()
        let frozenArtists = artistsByID
        let frozenSignatures = nextSignatures
        let status = SpotlightIndexStatus()
        let succeeded = await SpotlightIndexService.write(
            plan,
            payloads: [:],
            over: previousManifest,
            resumesRecovery: true,
            exceedsSongLimit: false,
            bookkeeping: nil,
            to: index,
            manifestURL: manifestURL,
            thumbnailDirectoryURL: thumbDir,
            status: status,
            payloadResolver: { batchIDs in
                await recorder.record(batchIDs.count)
                var resolved: [String: SpotlightIndexService.IndexPayload] = [:]
                resolved.reserveCapacity(batchIDs.count)
                for id in batchIDs {
                    if let artist = frozenArtists[id] {
                        resolved[id] = .artist(artist)
                    }
                }
                return resolved
            },
            querySignatures: { frozenSignatures }
        )

        XCTAssertTrue(succeeded, "Recovery write with payloadResolver must not overrun slice when skipping text-only entries")
        let batchSizes = await recorder.batchSizes
        XCTAssertGreaterThanOrEqual(batchSizes.count, 2, "Must hydrate across multiple bounded batches")
        XCTAssertTrue(batchSizes.allSatisfy { $0 <= 250 })
        let savedData = try Data(contentsOf: manifestURL)
        let savedManifest = try JSONDecoder().decode(SpotlightIndexManifest.self, from: savedData)
        XCTAssertEqual(savedManifest.signaturesByIdentifier, nextSignatures)
    }

    func testSpotlightPruneOrphanedThumbnailsRemovesStaleAndAllWhenDisabled() throws {
        let thumbDir = directory.appendingPathComponent("thumbnails-v1", isDirectory: true)
        try FileManager.default.createDirectory(at: thumbDir, withIntermediateDirectories: true)
        let keepURL = thumbDir.appendingPathComponent("keep.jpg")
        let orphanURL = thumbDir.appendingPathComponent("orphan.jpg")
        let noteURL = thumbDir.appendingPathComponent("manifest.json")
        try Data([0xFF, 0xD8]).write(to: keepURL)
        try Data([0xFF, 0xD8]).write(to: orphanURL)
        try Data("{}".utf8).write(to: noteURL)

        let pruned = SpotlightIndexService.pruneOrphanedThumbnails(
            in: thumbDir, showsArtwork: true, keeping: ["keep.jpg"]
        )
        XCTAssertEqual(pruned, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: keepURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphanURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: noteURL.path))

        let clearedAll = SpotlightIndexService.pruneOrphanedThumbnails(
            in: thumbDir, showsArtwork: false, keeping: nil
        )
        XCTAssertEqual(clearedAll, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: keepURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: noteURL.path))
    }

    // MARK: - TV-40: CommentAvatarCache downsampling and decoded bitmap byte cost

    func testCommentAvatarCacheDownsamplesAndAccountsDecodedPixelBytes() throws {
        let bigPNG = try XCTUnwrap(Self.makePNGData(size: 1024, color: .systemTeal))
        let decoded = try XCTUnwrap(
            CommentAvatarCache.decodeDownsampledAvatar(from: bigPNG, maxPixelSize: 160)
        )
        let cgImage = try XCTUnwrap(decoded.image.cgImage)
        XCTAssertLessThanOrEqual(max(cgImage.width, cgImage.height), 160)
        XCTAssertEqual(decoded.byteCost, cgImage.bytesPerRow * cgImage.height)
        XCTAssertGreaterThan(decoded.byteCost, bigPNG.count, "Solid-color PNG decoded bitmap cost exceeds compressed PNG bytes")

        XCTAssertNil(CommentAvatarCache.decodeDownsampledAvatar(from: Data("not-an-image".utf8)))
        XCTAssertNil(CommentAvatarCache.decodeDownsampledAvatar(from: Data()))
    }

    private static func makePNGData(size: Int, color: UIColor) -> Data? {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(size: CGSize(width: size, height: size), format: format).image { ctx in
            color.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: size, height: size))
        }
        return image.pngData()
    }
}
#endif
