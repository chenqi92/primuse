import Foundation
import PrimuseKit
import SQLite3
import XCTest
@testable import Primuse

@MainActor
final class LibraryCatalogMirrorTests: XCTestCase {
    private var directory: URL!
    private var mirrors: [LibraryCatalogMirror] = []

    override func setUp() async throws {
        try await super.setUp()
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("LibraryCatalogMirror-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // 测试机自己可能正热着或省着电:默认当作没有。
        LibraryCatalogHost.deviceIsConstrainedForTesting = { false }
    }

    override func tearDown() async throws {
        LibraryCatalogHost.importBatchHookForTesting = nil
        LibraryCatalogHost.importBatchSizeForTesting = nil
        LibraryCatalogHost.journalCatchUpMaximumRowsForTesting = nil
        LibraryCatalogHost.deviceIsConstrainedForTesting = nil
        CatalogUpgradeLaunchSession.overrideIDForTesting = nil
        for mirror in mirrors { await Self.stopAndClose(mirror) }
        mirrors = []
        try? FileManager.default.removeItem(at: directory)
        try await super.tearDown()
    }

    /// 登记一个镜像:删目录之前由 `tearDown` 关掉它到目录文件的每一条连接。
    @discardableResult
    func closingInTearDown(_ mirror: LibraryCatalogMirror) -> LibraryCatalogMirror {
        mirrors.append(mirror)
        return mirror
    }

    /// 停写不关连接,连接要等镜像释放才关;而 `stop()`、`waitUntilIdle()` 都是在工作队列的一块代码里叫醒用例的,那时那块代码还拿着
    /// 镜像。用例接着就删目录的话,连接可能还开着。所以不靠释放,直接关。后台的索引检查自己另开一条,先等它关上。
    private static func stopAndClose(_ mirror: LibraryCatalogMirror) async {
        await mirror.stop()
        await mirror.waitForLocalizedIndexVerificationForTesting()
        mirror.lock.withLock { mirror.state.catalog }?.close()
    }

    var storeURL: URL { directory.appendingPathComponent("library-songs.sqlite") }
    var catalogURL: URL { directory.appendingPathComponent("library-catalog.sqlite") }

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
        closingInTearDown(host.mirror)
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

    /// 本地化排序索引的验证在镜像自己的后台队列上做(不占写入用的工作队列),目录空闲后做一次、记下来,不再重复。
    func testLocalizedIndexesAreVerifiedInTheBackgroundOnceTheCatalogIsIdle() async throws {
        let store = try IncrementalSongStore(path: storeURL.path)
        try store.replaceAll(with: Self.makeSongs(40))
        try store.markMigrationCompleted(version: 10)

        let lines = OSAllocatedLogLines()
        let host = LibraryCatalogHost(directory: directory, startDelay: .zero, log: { lines.append($0) })
        closingInTearDown(host.mirror)
        host.beginUpgradeMigrationIfNeeded(inputs: Self.defaultInputs, excludingSong: nil)
        await host.mirror.waitUntilIdle()
        let catalog = try XCTUnwrap(host.mirror.readableCatalog)

        let deadline = ContinuousClock.now + .seconds(20)
        while try catalog.needsLocalizedIndexVerification(), ContinuousClock.now < deadline {
            await host.mirror.waitForLocalizedIndexVerificationForTesting()
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertFalse(try catalog.needsLocalizedIndexVerification(), "verified once in the background")
        // 新建的空目录本身不欠验证;欠的是整库导入之后补建出来的索引 —— 这一遍确实跑过。
        XCTAssertEqual(lines.values.filter { $0.contains("catalog localized indexes verified") }.count, 1)
        XCTAssertTrue(try catalog.quarantinedLocalizedIndexNames().isEmpty, "indexes that verify cleanly are kept")
        XCTAssertFalse(try catalog.hasPendingIndexMaintenance())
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
        closingInTearDown(killed.mirror)
        killed.beginUpgradeMigrationIfNeeded(inputs: Self.defaultInputs, excludingSong: nil)
        await killed.mirror.waitUntilIdle()
        await killed.mirror.stop()
        XCTAssertEqual(killed.mirror.statistics.importsCompleted, 0)
        XCTAssertNil(killed.mirror.readableCatalog)

        LibraryCatalogHost.importBatchHookForTesting = nil
        let resumed = LibraryCatalogHost(directory: directory, startDelay: .zero, log: { _ in })
        closingInTearDown(resumed.mirror)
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
        closingInTearDown(host.mirror)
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
        let mirror = closingInTearDown(LibraryCatalogMirror(environment: environment, pendingWrites: pending))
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
        XCTAssertGreaterThanOrEqual(mirror.statistics.committedWriteChunks, 3)
        XCTAssertEqual(pending.pendingCount, 0)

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
        let mirror = closingInTearDown(LibraryCatalogMirror(environment: environment, pendingWrites: pending))
        let catalog = try LibraryCatalog(path: catalogURL.path)
        try catalog.markAuthoritative(minimumSongsContentRevision: 0)
        mirror.configureAuthoritativeReady(catalog: catalog, ownerReady: true, pendingWrites: pending)
        mirror.updateInputs(Self.defaultInputs)
        await mirror.waitUntilIdle()

        // 用户开始滑动:闸门与标志一起设。只设标志不设闸门的话,任何一次延后维护的重试都会按闸门(「允许」)把标志
        // 重新清掉,写入在 300 ms 之前就落下(构建机负载高时偶发)。
        scrolling.set(true)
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
        let mirror = closingInTearDown(LibraryCatalogMirror(environment: environment, pendingWrites: pending))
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

    // MARK: - A scroll that was going on when the library became ready

    /// 持有方:在不在滑由用例说了算,数一数被问了几次。
    private final class ScrollingOwner: LibraryCatalogOwner {
        var isScrolling = true
        private(set) var asks = 0

        func catalogWorkAllowed() -> Bool { !isScrolling }
        func catalogIncrementalApplyAllowed() -> Bool {
            asks += 1
            return !isScrolling
        }
        func catalogReadabilityDidChange(_ readable: Bool) {}
    }

    /// 备好一份不欠索引维护的空目录:欠着的话,维护的重试自己会去问在不在滑,看不出写入这条路有没有问。
    private func prepareSettledCatalog() async throws {
        let (mirror, _, catalog) = try makeWriteRetryMirror(backoff: []) {}
        await mirror.waitUntilIdle()
        try await waitForIndexMaintenance(mirror, catalog)
        XCTAssertFalse(try catalog.hasPendingIndexMaintenance())
        await Self.stopAndClose(mirror)
    }

    /// 曲库就绪那一刻在滑,标记就举起来了。滑动停下以后要有人重新问:没人问的话它一直举着,之后每笔写入都白等一秒。
    func testAScrollDuringStartupStopsHoldingBackWritesOnceItEnds() async throws {
        try await prepareSettledCatalog()
        let owner = ScrollingOwner()
        let host = LibraryCatalogHost(directory: directory, startDelay: .zero, ownerReadyAtInit: false, log: { _ in })
        closingInTearDown(host.mirror)
        host.link.owner = owner
        host.ownerBecameReady()
        host.mirror.start()
        await host.mirror.waitUntilIdle()
        XCTAssertTrue(host.mirror.applyInteraction.isSet, "the library became ready in the middle of a scroll")

        var songs = Self.makeSongs(6, prefix: "scroll")[...]
        func writeNextSong() async throws {
            let song = try XCTUnwrap(songs.popFirst())
            let seq = host.pendingWrites.record(upserts: [song])
            host.mirror.enqueueAuthoritativeApply(
                upserts: [song], deletingIDs: [], renaming: [:], throughSequence: seq, pendingWrites: host.pendingWrites
            )
            await host.mirror.waitUntilIdle()
            XCTAssertNotNil(try host.mirror.readableCatalog?.song(id: song.id), "every write lands, scrolling or not")
        }

        try await writeNextSong()
        XCTAssertTrue(host.mirror.applyInteraction.isSet, "still scrolling: the next write gives way too")

        // 停下来以后头几笔里就该问到,标记放下;不量一笔等了多久。
        owner.isScrolling = false
        let asksBefore = owner.asks
        while host.mirror.applyInteraction.isSet, !songs.isEmpty { try await writeNextSong() }
        XCTAssertFalse(host.mirror.applyInteraction.isSet, "the scroll ended, yet writes still give way to it")
        XCTAssertFalse(host.mirror.interaction.isSet, "and so does the work that waits for a quiet moment")
        XCTAssertGreaterThan(owner.asks, asksBefore, "the library was asked again")
        await host.mirror.stop()
    }

    /// 标记举着、问题一直没人答(主线程正忙)的镜像;`asked` 在问到时兑现,多问一次就算失败。
    private func makeUnansweredMirror(
        maximumPause: Duration
    ) async throws -> (mirror: LibraryCatalogMirror, pending: LibraryPendingSongWrites, asked: XCTestExpectation, answer: () -> Void) {
        try await prepareSettledCatalog()
        let asked = expectation(description: "asked whether the user is still scrolling")
        asked.assertForOverFulfill = true
        let (answers, answer) = AsyncStream.makeStream(of: Void.self)
        let pending = LibraryPendingSongWrites()
        var environment = LibraryCatalogMirrorEnvironment(catalogURL: catalogURL, storeURL: storeURL)
        environment.incrementalApplyMaximumPause = maximumPause
        environment.incrementalApplyGate = {
            asked.fulfill()
            for await _ in answers {}
            return true
        }
        let mirror = closingInTearDown(LibraryCatalogMirror(environment: environment, pendingWrites: pending))
        let catalog = try LibraryCatalog(path: catalogURL.path)
        try catalog.markAuthoritative(minimumSongsContentRevision: 0)
        mirror.configureAuthoritativeReady(catalog: catalog, ownerReady: true, pendingWrites: pending)
        await mirror.waitUntilIdle()
        mirror.primeInteractionFlags(workAllowed: true, applyAllowed: false)
        return (mirror, pending, asked, { answer.finish() })
    }

    /// 写入不等回答:没人答也照样到上限就落,这期间只问一次。
    func testAnUnansweredScrollQuestionDoesNotHoldTheWritePastTheCap() async throws {
        let (mirror, pending, asked, answer) = try await makeUnansweredMirror(maximumPause: .milliseconds(400))
        defer { answer() }
        let song = Self.makeSongs(1, prefix: "unanswered")[0]
        let seq = pending.record(upserts: [song])
        mirror.enqueueAuthoritativeApply(upserts: [song], deletingIDs: [], renaming: [:], throughSequence: seq, pendingWrites: pending)
        await mirror.waitUntilIdle()

        XCTAssertNotNil(try mirror.readableCatalog?.song(id: song.id), "the write landed without an answer")
        XCTAssertEqual(pending.pendingCount, 0)
        await fulfillment(of: [asked], timeout: 10)
        XCTAssertTrue(mirror.applyInteraction.isSet, "no answer yet: nothing lowered the mark")
        await mirror.stop()
    }

    /// 让路途中停下:马上放弃这一笔,不等回答、也不等到上限。
    func testStoppingWhileAWriteGivesWayWaitsForNeitherTheAnswerNorTheCap() async throws {
        let (mirror, pending, asked, answer) = try await makeUnansweredMirror(maximumPause: .seconds(600))
        defer { answer() }
        let song = Self.makeSongs(1, prefix: "stopped")[0]
        let seq = pending.record(upserts: [song])
        mirror.enqueueAuthoritativeApply(upserts: [song], deletingIDs: [], renaming: [:], throughSequence: seq, pendingWrites: pending)
        // 问到了,这一笔就在让路的循环里。
        await fulfillment(of: [asked], timeout: 10)

        await mirror.stop()
        let reopened = try LibraryCatalog(path: catalogURL.path)
        defer { reopened.close() }
        XCTAssertNil(try reopened.song(id: song.id), "a stopped write is given up, not forced through")
        XCTAssertEqual(pending.pendingCount, 1, "and it is not reported as written")
    }

    // MARK: - Transient write errors are retried before the mirror gives up

    private func makeWriteRetryMirror(
        backoff: [Duration],
        ownerReady: Bool = true,
        log: @escaping @Sendable (String) -> Void = { _ in },
        hook: @escaping @Sendable () throws -> Void
    ) throws -> (mirror: LibraryCatalogMirror, pending: LibraryPendingSongWrites, catalog: LibraryCatalog) {
        let pending = LibraryPendingSongWrites()
        var environment = LibraryCatalogMirrorEnvironment(catalogURL: catalogURL, storeURL: storeURL)
        environment.writeRetryBackoff = backoff
        environment.log = log
        environment.authoritativeWriteHook = hook
        let mirror = closingInTearDown(LibraryCatalogMirror(environment: environment, pendingWrites: pending))
        let catalog = try LibraryCatalog(path: catalogURL.path)
        try catalog.markAuthoritative(minimumSongsContentRevision: 0)
        mirror.configureAuthoritativeReady(catalog: catalog, ownerReady: ownerReady, pendingWrites: pending)
        return (mirror, pending, catalog)
    }

    func testTransientWriteErrorIsRetriedInOrderAndAcknowledgesTheOverlay() async throws {
        let calls = OSAllocatedCounter()
        let (mirror, pending, catalog) = try makeWriteRetryMirror(backoff: [.seconds(3), .seconds(1)]) {
            if calls.increment() == 0 { throw LibraryCatalogWriteFailure.makeTransientErrorForTesting() }
        }
        let first = Self.makeSongs(2, prefix: "first")
        let second = Self.makeSongs(1, prefix: "second")
        let seq1 = pending.record(upserts: first)
        mirror.enqueueAuthoritativeApply(upserts: first, deletingIDs: [], renaming: [:], throughSequence: seq1, pendingWrites: pending)
        try await Task.sleep(for: .milliseconds(100))
        // 重试等待期间:目录还没写,覆盖层照常回答排队的行,目录读者没有被停掉。
        XCTAssertEqual(pending.pendingCount, 2, "both rows are still answered from the overlay")
        XCTAssertNil(try catalog.song(id: first[0].id))
        XCTAssertNotNil(mirror.readableCatalog)
        let seq2 = pending.record(upserts: second, deletingIDs: [first[1].id])
        mirror.enqueueAuthoritativeApply(
            upserts: second, deletingIDs: [first[1].id], renaming: [:], throughSequence: seq2, pendingWrites: pending
        )
        await mirror.waitUntilIdle()

        XCTAssertNotNil(mirror.readableCatalog)
        XCTAssertEqual(mirror.statistics.failures, 0)
        XCTAssertEqual(pending.pendingCount, 0)
        XCTAssertNotNil(try catalog.song(id: first[0].id))
        XCTAssertNil(try catalog.song(id: first[1].id), "the later delete still runs after the earlier upsert")
        XCTAssertNotNil(try catalog.song(id: second[0].id))
        await mirror.stop()
    }

    func testTransientWriteErrorThatKeepsFailingPoisonsAfterTheLastAttempt() async throws {
        let calls = OSAllocatedCounter()
        let (mirror, pending, _) = try makeWriteRetryMirror(backoff: [.milliseconds(10), .milliseconds(10), .milliseconds(10)]) {
            _ = calls.increment()
            throw LibraryCatalogWriteFailure.makeTransientErrorForTesting()
        }
        let songs = Self.makeSongs(2)
        let seq = pending.record(upserts: songs)
        mirror.enqueueAuthoritativeApply(upserts: songs, deletingIDs: [], renaming: [:], throughSequence: seq, pendingWrites: pending)
        await mirror.waitUntilIdle()

        XCTAssertEqual(calls.increment(), 4, "one attempt plus three retries")
        XCTAssertEqual(mirror.statistics.failures, 1)
        XCTAssertNil(mirror.readableCatalog)
        await mirror.stop()
    }

    func testNonTransientWriteErrorPoisonsAtOnce() async throws {
        let calls = OSAllocatedCounter()
        let (mirror, pending, _) = try makeWriteRetryMirror(backoff: [.milliseconds(10), .milliseconds(10)]) {
            _ = calls.increment()
            throw LibraryCatalogWriteFailure.makePermanentErrorForTesting()
        }
        let songs = Self.makeSongs(2)
        let seq = pending.record(upserts: songs)
        mirror.enqueueAuthoritativeApply(upserts: songs, deletingIDs: [], renaming: [:], throughSequence: seq, pendingWrites: pending)
        await mirror.waitUntilIdle()

        XCTAssertEqual(calls.increment(), 1)
        XCTAssertEqual(mirror.statistics.failures, 1)
        XCTAssertNil(mirror.readableCatalog)
        await mirror.stop()
    }

    func testSynchronousFlushDoesNotSleepOnATransientErrorAndTheRetryLandsTheWrite() async throws {
        let calls = OSAllocatedCounter()
        let (mirror, pending, catalog) = try makeWriteRetryMirror(backoff: [.seconds(2), .seconds(2), .seconds(2)]) {
            if calls.increment() < 2 { throw LibraryCatalogWriteFailure.makeTransientErrorForTesting() }
        }
        let songs = Self.makeSongs(2)
        let seq = pending.record(upserts: songs)
        mirror.enqueueAuthoritativeApply(upserts: songs, deletingIDs: [], renaming: [:], throughSequence: seq, pendingWrites: pending)
        let started = ContinuousClock.now
        mirror.flushAuthoritativeWritesSync(pendingWrites: pending)
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(1), "the flush returns instead of sleeping")
        await mirror.waitUntilIdle()

        XCTAssertNotNil(mirror.readableCatalog)
        XCTAssertEqual(pending.pendingCount, 0)
        XCTAssertNotNil(try catalog.song(id: songs[0].id))
        await mirror.stop()
    }

    // MARK: - 索引损坏(SQLITE_CORRUPT)的写入拆掉本地化索引后重试一次

    func testCorruptIndexWriteQuarantinesTheLocalizedIndexesAndRetriesOnce() async throws {
        let calls = OSAllocatedCounter()
        let lines = OSAllocatedLogLines()
        let (mirror, pending, catalog) = try makeWriteRetryMirror(backoff: [.seconds(3)], log: { lines.append($0) }) {
            if calls.increment() == 0 { throw LibraryCatalogWriteFailure.makeCorruptIndexErrorForTesting() }
        }
        let songs = Self.makeSongs(3, prefix: "healed")
        let seq = pending.record(upserts: songs)
        mirror.enqueueAuthoritativeApply(upserts: songs, deletingIDs: [], renaming: [:], throughSequence: seq, pendingWrites: pending)
        await mirror.waitUntilIdle()

        XCTAssertEqual(calls.increment(), 2, "the failed write is retried exactly once")
        XCTAssertEqual(mirror.statistics.failures, 0, "a healed write is not a failure")
        XCTAssertNotNil(mirror.readableCatalog, "the library stays usable")
        XCTAssertEqual(pending.pendingCount, 0)
        XCTAssertNotNil(try catalog.song(id: songs[0].id))
        // 隔离之后后台会马上开始重验(空闲维护),所以不看隔离名单此刻的内容,看日志:三条本地化索引都隔离过(标题、专辑墙、艺人列表的键索引不在其中),写入重试过。
        XCTAssertEqual(lines.values.filter { $0.contains("localized index quarantined") && $0.contains("write failure") }.count, 3)
        XCTAssertTrue(lines.values.contains { $0.contains("write retried after quarantining") })
        try await waitForIndexMaintenance(mirror, catalog)
        await mirror.stop()
    }

    /// 等空闲维护(补建、验证、重验)做完,免得后台还在跑时拆掉镜像。
    func waitForIndexMaintenance(_ mirror: LibraryCatalogMirror, _ catalog: LibraryCatalog) async throws {
        let deadline = ContinuousClock.now + .seconds(30)
        while try catalog.hasPendingIndexMaintenance(), ContinuousClock.now < deadline {
            await mirror.waitForLocalizedIndexVerificationForTesting()
            try await Task.sleep(for: .milliseconds(20))
        }
        await mirror.waitForLocalizedIndexVerificationForTesting()
    }

    /// 设备热了或开着低电量模式:本地化索引的补建与核对都先放着,列表照样能读;恢复之后自己接着做完,不必重新启动。
    /// 便宜的那几条不等:省电模式一直开着的人,第一次问时碰巧在滑,过后也要补上。
    func testIndexMaintenanceWaitsWhileTheDeviceIsConstrained() async throws {
        let seeded = try LibraryCatalog(path: catalogURL.path)
        try seeded.apply(upserts: Self.makeSongs(40))
        try seeded.markAuthoritative(minimumSongsContentRevision: 0)
        seeded.close()
        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open(catalogURL.path, &handle), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(handle, "DROP INDEX song_mv", nil, nil, nil), SQLITE_OK)
        sqlite3_close(handle)

        let constrained = InteractionFlag()
        constrained.set()
        let lines = OSAllocatedLogLines()
        var environment = LibraryCatalogMirrorEnvironment(catalogURL: catalogURL, storeURL: storeURL)
        environment.resumeDelay = .milliseconds(200)
        environment.deviceIsConstrained = { constrained.isSet }
        environment.log = { lines.append($0) }
        let pending = LibraryPendingSongWrites()
        let mirror = closingInTearDown(LibraryCatalogMirror(environment: environment, pendingWrites: pending))
        // 系统大版本变了:本地化索引拆掉,欠着补建与核对。
        let catalog = try LibraryCatalog(path: catalogURL.path, systemVersion: "Version 99 (Build ZZZ)")
        mirror.primeInteractionFlags(workAllowed: false, applyAllowed: true)
        mirror.configureAuthoritativeReady(catalog: catalog, ownerReady: true, pendingWrites: pending)
        mirror.start()
        await mirror.waitUntilIdle()
        let deadline = ContinuousClock.now + .seconds(10)
        while try catalog.hasPendingUnheldSortIndexes(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertFalse(try catalog.hasPendingUnheldSortIndexes(), "the plain index does not wait for the constraint to go")
        try await Task.sleep(for: .milliseconds(900))

        XCTAssertTrue(try catalog.existingLocalizedIndexNames().isEmpty, "nothing expensive is built while constrained")
        XCTAssertTrue(try catalog.hasPendingIndexMaintenance())
        XCTAssertEqual(try catalog.songCount(.everything), 40)
        XCTAssertFalse(lines.values.contains { $0.contains("sortIndexes stage=begin") })

        constrained.set(false)
        try await waitForIndexMaintenance(mirror, catalog)
        XCTAssertFalse(try catalog.hasPendingIndexMaintenance(), "the work resumes by itself")
        XCTAssertEqual(try catalog.existingLocalizedIndexNames().count, 3)
        XCTAssertTrue(try catalog.quarantinedLocalizedIndexNames().isEmpty)
        await mirror.stop()
    }

    /// 核对正跑着,写入这边又把索引建了一遍来要核对:不能同时跑第二趟,也不能就此忘了,那一趟收尾后要自己再来一次。
    func testARequestMadeWhileTheIndexCheckRunsIsNotLost() async throws {
        let seeded = try LibraryCatalog(path: catalogURL.path)
        try seeded.apply(upserts: Self.makeSongs(40))
        try seeded.markAuthoritative(minimumSongsContentRevision: 0)
        seeded.close()
        var environment = LibraryCatalogMirrorEnvironment(catalogURL: catalogURL, storeURL: storeURL)
        environment.resumeDelay = .milliseconds(200)
        let pending = LibraryPendingSongWrites()
        let mirror = closingInTearDown(LibraryCatalogMirror(environment: environment, pendingWrites: pending))
        let catalog = try LibraryCatalog(path: catalogURL.path, systemVersion: "Version 99 (Build ZZZ)")
        mirror.lock.withLock { mirror.state.indexVerificationRunning = true }
        mirror.configureAuthoritativeReady(catalog: catalog, ownerReady: true, pendingWrites: pending)
        mirror.start()
        await mirror.waitUntilIdle()
        XCTAssertEqual(try catalog.existingLocalizedIndexNames().count, 3)
        XCTAssertTrue(try catalog.needsLocalizedIndexVerification(), "the running check did not cover the new indexes")

        mirror.finishLocalizedIndexVerification(paused: false)
        try await waitForIndexMaintenance(mirror, catalog)
        XCTAssertFalse(try catalog.hasPendingIndexMaintenance())
        await mirror.stop()
    }

    /// 写入失败自愈隔离的索引,在空闲维护里由后台一条一条验证后补回来(`requalifyLocalizedIndexesIfNeeded`):
    /// 平常的目录里三条都没问题,全部回来,隔离名单清空。
    func testHealthyIndexesComeBackInTheBackgroundAfterAHealedWrite() async throws {
        let calls = OSAllocatedCounter()
        let (mirror, pending, catalog) = try makeWriteRetryMirror(backoff: [.seconds(3)]) {
            if calls.increment() == 0 { throw LibraryCatalogWriteFailure.makeCorruptIndexErrorForTesting() }
        }
        let songs = Self.makeSongs(3, prefix: "restored")
        let seq = pending.record(upserts: songs)
        mirror.enqueueAuthoritativeApply(upserts: songs, deletingIDs: [], renaming: [:], throughSequence: seq, pendingWrites: pending)
        await mirror.waitUntilIdle()
        XCTAssertEqual(mirror.statistics.failures, 0)
        XCTAssertNotNil(try catalog.song(id: songs[0].id), "the write was applied")

        try await waitForIndexMaintenance(mirror, catalog)
        XCTAssertFalse(try catalog.hasPendingIndexMaintenance())
        XCTAssertTrue(try catalog.quarantinedLocalizedIndexNames().isEmpty, "indexes that check out come back")
        XCTAssertEqual(try catalog.existingLocalizedIndexNames().count, 3)
        XCTAssertNotNil(mirror.readableCatalog)
        await mirror.stop()
    }

    private struct StopRequalification: Error {}

    /// 同一笔写入要自愈两次:第一次只拆「已建、未验证」的那条嫌疑,真正的元凶是另一条,重试再失败,
    /// 第二次拆掉其余的,第三次落下。镜像没有中毒。
    func testAWriteThatNeedsTwoHealsStillLandsAndDoesNotPoisonTheMirror() async throws {
        do {
            // 先自愈一次(三条全拆、列进重验名单),再让重验停在第二条刚建好之后:此时有两条索引在
            // (song_sort_artist 已验证回来),其中 song_sort_album 是「已建、未验证」。
            let prepared = try LibraryCatalog(path: catalogURL.path)
            XCTAssertTrue(
                try prepared.healLocalizedIndexesAfterCorruptWrite(LibraryCatalogWriteFailure.makeCorruptIndexErrorForTesting())
            )
            XCTAssertThrowsError(try prepared.requalifyLocalizedIndexesIfNeeded(afterBuild: { name in
                if name == "song_sort_album" { throw StopRequalification() }
            }))
            XCTAssertEqual(try prepared.existingLocalizedIndexNames().count, 2)
            prepared.close()
        }
        let calls = OSAllocatedCounter()
        let lines = OSAllocatedLogLines()
        // 目录的主人先不就绪:这一段不跑空闲维护,后台重验不会抢在写入之前把「已建、未验证」的那条验完。
        let (mirror, pending, catalog) = try makeWriteRetryMirror(
            backoff: [.seconds(3)], ownerReady: false, log: { lines.append($0) }
        ) {
            if calls.increment() < 2 { throw LibraryCatalogWriteFailure.makeCorruptIndexErrorForTesting() }
        }
        let songs = Self.makeSongs(3, prefix: "twice")
        let seq = pending.record(upserts: songs)
        mirror.enqueueAuthoritativeApply(upserts: songs, deletingIDs: [], renaming: [:], throughSequence: seq, pendingWrites: pending)
        await mirror.waitUntilIdle()

        XCTAssertEqual(calls.increment(), 3, "two failed attempts, then the write lands on the third")
        XCTAssertEqual(mirror.statistics.failures, 0, "a healed write is not a failure, the mirror is not poisoned")
        XCTAssertEqual(pending.pendingCount, 0)
        XCTAssertNotNil(try catalog.song(id: songs[0].id))
        XCTAssertEqual(lines.values.filter { $0.contains("write retried after quarantining") }.count, 2)
        XCTAssertTrue(try catalog.existingLocalizedIndexNames().isEmpty, "first the suspect, then everything else")
        XCTAssertEqual(try catalog.quarantinedLocalizedIndexNames().count, 3)

        // 嫌疑 song_sort_album 是定论;其余在重验名单里,平常的目录里都验得过,回来。
        let ready = try catalog.hasPendingIndexRequalification()
        XCTAssertTrue(ready)
        _ = try catalog.requalifyLocalizedIndexesIfNeeded()
        XCTAssertEqual(try catalog.quarantinedLocalizedIndexNames(), ["song_sort_album"])
        XCTAssertEqual(try catalog.existingLocalizedIndexNames().count, 2)
        await mirror.stop()
    }

    func testCorruptIndexWriteThatKeepsFailingPoisonsAfterTheSingleRetry() async throws {
        let calls = OSAllocatedCounter()
        let (mirror, pending, _) = try makeWriteRetryMirror(backoff: [.milliseconds(10)]) {
            _ = calls.increment()
            throw LibraryCatalogWriteFailure.makeCorruptIndexErrorForTesting()
        }
        let songs = Self.makeSongs(2)
        let seq = pending.record(upserts: songs)
        mirror.enqueueAuthoritativeApply(upserts: songs, deletingIDs: [], renaming: [:], throughSequence: seq, pendingWrites: pending)
        await mirror.waitUntilIdle()

        XCTAssertEqual(calls.increment(), 2, "one attempt plus a single retry after healing")
        XCTAssertEqual(mirror.statistics.failures, 1)
        XCTAssertNil(mirror.readableCatalog)
        await mirror.stop()
    }

    // MARK: - Cold reopen stability & watchdog protection regressions

    func testColdReopenWithSourcesAndFoldersDoesNotIncrementGroupingGenerationOrFreezeReads() async throws {
        defer {
            SpokenWordStore.shared.updateFolderTagSources([], pruningStaleTags: false)
            SpokenWordStore.shared.updateFolderTopologies([:])
            SpokenWordBookSourcePaths.update(itemFolders: [:])
        }
        let sources: [MusicSource] = [
            MusicSource(id: "smb-main", name: "Main NAS", type: .smb),
            MusicSource(id: "abs-1", name: "ABS One", type: .audiobookshelf),
            MusicSource(id: "abs-2", name: "ABS Two", type: .audiobookshelf),
            MusicSource(id: "nav-1", name: "Navidrome", type: .navidrome),
            MusicSource(id: "drive-1", name: "Cloud Drive", type: .googleDrive),
            MusicSource(id: "disabled-smb", name: "Offline NAS", type: .smb, isEnabled: false),
        ]
        SpokenWordStore.shared.updateFolderTagSources(sources, pruningStaleTags: false)
        let driveParents = ["file-1": "folder-a", "file-2": "folder-b"]
        let topologies: [String: SpokenWordFolderTopology] = [
            "drive-1": SpokenWordFolderTopology(
                fileParents: driveParents,
                directoryParents: ["folder-a": "root", "folder-b": "root"],
                names: ["folder-a": "Disc 1", "folder-b": "Disc 2", "file-1": "01.flac", "file-2": "02.flac"],
                rootNames: ["root": "Music"]
            )
        ]
        // Bump itemFoldersRevision multiple times in Session 1 to simulate multi-batch scans.
        SpokenWordStore.shared.updateFolderTopologies([
            "drive-1": SpokenWordFolderTopology(fileParents: ["file-1": "folder-a"], directoryParents: [:])
        ])
        SpokenWordStore.shared.updateFolderTopologies(topologies)
        let folderIndex = AlbumArtistFolderIndex(parentsBySource: ["drive-1": driveParents])

        var seededSongs = Self.makeSongs(48, sources: ["smb-main", "nav-1"])
        seededSongs.append(Song(
            id: "drive-song-1", title: "Cloud Track 1", albumTitle: "Cloud Album",
            artistName: "Artist A", trackNumber: 1, duration: 180, fileFormat: .flac,
            filePath: "file-1", sourceID: "drive-1"
        ))
        seededSongs.append(Song(
            id: "drive-song-2", title: "Cloud Track 2", albumTitle: "Cloud Album",
            artistName: "Artist B", trackNumber: 2, duration: 195, fileFormat: .flac,
            filePath: "file-2", sourceID: "drive-1"
        ))
        seededSongs.append(Song(
            id: "abs-book-1", title: "Chapter 1", albumTitle: "Sci-Fi Book",
            artistName: "Narrator", trackNumber: 1, duration: 600, fileFormat: .m4a,
            filePath: "/items/b1/01.m4b", sourceID: "abs-1"
        ))

        let generationAfterSeed: Int64
        do {
            let seed = MusicLibrary(
                disabledSourceIDs: ["disabled-smb"],
                storageDirectory: directory,
                deferredMaintenanceAllowed: { true }
            )
            seed.updateCatalogSourceNames(Dictionary(uniqueKeysWithValues: sources.map { ($0.id, $0.name) }))
            seed.updateAlbumArtistFolders(folderIndex)
            seed.addSongs(seededSongs, affectedSourceIDs: Set(seededSongs.map(\.sourceID)))
            guard case .success = await seed.persistNowAndWait() else {
                return XCTFail("Seed snapshot failed to persist")
            }
            await seed.waitForCatalogMirror()
            let seedCatalog = try XCTUnwrap(seed.catalogHost?.mirror.readableCatalog)
            generationAfterSeed = try seedCatalog.groupingGeneration()
            await closeCatalog(of: seed)
        }

        // Simulate a fresh process launch where itemFoldersRevision starts from another counter value
        // and prepareStartup is called without an explicit spokenWordClassification (TVStore pattern).
        SpokenWordBookSourcePaths.update(itemFolders: [:])
        SpokenWordStore.shared.updateFolderTagSources(Array(sources.reversed()), pruningStaleTags: false)
        SpokenWordStore.shared.updateFolderTopologies(topologies)

        let reopened = MusicLibrary.makePreparing(
            storageDirectory: directory,
            disabledSourceIDs: ["disabled-smb"]
        )
        reopened.updateCatalogSourceNames(Dictionary(uniqueKeysWithValues: sources.map { ($0.id, $0.name) }))
        reopened.updateAlbumArtistFolders(folderIndex)
        let prepared = await MusicLibrary.prepareStartup(
            disabledSourceIDs: ["disabled-smb"],
            knownSourceIDs: Set(sources.map(\.id)),
            storageDirectory: directory
        )
        reopened.publish(prepared)
        await reopened.waitForCatalogMirror()

        let host = try XCTUnwrap(reopened.catalogHost)
        let catalog = try XCTUnwrap(host.mirror.readableCatalog)
        XCTAssertEqual(try catalog.groupingGeneration(), generationAfterSeed, "cold reopen must not rebuild grouping")
        XCTAssertEqual(host.mirror.statistics.groupingRebuilds, 0)
        XCTAssertEqual(host.mirror.statistics.frozenReads, 0)
        XCTAssertEqual(host.mirror.statistics.unreadableSpells, 0)
        await closeCatalog(of: reopened)
    }

    func testSupersededGroupingCancelsInFlightRebuildAndSyncFlushNeverStallsMainThread() async throws {
        let pending = LibraryPendingSongWrites()
        var environment = LibraryCatalogMirrorEnvironment(catalogURL: catalogURL, storeURL: storeURL)
        environment.synchronousGroupingRebuildMaximumSongs = 40
        environment.incrementalApplyMaximumPause = .milliseconds(400)
        let scrolling = InteractionFlag()
        environment.incrementalApplyGate = { !scrolling.isSet }
        let mirror = closingInTearDown(LibraryCatalogMirror(environment: environment, pendingWrites: pending))
        let catalog = try LibraryCatalog(path: catalogURL.path)
        let initialSongs = Self.makeSongs(320, sources: ["src-a", "src-b"])
        _ = try catalog.apply(upserts: initialSongs)
        try catalog.setGroupingConfiguration(Self.defaultInputs.grouping)
        try catalog.markAuthoritative(minimumSongsContentRevision: 1)
        let baseGeneration = try catalog.groupingGeneration()

        mirror.configureAuthoritativeReady(catalog: catalog, ownerReady: true, pendingWrites: pending)
        mirror.updateInputs(Self.defaultInputs)
        await mirror.waitUntilIdle()
        XCTAssertEqual(try catalog.groupingGeneration(), baseGeneration)
        XCTAssertEqual(mirror.statistics.groupingRebuilds, 0)

        // Hold incremental apply pause briefly so configA is guaranteed mid-rebuild when superseded & flushed.
        scrolling.set(true)
        mirror.applyInteraction.set(true)
        var configA = Self.defaultInputs
        configA.grouping = LibraryGroupingConfiguration(unknownArtist: "Unknown Artist", genreSeparators: [.slash])
        mirror.updateInputs(configA)
        try await Task.sleep(for: .milliseconds(60))

        // Enqueue an authoritative write + supersede with configB + call flushAuthoritativeWritesSync on MainActor.
        var configB = Self.defaultInputs
        configB.disabledSourceIDs = ["src-b"]
        configB.grouping = LibraryGroupingConfiguration(
            unknownArtist: "Unknown Artist", genreSeparators: [.slash, .comma]
        )
        mirror.updateInputs(configB)
        let urgentSong = Song(
            id: "urgent-main-thread-write", title: "Urgent", albumTitle: "Live",
            artistName: "Singer", duration: 150, fileFormat: .flac,
            filePath: "/Music/src-a/urgent.flac", sourceID: "src-a"
        )
        let seq = pending.record(upserts: [urgentSong])
        mirror.enqueueAuthoritativeApply(
            upserts: [urgentSong], deletingIDs: [], renaming: [:], throughSequence: seq, pendingWrites: pending
        )

        let flushStart = ContinuousClock.now
        mirror.flushAuthoritativeWritesSync(pendingWrites: pending)
        let flushElapsed = ContinuousClock.now - flushStart

        XCTAssertLessThan(flushElapsed, .seconds(1), "flushAuthoritativeWritesSync must never stall on grouping rebuild")
        XCTAssertEqual(pending.pendingCount, 0, "authoritative pending song writes committed synchronously")
        XCTAssertEqual(try catalog.song(id: urgentSong.id)?.title, "Urgent")
        XCTAssertNotNil(mirror.readableCatalog, "frozen snapshot keeps catalog readable while rebuild finishes async")

        scrolling.set(false)
        mirror.applyInteraction.set(false)
        await mirror.waitUntilIdle()

        XCTAssertFalse(mirror.readsAreFrozen)
        XCTAssertEqual(catalog.groupingConfiguration, configB.grouping)
        XCTAssertEqual(try catalog.groupingGeneration(), baseGeneration + 1, "superseded configA must not complete")
        XCTAssertEqual(mirror.statistics.groupingRebuilds, 1)
        XCTAssertEqual(try catalog.songCount(.visible), 161)
        await mirror.stop()
    }

    func testColdReopenRecoversInterruptedGroupingRebuildWithoutBlockingSyncFlush() async throws {
        do {
            let catalog = try LibraryCatalog(path: catalogURL.path)
            defer { catalog.close() }
            _ = try catalog.apply(upserts: Self.makeSongs(160))
            try catalog.setGroupingConfiguration(Self.defaultInputs.grouping)
            try catalog.markAuthoritative(minimumSongsContentRevision: 1)
            XCTAssertThrowsError(try catalog.setGroupingConfiguration(
                LibraryGroupingConfiguration(unknownArtist: "Unknown Artist", genreSeparators: [.slash]),
                isCancelled: { true }
            ))
            XCTAssertTrue(try catalog.groupingRebuildInProgress)
        }

        let pending = LibraryPendingSongWrites()
        var environment = LibraryCatalogMirrorEnvironment(catalogURL: catalogURL, storeURL: storeURL)
        environment.synchronousGroupingRebuildMaximumSongs = 20
        let mirror = closingInTearDown(LibraryCatalogMirror(environment: environment, pendingWrites: pending))
        let reopened = try LibraryCatalog(path: catalogURL.path)
        mirror.configureAuthoritativeReady(catalog: reopened, ownerReady: true, pendingWrites: pending)
        XCTAssertNil(mirror.readableCatalog, "half-rebuilt catalog stays unreadable until background recovery finishes")

        var targetInputs = Self.defaultInputs
        targetInputs.grouping = LibraryGroupingConfiguration(unknownArtist: "Unknown Artist", genreSeparators: [.slash])
        mirror.updateInputs(targetInputs)

        let flushStart = ContinuousClock.now
        mirror.flushAuthoritativeWritesSync(pendingWrites: pending)
        XCTAssertLessThan(ContinuousClock.now - flushStart, .seconds(1))

        await mirror.waitUntilIdle()
        XCTAssertNotNil(mirror.readableCatalog, "readability restored once interrupted rebuild completes")
        XCTAssertFalse(try reopened.groupingRebuildInProgress)
        XCTAssertEqual(reopened.groupingConfiguration, targetInputs.grouping)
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

final class OSAllocatedLogLines: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []

    var values: [String] { lock.withLock { lines } }

    func append(_ line: String) {
        lock.withLock { lines.append(line) }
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
