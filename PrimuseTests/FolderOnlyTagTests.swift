import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// 选目录页、文件页上的「其他」(#651):菜单里给在哪里、存下来的样子、改回音乐、改名挪走之后、别的设备改过之后。
@MainActor
final class FolderOnlyTagTests: XCTestCase {
    private var directory: URL!
    private let source = MusicSource(id: "listed-nas", name: "NAS", type: .smb)

    override func setUp() async throws {
        try await super.setUp()
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("FolderOnlyTagTests-\(UUID().uuidString)", isDirectory: true)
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

    private func tag(_ path: String, in store: SpokenWordStore) throws -> DirectoryFolderTag {
        try XCTUnwrap(DirectoryFolderTag.forFolder(path: path, of: source, store: store))
    }

    private func song(_ id: String, _ path: String) -> Song {
        Song(id: id, title: id, duration: 60, fileFormat: .mp3, filePath: path, sourceID: source.id)
    }

    private func key(_ path: String) -> String { SpokenWordFolderTag.overrideKey(sourceID: source.id, path: path) }

    private func savedJSON() throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: storeURL)) as? [String: Any])
    }

    func testTheMenuOffersItForFoldersAndWholeSourcesButNeverForSongs() throws {
        let store = makeStore()
        XCTAssertTrue(try tag("/Takes", in: store).options(separatesAmbient: false).contains(.folderOnly))
        XCTAssertTrue(try tag("/", in: store).options(separatesAmbient: true).contains(.folderOnly), "a share with nothing but samples")
        XCTAssertFalse(ListeningKindMoveButtons.targets(from: .music).contains(.folderOnly))
        store.setKind(.folderOnly, forSongIDs: ["one"])
        XCTAssertFalse(store.hasOverride(songID: "one"))

        let style = DirectoryFolderTagStyle(.folderOnly)
        XCTAssertNotEqual(style.title, "directory_tag_folder_only", "the name is translated")
        let caption = try XCTUnwrap(style.caption)
        XCTAssertNotEqual(caption, "directory_tag_folder_only_caption")
        XCTAssertNotEqual(caption, DirectoryFolderTagStyle(.excluded).caption)
        XCTAssertEqual(DirectoryFolderTagStyle(.folderOnly, hidesAfterScan: true).caption, caption)
    }

    func testTheTagSurvivesARestartReadsAsMusicInOlderVersionsAndIsHeardAsWhatItIs() throws {
        let store = makeStore()
        let take = song("take", "/Takes/loop.mp3"), chapter = song("chapter", "/Takes/part.m4b")
        try tag("/Takes", in: store).set(.folderOnly)
        for item in [take, chapter] { XCTAssertEqual(store.classificationSnapshot.kind(of: item), .folderOnly) }
        XCTAssertEqual(store.kind(for: take), .music, "played from its folder it is still a song")
        XCTAssertEqual(store.kind(for: chapter), .spokenWord)
        store.persistLocally()

        let json = try savedJSON()
        XCTAssertEqual((json["overrides"] as? [String: String])?[key("/Takes")], "music")
        XCTAssertEqual(json["folderOnlyTags"] as? [String], [key("/Takes")])
        XCTAssertEqual(json["excludedFolderTags"] as? [String] ?? [], [])

        let restored = makeStore()
        XCTAssertEqual(restored.folderKind(sourceID: source.id, path: "/Takes"), .folderOnly)
        XCTAssertEqual(restored.classificationSnapshot.kind(of: take), .folderOnly)

        // 改回「音乐」:标签整个去掉,里面的有声书照旧认得出来。
        try tag("/Takes", in: restored).set(.music)
        XCTAssertNil(restored.overrideSnapshot[key("/Takes")])
        XCTAssertEqual(restored.classificationSnapshot.kind(of: take), .music)
        XCTAssertEqual(restored.classificationSnapshot.kind(of: chapter), .spokenWord)
        restored.persistLocally()
        XCTAssertEqual(try savedJSON()["folderOnlyTags"] as? [String] ?? [], [])
    }

    func testAFolderInsideFollowsAndRenamedFoldersKeepTheTag() throws {
        let store = makeStore()
        store.setFolderKind(.folderOnly, sourceID: source.id, path: "/Takes")
        let child = try XCTUnwrap(DirectoryFolderTag.forFolder(
            path: "/Takes/Set", of: source, ancestors: ["/", "/Takes"], parentTitle: { _ in "Takes" }, store: store
        ))
        XCTAssertEqual(child.kind, .folderOnly)
        XCTAssertTrue(child.followsParent)
        child.set(.music)
        XCTAssertEqual(store.classificationSnapshot.kind(of: song("a", "/Takes/Set/1.mp3")), .music)
        XCTAssertEqual(store.classificationSnapshot.kind(of: song("b", "/Takes/2.mp3")), .folderOnly)

        store.relocateFolderTags(sourceID: source.id, from: "/Takes", to: "/Archive/Old Takes")
        XCTAssertEqual(store.overrideSnapshot[key("/Archive/Old Takes")], .folderOnly)
        XCTAssertEqual(store.overrideSnapshot[key("/Archive/Old Takes/Set")], .music)
        XCTAssertNil(store.overrideSnapshot[key("/Takes")])
    }

    func testAChangeOnAnotherDeviceArrivesAndTheLaterOneWins() {
        let store = makeStore()
        let path = "/Takes"
        func arrives(_ kind: ListeningContentKind, at stamp: Date) {
            store.mergeCloudState(SpokenWordSyncPolicy.state(from: SpokenWordLocalRecords(
                overrides: [key(path): SpokenWordOverrideStorage.storedValue(kind)],
                excludedFolderTags: kind == .excluded ? [key(path)] : [],
                folderOnlyTags: kind == .folderOnly ? [key(path)] : [],
                ledger: SpokenWordSyncLedger(
                    overrideChangedAt: [key(path): stamp],
                    excludedMarkChangedAt: kind == .excluded ? [key(path): stamp] : [:],
                    folderOnlyMarkChangedAt: [key(path): stamp]
                )
            )))
        }
        func kind() -> ListeningContentKind { store.folderKind(sourceID: source.id, path: path) }
        let now = Date()
        arrives(.folderOnly, at: now.addingTimeInterval(-60))
        XCTAssertEqual(kind(), .folderOnly)
        store.setFolderKind(.music, sourceID: source.id, path: path)
        arrives(.folderOnly, at: now.addingTimeInterval(-60))
        XCTAssertEqual(kind(), .music, "the older choice does not come back")
        arrives(.folderOnly, at: now.addingTimeInterval(60))
        XCTAssertEqual(kind(), .folderOnly)
        arrives(.excluded, at: now.addingTimeInterval(120))
        XCTAssertEqual(kind(), .excluded)
    }
}
