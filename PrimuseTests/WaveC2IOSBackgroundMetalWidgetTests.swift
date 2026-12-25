#if os(iOS)
import CoreGraphics
import ImageIO
import MetalKit
import os
import PrimuseKit
import UniformTypeIdentifiers
import XCTest
@testable import Primuse

@MainActor
final class WaveC2IOSBackgroundMetalWidgetTests: XCTestCase {
    func testGramophoneRendererBlocksMetalWorkWhenBackgroundedOrHidden() {
        let renderer = GramophoneRenderer()
        var appActive = true
        renderer.isApplicationActive = { appActive }

        XCTAssertTrue(renderer.canSubmitMetalWork(isVisible: true))
        XCTAssertFalse(renderer.canSubmitMetalWork(isVisible: false))

        renderer.handleApplicationBecameInactive()
        XCTAssertTrue(renderer.isBackgrounded)
        XCTAssertFalse(renderer.canSubmitMetalWork(isVisible: true))

        appActive = false
        renderer.handleApplicationBecameActive()
        XCTAssertFalse(renderer.canSubmitMetalWork(isVisible: true))

        appActive = true
        renderer.handleApplicationBecameActive()
        XCTAssertTrue(renderer.canSubmitMetalWork(isVisible: true))

        renderer.stop()
        XCTAssertTrue(renderer.isStopped)
        XCTAssertFalse(renderer.canSubmitMetalWork(isVisible: true))
    }

    func testIOSWidgetCoverPublisherWritesAtomicallyOffMainAndPrunesStaleAlbums() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("WaveC2IOSWidget-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let staleFile = dir.appendingPathComponent("widget_album_stale_old.jpg")
        try Data("stale".utf8).write(to: staleFile)

        let pngData = try makePNGData(width: 120, height: 180)
        let song = Song(
            id: "book-song-1",
            title: "Chapter 1",
            albumTitle: "Book Album",
            duration: 120,
            fileFormat: .m4a,
            filePath: "/books/ch1.m4b",
            sourceID: "local-source"
        )
        let albumEntry = RecentAlbumEntry(
            id: "album-keep",
            title: "Book Album",
            artistName: "Author",
            coverImageName: "widget_album_keep.jpg",
            albumID: nil,
            songID: song.id
        )

        let ranOffMainThread = OSAllocatedUnfairLock(initialState: false)
        let publisher = IOSWidgetCoverPublisher(
            executeSync: { job in
                ranOffMainThread.withLock { $0 = !Thread.isMainThread }
                return IOSWidgetCoverPublisher.performSync(
                    job,
                    in: dir,
                    readCoverData: { _ in pngData },
                    readCoverIdentity: { _ in "rev-1" },
                    recordAlbum: { _ in true },
                    loadAlbums: { [albumEntry] }
                )
            },
            executeClear: {
                IOSWidgetCoverPublisher.performClear(in: dir)
            }
        )

        let completed = expectation(description: "cover sync completes")
        var deliveredResult: IOSWidgetCoverResult?
        let job = IOSWidgetCoverJob(
            sequence: 1,
            song: song,
            coverKey: "key-1",
            fileName: "widget_cover.png",
            pixelSize: 200,
            keepsWholeCover: true,
            appleMusicArtworkData: nil,
            recentAlbumEntry: albumEntry,
            previousAlbumCoverContent: nil
        )
        await publisher.enqueueSync(job) { result in
            deliveredResult = result
            completed.fulfill()
        }
        await fulfillment(of: [completed], timeout: 5)

        XCTAssertTrue(ranOffMainThread.withLock { $0 }, "iOS widget blur and disk write must run off @MainActor")
        XCTAssertEqual(deliveredResult?.coverName, "widget_cover.png")
        XCTAssertTrue(deliveredResult?.recentAlbumsChanged == true)

        let files = Set(try FileManager.default.contentsOfDirectory(atPath: dir.path))
        XCTAssertEqual(files, Set(["widget_cover.png", "widget_album_keep.jpg"]))
        XCTAssertFalse(FileManager.default.fileExists(atPath: staleFile.path))
    }

    func testRetryNowPlayingArtworkClearsWidgetCoverKeyWithoutBumpingCoverRevision() {
        let player = AudioPlayerService(activateAudioSession: { _ in })
        let song = Song(
            id: "retry-artwork-song-\(UUID().uuidString)",
            title: "Retry Track",
            duration: 180,
            fileFormat: .flac,
            filePath: "/music/retry.flac",
            sourceID: "local-source"
        )
        player.currentSong = song
        player.lastWidgetCoverKey = "stale-cover-key"
        let revisionBefore = player.coverRevision

        player.retryNowPlayingArtwork(afterCachingSongID: song.id)

        XCTAssertNil(player.lastWidgetCoverKey, "Artwork cache notification must invalidate widget cover deduplication key")
        XCTAssertEqual(player.coverRevision, revisionBefore, "retryNowPlayingArtwork must not bump coverRevision")
    }

    func testBackgroundGPURenderGateFailsClosedWhenInitializedOffMainAndHonorsBackgroundState() async {
        let backgroundFlag = AppBackgroundState(isSet: true)
        let allowedOffMain = await Task.detached {
            let gate = BackgroundGPURenderGate(backgroundState: backgroundFlag)
            return gate.allowsGPURendering
        }.value
        XCTAssertFalse(allowedOffMain, "Off-main initialization while backgrounded must fail closed to software rendering")
    }

    private func makePNGData(width: Int, height: Int) throws -> Data {
        let context = try XCTUnwrap(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(red: 0.7, green: 0.3, blue: 0.2, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = try XCTUnwrap(context.makeImage())
        let out = NSMutableData()
        let dest = try XCTUnwrap(CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return out as Data
    }
}
#endif
