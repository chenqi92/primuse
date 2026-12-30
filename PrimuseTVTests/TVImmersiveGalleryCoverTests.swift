import CoreGraphics
import Foundation
import PrimuseKit
import XCTest
@testable import PrimuseTV

/// 沉浸播放页的封面画廊从曲库里挑哪些封面,曲库答不了时怎么办。
@MainActor
final class TVImmersiveGalleryCoverTests: XCTestCase {
    func testSongChangeRejectsLateDiscAndManualFinishKeepsCenterCover() throws {
        let context = try XCTUnwrap(CGContext(data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 8,
                                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let image = try XCTUnwrap(context.makeImage())
        let first = ImmersiveDiscFace(songID: "a", image: image, assetID: "album/disc1")
        let next = ImmersiveDiscFace(songID: "b", image: image, assetID: "album/disc2")
        XCTAssertNil(first.matching("b"))
        XCTAssertNil(first.matching("b", style: .pictureDisc))
        XCTAssertNil(next.matching("b", style: .splatter))
        XCTAssertNil(next.matching("b", style: .translucentCrystal))
        XCTAssertTrue(next.matching("b")?.image === image)
        XCTAssertTrue(next.matching("b", style: .pictureDisc)?.image === image)
        XCTAssertNotEqual(first.cacheKey, next.cacheKey)
        XCTAssertNotEqual(next.cacheKey, "b")
    }

    /// 沉浸页的封面画廊:只挑带封面的、不挑正在放的那首,同一首歌每次挑的一样。
    func testGallerySamplesOnlySongsWithACoverAndNeverThePlayingOne() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("TVGallery-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let catalog = try LibraryCatalog(path: directory.appendingPathComponent("c.sqlite").path)
        try catalog.apply(upserts: (0..<60).map { index in
            Song(id: "gallery-\(index)", title: "Song \(index)", fileFormat: .flac, filePath: "/Music/\(index).flac",
                 sourceID: "files", coverArtFileName: index.isMultiple(of: 3) ? "cover-\(index).jpg" : nil)
        })
        let picked = try TVStore.sampleGallerySongs(in: catalog, excludingSongID: "gallery-3", limit: 14)
        XCTAssertEqual(picked.count, 14)
        XCTAssertEqual(Set(picked.map(\.id)).count, 14)
        XCTAssertTrue(picked.allSatisfy { $0.coverArtFileName != nil && $0.id != "gallery-3" })
        XCTAssertEqual(picked.map(\.id), try TVStore.sampleGallerySongs(in: catalog, excludingSongID: "gallery-3", limit: 14).map(\.id))
        XCTAssertEqual(try TVStore.sampleGallerySongs(in: catalog, excludingSongID: "gallery-3", limit: 50).count, 19)
        catalog.close()
    }

    /// 曲库正忙、答不了时不是「没有带封面的歌」:以前给空,画廊一直空着到下次换歌;现在给 nil,隔一会儿再问就有。
    func testGalleryTellsABusyCatalogFromALibraryWithoutCovers() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("TVGallery-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let defaultsName = "TVGallery.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsName))
        let sources = SourcesStore(storageDirectoryURL: directory)
        try sources.addDurably(MusicSource(id: "gallery", name: "Gallery", type: .local))
        let library = MusicLibrary(storageDirectory: directory, catalogMirroring: .enabled(startDelay: .zero))
        library.addSongs((0..<4).map { index in
            Song(id: "gallery-\(index)", title: "Song \(index)", fileFormat: .flac, filePath: "/Music/\(index).flac",
                 sourceID: "gallery", coverArtFileName: index < 2 ? "cover-\(index).jpg" : nil)
        }, affectedSourceIDs: ["gallery"])
        await library.waitForPendingIndex()
        await library.waitForCatalogMirror()
        let store = TVStore(sourcesStore: sources, library: library, defaults: defaults,
                            sessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json")))
        defer {
            defaults.removePersistentDomain(forName: defaultsName)
            try? FileManager.default.removeItem(at: directory)
        }
        let covers = await store.gallerySongsOffTheMain(excludingSongID: "gallery-0")
        XCTAssertEqual(covers?.map(\.id), ["gallery-1"])

        let host = try XCTUnwrap(library.catalogHost)
        host.mirror.holdUnreadableForTesting(true)
        for _ in 0..<500 where host.revisions.isReadable { try await Task.sleep(for: .milliseconds(10)) }
        let busy = await store.gallerySongsOffTheMain(excludingSongID: "gallery-0")
        XCTAssertNil(busy, "a catalogue that cannot answer is not a library without covers")
        var asked = 0
        let later = await CatalogRetry.untilAnswered(delay: { _, _ in .milliseconds(20) }) {
            asked += 1
            if asked == 3 { host.mirror.holdUnreadableForTesting(false) }
            return await store.gallerySongsOffTheMain(excludingSongID: "gallery-0")
        }
        XCTAssertEqual(later?.map(\.id), ["gallery-1"])
        XCTAssertGreaterThanOrEqual(asked, 3)
        await library.stopCatalogMirror()
    }
}
