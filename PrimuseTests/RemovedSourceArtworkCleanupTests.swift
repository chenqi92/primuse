import Foundation
import PrimuseKit
import UIKit
import XCTest
@testable import Primuse

/// 音乐源、歌曲删掉以后清封面和歌词:留下的歌还在用的不动,没人用的不留在盘上。
@MainActor
final class RemovedSourceArtworkCleanupTests: XCTestCase {
    func testRemovedSourceArtworkWithoutSongRowsReclaimsBothSizesAndPreservesOtherSources() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let assets = MetadataAssetStore(storageDirectory: root)
        let reference = "/books/cover.jpg"
        let small = try image(color: .red)
        let full = try image(color: .blue)
        let surviving = try image(color: .green)
        _ = await assets.cacheSourceCover(small, songID: nil, sourceID: "removed", reference: reference, maximumPixels: 480)
        _ = await assets.cacheSourceCover(full, songID: nil, sourceID: "removed", reference: reference, maximumPixels: 1536)
        _ = await assets.cacheSourceCover(surviving, songID: nil, sourceID: "retained", reference: reference, maximumPixels: 480)
        XCTAssertNil(assets.cachedSourceCover(sourceID: "readded", reference: reference, maximumPixels: 480))

        await assets.invalidateSourceArtworkCaches(
            forSourceIDs: ["removed"], reader: try catalogReader(in: root), lastWrittenBefore: Date()
        )

        let restarted = MetadataAssetStore(storageDirectory: root)
        XCTAssertNil(restarted.cachedSourceCover(sourceID: "removed", reference: reference, maximumPixels: 480, allowsStale: true))
        XCTAssertNil(restarted.cachedSourceCover(sourceID: "removed", reference: reference, maximumPixels: 1536, allowsStale: true))
        XCTAssertEqual(restarted.cachedSourceCover(sourceID: "retained", reference: reference, maximumPixels: 480), surviving)
        XCTAssertEqual(try restarted.artworkContentUsage().count, 1)
    }

    func testRemovedSongAssetsKeepSharedAndReusableArtworkButReclaimUnmatchableLyrics() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let assets = MetadataAssetStore(storageDirectory: root)
        let reusable = try image(color: .red)
        let shared = try image(color: .green)
        let unique = try image(color: .blue)
        let custom = try image(color: .orange)
        let specs: [(String, Data, StoredArtworkOrigin)] = [
            ("album-song", reusable, .embedded), ("shared-song", shared, .sidecar),
            ("unique-song", unique, .scraped), ("custom-song", custom, .selected)
        ]
        var removed: [Song] = []
        for (id, bytes, origin) in specs {
            let reference = await assets.storeAttributedCover(bytes, songID: id, origin: origin)
            let lyrics = await assets.storeLyrics([LyricLine(timestamp: 0, text: id)], for: id)
            removed.append(Song(id: id, title: id, fileFormat: .flac, filePath: "/\(id).flac",
                                sourceID: "removed", coverArtFileName: try XCTUnwrap(reference), lyricsFileName: lyrics))
        }
        let legacyName = await assets.storeLyrics([LyricLine(timestamp: 0, text: "legacy")], for: "legacy-cache-key")
        removed[2].lyricsFileName = legacyName
        let retainedLyrics = await assets.storeLyrics([LyricLine(timestamp: 0, text: "retained")], for: "retained-song")
        let retained = Song(id: "retained-song", title: "Retained", fileFormat: .flac, filePath: "/retained.flac",
                            sourceID: "other", coverArtFileName: removed[1].coverArtFileName, lyricsFileName: retainedLyrics)
        _ = await assets.storeAlbumCover(reusable, forAlbumID: "stable-album")
        _ = await assets.storeArtistImage(reusable, forArtistID: "stable-artist")
        let cutoff = Date()

        let reader = try catalogReader(in: root, holding: [retained])
        await assets.invalidateRemovedSongCaches(songs: removed, songIDs: Set(removed.map(\.id)),
                                                reader: reader, lastWrittenBefore: cutoff)
        await assets.invalidateSourceArtworkCaches(forSourceIDs: ["removed"], reader: reader, lastWrittenBefore: cutoff)

        for song in removed {
            let lyrics = await assets.cachedLyrics(forSongID: song.id)
            XCTAssertNil(lyrics)
            XCTAssertNil(assets.readCoverData(named: assets.expectedCoverFileName(for: song.id)))
        }
        let legacyLyrics = await assets.lyrics(named: legacyName)
        XCTAssertNil(legacyLyrics)
        let remainingLyrics = await assets.cachedLyrics(forSongID: retained.id)
        XCTAssertEqual(remainingLyrics?.first?.text, "retained")
        XCTAssertNil(assets.readCoverData(named: try XCTUnwrap(removed[0].coverArtFileName)))
        XCTAssertNil(assets.readCoverData(named: try XCTUnwrap(removed[2].coverArtFileName)))
        XCTAssertEqual(assets.readCoverData(named: try XCTUnwrap(retained.coverArtFileName)), shared)
        XCTAssertEqual(assets.readCoverData(named: try XCTUnwrap(removed[3].coverArtFileName)), custom)
        let album = await assets.cachedAlbumCover(forAlbumID: "stable-album")
        let artist = await assets.cachedArtistImage(forArtistID: "stable-artist")
        XCTAssertEqual(album, reusable)
        XCTAssertEqual(artist, reusable)
        XCTAssertEqual(try assets.artworkContentUsage().count, 2)
    }

    func testRemovedSourceCleanupHandlesLegacySongOnlyArtworkReceipts() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let assets = MetadataAssetStore(storageDirectory: root)
        let reference = "subsonic-cover/album"
        let song = Song(id: "legacy-song", title: "Legacy", fileFormat: .flac, filePath: "/track.flac",
                        sourceID: "old-server", coverArtFileName: reference)
        for pixels in [480, 1536] {
            _ = await assets.cacheSourceCover(try image(color: pixels == 480 ? .red : .blue), songID: song.id,
                                             sourceID: song.sourceID, reference: reference, maximumPixels: pixels)
            let key = try XCTUnwrap(SourceArtworkPolicy.cacheID(sourceID: song.sourceID, reference: reference, maximumPixels: pixels))
            let receipt = assets.artworkDirectoryURL.appendingPathComponent("receipts")
                .appendingPathComponent(assets.expectedCoverFileName(for: key) + ".json")
            try FileManager.default.removeItem(at: receipt)
        }
        let cutoff = Date()
        let reader = try catalogReader(in: root)
        await assets.invalidateRemovedSongCaches(songs: [song], songIDs: [song.id], reader: reader, lastWrittenBefore: cutoff)
        await assets.invalidateSourceArtworkCaches(forSourceIDs: [song.sourceID], reader: reader, lastWrittenBefore: cutoff)

        XCTAssertNil(assets.cachedSourceCover(sourceID: song.sourceID, reference: reference, maximumPixels: 480, allowsStale: true))
        XCTAssertNil(assets.cachedSourceCover(sourceID: song.sourceID, reference: reference, maximumPixels: 1536, allowsStale: true))
        XCTAssertEqual(try assets.artworkContentUsage().count, 0)
        let receipts = try FileManager.default.contentsOfDirectory(atPath: assets.artworkDirectoryURL.appendingPathComponent("receipts").path)
        XCTAssertTrue(receipts.isEmpty)
    }

    func testRemovedSongCleanupPreservesLegacyAliasesReferencedByAnotherSong() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let assets = MetadataAssetStore(storageDirectory: root)
        let bytes = try image()
        let oldID = "portable-original"
        let cover = await assets.storeCover(bytes, for: oldID)
        let lyrics = await assets.storeLyrics([LyricLine(timestamp: 0, text: "shared")], for: oldID)
        _ = await assets.cacheSourceCover(bytes, songID: oldID, sourceID: "removed", reference: "/original.jpg", maximumPixels: 480)
        let removed = Song(id: oldID, title: "Old", fileFormat: .flac, filePath: "/old.flac", sourceID: "removed",
                           coverArtFileName: cover, lyricsFileName: lyrics)
        let retained = Song(id: "portable-copy", title: "Copy", fileFormat: .flac, filePath: "/copy.flac", sourceID: "retained",
                            coverArtFileName: cover, lyricsFileName: lyrics)
        let cutoff = Date()
        let reader = try catalogReader(in: root, holding: [retained])
        await assets.invalidateRemovedSongCaches(songs: [removed], songIDs: [oldID], reader: reader, lastWrittenBefore: cutoff)
        await assets.invalidateSourceArtworkCaches(forSourceIDs: ["removed"], reader: reader, lastWrittenBefore: cutoff)

        XCTAssertEqual(assets.readCoverData(named: try XCTUnwrap(cover)), bytes)
        let remaining = await assets.lyrics(named: lyrics)
        XCTAssertEqual(remaining?.first?.text, "shared")
        XCTAssertEqual(try assets.artworkContentUsage().count, 1)
    }

    func testRemovedSourceCleanupPreservesArtworkAndLyricsRewrittenAfterRemoval() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let assets = MetadataAssetStore(storageDirectory: root)
        let reference = "/album/cover.jpg"
        let song = Song(id: "restored-song", title: "Restored", fileFormat: .flac, filePath: "/track.flac",
                        sourceID: "restored-source", coverArtFileName: reference)
        _ = await assets.cacheSourceCover(try image(color: .red), songID: song.id, sourceID: song.sourceID,
                                         reference: reference, maximumPixels: 480)
        _ = await assets.cacheLyrics([LyricLine(timestamp: 0, text: "old")], forSongID: song.id)
        let cutoff = Date()
        try await Task.sleep(for: .milliseconds(30))
        let updated = try image(color: .blue)
        _ = await assets.cacheSourceCover(updated, songID: song.id, sourceID: song.sourceID,
                                         reference: reference, maximumPixels: 480)
        _ = await assets.cacheLyrics([LyricLine(timestamp: 0, text: "new")], forSongID: song.id)
        let reader = try catalogReader(in: root)
        await assets.invalidateRemovedSongCaches(songs: [song], songIDs: [song.id], reader: reader, lastWrittenBefore: cutoff)
        await assets.invalidateSourceArtworkCaches(forSourceIDs: [song.sourceID], reader: reader, lastWrittenBefore: cutoff)

        XCTAssertEqual(assets.cachedSourceCover(sourceID: song.sourceID, reference: reference, maximumPixels: 480), updated)
        XCTAssertEqual(assets.readCoverData(named: assets.expectedCoverFileName(for: song.id)), updated)
        let lyrics = await assets.cachedLyrics(forSongID: song.id)
        XCTAssertEqual(lyrics?.first?.text, "new")
        XCTAssertEqual(try assets.artworkContentUsage().count, 1)
    }

    /// 整个源删掉时通知里只带歌单、评价提到的那些歌,别的歌用过的封面也要清掉。
    func testCoversNoSongUsesAreReclaimedEvenWhenTheRemovedSongsAreNotListed() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let assets = MetadataAssetStore(storageDirectory: root)
        let unused = try image(color: .red), shared = try image(color: .green)
        let chosen = try image(color: .orange), fresh = try image(color: .purple)
        let unusedStored = await assets.storeAttributedCover(unused, songID: "gone-1", origin: .embedded)
        let sharedStored = await assets.storeAttributedCover(shared, songID: "gone-2", origin: .embedded)
        let chosenStored = await assets.storeAttributedCover(chosen, songID: "gone-3", origin: .selected)
        let unusedName = try XCTUnwrap(unusedStored), sharedName = try XCTUnwrap(sharedStored)
        let chosenName = try XCTUnwrap(chosenStored)
        try backdateArtwork(of: assets)
        // 刚读出来的:先存封面、攒一批再写歌,目录里还没有歌记着它。
        let freshStored = await assets.storeAttributedCover(fresh, songID: nil, origin: .embedded)
        let freshName = try XCTUnwrap(freshStored)
        let retained = Song(id: "kept", title: "Paper Boats", fileFormat: .flac, filePath: "/kept.flac",
                            sourceID: "other", coverArtFileName: sharedName)
        let reader = try catalogReader(in: root, holding: [retained])
        let cutoff = Date()

        await assets.invalidateRemovedSongCaches(
            songs: [], songIDs: ["gone-1", "gone-2", "gone-3"], reader: reader, lastWrittenBefore: cutoff
        )
        await assets.invalidateSourceArtworkCaches(forSourceIDs: ["removed"], reader: reader, lastWrittenBefore: cutoff)

        XCTAssertNil(assets.readCoverData(named: unusedName))
        XCTAssertEqual(assets.readCoverData(named: sharedName), shared)
        XCTAssertEqual(assets.readCoverData(named: chosenName), chosen)
        XCTAssertEqual(assets.readCoverData(named: freshName), fresh)
        XCTAssertEqual(try assets.artworkContentUsage().count, 2)
    }

    /// 曲库里只剩这些歌时的目录读接口。
    private func catalogReader(in root: URL, holding songs: [Song] = []) throws -> LibraryCatalogReader {
        let catalog = try LibraryCatalog(path: root.appendingPathComponent("library.sqlite").path)
        if !songs.isEmpty { try catalog.apply(upserts: songs) }
        return LibraryCatalogReader(catalog: { catalog })
    }

    /// 把已经存下的封面都改成一小时前存的。
    private func backdateArtwork(of assets: MetadataAssetStore) throws {
        let earlier = Date().addingTimeInterval(-3_600)
        for directory in [assets.artworkDirectoryURL, assets.artworkContentDirectoryURL] {
            for name in try FileManager.default.contentsOfDirectory(atPath: directory.path) where name.hasSuffix(".jpg") {
                try FileManager.default.setAttributes(
                    [.modificationDate: earlier], ofItemAtPath: directory.appendingPathComponent(name).path
                )
            }
        }
    }

    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("RemovedSourceArtworkCleanupTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func image(color: UIColor = .red) throws -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let size = CGSize(width: 32, height: 16)
        let rendered = UIGraphicsImageRenderer(size: size, format: format).image { context in
            color.setFill()
            context.fill(CGRect(origin: .zero, size: size))
        }
        return try XCTUnwrap(rendered.pngData())
    }
}
