#if os(tvOS)
import Foundation
import os
import PrimuseKit
import XCTest
@testable import PrimuseTV

/// 装快照前读电视扫过的歌,途中目录可读不可读变来变去:给出来的一定是整份,给不了整份就不给。
@MainActor
final class TVScannedSongsReadTests: XCTestCase {
    private struct Television {
        let directory: URL
        let defaultsName: String
        let library: MusicLibrary
        let store: TVStore
        let mirror: LibraryCatalogMirror
        let songIDs: Set<String>

        /// 两个电视扫过的源,各有这么多首。
        @MainActor
        init(first: Int, second: Int) async throws {
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("TVScannedSongsRead-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let defaultsName = "TVScannedSongsRead.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsName))
            let sources = SourcesStore(storageDirectoryURL: directory)
            let library = MusicLibrary(storageDirectory: directory)
            for id in ["scanned-a", "scanned-b"] { try sources.addDurably(MusicSource(id: id, name: id, type: .local)) }
            defaults.set(["scanned-a", "scanned-b"], forKey: "tv.scannedSourceIDs")
            let songs = [("scanned-a", first), ("scanned-b", second)].flatMap { sourceID, count in
                (0..<count).map { index in
                    Song(id: "\(sourceID)-\(index)", title: "Track \(index)", fileFormat: .mp3,
                         filePath: "/Music/\(index).mp3", sourceID: sourceID)
                }
            }
            library.addSongs(songs)
            await library.waitForCatalogMirror()
            store = TVStore(sourcesStore: sources, library: library, defaults: defaults,
                            sessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json")))
            await library.waitForCatalogMirror()
            mirror = try XCTUnwrap(library.catalogHost?.mirror)
            (self.directory, self.defaultsName, self.library) = (directory, defaultsName, library)
            songIDs = Set(songs.map(\.id))
        }

        func cleanup() {
            LibraryCatalogWalks.betweenBatches.withLock { $0 = nil }
            UserDefaults.standard.removePersistentDomain(forName: defaultsName)
        }
    }

    /// 读不了的时候来了一份配置(音乐源改名这样的小事),工作队列应用完就又读得了了:这时读到的是整份。
    func testAConfigurationArrivingWhileUnreadableMakesTheWholeListReadableAgain() async throws {
        let tv = try await Television(first: 3, second: 2)
        defer { tv.cleanup() }
        tv.mirror.setReadable(false)
        XCTAssertNil(tv.mirror.caughtUpCatalog)
        tv.library.updateCatalogSourceNames(["scanned-a": "Renamed once", "scanned-b": "scanned-b"])
        await tv.mirror.waitUntilIdle()
        XCTAssertNotNil(tv.mirror.caughtUpCatalog, "The mirror's own worker made it readable")
        let whole = await tv.store.locallyScannedSongs(settle: .milliseconds(300))
        XCTAssertEqual(whole.map { Set($0.map(\.id)) }, tv.songIDs)

        // 按住不放时,同样的配置改不回来,也就不答。
        tv.mirror.holdUnreadableForTesting(true)
        tv.library.updateCatalogSourceNames(["scanned-a": "Renamed twice", "scanned-b": "scanned-b"])
        await tv.mirror.waitUntilIdle()
        XCTAssertNil(tv.mirror.caughtUpCatalog)
        let unreadable = await tv.store.locallyScannedSongs(settle: .milliseconds(300))
        XCTAssertNil(unreadable)
        tv.mirror.holdUnreadableForTesting(false)
        let again = await tv.store.locallyScannedSongs(settle: .seconds(5))
        XCTAssertEqual(again.map { Set($0.map(\.id)) }, tv.songIDs)
    }

    /// 读到两批之间,目录变得读不了、又马上读得了:开头结尾看着都可读,也不把这次读到的当整份交出去。
    func testReadabilityFlippingWhileTheListIsReadGivesNoListAtAll() async throws {
        let tv = try await Television(first: LibraryScale.importBatchSize * 2 + 10, second: 10)
        defer { tv.cleanup() }
        let mirror = tv.mirror
        let flips = OSAllocatedUnfairLock(initialState: 0)
        LibraryCatalogWalks.betweenBatches.withLock {
            $0 = LibraryCatalogWalks.Pause {
                mirror.setReadable(false)
                mirror.setReadable(true)
                flips.withLock { $0 += 1 }
            }
        }
        let flipped = await tv.store.locallyScannedSongs(settle: .seconds(5))
        LibraryCatalogWalks.betweenBatches.withLock { $0 = nil }
        XCTAssertGreaterThanOrEqual(flips.withLock { $0 }, 2, "fixture: the read spans several batches")
        XCTAssertNotNil(mirror.caughtUpCatalog)
        XCTAssertNil(flipped)
        let whole = await tv.store.locallyScannedSongs(settle: .seconds(5))
        XCTAssertEqual(whole.map { Set($0.map(\.id)) }, tv.songIDs)
    }
}
#endif
