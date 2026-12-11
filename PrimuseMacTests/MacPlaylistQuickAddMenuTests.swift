import AppKit
import PrimuseKit
import XCTest
@testable import Primuse

/// Mac 右键菜单「添加到歌单」的子菜单:最上面「新建歌单…」,已经在里面的歌单打勾不能点,点别的歌单一下就加进去;
/// 多选时的批量子菜单把选中的歌交给页面登记的那一份去加,「其他歌单…」打开原来那张表。
@MainActor
final class MacPlaylistQuickAddMenuTests: XCTestCase {
    func testSongSubmenuAddsWithOneClickAndMarksPlaylistsThatHaveTheSong() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MacQuickAdd-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = MusicLibrary(storageDirectory: directory)
        await library.whenReady()
        let song = Song(id: "quick-1", title: "Quick", fileFormat: .flac, filePath: "/quick.flac", sourceID: "local")
        library.addSongs([song])
        await library.waitForPendingIndex()
        let hasIt = library.createPlaylist(name: "Has It", songIDs: [song.id])
        let other = library.createPlaylist(name: "Other")

        var moreCalls = 0
        let item = MacPlaylistQuickAddMenu.item(
            songs: [song], library: library, sourcesStore: nil, sourceManager: nil
        ) { moreCalls += 1 }
        XCTAssertEqual(item.title, String(localized: "add_to_playlist"))
        let submenu = try XCTUnwrap(item.submenu)
        XCTAssertEqual(submenu.items.first?.title, String(localized: "playlist_quick_add_new"))

        let hasItem = try XCTUnwrap(submenu.items.first { $0.title == hasIt.name })
        XCTAssertEqual(hasItem.state, .on)
        XCTAssertFalse(hasItem.isEnabled)

        let otherIndex = try XCTUnwrap(submenu.items.firstIndex { $0.title == other.name })
        XCTAssertTrue(submenu.items[otherIndex].isEnabled)
        submenu.performActionForItem(at: otherIndex)
        XCTAssertTrue(library.contains(songID: song.id, inPlaylist: other.id))

        // 歌单不多时没有「其他歌单…」。
        XCTAssertNil(submenu.items.first { $0.title == String(localized: "playlist_quick_add_more") })
        XCTAssertEqual(moreCalls, 0)
    }

    func testBatchSubmenuHandsTheChosenPlaylistToThePageAndOffersTheFullSheet() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MacQuickAddBatch-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = MusicLibrary(storageDirectory: directory)
        await library.whenReady()
        let target = library.createPlaylist(name: "Batch Target")

        var added: [String] = []
        var moreCalls = 0
        let quickAdd = SongBatchQuickAdd(library: library) { added.append($0.id) }
        let submenu = try XCTUnwrap(MacPlaylistQuickAddMenu.batchItem(quickAdd: quickAdd) { moreCalls += 1 }.submenu)
        XCTAssertEqual(submenu.items.first?.title, String(localized: "playlist_quick_add_new"))

        let targetIndex = try XCTUnwrap(submenu.items.firstIndex { $0.title == target.name })
        submenu.performActionForItem(at: targetIndex)
        XCTAssertEqual(added, [target.id])

        let moreIndex = try XCTUnwrap(submenu.items.firstIndex { $0.title == String(localized: "playlist_quick_add_more") })
        submenu.performActionForItem(at: moreIndex)
        XCTAssertEqual(moreCalls, 1)
    }
}
