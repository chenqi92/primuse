import AppKit
import Foundation
import PrimuseKit
import SwiftUI
import XCTest
@testable import Primuse

@MainActor
final class LibraryTableHeaderAndContextTests: XCTestCase {
    private var librariesToCleanUp: [MusicLibrary] = []
    private var directoriesToCleanUp: [URL] = []

    override func tearDown() async throws {
        for library in librariesToCleanUp {
            await library.stopCatalogMirror()
        }
        librariesToCleanUp.removeAll()
        for directory in directoriesToCleanUp {
            try? FileManager.default.removeItem(at: directory)
        }
        directoriesToCleanUp.removeAll()
        try await super.tearDown()
    }

    private func makeTempDirectory(prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        directoriesToCleanUp.append(dir)
        return dir
    }

    private func makeCatalogLibrary(prefix: String, songs: [Song]) async throws -> MusicLibrary {
        let dir = try makeTempDirectory(prefix: prefix)
        let library = MusicLibrary(
            storageDirectory: dir.appendingPathComponent("library"),
            catalogMirroring: .enabled(startDelay: .zero)
        )
        librariesToCleanUp.append(library)
        await library.whenReady()
        if !songs.isEmpty {
            library.addSongs(songs, affectedSourceIDs: Set(songs.map(\.sourceID)))
        }
        await library.waitForCatalogMirror()
        return library
    }

    private func makeSong(
        id: String,
        title: String? = nil,
        albumTitle: String? = "Album",
        artistName: String? = "Artist",
        artistID: String? = nil,
        sourceID: String = "src-local",
        filePath: String? = nil
    ) -> Song {
        var song = Song(
            id: id,
            title: title ?? "Song \(id)",
            albumTitle: albumTitle,
            artistName: artistName,
            duration: 180,
            fileFormat: .flac,
            filePath: filePath ?? "/Music/\(id).flac",
            sourceID: sourceID
        )
        if let artistID {
            song.artistID = artistID
        }
        return song
    }

    private func makeTableConfig(
        songs: [Song],
        library: MusicLibrary,
        selection: SongSelectionModel,
        layout: MacSongTableLayout,
        enablesMetadataLinks: Bool = false,
        onOpenArtist: (@MainActor (Song) -> Void)? = nil,
        onOpenNamedArtist: (@MainActor (Song, String, Int) -> Void)? = nil,
        onDeleteSelection: (@MainActor () -> Bool)? = nil
    ) -> MacSongNativeTableConfig {
        let ids = songs.map(\.id)
        return MacSongNativeTableConfig(
            rowCount: songs.count,
            rowRevision: 1,
            loadedGeneration: 1,
            visualRevision: 1,
            isCompact: false,
            rowHeight: 40,
            showsRowNumbers: true,
            ordinalWidth: 36,
            showsHeader: true,
            columns: layout.activeColumns,
            columnWidths: Dictionary(uniqueKeysWithValues: layout.activeColumns.map { ($0, layout.width($0)) }),
            sortOrder: .title,
            currentSongID: nil,
            locatedSongID: nil,
            selectionIsActive: selection.isActive,
            selectionRevision: selection.selectionRevision,
            locale: Locale(identifier: "en_US"),
            playCountsBySongID: [:],
            isSongDownloaded: { _ in false },
            sourceLookup: [:],
            resetKey: "test",
            locateRequest: nil,
            chromeModel: MacSongScrollChromeModel(),
            tableLayout: layout,
            library: library,
            sourceManager: SourceManager(sourcesProvider: { [] }),
            selection: selection,
            songAt: { songs.indices.contains($0) ? songs[$0] : nil },
            cachedSongAt: { songs.indices.contains($0) ? songs[$0] : nil },
            orderedSongIDs: { ids },
            resolveAllSongIDs: { $0(ids) },
            resolveRangeSongIDs: { range, done in done(Array(ids[range])) },
            onPrefetchRange: { _ in },
            onPlay: { _ in },
            onSort: { _ in },
            enablesMetadataLinks: enablesMetadataLinks,
            onOpenArtist: onOpenArtist,
            onOpenNamedArtist: onOpenNamedArtist,
            onOpenAlbum: nil,
            onDeleteSelection: onDeleteSelection,
            buildContextMenu: { _ in NSMenu() },
            onScrollInteractionChanged: { _ in },
            onLocateRevealed: { _, _ in }
        )
    }

    // MARK: - LIB-P2-1: Quiet single-row external deselection clears highlight

    func testQuietSingleSelectionClearPropagatesRevisionToNativeTableRow() async throws {
        let songs = [makeSong(id: "s1"), makeSong(id: "s2")]
        let library = try await makeCatalogLibrary(prefix: "quiet-sel", songs: songs)
        let suite = "QuietSel.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let layout = MacSongTableLayout(scope: .library, defaults: defaults)
        let selection = SongSelectionModel()

        selection.selectQuietly("s1")
        XCTAssertFalse(selection.isActive)
        XCTAssertTrue(selection.contains("s1"))
        let selectedRev = selection.selectionRevision
        XCTAssertGreaterThan(selectedRev, 0)

        let scrollView = MacSongNativeScrollView(frame: NSRect(x: 0, y: 0, width: 800, height: 300))
        let tableView = MacSongNativeTableNSView(frame: NSRect(x: 0, y: 0, width: 800, height: 300))
        scrollView.documentView = tableView
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 300),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = scrollView
        defer { window.contentView = nil; window.close() }

        let initialConfig = makeTableConfig(songs: songs, library: library, selection: selection, layout: layout)
        let coordinator = MacSongNativeTableView.Coordinator(config: initialConfig)
        coordinator.attach(scrollView: scrollView, tableView: tableView)
        coordinator.apply(config: initialConfig, reduceMotion: true)
        scrollView.layoutSubtreeIfNeeded()

        let row0Before = try XCTUnwrap(tableView.rowView(atRow: 0, makeIfNecessary: true) as? MacSongNativeRowView)
        XCTAssertTrue(row0Before.isBatchSelectedRow)

        // External deselection leaves `selection.isActive == false` while incrementing `selectionRevision`.
        selection.clear()
        XCTAssertFalse(selection.isActive)
        XCTAssertGreaterThan(selection.selectionRevision, selectedRev)

        let clearedConfig = makeTableConfig(songs: songs, library: library, selection: selection, layout: layout)
        coordinator.apply(config: clearedConfig, reduceMotion: true)
        let row0After = try XCTUnwrap(tableView.rowView(atRow: 0, makeIfNecessary: false) as? MacSongNativeRowView)
        XCTAssertFalse(row0After.isBatchSelectedRow)
    }

    // MARK: - LIB-P2-3: Debounced column resize, disliked artwork dimming, multi-artist chips & keyboard

    func testLiveColumnResizeDebouncesDefaultsPersistenceAndFlushesOnDismantle() async throws {
        let songs = [makeSong(id: "s1")]
        let library = try await makeCatalogLibrary(prefix: "col-resize", songs: songs)
        let suite = "ColResize.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let layout = MacSongTableLayout(scope: .library, defaults: defaults)
        let selection = SongSelectionModel()

        let previousDebounce = MacSongNativeTableView.Coordinator.columnWidthSaveDebounce
        MacSongNativeTableView.Coordinator.columnWidthSaveDebounce = .milliseconds(80)
        defer { MacSongNativeTableView.Coordinator.columnWidthSaveDebounce = previousDebounce }

        let scrollView = MacSongNativeScrollView(frame: NSRect(x: 0, y: 0, width: 900, height: 300))
        let tableView = MacSongNativeTableNSView(frame: NSRect(x: 0, y: 0, width: 900, height: 300))
        scrollView.documentView = tableView
        let config = makeTableConfig(songs: songs, library: library, selection: selection, layout: layout)
        let coordinator = MacSongNativeTableView.Coordinator(config: config)
        coordinator.attach(scrollView: scrollView, tableView: tableView)
        coordinator.apply(config: config, reduceMotion: true)

        let titleCol = try XCTUnwrap(tableView.tableColumn(withIdentifier: .init(MacSongsColumn.title.rawValue)))
        let widthsKey = "library.macSongTable.columnWidths.v1"
        XCTAssertNil(defaults.dictionary(forKey: widthsKey))

        for step in 1...6 {
            titleCol.width = 240 + CGFloat(step * 10)
            coordinator.tableViewColumnDidResize(
                Notification(name: NSTableView.columnDidResizeNotification, object: tableView, userInfo: ["NSTableColumn": titleCol])
            )
        }

        XCTAssertEqual(layout.width(.title), 300, accuracy: 0.5)
        XCTAssertTrue(coordinator.hasUnsavedColumnWidths)
        XCTAssertNil(defaults.dictionary(forKey: widthsKey), "Burst live resize frames must not write UserDefaults synchronously")

        try await Task.sleep(for: .milliseconds(140))
        XCTAssertFalse(coordinator.hasUnsavedColumnWidths)
        let saved = try XCTUnwrap(defaults.dictionary(forKey: widthsKey)?[MacSongsColumn.title.rawValue] as? NSNumber)
        XCTAssertEqual(CGFloat(truncating: saved), 300, accuracy: 0.5)

        // Dismantle flushes any remaining unsaved resize immediately.
        titleCol.width = 336
        coordinator.tableViewColumnDidResize(
            Notification(name: NSTableView.columnDidResizeNotification, object: tableView, userInfo: ["NSTableColumn": titleCol])
        )
        XCTAssertTrue(coordinator.hasUnsavedColumnWidths)
        MacSongNativeTableView.dismantleNSView(scrollView, coordinator: coordinator)
        XCTAssertFalse(coordinator.hasUnsavedColumnWidths)
        let flushed = try XCTUnwrap(defaults.dictionary(forKey: widthsKey)?[MacSongsColumn.title.rawValue] as? NSNumber)
        XCTAssertEqual(CGFloat(truncating: flushed), 336, accuracy: 0.5)
    }

    func testNativeTableDimsDislikedArtworkAndLinksMultiArtistChipsIndividually() async throws {
        let collab = makeSong(id: "collab", artistName: "Alpha & Beta", artistID: "artist-alpha")
        let disliked = makeSong(id: "disliked", artistName: "Solo", artistID: "artist-solo")
        let library = try await makeCatalogLibrary(prefix: "multi-chip", songs: [collab, disliked])
        library.toggleDisliked(songID: "disliked")

        let suite = "MultiChip.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let layout = MacSongTableLayout(scope: .library, defaults: defaults)
        layout.enablesMetadataLinks = true
        let selection = SongSelectionModel()

        var openedNamed: [(String, Int)] = []
        let scrollView = MacSongNativeScrollView(frame: NSRect(x: 0, y: 0, width: 960, height: 300))
        let tableView = MacSongNativeTableNSView(frame: NSRect(x: 0, y: 0, width: 960, height: 300))
        scrollView.documentView = tableView
        let config = makeTableConfig(
            songs: [collab, disliked],
            library: library,
            selection: selection,
            layout: layout,
            enablesMetadataLinks: true,
            onOpenArtist: { song in openedNamed.append((song.artistName ?? "", -1)) },
            onOpenNamedArtist: { _, name, index in openedNamed.append((name, index)) }
        )
        let coordinator = MacSongNativeTableView.Coordinator(config: config)
        coordinator.attach(scrollView: scrollView, tableView: tableView)
        coordinator.apply(config: config, reduceMotion: true)

        let normalArtwork = try XCTUnwrap(
            coordinator.tableView(tableView, viewFor: tableView.tableColumn(withIdentifier: MacSongNativeColumnID.artwork), row: 0)
        )
        let dislikedArtwork = try XCTUnwrap(
            coordinator.tableView(tableView, viewFor: tableView.tableColumn(withIdentifier: MacSongNativeColumnID.artwork), row: 1)
        )
        XCTAssertEqual(normalArtwork.alphaValue, 1.0, accuracy: 0.001)
        XCTAssertEqual(dislikedArtwork.alphaValue, DislikedSongsPlaylistPolicy.dimmedRowOpacity, accuracy: 0.001)

        let artistCol = tableView.tableColumn(withIdentifier: .init(MacSongsColumn.artist.rawValue))
        let cell = try XCTUnwrap(coordinator.tableView(tableView, viewFor: artistCol, row: 0) as? MacSongLinkTextCellView)
        cell.frame = NSRect(x: 0, y: 0, width: 240, height: 36)
        cell.layoutSubtreeIfNeeded()

        let expectedNames = library.artistNames(for: collab)
        if expectedNames.count > 1 {
            XCTAssertEqual(cell.interactiveButtons.count, expectedNames.count)
            cell.interactiveButtons[1].performClick(nil)
            cell.interactiveButtons[0].performClick(nil)
            XCTAssertEqual(openedNamed.map(\.0), [expectedNames[1], expectedNames[0]])
            XCTAssertEqual(openedNamed.map(\.1), [1, 0])
        } else {
            // Configure 2 explicit artist segments directly to verify multi-chip routing regardless of splitter settings.
            var tapped: [String] = []
            cell.configure(
                segments: [
                    .init(title: "Alpha", accessibilityIdentifier: "a0") { tapped.append("Alpha") },
                    .init(title: "Beta", accessibilityIdentifier: "a1") { tapped.append("Beta") },
                ],
                font: .systemFont(ofSize: 12.5),
                help: nil
            )
            cell.layoutSubtreeIfNeeded()
            XCTAssertEqual(cell.interactiveButtons.count, 2)
            cell.interactiveButtons[1].performClick(nil)
            cell.interactiveButtons[0].performClick(nil)
            XCTAssertEqual(tapped, ["Beta", "Alpha"])
        }
    }

    func testNativeTableKeyboardPassthroughAndHomeEndDeleteHandling() throws {
        final class ResponderSpyView: NSView {
            var receivedKeyCodes: [UInt16] = []
            override func keyDown(with event: NSEvent) {
                receivedKeyCodes.append(event.keyCode)
            }
        }
        final class FourRowSource: NSObject, NSTableViewDataSource {
            func numberOfRows(in tableView: NSTableView) -> Int { 4 }
        }

        let spyContainer = ResponderSpyView(frame: NSRect(x: 0, y: 0, width: 400, height: 240))
        let tableView = MacSongNativeTableNSView(frame: NSRect(x: 0, y: 0, width: 400, height: 240))
        let source = FourRowSource()
        tableView.dataSource = source
        spyContainer.addSubview(tableView)
        tableView.reloadData()

        var activated: [(Int, Bool)] = []
        var navigated: [Int] = []
        var deleteCount = 0
        tableView.onKeyActivateRow = { row, isSpace in activated.append((row, isSpace)) }
        tableView.onKeyNavigateRow = { _, next, _ in navigated.append(next) }
        tableView.onKeyDelete = { deleteCount += 1; return true }

        func keyEvent(_ keyCode: UInt16, chars: String = " ") throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: 0, context: nil, characters: chars,
                charactersIgnoringModifiers: chars, isARepeat: false, keyCode: keyCode
            ))
        }

        // Unfocused Space (49) and Return (36) pass through instead of being swallowed.
        XCTAssertNil(tableView.focusedRow)
        tableView.keyDown(with: try keyEvent(49, chars: " "))
        tableView.keyDown(with: try keyEvent(36, chars: "\r"))
        XCTAssertTrue(activated.isEmpty)
        XCTAssertEqual(spyContainer.receivedKeyCodes, [49, 36])

        // End (119) jumps to last row; Home (115) jumps to row 0; Delete (51 / 117) triggers handler.
        tableView.keyDown(with: try keyEvent(119))
        XCTAssertEqual(tableView.focusedRow, 3)
        tableView.keyDown(with: try keyEvent(115))
        XCTAssertEqual(tableView.focusedRow, 0)
        XCTAssertEqual(navigated, [3, 0])

        tableView.keyDown(with: try keyEvent(51))
        tableView.keyDown(with: try keyEvent(117))
        XCTAssertEqual(deleteCount, 2)
    }

    // MARK: - LIB-P2-5, LIB-P2-6 & LIB-P3-3

    func testAlbumEmptyKindDragCapAndSpokenWordSortAndPlaylistShareOffMain() async throws {
        XCTAssertEqual(
            MacAlbumGridEmptyKind.resolve(
                query: "  ", effectiveOfflineOnly: false, showsLikedOnly: true,
                releaseCategory: nil, hidesSingleSongAlbums: false
            ),
            .likedOnly
        )
        XCTAssertEqual(
            MacAlbumGridEmptyKind.resolve(
                query: "", effectiveOfflineOnly: false, showsLikedOnly: false,
                releaseCategory: .live, hidesSingleSongAlbums: false
            ),
            .filtered(AlbumReleaseCategory.live.titleKey)
        )
        XCTAssertEqual(
            MacAlbumGridEmptyKind.resolve(
                query: "miles", effectiveOfflineOnly: true, showsLikedOnly: true,
                releaseCategory: .live, hidesSingleSongAlbums: true
            ),
            .search("miles")
        )

        let overLimit = (0...(SongDragPayload.maxSongs)).map { "id-\($0)" }
        XCTAssertNil(MacSongNativeTableNSView.validatedDragPayload(songIDs: overLimit))
        XCTAssertNotNil(MacSongNativeTableNSView.validatedDragPayload(songIDs: ["id-0", "id-1"]))

        // Artist header favorite toggle round-trip.
        let favDir = try makeTempDirectory(prefix: "artist-fav")
        let favorites = LibraryFavoritesStore(fileURL: favDir.appendingPathComponent("favorites.json"))
        XCTAssertFalse(favorites.isLiked(artistNamed: "Nujabes"))
        ArtistDetailView.makeFavoriteToggle(artistName: "Nujabes", favorites: favorites).toggle()
        XCTAssertTrue(favorites.isLiked(artistNamed: "Nujabes"))

        // PlaylistShareTargets off-MainActor catalog resolution.
        let navSong1 = makeSong(id: "n1", sourceID: "nav-1", filePath: "/songs/track-101.flac")
        let navSong2 = makeSong(id: "n2", sourceID: "nav-1", filePath: "/songs/track-102.flac")
        let library = try await makeCatalogLibrary(prefix: "share-offmain", songs: [navSong1, navSong2])
        let playlist = library.createPlaylist(name: "Subsonic Mix")
        library.add(songIDs: ["n1", "n2"], toPlaylist: playlist.id)
        await library.waitForCatalogMirror()

        let sourcesDir = try makeTempDirectory(prefix: "sources-offmain")
        let sources = SourcesStore(storageDirectoryURL: sourcesDir)
        sources.add(MusicSource(id: "nav-1", name: "Navidrome", type: .navidrome))

        let resolvedTarget = await PlaylistShareTargets.makeOffMainActor(
            for: playlist, library: library, sourcesStore: sources
        )
        XCTAssertEqual(resolvedTarget?.itemIDs, ["track-101", "track-102"])

        // SpokenWordShelfSortOrder modes: custom, recent, title, author.
        struct SampleBook: Equatable {
            let id: String
            let title: String
            let author: String?
            let lastListenedAt: Date?
        }
        let sampleBooks = [
            SampleBook(id: "b1", title: "Zenith", author: "Clarke", lastListenedAt: Date(timeIntervalSince1970: 100)),
            SampleBook(id: "b2", title: "Atlas", author: "Asimov", lastListenedAt: Date(timeIntervalSince1970: 300)),
            SampleBook(id: "b3", title: "Beacon", author: nil, lastListenedAt: nil),
        ]
        XCTAssertEqual(
            SpokenWordShelfSortOrder.custom.sortItems(
                sampleBooks, title: \.title, author: \.author, lastListenedAt: \.lastListenedAt
            ).map(\.id),
            ["b1", "b2", "b3"]
        )
        XCTAssertEqual(
            SpokenWordShelfSortOrder.recent.sortItems(
                sampleBooks, title: \.title, author: \.author, lastListenedAt: \.lastListenedAt
            ).map(\.id),
            ["b2", "b1", "b3"]
        )
        XCTAssertEqual(
            SpokenWordShelfSortOrder.title.sortItems(
                sampleBooks, title: \.title, author: \.author, lastListenedAt: \.lastListenedAt
            ).map(\.id),
            ["b2", "b3", "b1"]
        )
        XCTAssertEqual(
            SpokenWordShelfSortOrder.author.sortItems(
                sampleBooks, title: \.title, author: \.author, lastListenedAt: \.lastListenedAt
            ).map(\.id),
            ["b2", "b1", "b3"]
        )
    }

    func testUnifiedContextMenuParityServerAlbumFitAndHeroFormatter() async throws {
        let inactiveItems = MacSongContextMenuContent.visibleItemIDs(
            isAppleMusicSystemSong: false, isMusic: true, isSelectionActive: false,
            hasSelectionModel: true, hasShowInLibrary: true, hasPinToggle: true, canRemoveFromPlaylist: true
        )
        XCTAssertTrue(inactiveItems.contains(.showInLibrary))
        XCTAssertTrue(inactiveItems.contains(.similarSongs))
        XCTAssertTrue(inactiveItems.contains(.batchSelect))
        XCTAssertTrue(inactiveItems.contains(.togglePin))
        XCTAssertTrue(inactiveItems.contains(.removeFromPlaylist))

        let activeSpokenItems = MacSongContextMenuContent.visibleItemIDs(
            isAppleMusicSystemSong: true, isMusic: false, isSelectionActive: true, hasSelectionModel: true
        )
        XCTAssertFalse(activeSpokenItems.contains(.similarSongs))
        XCTAssertFalse(activeSpokenItems.contains(.offlineActions))
        XCTAssertFalse(activeSpokenItems.contains(.batchSelect))

        XCTAssertEqual(SearchView.serverAlbumFitCount(forWidth: 300), 2)
        XCTAssertEqual(SearchView.serverAlbumFitCount(forWidth: 900), 6)
        XCTAssertEqual(MacHomeView.formatHeroSongCount(11_248, locale: Locale(identifier: "en_US")), "11,248")
    }
}
