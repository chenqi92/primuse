import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// U12:音乐源的文件页在歌曲模型不在内存里时(真放掉、这次启动没装)从曲库目录答 —— 各目录(含子目录)的歌数、
/// 每一层列出来的文件是曲库里的哪几首(CUE 一个文件几首)、「播放这个文件夹」的队列,与模型在内存里时相同;页面不占用、
/// 不装模型、不读整库数组。目录读不了时页面要占用(`needsTheSongModel`),目录行不写数(不是 0);队列占用模型照原来取。
/// 目录上的改名、删除这类要整库数组的操作在模型不在内存里时占着模型做(装回来再做)。
@MainActor
final class SourceFilesCatalogTests: LibraryReadyCatalogFixture {
    private let folders = ["/", "/Music", "/Music/Ada", "/Music/Ada/Blue Room", "/Music/Live", "/Books", "/Nowhere", "/Share"]

    /// 两层列出来的文件:一层四首加一个不在曲库里的,一层是 CUE 两轨共用的文件。
    private func listings() -> [(location: String, listing: SourceFileBrowserPolicy.Listing)] {
        func listing(_ directory: String, _ names: [String]) -> SourceFileBrowserPolicy.Listing {
            SourceFileBrowserPolicy.listing(of: names.map {
                SourceFileBrowserPolicy.Entry(name: $0, path: "\(directory)/\($0)", isDirectory: false, size: 1, modifiedDate: nil)
            })
        }
        return [
            ("/Music/Ada/Blue Room", listing("/Music/Ada/Blue Room", ["1.flac", "2.flac", "3.flac", "4.flac", "5.flac"])),
            ("/Music/Live", listing("/Music/Live", ["set.flac"])),
        ]
    }

    private struct Picture: Equatable {
        var counts: [String: Int?] = [:]
        var files: [String: [String]] = [:]
        var queues: [String: [String]] = [:]
    }

    private func picture(_ model: SourceFilesModel, library: MusicLibrary, _ step: String) async throws -> Picture {
        var picture = Picture()
        for (location, listing) in listings() {
            _ = model.listed(listing, at: location, library: library)
        }
        try await waitUntil("\(step): rows answered") { model.isLoaded && (!model.readsTheCatalog || model.countsAnswered) }
        for folder in folders { picture.counts[folder] = model.folderCount(folder) }
        for (_, listing) in listings() {
            for file in listing.audioFiles { picture.files[file.entry.path] = model.songs(atPath: file.entry.path).map(\.id) }
        }
        for folder in ["/", "/Music", "/Music/Ada", "/Nowhere"] {
            picture.queues[folder] = await model.queue(underFolder: folder, library: library)?.map(\.id)
        }
        return picture
    }

    private func loadedPicture(_ library: MusicLibrary) async throws -> Picture {
        XCTAssertTrue(library.isReady)
        let model = SourceFilesModel(sourceID: Self.sourceA)
        model.refresh(library: library, countsFolders: true)
        let picture = try await picture(model, library: library, "loaded")
        XCTAssertTrue(model.readsTheCatalog)
        XCTAssertEqual(picture.counts["/Music/Ada/Blue Room"], 4)
        XCTAssertEqual(picture.files["/Music/Live/set.flac"]?.count, 2, "the CUE file is two songs")
        XCTAssertEqual(picture.files["/Music/Ada/Blue Room/5.flac"], [], "not in the library")
        XCTAssertGreaterThan(picture.queues["/Music"]?.count ?? 0, 5)
        return picture
    }

    private func assertFromTheCatalog(
        _ library: MusicLibrary, _ expected: Picture, _ step: String, file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        let model = SourceFilesModel(sourceID: Self.sourceA)
        model.refresh(library: library, countsFolders: true)
        XCTAssertTrue(model.readsTheCatalog, "\(step): from the catalog", file: file, line: line)
        XCTAssertNil(model.folderCount("/Music"), "\(step): no number before the counts arrive", file: file, line: line)
        XCTAssertFalse(model.needsTheSongModel(library), "\(step): the page does not hold", file: file, line: line)
        let actual = try await picture(model, library: library, step)
        XCTAssertEqual(actual.counts, expected.counts, "\(step): folder counts", file: file, line: line)
        XCTAssertEqual(actual.files, expected.files, "\(step): the songs of each listed file", file: file, line: line)
        XCTAssertEqual(actual.queues, expected.queues, "\(step): folder queues", file: file, line: line)
        XCTAssertFalse(model.needsTheSongModel(library), file: file, line: line)
    }

    func testSourceFilePageFromTheCatalogEqualsTheModel() async throws {
        let prefix = "source-files"
        let (library, _) = try makeLaunchedTwin(prefix, songs: Self.catalogFixture(prefix: prefix))
        await assertShadowMatches(library, "fixture")
        let expected = try await loadedPicture(library)

        let before = try await releaseForReal(library)
        try await assertFromTheCatalog(library, expected, "released")
        assertNoLoadAndNoArrayRead(library, since: before, "released")

        // 目录读不了:目录行不写数(不是 0),队列也返回 nil 而不是空数组,不把模型装回来。
        let revisions = try XCTUnwrap(library.catalogHost?.revisions)
        revisions.setReadable(false)
        defer { revisions.setReadable(true) }
        let stuck = SourceFilesModel(sourceID: Self.sourceA)
        stuck.refresh(library: library, countsFolders: true)
        XCTAssertFalse(stuck.needsTheSongModel(library), "never holds the song model")
        XCTAssertNil(stuck.folderCount("/Music"), "not a zero")
        assertNoLoadAndNoArrayRead(library, since: before, "released, catalog unreadable, page")
    }

    func testFolderActionsRunWithoutHoldingTheSongModelWhileReleased() async throws {
        let prefix = "source-folder-actions"
        let (library, _) = try makeLaunchedTwin(prefix, songs: Self.catalogFixture(prefix: prefix))
        await assertShadowMatches(library, "fixture")
        func underMusic() throws -> [String] {
            let catalog = try XCTUnwrap(library.catalogHost?.mirror.caughtUpCatalog)
            let rows = try catalog.readingOneVersion {
                try $0.relocatableSongs(sourceID: Self.sourceA, from: "/Music", to: "/Moved")
            }.value
            return try XCTUnwrap(rows).map(\.id)
        }
        let loaded = try await SourceFolderActionHold.run(library) { try underMusic() }
        XCTAssertGreaterThan(loaded.count, 5)
        let before = try await releaseForReal(library)
        let ran = try await SourceFolderActionHold.run(library) { try underMusic() }
        XCTAssertEqual(ran, loaded, "the operation read from the catalog")
        assertNoLoadAndNoArrayRead(library, since: before, "folder action from catalog")
    }

    func testSourceFilePageAfterALaunchThatDidNotLoadTheSongModel() async throws {
        let unloaded = try await launchWithoutTheSongModel("source-files-unloaded")
        let expected = try await loadedPicture(unloaded.source)
        let stats = TwinBaseline()
        try await assertFromTheCatalog(unloaded.library, expected, "unloaded launch")
        assertNoLoadAndNoArrayRead(unloaded.library, since: stats, "unloaded launch")
    }

    func testSourceFilesModelRefreshesWhenCatalogUpdatesAfterModelLoads() async throws {
        let prefix = "source-files-subscan"
        let (library, _) = try makeLaunchedTwin(prefix, songs: Self.catalogFixture(prefix: prefix))
        await assertShadowMatches(library, "fixture")
        _ = try await releaseForReal(library)

        let model = SourceFilesModel(sourceID: Self.sourceA)
        model.refresh(library: library, countsFolders: true)
        let pendingPath = "/Music/Ada/Blue Room/5.flac"
        _ = model.listed(
            SourceFileBrowserPolicy.listing(of: [
                SourceFileBrowserPolicy.Entry(name: "5.flac", path: pendingPath, isDirectory: false, size: 1, modifiedDate: nil)
            ]),
            at: "/Music/Ada/Blue Room",
            library: library
        )
        try await waitUntil("initial catalog listing loaded") { model.isLoaded && model.countsAnswered }
        XCTAssertEqual(model.songs(atPath: pendingPath), [])
        XCTAssertEqual(model.folderCount("/Music/Ada/Blue Room"), 4)

        // Simulate a folder scan adding songs to the catalog while the user
        // stays inside a subfolder (where the root page's onChange does not fire).
        let added = Song(
            id: "\(prefix)-added-5", title: "Track 5", albumTitle: "Blue Room",
            artistName: "Ada", duration: 180, fileFormat: .flac,
            filePath: pendingPath, sourceID: Self.sourceA, fileSize: 1024
        )
        library.addSongs([added], affectedSourceIDs: [Self.sourceA], notifyRemovals: false, pruneMissingSongs: false)
        await assertShadowMatches(library, "after-merge")

        try await waitUntil("model refreshes catalog listing and reflects added song") {
            model.readsTheCatalog
                && model.songs(atPath: pendingPath).map(\.id) == [added.id]
                && model.folderCount("/Music/Ada/Blue Room") == 5
        }
    }
}
