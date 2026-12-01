import Foundation
import XCTest
import os
@testable import Primuse
import PrimuseKit

/// 整库导入曲库目录失败、在等重试的那段时间里,排队的修改重放时会把自己排回去。
/// 重放不能因此原地转圈:真机上那是主线程死循环,启动即卡死、被系统杀掉。
@MainActor
final class DeferredMutationReplayTests: XCTestCase {
    func testReplayReturnsWhileTheSnapshotImportIsStillOwedAndAppliesTheChangeAfterTheRetry() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("PrimuseDeferredReplay-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let seed = MusicLibrary(storageDirectory: directory)
        seed.addSongs([song("old")], affectedSourceIDs: ["source-1"])
        guard case .success = await seed.persistNowAndWait() else {
            return XCTFail("The seed library did not finish persistence")
        }
        await seed.stopCatalogMirror()

        let incoming = MusicLibrary.Snapshot(songs: [song("old"), song("imported")], playlists: [])
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(incoming).write(to: directory.appendingPathComponent("library-cache.json"), options: .atomic)

        let failsWrites = OSAllocatedUnfairLock(initialState: true)
        let writer: @Sendable (LibraryCatalog, [Song], String?) throws -> Void = { catalog, songs, importID in
            if failsWrites.withLock({ $0 }) { throw CocoaError(.fileWriteOutOfSpace) }
            try LibraryCatalogMirror.defaultReplaceAll(
                in: catalog, songs: songs, snapshotImportID: importID, chunkSize: LibraryScale.importBatchSize
            )
        }

        let library = MusicLibrary(storageDirectory: directory, preferExternalSnapshot: true, catalogSnapshotWriter: writer)
        XCTAssertTrue(library.catalogRequiresExternalSnapshotRetry, "The failed import must leave the retry owed")

        // 等重试期间来的修改排队。
        library.updateDisabledSourceIDs(["source-2"])
        XCTAssertEqual(library.disabledSourceIDs, [], "The change waits for the retry")

        // 修复前:这一句永远不返回(每条重放的修改又把自己排回去)。
        library.replayDeferredMutations()
        XCTAssertEqual(library.disabledSourceIDs, [], "Replaying while the retry is owed keeps the change queued")

        // 重试成功之后,排队的修改生效。
        failsWrites.withLock { $0 = false }
        guard case .success = await library.persistIncrementalNowAndWait() else {
            return XCTFail("The retried import must succeed")
        }
        XCTAssertFalse(library.catalogRequiresExternalSnapshotRetry)
        XCTAssertEqual(library.disabledSourceIDs, ["source-2"])
        XCTAssertEqual(Set(library.songs.map(\.id)), ["old", "imported"])
        await library.stopCatalogMirror()
    }

    /// 真机上见到的那份快照:一首歌都没有,也没有「歌另存在目录里」的记号,而目录里是整个曲库。
    /// 照内嵌快照处理会拿空表整库替换、再把歌单按「没有的歌」清空;必须以目录为准。
    func testASonglessSnapshotWithoutTheCatalogMarkerDoesNotEraseTheLibrary() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("PrimuseSonglessSnapshot-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let seed = MusicLibrary(storageDirectory: directory)
        seed.addSongs([song("one"), song("two")], affectedSourceIDs: ["source-1"])
        let playlist = seed.createPlaylist(name: "Kept")
        seed.add(songID: "one", toPlaylist: playlist.id)
        guard case .success = await seed.persistNowAndWait() else {
            return XCTFail("The seed library did not finish persistence")
        }
        await seed.stopCatalogMirror()

        // 把磁盘上的快照换成「没有歌、没有记号」的那种,歌单留着;备份和校验指纹拿掉,免得读取绕开它。
        let snapshotURL = directory.appendingPathComponent("library-cache.json")
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var broken = try decoder.decode(MusicLibrary.Snapshot.self, from: Data(contentsOf: snapshotURL))
        XCTAssertEqual(broken.separateSongStore, true, "The seed keeps its songs in the catalog")
        broken.separateSongStore = nil
        broken.songs = []
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(broken).write(to: snapshotURL, options: .atomic)
        for name in ["library-cache.backup.json", "library-cache.verified-fingerprint.json"] {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }

        let reopened = MusicLibrary(storageDirectory: directory)
        XCTAssertFalse(reopened.catalogRequiresExternalSnapshotRetry)
        XCTAssertEqual(Set(reopened.songs.map(\.id)), ["one", "two"], "The catalog still holds the library")
        XCTAssertEqual(reopened.songIDs(forPlaylist: playlist.id), ["one"], "Playlists keep their songs")
        await reopened.stopCatalogMirror()

        let catalog = try LibraryCatalog(path: directory.appendingPathComponent("library-catalog.sqlite").path)
        XCTAssertEqual(try catalog.readingOneVersion { try $0.songIDSet(.everything) }.value, ["one", "two"])
    }

    /// 写的一侧:目录暂时答不了时写出去的快照没有歌、也没有记号,正是上面那种会把曲库删空的文件。这时不写。
    func testNoSnapshotIsWrittenWithoutTheCatalogMarkerWhileTheCatalogCannotAnswer() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("PrimuseMarkerlessWrite-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let library = MusicLibrary(storageDirectory: directory)
        library.addSongs([song("one"), song("two")], affectedSourceIDs: ["source-1"])
        guard case .success = await library.persistNowAndWait() else {
            return XCTFail("The seed library did not finish persistence")
        }
        await library.stopCatalogMirror()
        XCTAssertFalse(library.hasAuthoritativeCatalog, "A stopped mirror is the state under test")

        // 小状态变了,照常请求落盘;目录答不了,这次不能写出没有记号的快照。
        _ = library.createPlaylist(name: "Later")
        let finished = expectation(description: "persist returned")
        Task { @MainActor in
            _ = await library.persistNowAndWait()
            finished.fulfill()
        }
        await fulfillment(of: [finished], timeout: 20)

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let onDisk = try decoder.decode(
            MusicLibrary.Snapshot.self, from: Data(contentsOf: directory.appendingPathComponent("library-cache.json"))
        )
        XCTAssertTrue(
            !onDisk.songs.isEmpty || onDisk.separateSongStore == true,
            "A snapshot on disk without songs must say that the songs live in the catalog"
        )
    }

    /// 系统升级之后的那次启动:打开目录时只拆掉按系统排序规则建的索引(不在启动路径上重排),曲库马上可用,
    /// 缺的索引由目录镜像在空闲时补齐。
    func testALibraryOpenedAfterASystemChangeIsUsableAtOnceAndGetsItsSortIndexesBackInTheBackground() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("PrimuseCollationChange-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let seed = MusicLibrary(storageDirectory: directory)
        seed.addSongs([song("one"), song("two"), song("three")], affectedSourceIDs: ["source-1"])
        guard case .success = await seed.persistNowAndWait() else {
            return XCTFail("The seed library did not finish persistence")
        }
        await seed.stopCatalogMirror()

        // 把目录变成「在另一个系统版本上建好的」:用别的版本串打开一次(拆索引),当场补齐(索引都在、记的是那个版本)。
        let catalogPath = directory.appendingPathComponent("library-catalog.sqlite").path
        do {
            let elsewhere = try LibraryCatalog(path: catalogPath, systemVersion: "Version 0.0 (Build elsewhere)")
            XCTAssertNotNil(elsewhere.localizedIndexDropAtOpen)
            XCTAssertTrue(try elsewhere.buildPendingSortIndexes())
            XCTAssertFalse(try elsewhere.hasPendingSortIndexes())
        }

        let reopened = MusicLibrary(
            disabledSourceIDs: [], storageDirectory: directory, artistNameConfiguration: .defaultValue,
            deferredMaintenanceAllowed: { true }, catalogMirroring: .enabled(startDelay: .zero)
        )
        XCTAssertEqual(Set(reopened.songs.map(\.id)), ["one", "two", "three"], "usable at once, nothing lost")
        let host = try XCTUnwrap(reopened.catalogHost)
        await reopened.waitForCatalogMirror()
        let catalog = try XCTUnwrap(host.mirror.readableCatalog)
        XCTAssertEqual(try catalog.collationSystemVersion(), ProcessInfo.processInfo.operatingSystemVersionString)
        let deadline = ContinuousClock.now + .seconds(30)
        while try catalog.hasPendingSortIndexes(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertFalse(try catalog.hasPendingSortIndexes(), "the mirror rebuilt the sort indexes while idle")
        XCTAssertEqual(Set(reopened.songs.map(\.id)), ["one", "two", "three"])
        await reopened.stopCatalogMirror()
    }

    private func song(_ id: String) -> Song {
        Song(id: id, title: id, fileFormat: .mp3, filePath: "/music/\(id).mp3", sourceID: "source-1")
    }
}
