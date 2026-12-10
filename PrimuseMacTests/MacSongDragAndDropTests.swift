import AppKit
import PrimuseKit
import XCTest
@testable import Primuse

/// 拖歌:侧栏哪些歌单接、接了怎么加;歌曲页表格拖的是哪几首,哪些单击要等松开再算。
@MainActor
final class MacSongDragAndDropTests: XCTestCase {
    private func makeLibrary(songIDs: [String]) async -> (MusicLibrary, URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MacSongDrag-\(UUID().uuidString)", isDirectory: true)
        let library = MusicLibrary(storageDirectory: directory)
        await library.whenReady()
        library.addSongs(songIDs.map {
            Song(id: $0, title: $0, fileFormat: .flac, filePath: "/\($0).flac", sourceID: "local")
        })
        await library.waitForPendingIndex()
        return (library, directory)
    }

    func testSidebarDropAddsToLocalPlaylistsAndLikedSongsOnly() async throws {
        let (library, directory) = await makeLibrary(songIDs: ["a", "b"])
        defer { try? FileManager.default.removeItem(at: directory) }

        let mix = library.createPlaylist(name: "Mix")
        XCTAssertTrue(MacSidebarSongDrop.accepts(mix))
        XCTAssertTrue(MacSidebarSongDrop.add(["a", "b", "a"], to: mix, library: library, sourcesStore: nil, sourceManager: nil))
        XCTAssertEqual(library.songCount(forPlaylist: mix.id), 2)

        // 拖进「我喜欢」就是喜欢这几首;还没喜欢过歌、这张歌单还没建时也接。
        XCTAssertTrue(MacSidebarSongDrop.acceptsDrops(onPlaylistID: MusicLibrary.likedSongsPlaylistID, library: library))
        XCTAssertTrue(MacSidebarSongDrop.add(
            ["b"], toPlaylistID: MusicLibrary.likedSongsPlaylistID, library: library, sourcesStore: nil, sourceManager: nil
        ))
        XCTAssertTrue(library.isLiked(songID: "b"))
        XCTAssertTrue(MacSidebarSongDrop.acceptsDrops(onPlaylistID: mix.id, library: library))
        XCTAssertFalse(MacSidebarSongDrop.acceptsDrops(onPlaylistID: "missing", library: library))

        // 删掉的歌单不接;服务器歌单没有音乐源时加不了,拖放算没成。
        XCTAssertFalse(MacSidebarSongDrop.accepts(Playlist(name: "Gone", isDeleted: true)))
        let server = Playlist(id: ServerPlaylistIdentity.playlistID(sourceID: "srv", serverPlaylistID: "p1"), name: "Server")
        XCTAssertTrue(MacSidebarSongDrop.accepts(server))
        XCTAssertFalse(MacSidebarSongDrop.add(["a"], to: server, library: library, sourcesStore: nil, sourceManager: nil))
        XCTAssertFalse(MacSidebarSongDrop.add([], to: mix, library: library, sourcesStore: nil, sourceManager: nil))
    }

    func testNativeTableDragsTheSelectionAndDefersClicksThatMightStartADrag() async throws {
        let ids = (0..<6).map { "drag-\($0)" }
        let (library, directory) = await makeLibrary(songIDs: [])
        let suiteName = "MacSongDrag.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let previousClick = UserDefaults.standard.string(forKey: SongRowClickBehavior.storageKey)
        defer {
            UserDefaults.standard.set(previousClick, forKey: SongRowClickBehavior.storageKey)
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: directory)
        }
        let songs = ids.map { Song(id: $0, title: $0, fileFormat: .flac, filePath: "/\($0).flac", sourceID: "local") }
        let selection = SongSelectionModel()
        let layout = MacSongTableLayout(scope: .library, defaults: defaults)
        var played: [String] = []
        let config = MacSongNativeTableConfig(
            rowCount: songs.count, rowRevision: 1, loadedGeneration: 1, visualRevision: 1,
            isCompact: false, rowHeight: 40, showsRowNumbers: true, ordinalWidth: 36,
            showsHeader: true, columns: layout.activeColumns, columnWidths: [:],
            sortOrder: .title, currentSongID: nil, locatedSongID: nil,
            selectionIsActive: false, selectionRevision: 0, locale: Locale(identifier: "en"),
            playCountsBySongID: [:], isSongDownloaded: { _ in false }, sourceLookup: [:],
            resetKey: "drag", locateRequest: nil, chromeModel: MacSongScrollChromeModel(),
            tableLayout: layout, library: library, sourceManager: SourceManager(sourcesProvider: { [] }),
            selection: selection,
            songAt: { songs.indices.contains($0) ? songs[$0] : nil },
            cachedSongAt: { songs.indices.contains($0) ? songs[$0] : nil },
            orderedSongIDs: { ids },
            resolveAllSongIDs: { $0(ids) },
            resolveRangeSongIDs: { range, done in done(Array(ids[range])) },
            onPrefetchRange: { _ in }, onPlay: { played.append($0.id) }, onSort: { _ in },
            buildContextMenu: { _ in NSMenu() }, onScrollInteractionChanged: { _ in },
            onLocateRevealed: { _, _ in }
        )
        let coordinator = MacSongNativeTableView.Coordinator(config: config)

        UserDefaults.standard.set(SongRowClickBehavior.select.rawValue, forKey: SongRowClickBehavior.storageKey)
        // 没选中时拖的只是这一行;单击立刻选中,不用等松开。
        XCTAssertEqual(coordinator.dragSongIDs(forRow: 2), ["drag-2"])
        XCTAssertFalse(coordinator.shouldDeferRowClick(row: 2, modifiers: [], clickCount: 1))

        // 选了几首后,按在其中一首上:拖走的是全部选中的(按列表先后),单击等松开才只选这一首。
        coordinator.handleRowClick(row: 4, modifiers: [], clickCount: 1)
        coordinator.handleRowClick(row: 1, modifiers: .command, clickCount: 1)
        XCTAssertTrue(selection.isActive)
        XCTAssertEqual(coordinator.dragSongIDs(forRow: 4), ["drag-1", "drag-4"])
        XCTAssertTrue(coordinator.shouldDeferRowClick(row: 4, modifiers: [], clickCount: 1))
        XCTAssertFalse(coordinator.shouldDeferRowClick(row: 3, modifiers: [], clickCount: 1))
        XCTAssertFalse(coordinator.shouldDeferRowClick(row: 4, modifiers: .command, clickCount: 1))
        XCTAssertEqual(coordinator.dragSongIDs(forRow: 5), ["drag-5"])

        // 「单击就播放」:单击等松开再播,按住拖走就不播。
        selection.deactivate()
        UserDefaults.standard.set(SongRowClickBehavior.play.rawValue, forKey: SongRowClickBehavior.storageKey)
        XCTAssertTrue(coordinator.shouldDeferRowClick(row: 0, modifiers: [], clickCount: 1))
        XCTAssertFalse(coordinator.shouldDeferRowClick(row: 0, modifiers: [], clickCount: 2))
        XCTAssertTrue(played.isEmpty)
    }

    func testDeferredClickRunsOnMouseUpWithoutADrag() throws {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 200),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        let tableView = MacSongNativeTableNSView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
        let column = NSTableColumn(identifier: .init("title"))
        column.width = 300
        tableView.addTableColumn(column)
        tableView.rowHeight = 40
        final class TwoRowSource: NSObject, NSTableViewDataSource {
            func numberOfRows(in tableView: NSTableView) -> Int { 2 }
        }
        let source = TwoRowSource()
        tableView.dataSource = source
        window.contentView = tableView
        defer { window.contentView = nil; window.close() }
        tableView.reloadData()
        window.contentView?.layoutSubtreeIfNeeded()

        var clicked: [Int] = []
        tableView.onClickRow = { row, _, _, _ in clicked.append(row) }
        tableView.shouldDeferClick = { _, _, _ in true }
        // 点不到行时 NSTableView 自己的按下处理会等真的鼠标事件,测试里会卡住:先确认点得到第 0 行。
        let rowPoint = NSPoint(x: 40, y: 20)
        guard tableView.row(at: rowPoint) == 0 else {
            return XCTFail("The fixture row is not under the click point")
        }
        let point = tableView.convert(rowPoint, to: nil)
        func event(_ type: NSEvent.EventType, number: Int) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, eventNumber: number, clickCount: 1, pressure: 1
            ))
        }
        tableView.mouseDown(with: try event(.leftMouseDown, number: 1))
        XCTAssertTrue(clicked.isEmpty, "A click that might start a drag waits for the mouse to go up")
        tableView.mouseUp(with: try event(.leftMouseUp, number: 2))
        XCTAssertEqual(clicked, [0])
    }
}
