import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// 扫描剪枝、源移除与目录写入落盘三处「读不出 / 没做成」不能当「没有」的回归。
@MainActor
final class ScanPruneAndWriteDurabilityTests: XCTestCase {
    private var rootDirectory: URL!
    private var libraries: [MusicLibrary] = []

    private final class RootFileManager: FileManager, @unchecked Sendable {
        let root: URL
        init(root: URL) { self.root = root; super.init() }
        override func urls(for directory: FileManager.SearchPathDirectory,
                           in domainMask: FileManager.SearchPathDomainMask) -> [URL] { [root] }
    }

    override func setUp() async throws {
        try await super.setUp()
        rootDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ScanPruneAndWriteDurabilityTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: rootDirectory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        for library in libraries { await library.stopCatalogMirror() }
        libraries.removeAll()
        try? FileManager.default.removeItem(at: rootDirectory)
        try await super.tearDown()
    }

    private func makeLibrary(_ name: String) throws -> (MusicLibrary, URL) {
        let dir = rootDirectory.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let library = MusicLibrary(storageDirectory: dir, artistNameConfiguration: .defaultValue)
        libraries.append(library)
        XCTAssertTrue(library.isUsable)
        return (library, dir)
    }

    private static func song(_ id: String, source: String) -> Song {
        var song = Song(
            id: id, title: id, albumTitle: "Album", artistName: "Artist", albumArtistName: "Artist",
            trackNumber: 1, discNumber: 1, duration: 200, fileFormat: .flac,
            filePath: "/Music/\(id).flac", sourceID: source, genre: nil, year: 2024
        )
        song.dateAdded = Date(timeIntervalSince1970: 1_710_000_000)
        return song
    }

    private func catalogSongIDs(in dir: URL) -> Set<String> {
        Set((LibraryCatalog.readAllSongsIfAuthoritative(
            atCatalogPath: dir.appendingPathComponent("library-catalog.sqlite").path
        ) ?? []).map(\.id))
    }

    // MARK: C1

    func testFolderRemovalKeepSetIsNilWhenTheCatalogCouldNotListTheSource() {
        XCTAssertNil(ScanService.folderRemovalKeepSet(
            existing: nil, locallyRemoved: ["local"], walked: ["walked"], removed: ["gone"]
        ))
        XCTAssertEqual(
            ScanService.folderRemovalKeepSet(
                existing: ["a", "gone", "b"], locallyRemoved: ["local"], walked: ["walked"], removed: ["gone"]
            ),
            ["a", "b", "local", "walked"]
        )
        // 读成功但这个源确实没有歌: 是空集, 不是读不出, 照常往下走。
        XCTAssertEqual(
            ScanService.folderRemovalKeepSet(existing: [], locallyRemoved: [], walked: [], removed: ["x"]), []
        )
    }

    func testCatalogSourceSongIDsAnswersWithTheSourceSongsWhenTheCatalogIsReadable() async throws {
        let (library, dir) = try makeLibrary("scan-ids")
        library.addSongs(
            [Self.song("a-1", source: "src-a"), Self.song("a-2", source: "src-a"), Self.song("b-1", source: "src-b")],
            affectedSourceIDs: ["src-a", "src-b"], pruneMissingSongs: false
        )
        _ = await library.catalogHost?.waitUntilAuthoritativeWritesCommitted()
        let scan = ScanService(fileManager: RootFileManager(root: dir), defersSyncStateLoading: true)
        let ids = await scan.catalogSourceSongIDs(sourceID: "src-a", library: library)
        XCTAssertEqual(ids, ["a-1", "a-2"])
        let kept = try await scan.folderRemovalKeepSet(
            sourceID: "src-a", walked: ["a-3"], removed: ["a-2"], library: library
        )
        XCTAssertEqual(kept, ["a-1", "a-3"])
    }

    // MARK: C2

    func testFailedSourceRemovalIsReportedAndLeavesTheSongsInTheCatalog() async throws {
        let (library, dir) = try makeLibrary("remove-fail")
        library.addSongs(
            [Self.song("a-1", source: "src-a"), Self.song("b-1", source: "src-b")],
            affectedSourceIDs: ["src-a", "src-b"], pruneMissingSongs: false
        )
        _ = await library.catalogHost?.waitUntilAuthoritativeWritesCommitted()
        await library.stopCatalogMirror()

        let result = await library.removeSongsForSourcesReportingFailure(["src-a"])
        XCTAssertNil(result, "a removal the catalog could not perform must not look like an empty removal")
        XCTAssertEqual(catalogSongIDs(in: dir), ["a-1", "b-1"])
    }

    func testSuccessfulSourceRemovalReturnsTheRemovedIDs() async throws {
        let (library, dir) = try makeLibrary("remove-ok")
        library.addSongs(
            [Self.song("a-1", source: "src-a"), Self.song("b-1", source: "src-b")],
            affectedSourceIDs: ["src-a", "src-b"], pruneMissingSongs: false
        )
        _ = await library.catalogHost?.waitUntilAuthoritativeWritesCommitted()
        let removed = await library.removeSongsForSourcesReportingFailure(["src-a"])
        XCTAssertEqual(removed, ["a-1"])
        _ = await library.catalogHost?.waitUntilAuthoritativeWritesCommitted()
        XCTAssertEqual(catalogSongIDs(in: dir), ["b-1"])
    }

    func testFailedSourceCleanupStaysPendingWithBackoffAndMergesFlags() {
        var first = AppServices.SourceCleanupRequest()
        first.purgePersistentCaches = true
        var arrivedMeanwhile = AppServices.SourceCleanupRequest()
        arrivedMeanwhile.removeImportedFiles = true
        let merged = AppServices.mergingFailedSourceCleanups(
            ["src-a": first, "src-b": first], into: ["src-a": arrivedMeanwhile]
        )
        XCTAssertEqual(Set(merged.keys), ["src-a", "src-b"])
        XCTAssertTrue(merged["src-a"]?.purgePersistentCaches == true)
        XCTAssertTrue(merged["src-a"]?.removeImportedFiles == true)
        XCTAssertEqual(merged["src-a"]?.failedAttempts, 1)
        let again = AppServices.mergingFailedSourceCleanups(merged, into: [:])
        XCTAssertEqual(again["src-a"]?.failedAttempts, 2)

        XCTAssertEqual(AppServices.sourceCleanupRetryDelay(failedAttempts: 1), .seconds(30))
        XCTAssertEqual(AppServices.sourceCleanupRetryDelay(failedAttempts: 2), .seconds(60))
        XCTAssertEqual(AppServices.sourceCleanupRetryDelay(failedAttempts: 50), .seconds(600))
    }

    // MARK: C3

    func testQueuedCatalogWritesAreInTheCatalogFileAfterTheExitCommit() async throws {
        let (library, dir) = try makeLibrary("exit-commit")
        library.addSongs(
            [Self.song("q-1", source: "src-a"), Self.song("q-2", source: "src-a")],
            affectedSourceIDs: ["src-a"], pruneMissingSongs: false
        )
        library.commitQueuedCatalogWritesBeforeExit()
        XCTAssertEqual(catalogSongIDs(in: dir), ["q-1", "q-2"])
    }

    func testQueuedCatalogWritesAreInTheCatalogFileAfterTheBackgroundCommit() async throws {
        let (library, dir) = try makeLibrary("background-commit")
        library.addSongs([Self.song("q-1", source: "src-a")], affectedSourceIDs: ["src-a"], pruneMissingSongs: false)
        let committed = await library.commitQueuedCatalogWrites()
        XCTAssertTrue(committed)
        XCTAssertEqual(catalogSongIDs(in: dir), ["q-1"])
    }
}
