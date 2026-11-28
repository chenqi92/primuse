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
        XCTAssertFalse(model.readsTheCatalog)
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

        // 目录读不了:页面要占用,目录行不写数;队列占用模型照原来取(装一次),结果相同。
        let revisions = try XCTUnwrap(library.catalogHost?.revisions)
        revisions.setReadable(false)
        defer { revisions.setReadable(true) }
        let stuck = SourceFilesModel(sourceID: Self.sourceA)
        stuck.refresh(library: library, countsFolders: true)
        XCTAssertTrue(stuck.needsTheSongModel(library), "cannot answer: the page holds")
        XCTAssertNil(stuck.folderCount("/Music"), "not a zero")
        assertNoLoadAndNoArrayRead(library, since: before, "released, catalog unreadable, page")
        let queue = await stuck.queue(underFolder: "/Music", library: library)
        XCTAssertEqual(queue?.map(\.id), expected.queues["/Music"], "the model was brought back and gave the same queue")
        XCTAssertEqual(library.songModelResidencyStatistics.loads, before.loads + 1)
    }

    /// 目录上改名、删除这类操作:模型不在内存里时占着模型做,做的时候看到的是整库数组(装一次、做完放手)。
    func testFolderActionsHoldTheSongModelWhileReleased() async throws {
        let prefix = "source-folder-actions"
        let (library, _) = try makeLaunchedTwin(prefix, songs: Self.catalogFixture(prefix: prefix))
        await assertShadowMatches(library, "fixture")
        func underMusic() -> [String] {
            library.songs.filter {
                $0.sourceID == Self.sourceA && SourceFolderRelocationPolicy.relocatedPath($0.filePath, from: "/Music", to: "/Music") != nil
            }.map(\.id)
        }
        let loaded = try await SourceFolderActionHold.run(library) { underMusic() }
        XCTAssertGreaterThan(loaded.count, 5)
        MusicLibrary.songModelHoldRequestsForTesting = []
        defer { MusicLibrary.songModelHoldRequestsForTesting = nil }
        let before = try await releaseForReal(library)
        let held = try await SourceFolderActionHold.run(library) { underMusic() }
        XCTAssertEqual(held, loaded, "the operation saw the whole library, not an empty array")
        XCTAssertEqual(library.songModelResidencyStatistics.loads, before.loads + 1)
        XCTAssertEqual(songModelHolds(of: library), [.userAction])
        XCTAssertFalse(library.songModelHoldReasons.contains(.userAction), "and let go")
    }

    func testSourceFilePageAfterALaunchThatDidNotLoadTheSongModel() async throws {
        let unloaded = try await launchWithoutTheSongModel("source-files-unloaded")
        let expected = try await loadedPicture(unloaded.source)
        let stats = unloaded.library.songModelResidencyStatistics
        try await assertFromTheCatalog(unloaded.library, expected, "unloaded launch")
        assertNoLoadAndNoArrayRead(unloaded.library, since: stats, "unloaded launch")
    }
}
