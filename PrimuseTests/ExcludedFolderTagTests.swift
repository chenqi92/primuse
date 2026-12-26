import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// 选目录页、文件页上的「不放进资料库」(#651):菜单里给哪几项、存下来的样子、别的设备改过之后、文件夹改名挪走之后。
@MainActor
final class ExcludedFolderTagTests: XCTestCase {
    private var directory: URL!
    private let source = MusicSource(id: "tagged-nas", name: "NAS", type: .smb)

    override func setUp() async throws {
        try await super.setUp()
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ExcludedFolderTagTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
        try await super.tearDown()
    }

    private var storeURL: URL { directory.appendingPathComponent("kinds.json") }

    private func makeStore() -> SpokenWordStore {
        let store = SpokenWordStore(storeURL: storeURL)
        store.updateFolderTagSources([source])
        return store
    }

    private func song(_ id: String, _ path: String) -> Song {
        Song(id: id, title: id, duration: 60, fileFormat: .mp3, filePath: path, sourceID: source.id)
    }

    private func key(_ path: String) -> String { SpokenWordFolderTag.overrideKey(sourceID: source.id, path: path) }

    private func savedJSON() throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: storeURL)) as? [String: Any])
    }

    func testTheMenuOffersItForFoldersOnly() throws {
        let store = makeStore()
        let folder = try XCTUnwrap(DirectoryFolderTag.forFolder(path: "/Samples", of: source, store: store))
        XCTAssertEqual(folder.options(separatesAmbient: true), [.music, .spokenWord, .podcast, .ambient, .folderOnly, .excluded])
        XCTAssertEqual(folder.options(separatesAmbient: false), [.music, .spokenWord, .podcast, .folderOnly, .excluded])
        let whole = try XCTUnwrap(DirectoryFolderTag.forFolder(path: "/", of: source, store: store))
        XCTAssertFalse(whole.options(separatesAmbient: true).contains(.excluded), "a whole source is turned off instead")
        XCTAssertFalse(ListeningKindMoveButtons.targets(from: .music).contains(.excluded), "single songs are removed instead")
        store.setKind(.excluded, forSongIDs: ["one"])
        XCTAssertFalse(store.hasOverride(songID: "one"))

        let style = DirectoryFolderTagStyle(.excluded)
        XCTAssertNotEqual(style.title, "directory_tag_excluded", "the name is translated")
        XCTAssertNotEqual(try XCTUnwrap(style.caption), "directory_tag_excluded_caption")
        XCTAssertNil(DirectoryFolderTagStyle(.podcast).caption)
    }

    /// 网盘按文件编号寻址,新扫到的歌在哪个文件夹里要扫描走完才知道:选的时候就说清楚那时才隐藏。
    func testDrivesThatNameFilesByIDSayWhenNewSongsAreHidden() throws {
        let store = makeStore()
        XCTAssertFalse(try XCTUnwrap(DirectoryFolderTag.forFolder(path: "/Samples", of: source, store: store)).hidesAfterScan)
        let drive = MusicSource(id: "tagged-drive", name: "Drive", type: .googleDrive)
        XCTAssertTrue(try XCTUnwrap(DirectoryFolderTag.forFolder(path: "samples", of: drive, store: store)).hidesAfterScan)
        let caption = try XCTUnwrap(DirectoryFolderTagStyle(.excluded, hidesAfterScan: true).caption)
        XCTAssertNotEqual(caption, "directory_tag_excluded_drive_caption", "the note is translated")
        XCTAssertNotEqual(caption, DirectoryFolderTagStyle(.excluded).caption)
        XCTAssertNil(DirectoryFolderTagStyle(.music, hidesAfterScan: true).caption)
    }

    /// 标出去又改回「音乐」:标签整个去掉,里面的有声书照旧认得出来,不会因此成了歌;再选一次音乐才全当音乐。
    func testGoingBackToMusicBringsBooksBackAsBooks() throws {
        let store = makeStore()
        let track = song("track", "/Mixed/loop.mp3"), chapter = song("chapter", "/Mixed/part.m4b")
        func choose(_ kind: ListeningContentKind) throws {
            try XCTUnwrap(DirectoryFolderTag.forFolder(path: "/Mixed", of: source, store: store)).set(kind)
        }
        XCTAssertEqual(store.classificationSnapshot.kind(of: chapter), .spokenWord)
        try choose(.excluded)
        XCTAssertEqual(store.classificationSnapshot.kind(of: chapter), .excluded)
        try choose(.music)
        XCTAssertNil(store.overrideSnapshot[key("/Mixed")])
        XCTAssertEqual(store.classificationSnapshot.kind(of: chapter), .spokenWord)
        XCTAssertEqual(store.classificationSnapshot.kind(of: track), .music)
        XCTAssertEqual(try XCTUnwrap(DirectoryFolderTag.forFolder(path: "/Mixed", of: source, store: store)).kind, .music)
        try choose(.music)
        XCTAssertEqual(store.classificationSnapshot.kind(of: chapter), .music)
    }

    func testTheTagSurvivesARestartAndReadsAsMusicInOlderVersions() throws {
        let store = makeStore()
        let inside = song("inside", "/Samples/loop.mp3"), chapter = song("chapter", "/Samples/part.m4b")
        try XCTUnwrap(DirectoryFolderTag.forFolder(path: "/Samples", of: source, store: store)).set(.excluded)
        XCTAssertEqual(store.classificationSnapshot.kind(of: inside), .excluded)
        XCTAssertEqual(store.kind(for: inside), .music, "played from the files page it is still a song")
        XCTAssertEqual(store.kind(for: chapter), .spokenWord)
        store.persistLocally()

        let json = try savedJSON()
        XCTAssertEqual((json["overrides"] as? [String: String])?[key("/Samples")], "music")
        XCTAssertEqual(json["excludedFolderTags"] as? [String], [key("/Samples")])

        let restored = makeStore()
        XCTAssertEqual(restored.folderKind(sourceID: source.id, path: "/Samples"), .excluded)
        XCTAssertEqual(restored.classificationSnapshot.kind(of: inside), .excluded)
        try XCTUnwrap(DirectoryFolderTag.forFolder(path: "/Samples", of: source, store: restored)).set(.music)
        XCTAssertEqual(restored.classificationSnapshot.kind(of: inside), .music)
        restored.persistLocally()
        XCTAssertEqual(try savedJSON()["excludedFolderTags"] as? [String], [])
    }

    func testAFolderInsideFollowsAndCanBePutBackOnItsOwn() throws {
        let store = makeStore()
        store.setFolderKind(.excluded, sourceID: source.id, path: "/Samples")
        let child = try XCTUnwrap(DirectoryFolderTag.forFolder(
            path: "/Samples/Set", of: source, ancestors: ["/", "/Samples"], parentTitle: { _ in "Samples" }, store: store
        ))
        XCTAssertEqual(child.kind, .excluded)
        XCTAssertTrue(child.followsParent)
        XCTAssertNotNil(child.followCaption)
        child.set(.music)
        XCTAssertEqual(store.classificationSnapshot.kind(of: song("a", "/Samples/Set/1.mp3")), .music)
        XCTAssertEqual(store.classificationSnapshot.kind(of: song("b", "/Samples/2.mp3")), .excluded)
    }

    /// 改名、挪走的文件夹连同里面各级的标签一起跟过去;以前只带它自己的「有声书」。
    func testRenamedAndMovedFoldersKeepEveryTagInside() {
        let store = makeStore()
        for (path, kind) in [("/Samples", ListeningContentKind.excluded), ("/Samples/Set", .spokenWord), ("/Samples 2", .podcast)] {
            store.setFolderKind(kind, sourceID: source.id, path: path)
        }
        store.relocateFolderTags(sourceID: source.id, from: "/Samples", to: "/Archive/Old Samples")
        XCTAssertEqual(store.overrideSnapshot[key("/Archive/Old Samples")], .excluded)
        XCTAssertEqual(store.overrideSnapshot[key("/Archive/Old Samples/Set")], .spokenWord)
        XCTAssertNil(store.overrideSnapshot[key("/Samples")])
        XCTAssertNil(store.overrideSnapshot[key("/Samples/Set")])
        XCTAssertEqual(store.overrideSnapshot[key("/Samples 2")], .podcast)
    }

    func testAChangeOnAnotherDeviceArrivesAndTheLaterOneWins() {
        let store = makeStore()
        let path = "/Samples"
        func remote(_ kind: ListeningContentKind, at stamp: Date) -> SpokenWordSyncState {
            SpokenWordSyncPolicy.state(from: SpokenWordLocalRecords(
                overrides: [key(path): SpokenWordOverrideStorage.storedValue(kind)],
                excludedFolderTags: kind == .excluded ? [key(path)] : [],
                ledger: SpokenWordSyncLedger(
                    overrideChangedAt: [key(path): stamp], excludedMarkChangedAt: [key(path): stamp]
                )
            ))
        }
        let now = Date()
        store.mergeCloudState(remote(.excluded, at: now.addingTimeInterval(-60)))
        XCTAssertEqual(store.folderKind(sourceID: source.id, path: path), .excluded)
        store.setFolderKind(.music, sourceID: source.id, path: path)
        store.mergeCloudState(remote(.excluded, at: now.addingTimeInterval(-60)))
        XCTAssertEqual(store.folderKind(sourceID: source.id, path: path), .music, "the older choice does not come back")
        store.mergeCloudState(remote(.excluded, at: now.addingTimeInterval(60)))
        XCTAssertEqual(store.folderKind(sourceID: source.id, path: path), .excluded)
    }
}
