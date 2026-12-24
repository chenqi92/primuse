import Foundation
import os
import PrimuseKit
import SQLite3
import XCTest
@testable import Primuse

/// 发布那一刻目录还读不了(上次的整库分组重建被打断,这次打开接着做)时,曲库先发布、目录后接上。
/// 这之后改的艺人名设置、专辑艺人文件夹不能丢:目录可读、接上之后照最新的一份做。
@MainActor
final class CatalogLateAttachTests: XCTestCase {
    func testArtistNameSettingChangedAfterOpeningOnAnInterruptedRebuildIsApplied() async throws {
        let directory = Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = try await openedOnAnInterruptedGroupingRebuild(directory)

        library.updateArtistNameConfiguration(Self.split)

        try await waitUntil { library.catalogAttached && library.albums.count == 3 }
        XCTAssertTrue(library.catalogAttached)
        XCTAssertEqual(library.artistNameConfiguration, Self.split.normalized())
        XCTAssertEqual(library.albums.count, 3)
        XCTAssertEqual(Set(library.songs.compactMap(\.albumID)).count, 3)
        await library.stopCatalogMirror()
    }

    func testAlbumArtistFoldersChangedAfterOpeningOnAnInterruptedRebuildAreApplied() async throws {
        let directory = Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = try await openedOnAnInterruptedGroupingRebuild(directory)
        let folders = AlbumArtistFolderIndex(parentsBySource: ["baidu": ["/folder/0/track.mp3": "parent-folder"]])

        library.updateAlbumArtistFolders(folders)

        try await waitUntil { library.catalogAttached && library.albumArtistFolders == folders }
        XCTAssertTrue(library.catalogAttached)
        XCTAssertEqual(library.albumArtistFolders, folders)
        await library.stopCatalogMirror()
    }

    /// 目录接着但此刻读不了:设置先留着,不只换设置、不动歌;目录一可读就补做。
    func testSettingReceivedWhileTheCatalogIsUnreadableIsAppliedOnceItIsReadable() async throws {
        let directory = Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = try await mergedLibrary(directory)
        let mirror = try XCTUnwrap(library.catalogHost?.mirror)

        mirror.setReadable(false)
        library.updateArtistNameConfiguration(Self.split)
        XCTAssertEqual(library.artistNameConfiguration, Self.merged.normalized(), "Waits for a readable catalog")
        mirror.setReadable(true)

        try await waitUntil { library.albums.count == 3 }
        XCTAssertEqual(library.artistNameConfiguration, Self.split.normalized())
        XCTAssertEqual(library.albums.count, 3)
        await library.stopCatalogMirror()
    }

    func testSettingChangedBackWhileTheCatalogIsUnreadableKeepsTheLatestValue() async throws {
        let directory = Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = try await mergedLibrary(directory)
        let mirror = try XCTUnwrap(library.catalogHost?.mirror)

        mirror.setReadable(false)
        library.updateArtistNameConfiguration(Self.split)
        library.updateArtistNameConfiguration(Self.merged)
        mirror.setReadable(true)

        // 可读的通知经主线程转一圈才到曲库:等它到了,确认没有把中间那一份补做回来。
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(library.hasAuthoritativeCatalog)
        XCTAssertEqual(library.artistNameConfiguration, Self.merged.normalized())
        XCTAssertEqual(library.albums.count, 1)
        await library.stopCatalogMirror()
    }

    private static let merged = ArtistNameConfiguration.defaultValue

    private static var split: ArtistNameConfiguration {
        var value = merged
        value.mergesCollaborativeAlbums = false
        return value
    }

    /// 按合并合作专辑建好的一张专辑(三首合作曲)。
    private func mergedLibrary(_ directory: URL) async throws -> MusicLibrary {
        let library = MusicLibrary(storageDirectory: directory, artistNameConfiguration: Self.merged)
        library.addSongs(Self.collaborationSongs(), affectedSourceIDs: ["baidu", "smb"])
        try await waitUntil { library.albums.count == 1 }
        XCTAssertEqual(library.albums.count, 1)
        return library
    }

    /// 落盘后在目录里留下一次做到一半的整库分组重建(进程在重建中途被杀),再重新打开:打开时目录先读不了。
    private func openedOnAnInterruptedGroupingRebuild(_ directory: URL) async throws -> MusicLibrary {
        let seed = try await mergedLibrary(directory)
        _ = await seed.persistNowAndWait()
        await seed.stopCatalogMirror()
        do {
            let catalog = try LibraryCatalog(path: directory.appendingPathComponent("library-catalog.sqlite").path)
            defer { catalog.close() }
            XCTAssertThrowsError(try catalog.setGroupingConfiguration(
                LibraryGroupingConfiguration(unknownArtist: "Interrupted"), isCancelled: { true }
            ))
            XCTAssertTrue(try catalog.groupingRebuildInProgress)
        }
        let library = MusicLibrary(storageDirectory: directory, artistNameConfiguration: Self.merged)
        XCTAssertTrue(library.isReady)
        return library
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<500 where !condition() {
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private static func temporaryDirectory() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("PrimuseLateAttach-\(UUID().uuidString)", isDirectory: true)
    }

    private static func collaborationSongs() -> [Song] {
        ["A-Tes", "陈拟农", "黄示弘例"].enumerated().map { index, guest in
            let artist = "林小测 & \(guest)"
            var row = Song(
                id: "\(index)", title: "\(index)", albumTitle: "纸船夜航",
                artistName: artist,
                albumArtistName: AlbumGroupingPolicy.resolvedAlbumArtistName(
                    albumArtistName: nil, trackArtistName: artist
                ),
                duration: 180, fileFormat: .mp3, filePath: "/folder/\(index)/track.mp3",
                sourceID: index == 0 ? "baidu" : "smb", genre: nil
            )
            row.trackNumber = index + 1
            return row
        }
    }
}

@MainActor
extension LibraryCatalogMirrorTests {
    // MARK: - Heavy work rests while the app is in the background

    /// 目录备好、索引都维护完了的镜像;`rest` 是在后台时每两批之间要歇的秒数。
    private func makeRestingMirror(
        background: InteractionFlag, frozenLogLimit: Int64 = .max, rest: @escaping @Sendable (BackgroundCPUPacer) -> TimeInterval
    ) async throws -> (mirror: LibraryCatalogMirror, pending: LibraryPendingSongWrites, catalog: LibraryCatalog) {
        let pending = LibraryPendingSongWrites()
        var environment = LibraryCatalogMirrorEnvironment(catalogURL: catalogURL, storeURL: storeURL)
        environment.isAppInBackground = { background.isSet }
        environment.backgroundRest = rest
        environment.frozenLogLimitBytes = frozenLogLimit
        let mirror = closingInTearDown(LibraryCatalogMirror(environment: environment, pendingWrites: pending))
        let catalog = try LibraryCatalog(path: catalogURL.path)
        _ = try catalog.apply(upserts: Self.makeSongs(40))
        try catalog.setGroupingConfiguration(Self.defaultInputs.grouping)
        try catalog.markAuthoritative(minimumSongsContentRevision: 1)
        mirror.configureAuthoritativeReady(catalog: catalog, ownerReady: true, pendingWrites: pending)
        mirror.updateInputs(Self.defaultInputs)
        await mirror.waitUntilIdle()
        try await waitForIndexMaintenance(mirror, catalog)
        XCTAssertEqual(mirror.statistics.backgroundRests, 0, "nothing rests in the foreground")
        return (mirror, pending, catalog)
    }

    private func waitForRests(_ count: Int, _ mirror: LibraryCatalogMirror) async throws {
        let deadline = ContinuousClock.now + .seconds(20)
        while mirror.statistics.backgroundRests < count, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertGreaterThanOrEqual(mirror.statistics.backgroundRests, count, "the rebuild rests between batches")
    }

    /// 每次都要歇十分钟:只有排进来的写入、回到前台、停下能让它往下走。
    func testABackgroundRebuildRestsUntilAWriteTheForegroundOrAStopNeedsTheQueue() async throws {
        let background = InteractionFlag()
        let (mirror, pending, catalog) = try await makeRestingMirror(background: background) { _ in 600 }
        background.set(true)
        var inputs = Self.defaultInputs
        inputs.grouping = LibraryGroupingConfiguration(unknownArtist: "Unknown Artist", genreSeparators: [.slash])
        mirror.updateInputs(inputs)
        try await waitForRests(1, mirror)
        XCTAssertEqual(mirror.statistics.groupingRebuilds, 0)

        let song = Self.makeSongs(1, prefix: "queued")[0]
        let seq = try XCTUnwrap(pending.record(upserts: [song]))
        mirror.enqueueAuthoritativeApply(upserts: [song], deletingIDs: [], renaming: [:], throughSequence: seq, pendingWrites: pending)
        let landed = await pending.waitUntilAcknowledged(through: seq, timeout: .seconds(30))
        XCTAssertTrue(landed, "a queued write does not wait for the rest to end")
        try await waitForRests(2, mirror)

        background.set(false)
        await mirror.waitUntilIdle()
        XCTAssertEqual(mirror.statistics.groupingRebuilds, 1)
        XCTAssertEqual(catalog.groupingConfiguration, inputs.grouping)
        XCTAssertEqual(try catalog.songCount(.everything), 41)

        background.set(true)
        let rests = mirror.statistics.backgroundRests
        mirror.updateInputs(Self.defaultInputs)
        try await waitForRests(rests + 1, mirror)
        await mirror.stop()
        XCTAssertTrue(try catalog.groupingRebuildInProgress, "the next launch goes on from the last batch")
    }

    /// 读者读着冻结视图时日志收不回来:日志已经过大,重建途中排进来的写入不再打断它,先做完、解冻,再写。
    func testARebuildWithAnOversizedLogFinishesBeforeTheQueuedWrites() async throws {
        let background = InteractionFlag()
        let (mirror, pending, catalog) = try await makeRestingMirror(background: background, frozenLogLimit: 0) { _ in 0.2 }
        background.set(true)
        var inputs = Self.defaultInputs
        inputs.grouping = LibraryGroupingConfiguration(unknownArtist: "Unknown Artist", genreSeparators: [.slash])
        mirror.updateInputs(inputs)
        try await waitForRests(1, mirror)

        let song = Self.makeSongs(1, prefix: "queued")[0]
        let seq = try XCTUnwrap(pending.record(upserts: [song]))
        mirror.enqueueAuthoritativeApply(upserts: [song], deletingIDs: [], renaming: [:], throughSequence: seq, pendingWrites: pending)
        let landed = await pending.waitUntilAcknowledged(through: seq, timeout: .seconds(60))
        XCTAssertTrue(landed)
        XCTAssertEqual(mirror.statistics.groupingRebuilds, 1, "the rebuild was finished, not interrupted")
        XCTAssertFalse(mirror.readsAreFrozen, "the log is no longer pinned")
        XCTAssertEqual(catalog.groupingConfiguration, inputs.grouping)
        XCTAssertEqual(try catalog.songCount(.everything), 41)
        await mirror.stop()
    }

    /// 没歇够就被叫醒的不重新起算,欠着的下一次补上;歇够了才重新起算。
    func testARestCutShortIsOwedToTheNextOne() async throws {
        let background = InteractionFlag()
        let marks = OSAllocatedLogLines()
        // 拿固定的时刻去问,答案只随上一次起算的时刻变。
        let (mirror, _, catalog) = try await makeRestingMirror(background: background) { pacer in
            marks.append(String(pacer.restNeeded(uptime: 1e9, cpu: 1e9)))
            return 0.05
        }
        background.set(true)
        for isWaitedOn in [true, false, false] {
            mirror.workQueue.sync { mirror.restWhileInBackground { isWaitedOn } }
        }
        let seen = marks.values
        XCTAssertEqual(seen.count, 3)
        XCTAssertEqual(seen[0], seen[1], "cut short: still counted from the same moment")
        XCTAssertNotEqual(seen[1], seen[2], "rested in full: counted from now on")
        _ = try mirror.workQueue.sync { try mirror.runReleaseCategoryBackfill(catalog: catalog) }
        XCTAssertEqual(mirror.statistics.backgroundRests, 4, "idle maintenance rests too")
        await mirror.stop()
    }

    /// 建索引的途中在后台歇着,写事务是开着的:有线程停着等目录、或者主线程停在写连接上时,马上建完让出来。
    /// 每次都要歇十分钟:叫不醒的话,主线程就停在这里十分钟。
    func testAnIndexBuildRestingInTheBackgroundGoesOnWhenTheMainThreadWaits() async throws {
        let (mirror, pending, catalog) = try await makeRestingMirror(background: InteractionFlag()) { _ in 0 }
        try catalog.apply(upserts: Self.makeSongs(4_000, prefix: "filler"))
        defer { LibraryPasses.paceCatalogWalksInBackground() }

        let queued = Self.makeSongs(1, prefix: "queued")[0]
        var direct = Self.makeSongs(1, prefix: "direct")[0]
        direct.title = "Written straight to the catalog"
        let waits: [(name: String, wait: () throws -> Void)] = [
            ("a synchronous flush", {
                let seq = try XCTUnwrap(pending.record(upserts: [queued]))
                mirror.enqueueAuthoritativeApply(
                    upserts: [queued], deletingIDs: [], renaming: [:], throughSequence: seq, pendingWrites: pending
                )
                mirror.flushAuthoritativeWritesSync(pendingWrites: pending)
            }),
            ("a direct write that nobody announced", { try catalog.apply(upserts: [direct]) }),
        ]
        for (name, wait) in waits {
            // 上一轮排下的闲时维护先做完,免得它抢先把下面拆掉的索引补上。
            await mirror.waitUntilIdle()
            try await waitForIndexMaintenance(mirror, catalog)
            var handle: OpaquePointer?
            XCTAssertEqual(sqlite3_open(catalogURL.path, &handle), SQLITE_OK)
            sqlite3_busy_timeout(handle, 5_000)
            XCTAssertEqual(sqlite3_exec(handle, "DROP INDEX song_mv", nil, nil, nil), SQLITE_OK)
            sqlite3_close(handle)

            let builder = OSAllocatedUnfairLock<ObjectIdentifier?>(initialState: nil)
            let rests = OSAllocatedUnfairLock(initialState: 0)
            LibraryPasses.paceCatalogWalksInBackground(rest: {
                // 别的线程上同时在走的不算。
                guard builder.withLock({ $0 }) == ObjectIdentifier(Thread.current) else { return 0 }
                rests.withLock { $0 += 1 }
                return 600
            }, isInBackground: { true })
            let built = InteractionFlag()
            mirror.workQueue.async {
                builder.withLock { $0 = ObjectIdentifier(Thread.current) }
                defer { builder.withLock { $0 = nil } }
                if (try? catalog.buildPendingSortIndexes()) == true { built.set() }
            }
            let deadline = ContinuousClock.now + .seconds(20)
            while rests.withLock({ $0 }) == 0, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertGreaterThan(rests.withLock { $0 }, 0, name)
            // 主线程应着声的时候接着歇,不提前醒。
            try await Task.sleep(for: .milliseconds(300))
            XCTAssertFalse(built.isSet, name)

            let started = ContinuousClock.now
            try wait()
            XCTAssertLessThan(ContinuousClock.now - started, .seconds(10), name)
            mirror.workQueue.sync {}
            XCTAssertTrue(built.isSet, "the index is finished, not thrown away: \(name)")
        }
        XCTAssertEqual(try catalog.song(id: queued.id)?.title, queued.title)
        XCTAssertEqual(try catalog.song(id: direct.id)?.title, direct.title)
        XCTAssertFalse(try catalog.hasPendingUnheldSortIndexes())
        XCTAssertFalse(LibraryPasses.isWaitedOn, "nobody waits any more")
        await mirror.stop()
    }

    /// 升级导入、那时的整库分组两批之间歇着,只问「停下了没有」:同步冲洗排在同一条队列后面,也要叫得醒。
    func testARestThatOnlyWatchesForAStopEndsForASynchronousFlush() async throws {
        let background = InteractionFlag()
        let (mirror, pending, catalog) = try await makeRestingMirror(background: background) { _ in 600 }
        background.set(true)
        mirror.workQueue.async { mirror.restWhileInBackground { mirror.isStopped } }
        try await waitForRests(1, mirror)

        let song = Self.makeSongs(1, prefix: "queued")[0]
        let seq = try XCTUnwrap(pending.record(upserts: [song]))
        mirror.enqueueAuthoritativeApply(upserts: [song], deletingIDs: [], renaming: [:], throughSequence: seq, pendingWrites: pending)
        let started = ContinuousClock.now
        mirror.flushAuthoritativeWritesSync(pendingWrites: pending)
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(10))
        XCTAssertEqual(try catalog.song(id: song.id)?.title, song.title)
        background.set(false)
        await mirror.stop()
    }

    // MARK: - Truncating the write-ahead log

    /// 日志被读者钉着,整理正在等它放手时来了写入:整理马上收手,主线程上的同步冲洗不用陪着等满那几秒。
    func testAWriteDoesNotWaitWhileTheLogTruncationWaitsForAReader() async throws {
        try XCTSkipIf(ProcessInfo.processInfo.isLowPowerModeEnabled, "the truncation is skipped in Low Power Mode")
        let (mirror, pending, catalog) = try await makeRestingMirror(background: InteractionFlag()) { _ in 0 }
        let reader = try catalog.frozenView()
        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open(catalogURL.path, &handle), SQLITE_OK)
        sqlite3_busy_timeout(handle, 5_000)
        XCTAssertEqual(sqlite3_exec(handle, """
            CREATE TABLE scratch (payload BLOB NOT NULL);
            WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 70)
            INSERT INTO scratch SELECT zeroblob(1000000) FROM n;
            """, nil, nil, nil), SQLITE_OK)
        sqlite3_close(handle)
        XCTAssertGreaterThan(catalog.writeAheadLogBytes, SQLiteDiskReclaim.walLimitBytes)

        let finished = InteractionFlag()
        mirror.workQueue.async {
            mirror.runWriteAheadLogMaintenance(catalog: catalog, now: Date().addingTimeInterval(600))
            finished.set()
        }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertFalse(finished.isSet, "still waiting for the reader")

        let song = Self.makeSongs(1, prefix: "queued")[0]
        let seq = try XCTUnwrap(pending.record(upserts: [song]))
        mirror.enqueueAuthoritativeApply(upserts: [song], deletingIDs: [], renaming: [:], throughSequence: seq, pendingWrites: pending)
        let flushStart = ContinuousClock.now
        mirror.flushAuthoritativeWritesSync(pendingWrites: pending)
        XCTAssertLessThan(ContinuousClock.now - flushStart, .seconds(2))
        XCTAssertTrue(finished.isSet)
        XCTAssertEqual(pending.pendingCount, 0)
        XCTAssertEqual(try catalog.song(id: song.id)?.title, song.title)
        reader.close()
        await mirror.stop()
    }
}
