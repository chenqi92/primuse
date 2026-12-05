import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// 车机「歌单」里的智能歌单:点开列出命中的歌(主线程外在目录上匹配,歌按 id 只取有上限的一截),规则改了跟着重算。
@MainActor
final class CarPlaySmartPlaylistSongsTests: XCTestCase {
    private var directory: URL!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func makeLibrary() async -> MusicLibrary {
        let library = MusicLibrary(storageDirectory: directory)
        let songs = (1...5).map { index in
            Song(id: "s-\(index)", title: "Song \(index)", albumTitle: "Album", artistName: "Artist",
                 fileFormat: .flac, filePath: "/Album/\(index).flac", sourceID: "source",
                 genre: index % 2 == 1 ? "Rock" : "Jazz")
        }
        library.addSongs(songs, affectedSourceIDs: ["source"])
        await library.waitForPendingIndex()
        await library.waitForCatalogMirror()
        return library
    }

    func testVisibleSongsOffTheMainKeepTheGivenOrderSkipMissingAndStopAtTheLimit() async throws {
        let library = await makeLibrary()
        let read = await library.visibleSongsOffTheMain(ids: ["s-4", "missing", "s-1", "s-3"])
        XCTAssertEqual(read?.map(\.id), ["s-4", "s-1", "s-3"])
        let capped = await library.visibleSongsOffTheMain(ids: ["s-5", "s-2", "s-1"], limit: 2)
        XCTAssertEqual(capped?.map(\.id), ["s-5", "s-2"])
        let empty = await library.visibleSongsOffTheMain(ids: [])
        XCTAssertEqual(empty?.count, 0)
    }

    func testTheSmartPlaylistPageListsTheMatchesAndFollowsRuleChanges() async throws {
        let library = await makeLibrary()
        var smart = SmartPlaylist(
            name: "Rock", rules: [SmartPlaylistRule(field: .genre, op: .equals, value: "Rock")],
            sortField: .title, sortDirection: .descending
        )
        library.saveSmartPlaylist(smart)
        let lists = CarPlayCatalogLists()

        let rock = await answer { lists.smartPlaylistSongs(smart.id, in: library) }
        XCTAssertEqual(rock?.map(\.id), ["s-5", "s-3", "s-1"])

        smart.rules = [SmartPlaylistRule(field: .genre, op: .equals, value: "Jazz")]
        library.saveSmartPlaylist(smart)
        let jazz = await answer(until: { $0.map(\.id) != rock?.map(\.id) }) { lists.smartPlaylistSongs(smart.id, in: library) }
        XCTAssertEqual(jazz?.map(\.id), ["s-4", "s-2"])

        let gone = await answer { lists.smartPlaylistSongs("no-such-smart-playlist", in: library) }
        XCTAssertEqual(gone?.count, 0)
    }

    /// 列表是在后台算的:先给「还没有」(nil 或上一份),算好之后再问才是新的那份。
    private func answer(
        until accepts: ([Song]) -> Bool = { _ in true },
        _ read: () -> [Song]?
    ) async -> [Song]? {
        for _ in 0..<300 {
            if let songs = read(), accepts(songs) { return songs }
            try? await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("the CarPlay smart playlist list never answered")
        return nil
    }
}
