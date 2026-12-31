#if os(tvOS)
import Foundation
import os
import PrimuseKit
import XCTest
@testable import PrimuseTV

/// 与 `installSnapshot` 相同的前半段:等目录落定,把电视扫过的歌抄进新快照;只算,不落盘。
@MainActor
enum TVSnapshotCopy {
    /// 抄进新快照的歌;nil 是这次不装。
    static func songIDs(
        _ store: TVStore, sources: SourcesStore, directory: URL, settle: Duration
    ) async throws -> Set<String>? {
        guard let preserved = await store.settledLocallyScannedCatalogForSnapshot(settle: settle) else { return nil }
        let encoder = LibrarySnapshotSync.makeSnapshotEncoder()
        let local = try sources.validatedSourcesForSnapshot()
        let payload = LANSyncPayload(
            libraryGz: LibrarySnapshotSync.gzip(try encoder.encode(MusicLibrary.Snapshot(songs: [], playlists: []))),
            sourcesGz: LibrarySnapshotSync.gzip(try encoder.encode(local)),
            credentials: CredentialBundle()
        )
        let plan = await Task.detached {
            LibrarySnapshotSync.shared.prepareTVPayloadInstall(
                payload, credentialReference: nil, fromCloud: true,
                preservingCatalogURL: preserved.catalogURL, preservingSourceIDs: preserved.sourceIDs, localSources: local,
                hasExistingRadioStations: true, destinationDirectory: directory
            )
        }.value
        guard let plan, store.isStillSettled(preserved) else { return nil }
        let data = try XCTUnwrap(plan.files[directory.appendingPathComponent("library-cache.json")])
        let snapshot = try LibrarySnapshotSync.makeSnapshotDecoder().decode(MusicLibrary.Snapshot.self, from: data)
        return Set(snapshot.songs.map(\.id))
    }
}

/// 装快照前抄电视扫过的歌,途中目录可读不可读变来变去:抄进去的一定是整份,抄不全这次就不装。
@MainActor
final class TVScannedSongsReadTests: XCTestCase {
    func testCatalogProbeSurvivesRelaunchWithoutAdvancingAppliedRevision() throws {
        let suite = "TVProbe-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let source = MusicSource(id: "abs", name: "Books", type: .audiobookshelf, host: "books.invalid")
        let date = Date(timeIntervalSince1970: 1_800_000_000.8)
        TVServerCatalogMarker.recordProbe(for: source, in: defaults, at: date)
        let reopened = try XCTUnwrap(UserDefaults(suiteName: suite))
        XCTAssertTrue(TVServerCatalogMarker.load(from: reopened).isEmpty)
        for changed in [true, false] {
            XCTAssertTrue(TVServerCatalogMarker.shouldDefer(source, marker: nil, changed: changed,
                                                           defaults: reopened, now: date.addingTimeInterval(30)))
            XCTAssertFalse(TVServerCatalogMarker.shouldDefer(source, marker: nil, changed: changed,
                                                            defaults: reopened, now: date.addingTimeInterval(900)))
        }
        let marker = TVServerCatalogMarker(identityFingerprint: ServerCatalogAutoRefreshPolicy.routeIndependentIdentity(for: source),
                                           contentRevision: "applied", lastCheckedAt: date)
        TVServerCatalogMarker.persist([source.id: marker], to: defaults)
        let applied = TVServerCatalogMarker.load(from: reopened)[source.id]
        XCTAssertFalse(TVServerCatalogMarker.shouldDefer(source, marker: applied, changed: true, defaults: reopened, now: date))
        XCTAssertTrue(TVServerCatalogMarker.shouldDefer(source, marker: applied, changed: false, defaults: reopened, now: date))
        TVServerCatalogMarker.forgetProbe(source.id, in: defaults)
        XCTAssertFalse(TVServerCatalogMarker.shouldDefer(source, marker: nil, changed: false, defaults: reopened, now: date))
    }

    private struct Television {
        let directory: URL
        let defaultsName: String
        let library: MusicLibrary
        let sources: SourcesStore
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
            (self.directory, self.defaultsName, self.library, self.sources) = (directory, defaultsName, library, sources)
            songIDs = Set(songs.map(\.id))
        }

        @MainActor
        func copiedSongIDs(settle: Duration) async throws -> Set<String>? {
            try await TVSnapshotCopy.songIDs(store, sources: sources, directory: directory, settle: settle)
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
        let whole = try await tv.copiedSongIDs(settle: .milliseconds(300))
        XCTAssertEqual(whole, tv.songIDs)

        // 按住不放时,同样的配置改不回来,也就不答。
        tv.mirror.holdUnreadableForTesting(true)
        tv.library.updateCatalogSourceNames(["scanned-a": "Renamed twice", "scanned-b": "scanned-b"])
        await tv.mirror.waitUntilIdle()
        XCTAssertNil(tv.mirror.caughtUpCatalog)
        let unreadable = try await tv.copiedSongIDs(settle: .milliseconds(300))
        XCTAssertNil(unreadable)
        tv.mirror.holdUnreadableForTesting(false)
        let again = try await tv.copiedSongIDs(settle: .seconds(5))
        XCTAssertEqual(again, tv.songIDs)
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
        let flipped = try await tv.copiedSongIDs(settle: .seconds(5))
        LibraryCatalogWalks.betweenBatches.withLock { $0 = nil }
        XCTAssertGreaterThanOrEqual(flips.withLock { $0 }, 2, "fixture: the read spans several batches")
        XCTAssertNotNil(mirror.caughtUpCatalog)
        XCTAssertNil(flipped)
        let whole = try await tv.copiedSongIDs(settle: .seconds(5))
        XCTAssertEqual(whole, tv.songIDs)
    }
}
#endif
