import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// 升级与打开目录这条路上「答不了不等于没有」的几条保证:旧歌曲文件读不出来不当成空库;损坏的目录留着不删;
/// 目录从空重新开始的这段时间,歌单成员与播放记录不照它清;退休的旧文件过了保留期、与旧库对得上才清。
@MainActor
final class CatalogUpgradeSafetyTests: XCTestCase {
    private var rootDirectory: URL!
    private var libraries: [MusicLibrary] = []

    override func setUp() async throws {
        try await super.setUp()
        rootDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("CatalogUpgradeSafetyTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: rootDirectory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        CatalogUpgradeLaunchSession.overrideIDForTesting = nil
        CatalogAuthoritativeBootstrapPlan.retiredLegacyFilesRetentionForTesting = nil
        for library in libraries {
            await library.stopCatalogMirror()
        }
        libraries.removeAll()
        try? FileManager.default.removeItem(at: rootDirectory)
        try await super.tearDown()
    }

    private func makeSubdirectory(_ name: String) throws -> URL {
        let dir = rootDirectory.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func track(_ library: MusicLibrary) -> MusicLibrary {
        libraries.append(library)
        return library
    }

    private static func makeSong(_ index: Int) -> Song {
        Song(
            id: "song-\(index)",
            title: "Track \(index)",
            albumTitle: "Album",
            artistName: "Artist",
            duration: 200,
            fileFormat: .flac,
            filePath: "/Music/Album/\(index).flac",
            sourceID: "source-a"
        )
    }

    /// 小状态快照:歌不在它里面(另外存着),带一张歌单。
    private func writeSonglessSnapshot(in directory: URL, playlistSongIDs: [String: [String]] = [:]) throws {
        var snapshot = MusicLibrary.Snapshot(
            songs: [], playlists: playlistSongIDs.keys.sorted().map { Playlist(id: $0, name: $0) }
        )
        snapshot.separateSongStore = true
        snapshot.playlistSongIDs = playlistSongIDs
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(snapshot).write(to: directory.appendingPathComponent("library-cache.json"), options: .atomic)
    }

    private static let notADatabase = Data(repeating: 0xAB, count: 16_384)

    // MARK: - 旧歌曲文件读不出来

    func testALegacyStoreThatCannotBeReadIsNotTreatedAsAnEmptyLibrary() throws {
        let dir = try makeSubdirectory("unreadable-store")
        let storeURL = dir.appendingPathComponent("library-songs.sqlite")
        try Self.notADatabase.write(to: storeURL)
        try writeSonglessSnapshot(in: dir, playlistSongIDs: ["p-1": ["song-1"]])

        guard case .unreadable(let fileName, _) = CatalogUpgradeLegacySource.detect(in: dir) else {
            return XCTFail("a store that cannot be read must not be reported as holding no songs")
        }
        XCTAssertEqual(fileName, "library-songs.sqlite")

        guard case .failed = CatalogAuthoritativeBootstrapPlan.openAndClassify(directory: dir, log: { _ in }) else {
            return XCTFail("the launch must stop instead of promoting an empty catalog")
        }
        // 空目录没有被标成歌曲真相,旧文件原样留着:下次启动还能再试。
        let catalog = try LibraryCatalog(path: dir.appendingPathComponent("library-catalog.sqlite").path)
        XCTAssertFalse(try catalog.isAuthoritative())
        XCTAssertEqual(try Data(contentsOf: storeURL), Self.notADatabase)
    }

    func testASnapshotThatCannotBeReadIsNotTreatedAsAnEmptyLibrary() throws {
        let dir = try makeSubdirectory("unreadable-snapshot")
        let snapshotURL = dir.appendingPathComponent("library-cache.json")
        try writeSonglessSnapshot(in: dir)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: snapshotURL.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: snapshotURL.path) }
        try XCTSkipIf((try? Data(contentsOf: snapshotURL)) != nil, "this user can read the file regardless of its permissions")

        guard case .unreadable(let fileName, _) = CatalogUpgradeLegacySource.detect(in: dir) else {
            return XCTFail("a snapshot that cannot be read must not be reported as holding no songs")
        }
        XCTAssertEqual(fileName, "library-cache.json")
    }

    func testAnEmptyOrNeverWrittenLegacyStoreCountsAsNoSongs() throws {
        let dir = try makeSubdirectory("empty-store")
        let storeURL = dir.appendingPathComponent("library-songs.sqlite")
        XCTAssertEqual(CatalogUpgradeLegacySource.probeStore(at: storeURL), .empty)

        try Data().write(to: storeURL)
        XCTAssertEqual(CatalogUpgradeLegacySource.probeStore(at: storeURL), .empty)
        try FileManager.default.removeItem(at: storeURL)

        do {
            let store = try IncrementalSongStore(path: storeURL.path)
            _ = try store.replaceAll(with: [], snapshotImportID: nil)
        }
        XCTAssertEqual(CatalogUpgradeLegacySource.probeStore(at: storeURL), .empty)
        guard case .none = CatalogUpgradeLegacySource.detect(in: dir) else {
            return XCTFail("an empty store holds no songs")
        }
    }

    func testAnUnreadableStoreIsLeftAloneWhenTheSnapshotCarriesTheSongs() throws {
        let dir = try makeSubdirectory("inline-snapshot")
        try Self.notADatabase.write(to: dir.appendingPathComponent("library-songs.sqlite"))
        try Data(#"{"songs":[{"id":"a"},{"id":"b"}]}"#.utf8)
            .write(to: dir.appendingPathComponent("library-cache.json"))

        // 歌在快照里(不到 2,000 首的走装载那条路导入):读不出来的旧歌曲库只是残留,不挡启动。
        guard case .none = CatalogUpgradeLegacySource.detect(in: dir) else {
            return XCTFail("the snapshot holds the songs, so the stale store does not matter")
        }
    }

    // MARK: - 目录损坏或者不见了

    func testACorruptCatalogIsKeptAsideAndTheNewOneRemembersItStartedEmpty() throws {
        let dir = try makeSubdirectory("corrupt-catalog")
        let fm = FileManager.default
        try Self.notADatabase.write(to: dir.appendingPathComponent("library-catalog.sqlite"))
        try writeSonglessSnapshot(in: dir, playlistSongIDs: ["p-1": ["song-1", "song-2"]])

        guard case .authoritativeReady(let catalog, _) =
            CatalogAuthoritativeBootstrapPlan.openAndClassify(directory: dir, log: { _ in }) else {
            return XCTFail("the app must come up on a new catalog")
        }
        XCTAssertEqual(try catalog.songCount(.everything), 0)
        XCTAssertNotNil(try catalog.rebuiltAfterCorruptionAt())

        let kept = try fm.contentsOfDirectory(atPath: dir.path)
            .filter { $0.hasPrefix(CatalogAuthoritativeBootstrapPlan.quarantinedCatalogPrefix) }
        XCTAssertEqual(kept.count, 1, "the corrupt catalog must be kept, not deleted")
        XCTAssertEqual(try Data(contentsOf: dir.appendingPathComponent(try XCTUnwrap(kept.first))), Self.notADatabase)
    }

    func testOnlyTheNewestCorruptCatalogIsKept() throws {
        let dir = try makeSubdirectory("corrupt-twice")
        let fm = FileManager.default
        let catalogURL = dir.appendingPathComponent("library-catalog.sqlite")
        let first = Data(repeating: 0x01, count: 4_096)
        let second = Data(repeating: 0x02, count: 4_096)

        try first.write(to: catalogURL)
        XCTAssertTrue(CatalogAuthoritativeBootstrapPlan.quarantineCatalogFiles(
            at: catalogURL, now: Date(timeIntervalSince1970: 1_800_000_000)
        ))
        try second.write(to: catalogURL)
        try Data("wal".utf8).write(to: URL(fileURLWithPath: catalogURL.path + "-wal"))
        XCTAssertTrue(CatalogAuthoritativeBootstrapPlan.quarantineCatalogFiles(
            at: catalogURL, now: Date(timeIntervalSince1970: 1_800_000_500)
        ))

        XCTAssertFalse(fm.fileExists(atPath: catalogURL.path))
        XCTAssertFalse(fm.fileExists(atPath: catalogURL.path + "-wal"))
        let kept = try fm.contentsOfDirectory(atPath: dir.path).sorted()
        XCTAssertEqual(kept, ["library-catalog.corrupt-1800000500.sqlite", "library-catalog.corrupt-1800000500.sqlite-wal"])
        XCTAssertEqual(try Data(contentsOf: dir.appendingPathComponent(kept[0])), second)
    }

    func testACatalogThatWentMissingIsRememberedAsStartingEmpty() throws {
        // 小状态说歌另外存着,旧歌曲库早已退休清掉,目录文件却不在:歌本来在目录里。
        let lost = try makeSubdirectory("catalog-lost")
        try writeSonglessSnapshot(in: lost, playlistSongIDs: ["p-1": ["song-1"]])
        guard case .authoritativeReady(let lostCatalog, _) =
            CatalogAuthoritativeBootstrapPlan.openAndClassify(directory: lost, log: { _ in }) else {
            return XCTFail("the app must come up on a new catalog")
        }
        XCTAssertNotNil(try lostCatalog.rebuiltAfterCorruptionAt())

        // 全新安装:什么都没有,不是丢了。
        let fresh = try makeSubdirectory("fresh-install")
        guard case .authoritativeReady(let freshCatalog, _) =
            CatalogAuthoritativeBootstrapPlan.openAndClassify(directory: fresh, log: { _ in }) else {
            return XCTFail("a fresh install starts on an empty catalog")
        }
        XCTAssertNil(try freshCatalog.rebuiltAfterCorruptionAt())

        // 旧歌曲库还在、里面确实一首歌都没有:空库是真的。
        let empty = try makeSubdirectory("empty-library")
        try writeSonglessSnapshot(in: empty)
        do {
            let store = try IncrementalSongStore(path: empty.appendingPathComponent("library-songs.sqlite").path)
            _ = try store.replaceAll(with: [], snapshotImportID: nil)
        }
        guard case .authoritativeReady(let emptyCatalog, _) =
            CatalogAuthoritativeBootstrapPlan.openAndClassify(directory: empty, log: { _ in }) else {
            return XCTFail("an empty library starts on an empty catalog")
        }
        XCTAssertNil(try emptyCatalog.rebuiltAfterCorruptionAt())
    }

    func testPlaylistMembersSurviveALaunchOnACatalogThatStartedEmpty() async throws {
        let dir = try makeSubdirectory("playlists-survive")
        try Self.notADatabase.write(to: dir.appendingPathComponent("library-catalog.sqlite"))
        try writeSonglessSnapshot(in: dir, playlistSongIDs: ["p-1": ["song-1", "song-2"]])

        let library = track(MusicLibrary(storageDirectory: dir, artistNameConfiguration: .defaultValue))
        await library.waitForCatalogMirror()
        XCTAssertNotNil(library.catalogHost?.rebuiltAfterCorruptionAt)

        // 启动时那一遍清理与这里再叫的一遍都不动:目录里没有这两首歌,不能证明它们不在了。
        let skipped = await library.cleanPlaylistAndHistoryEntriesWithoutTheModel()
        XCTAssertNil(skipped)
        library.cleanPlaylistAndHistoryEntriesForTesting()
        XCTAssertEqual(library.playlistSongIDs["p-1"], ["song-1", "song-2"])

        // 这份不完整的曲库也不自动上传去替换云端那一份。
        let sync = LibrarySnapshotSync(storageDirectoryURL: dir)
        XCTAssertNil(sync.automaticUploadFingerprint())
        XCTAssertFalse(sync.hasPendingAutomaticUpload())

        // 只补齐了两个源里的一个:记号还在。
        library.catalogHost?.noteSourceRefilled("source-a", requiredSourceIDs: ["source-a", "source-b"])
        library.catalogHost?.mirror.workQueue.sync {}
        await Task.yield()
        XCTAssertNotNil(library.catalogHost?.rebuiltAfterCorruptionAt)

        // 对照:每个源都重新完整扫描过、记号去掉之后,同样的清理照常进行,自动上传也恢复。
        library.catalogHost?.noteSourceRefilled("source-b", requiredSourceIDs: ["source-a", "source-b"])
        library.catalogHost?.mirror.workQueue.sync {}
        for _ in 0..<200 where library.catalogHost?.rebuiltAfterCorruptionAt != nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNil(library.catalogHost?.rebuiltAfterCorruptionAt)
        XCTAssertNotNil(sync.automaticUploadFingerprint())
        _ = await library.cleanPlaylistAndHistoryEntriesWithoutTheModel()
        XCTAssertEqual(library.playlistSongIDs["p-1"] ?? [], [])
    }

    // MARK: - 退休的旧文件

    private static let retiredNames = [
        "library-songs.sqlite", "library-songs.sqlite-wal", "library-songs.sqlite-shm",
        "library-startup-cache.plist", "library-derived-index.plist", "library-songs-fallback.json",
    ]

    private func writeRetiredFiles(in directory: URL) throws {
        for name in Self.retiredNames {
            try Data("retired".utf8).write(to: directory.appendingPathComponent(name))
        }
    }

    private func remainingRetiredFiles(in directory: URL) -> [String] {
        Self.retiredNames.filter { FileManager.default.fileExists(atPath: directory.appendingPathComponent($0).path) }
    }

    func testRetiredLegacyFilesAreKeptThroughTheRetentionPeriod() throws {
        let dir = try makeSubdirectory("retention")
        let catalog = try LibraryCatalog(path: dir.appendingPathComponent("library-catalog.sqlite").path)
        let migratedAt = Date(timeIntervalSince1970: 1_800_000_000)
        try catalog.markAuthoritative(migratedInSession: "upgrade", minimumSongsContentRevision: 1, migratedAt: migratedAt)
        try writeRetiredFiles(in: dir)
        let retention = LibraryCatalog.retiredLegacyFilesRetention

        CatalogAuthoritativeBootstrapPlan.cleanupRetiredLegacyFilesIfNeeded(
            directory: dir, catalog: catalog, sessionID: "next-launch",
            now: migratedAt.addingTimeInterval(retention - 60), log: { _ in }
        )
        XCTAssertEqual(remainingRetiredFiles(in: dir), Self.retiredNames, "still inside the retention period")

        CatalogAuthoritativeBootstrapPlan.cleanupRetiredLegacyFilesIfNeeded(
            directory: dir, catalog: catalog, sessionID: "next-launch",
            now: migratedAt.addingTimeInterval(retention), log: { _ in }
        )
        XCTAssertEqual(remainingRetiredFiles(in: dir), [])
        XCTAssertFalse(try catalog.shouldCleanRetiredLegacyFiles(
            currentSessionID: "later-launch", now: migratedAt.addingTimeInterval(retention * 2)
        ))
    }

    func testRetiredLegacyFilesAreKeptWhenTheUpgradeDidNotMatchTheLegacyStore() throws {
        let dir = try makeSubdirectory("discrepancy")
        let catalog = try LibraryCatalog(path: dir.appendingPathComponent("library-catalog.sqlite").path)
        let migratedAt = Date(timeIntervalSince1970: 1_800_000_000)
        try catalog.markAuthoritative(
            migratedInSession: "upgrade", minimumSongsContentRevision: 1,
            migratedAt: migratedAt, upgradeDiscrepancy: "store=3 catalog=2"
        )
        try writeRetiredFiles(in: dir)

        CatalogAuthoritativeBootstrapPlan.cleanupRetiredLegacyFilesIfNeeded(
            directory: dir, catalog: catalog, sessionID: "next-launch",
            now: migratedAt.addingTimeInterval(LibraryCatalog.retiredLegacyFilesRetention * 10), log: { _ in }
        )
        XCTAssertEqual(remainingRetiredFiles(in: dir), Self.retiredNames)
    }

    func testTheImportIsComparedWithTheLegacyStoreBeforeTheCatalogIsTrusted() throws {
        let dir = try makeSubdirectory("compare")
        let storeURL = dir.appendingPathComponent("library-songs.sqlite")
        let songs = (0..<3).map(Self.makeSong)
        do {
            let store = try IncrementalSongStore(path: storeURL.path)
            _ = try store.replaceAll(with: songs, snapshotImportID: nil)
        }
        let catalog = try LibraryCatalog(path: dir.appendingPathComponent("library-catalog.sqlite").path)

        _ = try catalog.apply(upserts: Array(songs.prefix(2)))
        XCTAssertEqual(
            LibraryCatalogMirror.storeImportDiscrepancy(storeURL: storeURL, catalog: catalog), "store=3 catalog=2"
        )
        _ = try catalog.apply(upserts: songs)
        XCTAssertNil(LibraryCatalogMirror.storeImportDiscrepancy(storeURL: storeURL, catalog: catalog))

        try Self.notADatabase.write(to: storeURL)
        XCTAssertNotNil(
            LibraryCatalogMirror.storeImportDiscrepancy(storeURL: storeURL, catalog: catalog),
            "a store that can no longer be counted is not a match"
        )
    }

    // MARK: - 升级没做成时界面给出说明

    func testAFailedUpgradeIsShownInsteadOfAnEmptyLibrary() {
        XCTAssertTrue(CatalogUpgradeMigrationState.failed("disk full").showsProgressUI)
        XCTAssertTrue(CatalogUpgradeMigrationState.failed("disk full").isFailed)
        XCTAssertFalse(CatalogUpgradeMigrationState.ready.showsProgressUI)
        XCTAssertFalse(CatalogUpgradeMigrationState.idle.showsProgressUI)
        XCTAssertFalse(CatalogUpgradeMigrationState.migrating(imported: 1, total: 19_999, phase: .importingSongs).isFailed)
    }
}
