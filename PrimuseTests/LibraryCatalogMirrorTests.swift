import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

@MainActor
final class LibraryCatalogMirrorTests: XCTestCase {
    private var directory: URL!

    override func setUp() async throws {
        try await super.setUp()
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("LibraryCatalogMirror-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        LibraryCatalogHost.importBatchHookForTesting = nil
        LibraryCatalogHost.importBatchSizeForTesting = nil
        LibraryCatalogHost.journalCatchUpMaximumRowsForTesting = nil
        CatalogUpgradeLaunchSession.overrideIDForTesting = nil
        try? FileManager.default.removeItem(at: directory)
        try await super.tearDown()
    }

    private var storeURL: URL { directory.appendingPathComponent("library-songs.sqlite") }
    private var catalogURL: URL { directory.appendingPathComponent("library-catalog.sqlite") }

    static func makeSongs(_ count: Int, prefix: String = "song", sources: [String] = ["src-a", "src-b"]) -> [Song] {
        (0..<count).map { index in
            let sourceID = sources[index % sources.count]
            return Song(
                id: "\(prefix)-\(index)",
                title: "Title \(index)",
                albumTitle: "Album \(index / 4)",
                artistName: index % 5 == 0 ? "Singer \(index % 3)、Guest \(index % 2)" : "Singer \(index % 3)",
                albumArtistName: "Singer \(index % 3)",
                trackNumber: index % 4 + 1,
                discNumber: 1,
                duration: 120 + Double(index),
                fileFormat: .flac,
                filePath: "/Music/\(sourceID)/Album \(index / 4)/\(index).flac",
                sourceID: sourceID,
                genre: index % 2 == 0 ? "Rock" : "Jazz",
                year: 2000 + index % 7,
                coverArtFileName: index % 4 == 0 ? "cover-\(index / 4).jpg" : nil
            )
        }
    }

    static let defaultInputs = LibraryCatalogMirrorInputs(
        grouping: LibraryGroupingConfiguration(unknownArtist: "Unknown Artist"),
        disabledSourceIDs: [],
        sourceNames: ["src-a": "Alpha", "src-b": "Beta"]
    )

    private func assertCatalogMatchesStore(
        _ catalog: LibraryCatalog,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        let scanner = try IncrementalSongStoreScanner(path: storeURL.path)
        var storeSongs: [Song] = []
        var cursor: (orderKey: Int64, id: String)?
        while true {
            let rows = try scanner.rows(after: cursor, limit: 500)
            guard let last = rows.last else { break }
            storeSongs.append(contentsOf: rows.map(\.song))
            cursor = (last.orderKey, last.song.id)
        }
        var catalogIDs: [String] = []
        try catalog.forEachSongIdentity(.everything) { _, id, _ in
            catalogIDs.append(id)
            return true
        }
        XCTAssertEqual(catalogIDs, storeSongs.map(\.id), "library order", file: file, line: line)
        let catalogSongs = try catalog.songs(ids: storeSongs.map(\.id))
        XCTAssertEqual(catalogSongs.map(\.title), storeSongs.map(\.title), "content", file: file, line: line)
        XCTAssertEqual(catalogSongs.map(\.filePath), storeSongs.map(\.filePath), "paths", file: file, line: line)
    }

    // MARK: - Upgrade migration & resume

    func testFirstUpgradeMigrationImportsGroupsAndPromotesCatalogAuthoritative() async throws {
        let store = try IncrementalSongStore(path: storeURL.path)
        let revision = try store.replaceAll(with: Self.makeSongs(40))
        try store.markMigrationCompleted(version: 10)

        LibraryCatalogHost.importBatchSizeForTesting = 7
        let host = LibraryCatalogHost(directory: directory, startDelay: .zero, log: { _ in })
        XCTAssertTrue(host.isUpgradeMigrating)
        host.beginUpgradeMigrationIfNeeded(inputs: Self.defaultInputs, excludingSong: nil)
        await host.mirror.waitUntilIdle()

        let catalog = try XCTUnwrap(host.mirror.readableCatalog)
        XCTAssertTrue(try catalog.isAuthoritative())
        XCTAssertEqual(try catalog.songCount(.everything), 40)
        XCTAssertFalse(try catalog.groupingNeedsRebuild)
        XCTAssertGreaterThan(try catalog.albumKeys(visibleOnly: true).count, 0)
        XCTAssertEqual(try catalog.songsContentRevision(), revision)
        XCTAssertEqual(host.mirror.statistics.importsCompleted, 1)
        XCTAssertFalse(try catalog.hasPendingSortIndexes())
        try assertCatalogMatchesStore(catalog)
        await host.mirror.stop()
    }

    func testUpgradeMigrationResumesFromCursorAfterInterruption() async throws {
        let store = try IncrementalSongStore(path: storeURL.path)
        try store.replaceAll(with: Self.makeSongs(30))
        try store.markMigrationCompleted(version: 10)

        let batches = OSAllocatedCounter()
        LibraryCatalogHost.importBatchSizeForTesting = 5
        LibraryCatalogHost.importBatchHookForTesting = { _ in batches.increment() < 1 }
        let killed = LibraryCatalogHost(directory: directory, startDelay: .zero, log: { _ in })
        killed.beginUpgradeMigrationIfNeeded(inputs: Self.defaultInputs, excludingSong: nil)
        await killed.mirror.waitUntilIdle()
        await killed.mirror.stop()
        XCTAssertEqual(killed.mirror.statistics.importsCompleted, 0)
        XCTAssertNil(killed.mirror.readableCatalog)

        LibraryCatalogHost.importBatchHookForTesting = nil
        let resumed = LibraryCatalogHost(directory: directory, startDelay: .zero, log: { _ in })
        resumed.beginUpgradeMigrationIfNeeded(inputs: Self.defaultInputs, excludingSong: nil)
        await resumed.mirror.waitUntilIdle()
        XCTAssertEqual(resumed.mirror.statistics.importsCompleted, 1)
        XCTAssertEqual(resumed.mirror.statistics.lastImportStartedAt, 10)
        let catalog = try XCTUnwrap(resumed.mirror.readableCatalog)
        XCTAssertEqual(try catalog.songCount(.everything), 30)
        try assertCatalogMatchesStore(catalog)
        await resumed.mirror.stop()
    }

    func testPhaseACatchUpAndDriftResyncPromoteCatalogAuthoritative() async throws {
        let store = try IncrementalSongStore(path: storeURL.path)
        var songs = Self.makeSongs(24)
        let initialRev = try store.replaceAll(with: songs)
        try store.markMigrationCompleted(version: 10)

        // Seed a non-authoritative Phase A catalog that completed import at initialRev.
        do {
            let catalog = try LibraryCatalog(path: catalogURL.path)
            _ = try LibraryCatalogImporter.importIncrementalSongStore(
                at: storeURL.path, into: catalog, batchSize: 10
            )
            try catalog.setGroupingConfiguration(Self.defaultInputs.grouping)
            try catalog.setMirrorMetadata(["storeRevision": String(initialRev)])
            XCTAssertFalse(try catalog.isAuthoritative())
        }

        // Mutate legacy store while Phase A catalog was behind, then upgrade with journal catch-up.
        songs[3].title = "Retitled 3"
        let added = Self.makeSongs(3, prefix: "late")
        let caughtUpRev = try store.apply(upserts: [songs[3]] + added, deletingIDs: [songs[7].id])

        let host = LibraryCatalogHost(directory: directory, startDelay: .zero, log: { _ in })
        XCTAssertTrue(host.isUpgradeMigrating)
        host.beginUpgradeMigrationIfNeeded(inputs: Self.defaultInputs, excludingSong: nil)
        await host.mirror.waitUntilIdle()

        XCTAssertEqual(host.mirror.statistics.journalCatchUps, 1)
        XCTAssertEqual(host.mirror.statistics.resyncs, 0)
        let catalog = try XCTUnwrap(host.mirror.readableCatalog)
        XCTAssertTrue(try catalog.isAuthoritative())
        XCTAssertEqual(try catalog.songCount(.everything), 26)
        XCTAssertEqual(try catalog.song(id: songs[3].id)?.title, "Retitled 3")
        XCTAssertNil(try catalog.song(id: songs[7].id))
        XCTAssertEqual(try catalog.songsContentRevision(), caughtUpRev)
        try assertCatalogMatchesStore(catalog)
        await host.mirror.stop()
    }

    // MARK: - Authoritative writes, replacement, memory release & configuration

    func testAuthoritativeWritesPreserveOrderReplaceAllAndReleaseMemory() async throws {
        let pending = LibraryPendingSongWrites()
        var environment = LibraryCatalogMirrorEnvironment(catalogURL: catalogURL, storeURL: storeURL)
        environment.applyChunkSize = 4
        let mirror = LibraryCatalogMirror(environment: environment, pendingWrites: pending)
        let initialCatalog = try LibraryCatalog(path: catalogURL.path)
        try initialCatalog.markAuthoritative(minimumSongsContentRevision: 0)
        mirror.configureAuthoritativeReady(catalog: initialCatalog, ownerReady: true, pendingWrites: pending)
        mirror.updateInputs(Self.defaultInputs)

        let base = Self.makeSongs(6)
        let seq1 = pending.record(upserts: base)
        mirror.enqueueAuthoritativeApply(upserts: base, deletingIDs: [], renaming: [:], throughSequence: seq1, pendingWrites: pending)

        var extra = Self.makeSongs(3, prefix: "x")
        let seq2 = pending.record(upserts: [extra[0], extra[1]])
        mirror.enqueueAuthoritativeApply(upserts: [extra[0], extra[1]], deletingIDs: [], renaming: [:], throughSequence: seq2, pendingWrites: pending)

        let seq3 = pending.record(upserts: [], deletingIDs: [extra[0].id])
        mirror.enqueueAuthoritativeApply(upserts: [], deletingIDs: [extra[0].id], renaming: [:], throughSequence: seq3, pendingWrites: pending)

        extra[1].title = "Updated x1"
        let seq4 = pending.record(upserts: [extra[0], extra[1], extra[2]], deletingIDs: ["song-2"])
        mirror.enqueueAuthoritativeApply(
            upserts: [extra[0], extra[1], extra[2]], deletingIDs: ["song-2"], renaming: [:],
            throughSequence: seq4, pendingWrites: pending
        )
        await mirror.waitUntilIdle()

        let catalog = try XCTUnwrap(mirror.readableCatalog)
        XCTAssertEqual(try catalog.song(id: extra[1].id)?.title, "Updated x1")
        XCTAssertNil(try catalog.song(id: "song-2"))
        XCTAssertEqual(try catalog.songCount(.everything), 8)

        await mirror.releaseMemoryAndWait()
        XCTAssertEqual(mirror.statistics.memoryReleases, 1)
        XCTAssertEqual(try catalog.song(id: extra[1].id)?.title, "Updated x1")

        let replacement = Self.makeSongs(5, prefix: "snapshot")
        let replaced = await mirror.replaceAllAuthoritativeSongsAndWait(replacement, snapshotImportID: "imp-1", pendingWrites: pending)
        XCTAssertTrue(replaced)
        XCTAssertEqual(try catalog.songCount(.everything), 5)
        XCTAssertEqual(try catalog.mirrorMetadata("snapshot.lastImportID"), "imp-1")
        await mirror.stop()
    }

    func testAuthoritativeWritesYieldToScrollingOnlyUpToTheCap() async throws {
        let scrolling = InteractionFlag()
        let pending = LibraryPendingSongWrites()
        var environment = LibraryCatalogMirrorEnvironment(catalogURL: catalogURL, storeURL: storeURL)
        environment.incrementalApplyGate = { !scrolling.isSet }
        environment.incrementalApplyMaximumPause = .milliseconds(800)
        let mirror = LibraryCatalogMirror(environment: environment, pendingWrites: pending)
        let catalog = try LibraryCatalog(path: catalogURL.path)
        try catalog.markAuthoritative(minimumSongsContentRevision: 0)
        mirror.configureAuthoritativeReady(catalog: catalog, ownerReady: true, pendingWrites: pending)
        mirror.updateInputs(Self.defaultInputs)
        await mirror.waitUntilIdle()

        // Drive applyInteraction via incrementalApplyGate check or direct pause check:
        mirror.applyInteraction.set(true)
        let added = Self.makeSongs(1, prefix: "scroll")[0]
        let startedAt = ContinuousClock.now
        let seq = pending.record(upserts: [added])
        mirror.enqueueAuthoritativeApply(upserts: [added], deletingIDs: [], renaming: [:], throughSequence: seq, pendingWrites: pending)

        try await Task.sleep(for: .milliseconds(300))
        XCTAssertNil(try catalog.song(id: added.id), "write waits while user scrolls")

        await mirror.waitUntilIdle()
        XCTAssertNotNil(try catalog.song(id: added.id), "write lands after pause cap even if scrolling continues")
        XCTAssertGreaterThanOrEqual(ContinuousClock.now - startedAt, .milliseconds(600))
        await mirror.stop()
    }

    func testDisabledSourcesGroupingInputsAndFailedWritePoisoning() async throws {
        let pending = LibraryPendingSongWrites()
        let environment = LibraryCatalogMirrorEnvironment(catalogURL: catalogURL, storeURL: storeURL)
        let mirror = LibraryCatalogMirror(environment: environment, pendingWrites: pending)
        let catalog = try LibraryCatalog(path: catalogURL.path)
        try catalog.markAuthoritative(minimumSongsContentRevision: 0)
        mirror.configureAuthoritativeReady(catalog: catalog, ownerReady: true, pendingWrites: pending)

        let songs = Self.makeSongs(12)
        let seq = pending.record(upserts: songs)
        mirror.enqueueAuthoritativeApply(upserts: songs, deletingIDs: [], renaming: [:], throughSequence: seq, pendingWrites: pending)

        var inputs = Self.defaultInputs
        inputs.disabledSourceIDs = ["src-b"]
        mirror.updateInputs(inputs)
        await mirror.waitUntilIdle()
        XCTAssertEqual(try catalog.songCount(.visible), 6)
        XCTAssertEqual(try catalog.songCount(.everything), 12)

        inputs.disabledSourceIDs = []
        inputs.grouping = LibraryGroupingConfiguration(unknownArtist: "Unknown Artist", genreSeparators: [.slash, .comma])
        mirror.updateInputs(inputs)
        await mirror.waitUntilIdle()
        XCTAssertEqual(try catalog.songCount(.visible), 12)
        XCTAssertEqual(catalog.groupingConfiguration, inputs.grouping)

        // Invalid NUL identifier triggers write failure & poisons mirror cleanly.
        let broken = Song(id: "bad\u{0}id", title: "Broken", fileFormat: .mp3, filePath: "/b.mp3", sourceID: "src-a")
        mirror.enqueueAuthoritativeApply(upserts: [broken], deletingIDs: [], renaming: [:], throughSequence: nil, pendingWrites: pending)
        await mirror.waitUntilIdle()
        XCTAssertEqual(mirror.statistics.failures, 1)
        XCTAssertNil(mirror.readableCatalog)
        await mirror.stop()
    }
}

final class OSAllocatedReadabilityLog: @unchecked Sendable {
    private let lock = NSLock()
    private var log: [Bool] = []

    var values: [Bool] { lock.withLock { log } }

    func append(_ readable: Bool) {
        lock.withLock { log.append(readable) }
    }
}

final class OSAllocatedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    func increment() -> Int {
        lock.withLock {
            defer { value += 1 }
            return value
        }
    }
}
