#if os(iOS)
import CoreGraphics
import ImageIO
import MetalKit
import os
import PrimuseKit
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import XCTest
@testable import Primuse

@MainActor
final class WaveC2IOSBackgroundMetalWidgetTests: XCTestCase {
    func testWidgetPlaybackSampleKeepsWordTimedLyricsOnTheSameClockBetweenEngineTicks() throws {
        let player = AudioPlayerService(activateAudioSession: { _ in })
        player.isSystemAudioPlaybackActive = true
        player.duration = 60
        player.isPlaying = true
        defer { player.isPlaying = false }
        player.currentTime = 8
        let anchor = player.currentTimeAnchor
        let now = anchor.addingTimeInterval(0.4)
        let sample = player.widgetClockSample(at: now, includesProgress: true)
        XCTAssertEqual(sample.position, 8.4, accuracy: 0.0001)
        XCTAssertEqual(player.widgetClockSample(at: now, includesProgress: false).position, 0)
        let lyrics = LyricsContentParser.parseText("""
        [00:08.00]<00:08.00>远<00:08.20>岸<00:08.35>
        [00:08.45]<00:08.45>新<00:08.60>月<00:08.85>
        [00:09.10]<00:09.10>桥<00:09.30>灯<00:09.50>
        """)
        let lines = WidgetLyricsPresentationPolicy.displayLines(lyrics)
        XCTAssertEqual(lines.count, 3)
        XCTAssertEqual(WidgetLyricsPresentationPolicy.handoffLookahead(for: lyrics), 0.1)
        let snapshot = LyricsSnapshot(songID: "river", title: "河畔", artist: "山谷", coverImageName: nil,
                                      lines: lines, anchorIndex: 0, playbackPosition: 8, isPlaying: true, updatedAt: anchor)
        let playback = PlaybackState(currentSongID: "river", isPlaying: sample.playing,
                                     currentTime: sample.position, duration: 60, updatedAt: now, playbackRate: sample.rate)
        let aligned = try XCTUnwrap(WidgetLyricsPresentationPolicy.snapshotAlignedWithPlayback(snapshot, playback: playback))
        let timeline = WidgetLyricsPresentationPolicy.timeline(for: aligned, from: now)
        XCTAssertEqual(timeline.entries.map(\.index), [1, 2])
        let next = try XCTUnwrap(timeline.entries.last)
        XCTAssertEqual(
            next.date.timeIntervalSince(anchor),
            1.0 - WidgetLyricsPresentationPolicy.timelineDeliveryLead,
            accuracy: 0.0001
        )
        let initialState = PlaybackState(currentSongID: "river", isPlaying: true, currentTime: 0, duration: 60, updatedAt: anchor)
        let restartedState = PlaybackState(
            currentSongID: "river",
            isPlaying: true,
            currentTime: 0,
            duration: 60,
            updatedAt: anchor.addingTimeInterval(15)
        )
        XCTAssertNotEqual(
            AudioPlayerService.widgetTimelineSignature(for: initialState),
            AudioPlayerService.widgetTimelineSignature(for: restartedState)
        )
        player.isPlaying = false
        player.currentTime = 18
        let paused = player.widgetClockSample(at: player.currentTimeAnchor.addingTimeInterval(0.4), includesProgress: true)
        XCTAssertFalse(paused.playing)
        XCTAssertEqual(paused.position, 18)
    }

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

    /// 剧场的角色、背景还在后台读和画时清了缓存（退到后台、内存警告）：不留下，但照样交给等着的舞台。
    func testTheaterPicturesFinishedAfterAPurgeStillReachTheStage() async throws {
        ImmersiveWatercolorCaches.purgeAll()
        let character = Task { await ImmersiveTheaterPuppetLibrary.load(.yuanyin) }
        let backdrop = Task {
            await ImmersiveTheaterBackdropCache.paint(ImmersiveTheaterBackdropSpec(
                template: .night, variant: 0, seed: 7,
                world: ImmersiveTheaterWorld(width: 640, height: 360, floor: 300, spread: 150),
                primary: ImmersiveTheaterRGB(0.3, 0.4, 0.7), secondary: ImmersiveTheaterRGB(0.8, 0.5, 0.3), pixelWidth: 160
            ))
        }
        // 两件事都开始了再清。
        for _ in 0..<5 { await Task.yield() }
        ImmersiveWatercolorCaches.purgeAll()

        let loaded = await character.value
        let painted = await backdrop.value
        XCTAssertNotNil(loaded)
        XCTAssertNotNil(painted)
        XCTAssertEqual(ImmersiveTheaterPuppetLibrary.cachedCount, 0)
        XCTAssertEqual(ImmersiveTheaterBackdropCache.cachedCount, 0)
    }

    /// 画着的行自己攥着勾选状态：滚过再多行，前面还画着的行「全选」时照样打勾。
    func testMountedRowsKeepTheirSelectionStateAfterManyOthersPassed() throws {
        let selection = SongSelectionModel(maxRetainedMemberships: 4, maxRetainedGroupMemberships: 4)
        selection.activate()
        let ids = (0..<20).map { "row-\($0)" }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        autoreleasepool {
            window.rootViewController = UIHostingController(rootView: VStack(spacing: 0) {
                ForEach(ids, id: \.self) { id in
                    Text(verbatim: id).frame(height: 20).songSelectable(songID: id, selection: selection, orderedIDs: { ids })
                }
            })
            window.isHidden = false
            window.layoutIfNeeded()
        }
        // 又滚过一批别的行：模型只留最近四个，这二十行只能靠自己攥着。
        autoreleasepool {
            for index in 0..<40 { _ = selection.membership(for: "passed-\(index)") }
        }
        XCTAssertFalse(selection.keepsMembership(for: "passed-0"), "Rows that left the screen are released")
        XCTAssertEqual(ids.filter { !selection.keepsMembership(for: $0) }, [], "A row on screen must keep its own state")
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
