import Foundation
import Observation
import os
import PrimuseKit
import SQLite3
import XCTest
@testable import Primuse

/// 重新打开、什么都没改的时候目录一行都不该动,也不该当成「内容变了」:大曲库里动一次就是整张表删掉重写、首页整库多算一遍。
@MainActor
final class CatalogColdStartTests: XCTestCase {
    private var directory: URL!

    override func setUp() async throws {
        try await super.setUp()
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("CatalogColdStart-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
        try await super.tearDown()
    }

    // MARK: 按文件编号寻址的网盘:扫描状态给的父文件夹

    private static let folders = AlbumArtistFolderIndex(parentsBySource: [
        "drive-1": Dictionary(uniqueKeysWithValues: (0..<12).map { ("file-\($0)", "folder-\($0 / 4)") }),
    ])

    private struct FolderTable: Equatable {
        var revision: Int64
        var rows: Int
        var songsWithFolder: Int
        var sources: String?
    }

    /// 扫描状态和曲库各读各的,谁先好不一定。
    private enum Arrival: CaseIterable {
        case whilePreparing, afterPublishing, both, never
    }

    func testReopeningWithAnIDAddressedDriveLeavesItsFolderTableAlone() async throws {
        try await seedLibrary()
        let recorded = try await reopened(.afterPublishing)
        XCTAssertEqual(recorded.rows, 12)
        XCTAssertEqual(recorded.songsWithFolder, 12)
        for arrival in Arrival.allCases {
            let after = try await reopened(arrival)
            XCTAssertEqual(after, recorded, "\(arrival): nothing changed, nothing is written")
        }
    }

    /// 源真的删掉了:交来的是一份空表,不管那时曲库准备好没有,旧的行都要清掉。
    func testARemovedDriveGivesUpItsFolderRows() async throws {
        for arrival in [Arrival.whilePreparing, .afterPublishing] {
            try await seedLibrary()
            let recorded = try await reopened(.afterPublishing)
            XCTAssertEqual(recorded.rows, 12)
            let after = try await reopened(arrival, folders: .empty)
            XCTAssertEqual(after.rows, 0, "\(arrival)")
            XCTAssertEqual(after.songsWithFolder, 0, "\(arrival)")
            XCTAssertEqual(after.sources, "[]", "\(arrival)")
            XCTAssertGreaterThan(after.revision, recorded.revision)
            try FileManager.default.removeItem(at: directory)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
    }

    private func seedLibrary() async throws {
        var songs = (0..<12).map { index in
            Song(id: "drive-\(index)", title: "Harbor \(index)", albumTitle: "Paper Tides", artistName: "Singer \(index % 3)",
                 duration: 180, fileFormat: .flac, filePath: "file-\(index)", sourceID: "drive-1")
        }
        songs += (0..<8).map { index in
            Song(id: "nas-\(index)", title: "Meadow \(index)", albumTitle: "Quiet Rooms", artistName: "Ada",
                 duration: 200, fileFormat: .flac, filePath: "/Music/Quiet Rooms/\(index).flac", sourceID: "nas-1")
        }
        let library = MusicLibrary(storageDirectory: directory)
        library.updateAlbumArtistFolders(Self.folders)
        library.addSongs(songs, affectedSourceIDs: ["drive-1", "nas-1"])
        guard case .success = await library.persistNowAndWait() else { return XCTFail("the seed did not reach the disk") }
        await library.waitForCatalogMirror()
        await closeCatalog(of: library)
    }

    /// 像打开 App 那样重新打开一次再关上,给出关上之后磁盘上的样子。
    private func reopened(_ arrival: Arrival, folders: AlbumArtistFolderIndex = CatalogColdStartTests.folders) async throws -> FolderTable {
        let library = MusicLibrary.makePreparing(storageDirectory: directory, disabledSourceIDs: [])
        if arrival == .whilePreparing || arrival == .both { library.updateAlbumArtistFolders(folders) }
        let prepared = await MusicLibrary.prepareStartup(
            disabledSourceIDs: [], knownSourceIDs: ["drive-1", "nas-1"], storageDirectory: directory
        )
        library.publish(prepared)
        XCTAssertTrue(library.isReady)
        if arrival == .afterPublishing || arrival == .both { library.updateAlbumArtistFolders(folders) }
        await library.waitForCatalogMirror()
        if arrival != .never { XCTAssertEqual(library.albumArtistFolders, folders, "\(arrival)") }
        await closeCatalog(of: library)
        return try folderTable()
    }

    private func folderTable() throws -> FolderTable {
        let path = directory.appendingPathComponent("library-catalog.sqlite").path
        let catalog = try LibraryCatalog(path: path)
        defer { catalog.close() }
        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &handle), SQLITE_OK)
        defer { sqlite3_close(handle) }
        func count(_ sql: String) -> Int {
            var statement: OpaquePointer?
            XCTAssertEqual(sqlite3_prepare_v2(handle, sql, -1, &statement, nil), SQLITE_OK, sql)
            defer { sqlite3_finalize(statement) }
            XCTAssertEqual(sqlite3_step(statement), SQLITE_ROW)
            return Int(sqlite3_column_int64(statement, 0))
        }
        return FolderTable(
            revision: try catalog.revision(),
            rows: count("SELECT count(*) FROM fileParent"),
            songsWithFolder: count("SELECT count(*) FROM song WHERE inferenceDirectory IS NOT NULL"),
            sources: try catalog.mirrorMetadata(LibraryCatalogMirror.MetaKey.folderParentSources)
        )
    }

    // MARK: 发行类别算齐了没有

    /// 打开后头一次查明「本来就齐」:目录没变,只让问过「齐了没有」的地方再问一次。
    func testFindingReleaseCategoriesCompleteIsNotAContentChange() async throws {
        let events = try await eventsOfAColdOpen(categoriesComplete: true)
        XCTAssertEqual(events.confirmations, 1)
        XCTAssertEqual(events.invalidations, [], "nothing in the catalog changed")
    }

    /// 从没算齐补到算齐:专辑行真的变了,整个目录当成变了。
    func testCompletingReleaseCategoriesInvalidatesTheContent() async throws {
        let events = try await eventsOfAColdOpen(categoriesComplete: false)
        XCTAssertEqual(events.confirmations, 0)
        XCTAssertEqual(events.invalidations, ["release categories"])
    }

    private func eventsOfAColdOpen(categoriesComplete: Bool) async throws -> (confirmations: Int, invalidations: [String]) {
        let catalogURL = directory.appendingPathComponent("library-catalog.sqlite")
        do {
            let seed = try LibraryCatalog(path: catalogURL.path)
            defer { seed.close() }
            _ = try seed.apply(upserts: LibraryCatalogMirrorTests.makeSongs(40))
            try seed.setGroupingConfiguration(LibraryCatalogMirrorTests.defaultInputs.grouping)
            try seed.markAuthoritative(minimumSongsContentRevision: 1)
            if !categoriesComplete { try seed.simulateReleaseCategoryUpgradeForTesting() }
        }
        let events = OSAllocatedUnfairLock<(confirmations: Int, invalidations: [String])>(initialState: (0, []))
        let pending = LibraryPendingSongWrites()
        let mirror = LibraryCatalogMirror(
            environment: LibraryCatalogMirrorEnvironment(
                catalogURL: catalogURL, storeURL: directory.appendingPathComponent("library-songs.sqlite")
            ),
            pendingWrites: pending
        ) { event in
            switch event {
            case .releaseCategoriesConfirmed: events.withLock { $0.confirmations += 1 }
            case .invalidatedAll(let reason, _): events.withLock { $0.invalidations.append(reason) }
            default: break
            }
        }
        let catalog = try LibraryCatalog(path: catalogURL.path)
        XCTAssertFalse(mirror.releaseCategoriesComplete, "not known yet")
        mirror.configureAuthoritativeReady(catalog: catalog, ownerReady: true, pendingWrites: pending)
        for _ in 0..<1_000 where !mirror.releaseCategoriesComplete { try await Task.sleep(for: .milliseconds(10)) }
        await mirror.waitUntilIdle()
        XCTAssertTrue(mirror.releaseCategoriesComplete)
        await mirror.stop()
        await mirror.waitForLocalizedIndexVerificationForTesting()
        catalog.close()
        return events.withLock { $0 }
    }

    /// 「查明本来就齐」只叫醒问「齐了没有」的地方;跟着歌曲、专辑、整个目录走的(首页的文件夹索引)不动。攒着改动的时候也送得到。
    func testConfirmedCategoriesWakeOnlyWhoAskedAboutThem() throws {
        let revisions = LibraryCatalogRevisions()
        let relay = LibraryCatalogEventRelay(rowCache: LibraryRowCache(capacity: 8), revisions: revisions)
        relay.holdChangesUntilOwnerIsReady()
        let woken = OSAllocatedUnfairLock<[String]>(initialState: [])
        func watch(_ name: String, _ read: () -> Void) {
            withObservationTracking(read) { woken.withLock { $0.append(name) } }
        }
        watch("categories") { _ = revisions.releaseCategories }
        watch("everything") { _ = revisions.everything }
        watch("content") { _ = (revisions.songs, revisions.albums, revisions.artists, revisions.folders, revisions.catalogRevision) }

        relay.handle(.releaseCategoriesConfirmed)
        relay.drain()
        XCTAssertEqual(woken.withLock { $0 }, ["categories"])

        relay.ownerBecameReady()
        relay.handle(.invalidatedAll(reason: "release categories"))
        relay.drain()
        XCTAssertEqual(Set(woken.withLock { $0 }), ["categories", "everything", "content"])
    }

    /// 页面问的是 `LibraryCatalogHost.releaseCategoriesComplete`:两种「变成齐了」都让它再问一次。
    func testReadersAskAgainWhicheverWayCategoriesBecomeComplete() async throws {
        try await seedLibrary()
        let library = closingAtTeardown(MusicLibrary(storageDirectory: directory))
        await library.waitForCatalogMirror()
        let host = try XCTUnwrap(library.catalogHost)
        XCTAssertTrue(host.releaseCategoriesComplete)
        for (name, change) in [
            ("confirmed", { host.revisions.noteReleaseCategoriesConfirmed() }),
            ("completed", { host.revisions.apply(.everything()) }),
        ] {
            let asksAgain = OSAllocatedUnfairLock(initialState: false)
            withObservationTracking { _ = host.releaseCategoriesComplete } onChange: { asksAgain.withLock { $0 = true } }
            change()
            XCTAssertTrue(asksAgain.withLock { $0 }, name)
        }
    }
}
