import AppKit
import PrimuseKit
import SwiftUI
import XCTest
@testable import Primuse

@MainActor
final class MacUnifiedSongTableTests: XCTestCase {
    func testDetailScopesPersistIndependentlyWithOriginalDefaults() throws {
        let defaults = try fixtureDefaults()
        XCTAssertEqual(MacSongsRowDensity.compact.rowHeight, 34)
        XCTAssertEqual(MacSongsRowDensity.standard.rowHeight, 40)
        XCTAssertEqual(MacSongsRowDensity.relaxed.rowHeight, 48)

        let library = MacSongTableLayout(scope: .library, defaults: defaults)
        let playlist = MacSongTableLayout(scope: .playlist, defaults: defaults)
        let album = MacSongTableLayout(scope: .album, defaults: defaults)
        let artist = MacSongTableLayout(scope: .artist, defaults: defaults)

        XCTAssertEqual(library.visibleColumns, MacSongsColumn.defaultVisible)
        XCTAssertEqual(playlist.visibleColumns, [.title, .artist, .album, .format, .duration, .plays, .source])
        XCTAssertEqual(album.visibleColumns, [.title, .artist, .format, .duration])
        XCTAssertEqual(artist.visibleColumns, [.title, .artist, .album, .format, .duration])

        for layout in [library, playlist, album, artist] {
            XCTAssertEqual(layout.rowDensity, .standard)
            XCTAssertTrue(layout.showsHeader)
            XCTAssertFalse(layout.enablesMetadataLinks, "Artist/album links must be off by default")
        }

        album.toggle(.year)
        album.resize(.title, to: 333)
        album.saveWidths()
        album.rowDensity = .compact
        album.enablesMetadataLinks = true

        artist.toggle(.plays)
        artist.move(.duration, relativeTo: .title, after: true)
        artist.rowDensity = .relaxed
        artist.showsHeader = false

        playlist.toggle(.liked)
        playlist.enablesMetadataLinks = true

        let restoredLibrary = MacSongTableLayout(scope: .library, defaults: defaults)
        let restoredAlbum = MacSongTableLayout(scope: .album, defaults: defaults)
        let restoredArtist = MacSongTableLayout(scope: .artist, defaults: defaults)
        let restoredPlaylist = MacSongTableLayout(scope: .playlist, defaults: defaults)

        XCTAssertEqual(restoredLibrary.visibleColumns, MacSongsColumn.defaultVisible)
        XCTAssertEqual(restoredLibrary.rowDensity, .standard)
        XCTAssertTrue(restoredLibrary.showsHeader)
        XCTAssertFalse(restoredLibrary.enablesMetadataLinks)
        XCTAssertEqual(restoredLibrary.width(.title), MacSongsColumn.title.defaultWidth)

        XCTAssertTrue(restoredAlbum.visibleColumns.contains(.year))
        XCTAssertEqual(restoredAlbum.width(.title), 333, accuracy: 0.5)
        XCTAssertEqual(restoredAlbum.rowDensity, .compact)
        XCTAssertTrue(restoredAlbum.enablesMetadataLinks)

        XCTAssertTrue(restoredArtist.visibleColumns.contains(.plays))
        XCTAssertEqual(Array(restoredArtist.activeColumns.prefix(2)), [.title, .duration])
        XCTAssertEqual(restoredArtist.rowDensity, .relaxed)
        XCTAssertFalse(restoredArtist.showsHeader)
        XCTAssertFalse(restoredArtist.enablesMetadataLinks)

        XCTAssertTrue(restoredPlaylist.visibleColumns.contains(.liked))
        XCTAssertTrue(restoredPlaylist.enablesMetadataLinks)

        defaults.set("invalid-density", forKey: "album.macSongTable.rowDensity.v1")
        let recovered = MacSongTableLayout(scope: .album, defaults: defaults)
        XCTAssertEqual(recovered.rowDensity, .standard)

        let withArtwork = recovered.contentWidth(ordinalWidth: 32, showsArtwork: true)
        let withoutArtwork = recovered.contentWidth(ordinalWidth: 32, showsArtwork: false)
        XCTAssertEqual(withArtwork - withoutArtwork, MacSongTableLayout.artworkWidth + MacSongTableLayout.spacing, accuracy: 0.5)

        restoredAlbum.reset()
        XCTAssertEqual(restoredAlbum.visibleColumns, [.title, .artist, .format, .duration])
        XCTAssertEqual(restoredAlbum.rowDensity, .standard)
        XCTAssertTrue(restoredAlbum.showsHeader)
        XCTAssertFalse(restoredAlbum.enablesMetadataLinks)
    }

    func testSavedColumnOrderPlacesLikedAfterFormatAndMigratesLibraryOnce() throws {
        let defaults = try fixtureDefaults()
        let legacyOrder = [
            "title", "artist", "album", "format", "duration", "plays",
            "sourcePlays", "downloaded", "source", "year", "rating",
            "dateAdded", "bitRate", "bitDepth",
        ]
        defaults.set(legacyOrder, forKey: "library.macSongTable.columnOrder.v1")
        defaults.set(["title", "artist", "format", "duration", "plays"], forKey: "library.macSongTable.visibleColumns.v1")

        let firstLaunch = MacSongTableLayout.makeLibrary(defaults: defaults)
        XCTAssertTrue(firstLaunch.visibleColumns.contains(.liked))
        let formatIdx = try XCTUnwrap(firstLaunch.columnOrder.firstIndex(of: .format))
        let likedIdx = try XCTUnwrap(firstLaunch.columnOrder.firstIndex(of: .liked))
        XCTAssertEqual(likedIdx, formatIdx + 1, "Migrated Like column must land immediately after Format, not after Bit Depth")

        // Reordered legacy order without Like also places Like right after Format.
        defaults.set(["title", "duration", "format", "artist"], forKey: "album.macSongTable.columnOrder.v1")
        let customAlbum = MacSongTableLayout(scope: .album, defaults: defaults)
        let albumFormatIdx = try XCTUnwrap(customAlbum.columnOrder.firstIndex(of: .format))
        XCTAssertEqual(customAlbum.columnOrder[albumFormatIdx + 1], .liked)

        // Explicit saved Like position is preserved.
        firstLaunch.move(.liked, relativeTo: .bitDepth, after: true)
        firstLaunch.toggle(.liked)
        let secondLaunch = MacSongTableLayout.makeLibrary(defaults: defaults)
        XCTAssertFalse(secondLaunch.visibleColumns.contains(.liked), "User choice to hide Like must persist")
        XCTAssertEqual(secondLaunch.columnOrder.last, .liked, "Explicit user-chosen Like position must persist")
    }

    func testFormatCellPillFitsFormatLabelWithoutTruncation() throws {
        let cell = MacSongFormatCellView(frame: NSRect(x: 0, y: 0, width: MacSongsColumn.format.defaultWidth, height: 40))
        for (format, sampleRate) in [("WAV", "22.1 kHz"), ("FLAC", "96 kHz"), ("ALAC", "44.1 kHz"), ("DSD", "2.8 MHz")] {
            cell.configure(format: format, sampleRate: sampleRate, isCompact: false)
            cell.layoutSubtreeIfNeeded()

            let pillContainer = try XCTUnwrap(cell.subviews.first { !$0.subviews.isEmpty })
            let pillLabel = try XCTUnwrap(pillContainer.subviews.compactMap { $0 as? NSTextField }.first)
            let sampleRateLabel = try XCTUnwrap(cell.subviews.compactMap { $0 as? NSTextField }.first)

            XCTAssertEqual(pillLabel.stringValue, format)
            XCTAssertGreaterThanOrEqual(
                pillLabel.frame.width,
                ceil(pillLabel.fittingSize.width),
                "\(format) pill label must fit without truncating to ellipsis"
            )
            XCTAssertLessThanOrEqual(pillContainer.frame.maxX, sampleRateLabel.frame.minX)
        }
    }

    func testLikeCellShowsOutlineOnlyOnHoverAndFilledWhenLiked() throws {
        let likedCell = MacSongLikedCellView(frame: NSRect(x: 0, y: 0, width: 64, height: 40))
        var toggleCount = 0
        likedCell.configure(songID: "s-1", isLiked: false, isInteractive: true, isRowHovered: false) {
            toggleCount += 1
        }
        likedCell.layoutSubtreeIfNeeded()
        let button = try XCTUnwrap(likedCell.subviews.compactMap { $0 as? NSButton }.first)

        XCTAssertNil(button.image, "Unliked row must hide outline heart when not hovered")
        XCTAssertTrue(likedCell.hitTest(NSPoint(x: 32, y: 20)) === button)

        likedCell.setRowHovered(true)
        XCTAssertNotNil(button.image, "Hovering an unliked row must reveal outline heart")

        likedCell.setRowHovered(false)
        XCTAssertNil(button.image, "Leaving an unliked row must hide outline heart again")

        button.performClick(nil)
        XCTAssertEqual(toggleCount, 1)
        XCTAssertNotNil(button.image, "Liked song must keep filled heart visible without hover")

        likedCell.configure(songID: "s-1", isLiked: false, isInteractive: false, isRowHovered: true) {
            toggleCount += 1
        }
        likedCell.layoutSubtreeIfNeeded()
        XCTAssertNil(button.image, "Non-interactive batch-selection row must not show hover outline heart")
        XCTAssertNil(likedCell.hitTest(NSPoint(x: 32, y: 20)), "Disabled Like cell during batch selection must pass clicks to row")
        button.performClick(nil)
        XCTAssertEqual(toggleCount, 1)
    }

    func testLinkCellIgnoresModifierClicksEmptyIDsAndHugsText() throws {
        let linkCell = MacSongLinkTextCellView(frame: NSRect(x: 0, y: 0, width: 220, height: 40))
        var activeModifiers: NSEvent.ModifierFlags = []
        linkCell.modifierFlagsProvider = { activeModifiers }

        var openCount = 0
        linkCell.configure(
            text: "Kieran Vale",
            font: .systemFont(ofSize: 12.5),
            help: "Go to Artist",
            accessibilityIdentifier: "songTable.artist.test"
        ) {
            openCount += 1
        }
        linkCell.layoutSubtreeIfNeeded()

        let linkButton = try XCTUnwrap(linkCell.subviews.compactMap { $0 as? NSButton }.first)
        XCTAssertGreaterThan(linkButton.frame.width, 40)
        XCTAssertLessThan(linkButton.frame.width, 160, "Link hit area must hug the text, not fill trailing whitespace")
        XCTAssertTrue(linkCell.hitTest(NSPoint(x: 10, y: 20)) === linkButton)
        XCTAssertNil(linkCell.hitTest(NSPoint(x: 200, y: 20)), "Trailing whitespace must pass clicks to table row")

        for modifier in [NSEvent.ModifierFlags.command, .shift, .option, .control] {
            activeModifiers = modifier
            XCTAssertNil(linkCell.hitTest(NSPoint(x: 10, y: 20)), "Modifier \(modifier.rawValue) click must pass through to table selection")
            linkButton.performClick(nil)
            XCTAssertEqual(openCount, 0, "Modifier click must not trigger navigation")
        }

        activeModifiers = []
        linkButton.performClick(nil)
        XCTAssertEqual(openCount, 1)

        linkCell.configure(
            text: "Kieran Vale",
            font: .systemFont(ofSize: 12.5),
            help: nil,
            accessibilityIdentifier: nil,
            onOpen: nil
        )
        linkCell.layoutSubtreeIfNeeded()
        XCTAssertNil(linkCell.hitTest(NSPoint(x: 10, y: 20)), "Non-interactive link cell must pass clicks to table row")
        linkButton.performClick(nil)
        XCTAssertEqual(openCount, 1)

        let idlessSong = Song(
            id: "no-ids",
            title: "Loose Track",
            albumID: nil,
            artistID: "   ",
            albumTitle: "Orphan Album",
            artistName: "Orphan Artist",
            duration: 120,
            fileFormat: .mp3,
            filePath: "/demo/loose.mp3",
            sourceID: "demo-src"
        )
        XCTAssertFalse(MacSongTableNavigation.hasArtistID(for: idlessSong))
        XCTAssertFalse(MacSongTableNavigation.hasAlbumID(for: idlessSong))
    }

    func testArtistAllSongsUsesArtistScopeSortsOffMainActorAndGatesLinks() async throws {
        let fixture = try await makeDetailFixture()
        defer { fixture.cleanup() }

        let libraryLayout = MacSongTableLayout(scope: .library, defaults: fixture.defaults)
        let artistLayout = MacSongTableLayout(scope: .artist, defaults: fixture.defaults)
        XCTAssertFalse(artistLayout.enablesMetadataLinks)

        var openedAlbums: [Album] = []
        let albumObserver = NotificationCenter.default.addObserver(
            forName: .primuseDetailOpenAlbum, object: nil, queue: nil
        ) { note in
            if let album = note.object as? Album {
                MainActor.assumeIsolated { openedAlbums.append(album) }
            }
        }
        defer { NotificationCenter.default.removeObserver(albumObserver) }

        var inlineBackCount = 0
        let window = mountInWindow(
            fixture.wrap(
                ArtistAllSongsView(
                    artist: fixture.artist,
                    onMacInlineBack: { inlineBackCount += 1 },
                    tableLayout: artistLayout
                )
            ),
            width: 1280,
            height: 700
        )
        defer { window.contentView = nil; window.orderOut(nil); window.close() }
        let host = try XCTUnwrap(window.contentView)

        try await waitUntil(in: host, "artist table mounted") {
            guard let table = self.findDescendant(ofType: MacSongNativeTableNSView.self, in: host) else { return false }
            return table.numberOfRows == fixture.songs.count
        }
        let tableView = try XCTUnwrap(findDescendant(ofType: MacSongNativeTableNSView.self, in: host))

        XCTAssertEqual(mountedColumns(in: tableView), [.title, .artist, .album, .format, .duration])
        XCTAssertNotNil(tableView.headerView)
        XCTAssertEqual(tableView.rowHeight, MacSongsRowDensity.standard.rowHeight, accuracy: 0.5)

        // Links are OFF by default: artist and album cells must be plain text, not link buttons.
        let albumColIdx = tableView.column(withIdentifier: .init(MacSongsColumn.album.rawValue))
        let artistColIdx = tableView.column(withIdentifier: .init(MacSongsColumn.artist.rawValue))
        XCTAssertTrue(tableView.view(atColumn: albumColIdx, row: 0, makeIfNecessary: true) is MacSongTextCellView)
        XCTAssertTrue(tableView.view(atColumn: artistColIdx, row: 0, makeIfNecessary: true) is MacSongTextCellView)

        // Turn links ON: songs with valid IDs render interactive links and navigate without playing.
        artistLayout.enablesMetadataLinks = true
        try await waitUntil(in: host, "metadata links enabled") {
            tableView.view(atColumn: albumColIdx, row: 0, makeIfNecessary: true) is MacSongLinkTextCellView
        }
        let albumCell = try XCTUnwrap(
            tableView.view(atColumn: albumColIdx, row: 0, makeIfNecessary: true) as? MacSongLinkTextCellView
        )
        let albumButton = try XCTUnwrap(albumCell.subviews.compactMap { $0 as? NSButton }.first)
        albumButton.performClick(nil)
        XCTAssertEqual(openedAlbums.map(\.id), [fixture.album.id])
        XCTAssertNil(fixture.player.currentSong)

        let artistCell = try XCTUnwrap(
            tableView.view(atColumn: artistColIdx, row: 0, makeIfNecessary: true) as? MacSongLinkTextCellView
        )
        let artistButton = try XCTUnwrap(artistCell.subviews.compactMap { $0 as? NSButton }.first)
        artistButton.performClick(nil)
        XCTAssertEqual(inlineBackCount, 1)
        XCTAssertNil(fixture.player.currentSong)

        // Enable Like and Year columns on Artist scope; verify Like toggles without playing and Library scope stays untouched.
        artistLayout.toggle(.liked)
        artistLayout.toggle(.year)
        artistLayout.rowDensity = .relaxed
        try await waitUntil(in: host, "artist columns and row height updated") {
            self.mountedColumns(in: tableView).contains(.liked)
                && self.mountedColumns(in: tableView).contains(.year)
                && abs(tableView.rowHeight - MacSongsRowDensity.relaxed.rowHeight) < 0.5
        }
        let reloadedLibrary = MacSongTableLayout(scope: .library, defaults: fixture.defaults)
        XCTAssertEqual(reloadedLibrary.visibleColumns, libraryLayout.visibleColumns)
        XCTAssertEqual(reloadedLibrary.rowDensity, .standard)
        XCTAssertFalse(reloadedLibrary.enablesMetadataLinks)

        let likedColIdx = tableView.column(withIdentifier: .init(MacSongsColumn.liked.rawValue))
        let firstSongID = try XCTUnwrap(displayedSongID(at: 0, in: tableView, songs: fixture.songs))
        let likedCell = try XCTUnwrap(
            tableView.view(atColumn: likedColIdx, row: 0, makeIfNecessary: true) as? MacSongLikedCellView
        )
        let likeButton = try XCTUnwrap(likedCell.subviews.compactMap { $0 as? NSButton }.first)
        XCTAssertNil(likeButton.image, "Unliked cell starts without outline heart before hover")
        likeButton.performClick(nil)
        try await waitUntil(in: host, "like toggled on") { fixture.library.isLiked(songID: firstSongID) }
        XCTAssertNil(fixture.player.currentSong)

        // Clicking Title header sorts off-main ascending, then descending.
        let titleColumn = try XCTUnwrap(tableView.tableColumn(withIdentifier: .init(MacSongsColumn.title.rawValue)))
        tableView.delegate?.tableView?(tableView, didClick: titleColumn)
        try await waitUntil(in: host, "sorted ascending by title") {
            self.displayedTitles(in: tableView) == ["Alpha Mist", "Beta Wave", "Gamma Tide"]
        }

        tableView.delegate?.tableView?(tableView, didClick: titleColumn)
        try await waitUntil(in: host, "sorted descending by title") {
            self.displayedTitles(in: tableView) == ["Gamma Tide", "Beta Wave", "Alpha Mist"]
        }

        // Verify worker executes off the main thread.
        let ranOffMain = LockedFlag()
        let offMainSorted = await ArtistAllSongsSorter.sortOffMainActor(
            songs: fixture.songs,
            order: .title,
            sortValues: .empty,
            onWorkerStart: { ranOffMain.set(!Thread.isMainThread) }
        )
        XCTAssertTrue(ranOffMain.value, "ArtistAllSongsSorter must sort off the main actor")
        XCTAssertEqual(offMainSorted?.map(\.title), ["Alpha Mist", "Beta Wave", "Gamma Tide"])

        // Toggle headers off/on.
        artistLayout.showsHeader = false
        try await waitUntil(in: host, "header hidden") { tableView.headerView == nil }
        artistLayout.showsHeader = true
        try await waitUntil(in: host, "header restored") { tableView.headerView != nil }
    }

    func testNativeTableSkipsLinkCellWhenSongLacksArtistOrAlbumID() async throws {
        let fixture = try await makeDetailFixture()
        defer { fixture.cleanup() }

        let idlessSong = Song(
            id: "orphan-1",
            title: "Unlinked Signal",
            albumID: nil,
            artistID: nil,
            albumTitle: "Unlinked Album",
            artistName: "Unlinked Artist",
            duration: 180,
            fileFormat: .flac,
            filePath: "/demo/unlinked.flac",
            sourceID: "demo-src"
        )
        let layout = MacSongTableLayout(scope: .library, defaults: fixture.defaults)
        layout.enablesMetadataLinks = true
        let chrome = MacSongScrollChromeModel()
        let selection = SongSelectionModel()
        let columns: [MacSongsColumn] = [.title, .artist, .album, .duration]
        let config = MacSongNativeTableConfig(
            rowCount: 1,
            rowRevision: 1,
            loadedGeneration: 0,
            visualRevision: 1,
            isCompact: false,
            rowHeight: 40,
            showsRowNumbers: true,
            ordinalWidth: 32,
            showsHeader: true,
            columns: columns,
            columnWidths: Dictionary(uniqueKeysWithValues: columns.map { ($0, layout.width($0)) }),
            sortOrder: nil,
            currentSongID: nil,
            locatedSongID: nil,
            selectionIsActive: false,
            selectionRevision: 0,
            locale: Locale(identifier: "en"),
            playCountsBySongID: [:],
            isSongDownloaded: { _ in false },
            sourceLookup: [:],
            resetKey: "idless",
            locateRequest: nil,
            chromeModel: chrome,
            tableLayout: layout,
            library: fixture.library,
            sourceManager: fixture.manager,
            selection: selection,
            songAt: { $0 == 0 ? idlessSong : nil },
            cachedSongAt: { $0 == 0 ? idlessSong : nil },
            orderedSongIDs: { [idlessSong.id] },
            resolveAllSongIDs: { $0([idlessSong.id]) },
            resolveRangeSongIDs: { _, done in done([idlessSong.id]) },
            onPrefetchRange: { _ in },
            onPlay: { _ in },
            onSort: { _ in },
            enablesMetadataLinks: true,
            onOpenArtist: { _ in },
            onOpenAlbum: { _ in },
            buildContextMenu: { _ in NSMenu() },
            onScrollInteractionChanged: { _ in },
            onLocateRevealed: { _, _ in }
        )

        let window = mountInWindow(MacSongNativeTableView(config: config, reduceMotion: true), width: 960, height: 320)
        defer { window.contentView = nil; window.orderOut(nil); window.close() }
        let host = try XCTUnwrap(window.contentView)

        try await waitUntil(in: host, "idless table mounted") {
            self.findDescendant(ofType: MacSongNativeTableNSView.self, in: host)?.numberOfRows == 1
        }
        let tableView = try XCTUnwrap(findDescendant(ofType: MacSongNativeTableNSView.self, in: host))
        let artistCol = tableView.column(withIdentifier: .init(MacSongsColumn.artist.rawValue))
        let albumCol = tableView.column(withIdentifier: .init(MacSongsColumn.album.rawValue))
        XCTAssertTrue(tableView.view(atColumn: artistCol, row: 0, makeIfNecessary: true) is MacSongTextCellView)
        XCTAssertTrue(tableView.view(atColumn: albumCol, row: 0, makeIfNecessary: true) is MacSongTextCellView)
    }

    func testAlbumDetailUsesOwnAlbumScopeAndExposesAccessibleButtonRows() async throws {
        let fixture = try await makeDetailFixture()
        defer { fixture.cleanup() }

        let albumLayout = MacSongTableLayout(scope: .album, defaults: fixture.defaults)
        let window = mountInWindow(
            fixture.wrap(AlbumDetailView(album: fixture.album, tableLayout: albumLayout)),
            width: 1280,
            height: 760
        )
        defer { window.contentView = nil; window.orderOut(nil); window.close() }
        let host = try XCTUnwrap(window.contentView)
        try await skipUnlessSwiftUIAccessibilityIsAvailable(in: host)

        try await waitUntil(in: host, "album default headers rendered") {
            let ids = self.accessibilityIdentifiers(in: host)
            return ids.contains("albumDetail.viewOptions") && ids.contains("songTable.header.title")
        }

        let defaultIDs = accessibilityIdentifiers(in: host)
        XCTAssertTrue(defaultIDs.contains("songTable.header.title"))
        XCTAssertTrue(defaultIDs.contains("songTable.header.artist"))
        XCTAssertTrue(defaultIDs.contains("songTable.header.format"))
        XCTAssertTrue(defaultIDs.contains("songTable.header.duration"))
        XCTAssertFalse(defaultIDs.contains("songTable.header.plays"), "Album defaults must not include All Songs plays column")
        XCTAssertFalse(defaultIDs.contains("songTable.header.bitRate"), "Album defaults must not include All Songs bitRate column")

        // Verify track rows expose accessible buttons for VoiceOver.
        let buttonLabels = accessibilityButtonTexts(in: host)
        XCTAssertTrue(
            buttonLabels.contains { $0.contains("Gamma Tide") },
            "Album track row must expose an accessible button for VoiceOver, got \(buttonLabels)"
        )

        albumLayout.toggle(.year)
        albumLayout.toggle(.liked)
        try await waitUntil(in: host, "album toggled columns visible") {
            let ids = self.accessibilityIdentifiers(in: host)
            return ids.contains("songTable.header.year") && ids.contains("songTable.header.liked")
        }

        let libraryLayout = MacSongTableLayout(scope: .library, defaults: fixture.defaults)
        XCTAssertFalse(libraryLayout.visibleColumns.contains(.year), "Album View Options must not mutate All Songs scope")

        albumLayout.showsHeader = false
        try await waitUntil(in: host, "album header hidden") {
            !self.accessibilityIdentifiers(in: host).contains("songTable.header.title")
        }
    }

    func testArtistDetailPopularPreservesOriginalPlaysRowWithoutTableChrome() async throws {
        let fixture = try await makeDetailFixture()
        defer { fixture.cleanup() }

        let window = mountInWindow(
            fixture.wrap(ArtistDetailView(artist: fixture.artist)),
            width: 1280,
            height: 760
        )
        defer { window.contentView = nil; window.orderOut(nil); window.close() }
        let host = try XCTUnwrap(window.contentView)
        try await skipUnlessSwiftUIAccessibilityIsAvailable(in: host)

        let expectedPlaysText = LibraryCountText.plays(0)
        try await waitUntil(in: host, "artist popular rows rendered") {
            self.accessibilityTexts(in: host).contains { $0.contains(expectedPlaysText) }
        }

        let ids = accessibilityIdentifiers(in: host)
        XCTAssertFalse(ids.contains("artistDetail.viewOptions"), "Artist Popular must not show full-table View Options")
        XCTAssertFalse(ids.contains("songTable.header.title"), "Artist Popular must keep its compact Popular rows without table headers")

        let rowWindow = mountInWindow(
            fixture.wrap(
                MacArtistPopularSongRow(
                    song: fixture.songs[0],
                    index: 0,
                    playCount: 12,
                    isCurrent: false,
                    showsRowNumbers: true,
                    onPlay: {}
                )
            ),
            width: 720,
            height: 80
        )
        defer { rowWindow.contentView = nil; rowWindow.orderOut(nil); rowWindow.close() }
        let rowHost = try XCTUnwrap(rowWindow.contentView)
        let twelvePlays = LibraryCountText.plays(12)
        try await waitUntil(in: rowHost, "popular row play count text") {
            self.accessibilityTexts(in: rowHost).contains { $0.contains(twelvePlays) }
        }
    }

    func testAlbumDetailWindowsLargeTrackListInNarrowHorizontalViewport() async throws {
        let fixture = try await makeDetailFixture()
        defer { fixture.cleanup() }

        let boxSongs: [Song] = (0..<200).map { idx in
            Song(
                id: "box-\(idx)", title: String(format: "Box Track %03d", idx + 1),
                albumTitle: "Complete Archive Box", artistName: "Kieran Vale",
                trackNumber: idx % 50 + 1, discNumber: idx / 50 + 1, duration: 180,
                fileFormat: .flac, filePath: "/demo/box-\(idx).flac", sourceID: "demo-src"
            )
        }
        fixture.library.addSongs(boxSongs)
        await fixture.library.waitForPendingIndex()
        let boxAlbum = try XCTUnwrap(fixture.library.catalogAlbums().first { $0.title == "Complete Archive Box" })

        let discs: [(number: Int, title: String, songs: [Song])] = (1...4).map { disc in
            (disc, "Disc \(disc)", boxSongs.filter { $0.discNumber == disc })
        }
        let tableModel = MacAlbumTableRows(discs: discs, trackRowHeight: MacSongsRowDensity.standard.rowHeight)
        XCTAssertEqual(tableModel.rows.count, 204)
        XCTAssertLessThan(tableModel.windowRange(firstVisibleRow: 0, viewportHeight: 520).count, 60)

        let albumLayout = MacSongTableLayout(scope: .album, defaults: fixture.defaults)
        let window = mountInWindow(fixture.wrap(AlbumDetailView(album: boxAlbum, tableLayout: albumLayout)), width: 460, height: 520)
        defer { window.contentView = nil; window.orderOut(nil); window.close() }
        let host = try XCTUnwrap(window.contentView)
        try await skipUnlessSwiftUIAccessibilityIsAvailable(in: host)

        try await waitUntil(in: host, "narrow large album first track mounted") {
            self.accessibilityButtonTexts(in: host).contains { $0.contains("Box Track 001") }
        }
        let mountedTracks = accessibilityButtonTexts(in: host).filter { $0.contains("Box Track ") }
        XCTAssertTrue(mountedTracks.contains { $0.contains("Box Track 001") })
        XCTAssertFalse(mountedTracks.contains { $0.contains("Box Track 200") }, "Album track list must window rows when columns overflow horizontally")
        XCTAssertLessThan(mountedTracks.count, 80, "Only visible window rows should mount, got \(mountedTracks.count)")

        let horizontalScroll = findAllDescendants(ofType: NSScrollView.self, in: host).first { scroll in
            guard let doc = scroll.documentView else { return false }
            return doc.frame.width > scroll.contentView.bounds.width + 1
        }
        XCTAssertNotNil(horizontalScroll, "Narrow album table must still allow horizontal scrolling")
    }

    func testArtistCellAvoidsSplittingWhenLinksOffAndResolvesCatalogLazilyOnClick() async throws {
        let fixture = try await makeDetailFixture()
        defer { fixture.cleanup() }

        let collabSong = Song(
            id: "collab-1", title: "Shared Horizon", albumID: fixture.album.id, artistID: fixture.artist.id,
            albumTitle: fixture.album.title, artistName: "Kieran Vale / Mira Sol",
            sourceArtistNames: ["Kieran Vale", "Mira Sol"], duration: 200,
            fileFormat: .flac, filePath: "/demo/collab.flac", sourceID: "demo-src"
        )
        var splitCalls = 0
        let spySplit: (Song, MusicLibrary) -> [String] = { song, library in
            splitCalls += 1
            return library.artistNames(for: song)
        }
        func mountCell(_ song: Song, displayName: String, links: Bool) -> NSWindow {
            mountInWindow(
                fixture.wrap(MacSongTableArtistCell(song: song, displayName: displayName, enablesLinks: links, splitArtistNames: spySplit)),
                width: 240, height: 44
            )
        }

        MacSongTableNavigation.artistLookupCountForTesting = 0
        let offWindow = mountCell(collabSong, displayName: "Kieran Vale / Mira Sol", links: false)
        defer { offWindow.contentView = nil; offWindow.orderOut(nil); offWindow.close() }
        let offHost = try XCTUnwrap(offWindow.contentView)
        try await skipUnlessSwiftUIAccessibilityIsAvailable(in: offHost)
        try await waitUntil(in: offHost, "plain artist text rendered") {
            self.accessibilityTexts(in: offHost).contains("Kieran Vale / Mira Sol")
        }
        XCTAssertEqual(splitCalls, 0, "Links OFF must not call library.artistNames(for:)")
        XCTAssertEqual(MacSongTableNavigation.artistLookupCountForTesting, 0)
        XCTAssertFalse(accessibilityIdentifiers(in: offHost).contains("songTable.artist.collab-1"))

        let idlessSong = Song(
            id: "collab-no-id", title: "Orphan Collab", albumID: nil, artistID: nil, albumTitle: nil,
            artistName: "Kieran Vale / Mira Sol", sourceArtistNames: ["Kieran Vale", "Mira Sol"],
            duration: 180, fileFormat: .flac, filePath: "/demo/collab-noid.flac", sourceID: "demo-src"
        )
        let idlessWindow = mountCell(idlessSong, displayName: "Kieran Vale / Mira Sol", links: true)
        defer { idlessWindow.contentView = nil; idlessWindow.orderOut(nil); idlessWindow.close() }
        let idlessHost = try XCTUnwrap(idlessWindow.contentView)
        try await waitUntil(in: idlessHost, "idless artist text rendered") {
            self.accessibilityTexts(in: idlessHost).contains("Kieran Vale / Mira Sol")
        }
        XCTAssertEqual(splitCalls, 0, "Song without artistID must not split artist names")
        XCTAssertEqual(MacSongTableNavigation.artistLookupCountForTesting, 0)

        var openedArtists: [Artist] = []
        let observer = NotificationCenter.default.addObserver(forName: .primuseDetailOpenArtist, object: nil, queue: nil) { note in
            if let artist = note.object as? Artist { MainActor.assumeIsolated { openedArtists.append(artist) } }
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        let onWindow = mountCell(collabSong, displayName: "Kieran Vale · Mira Sol", links: true)
        defer { onWindow.contentView = nil; onWindow.orderOut(nil); onWindow.close() }
        let onHost = try XCTUnwrap(onWindow.contentView)
        try await waitUntil(in: onHost, "split artist link buttons rendered") {
            let ids = self.accessibilityIdentifiers(in: onHost)
            return ids.contains("songTable.artist.collab-1") && ids.contains("songTable.artist.collab-1.1")
        }
        XCTAssertGreaterThan(splitCalls, 0, "Links ON should split artist names")
        XCTAssertEqual(MacSongTableNavigation.artistLookupCountForTesting, 0, "Rendering artist links must not read catalog inside body")

        fixture.library.addSongs([
            Song(id: "mira-solo", title: "Solo Dawn", albumTitle: "Dawn", artistName: "Mira Sol",
                 duration: 160, fileFormat: .flac, filePath: "/demo/mira.flac", sourceID: "demo-src"),
        ])
        await fixture.library.waitForPendingIndex()

        XCTAssertTrue(pressAccessibilityElement(identifier: "songTable.artist.collab-1.1", in: onHost))
        XCTAssertGreaterThan(MacSongTableNavigation.artistLookupCountForTesting, 0)
        XCTAssertEqual(openedArtists.map(\.name), ["Mira Sol"])
    }

    // MARK: - Helpers

    private final class LockedFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var storage = false

        var value: Bool {
            lock.lock(); defer { lock.unlock() }
            return storage
        }

        func set(_ newValue: Bool) {
            lock.lock(); defer { lock.unlock() }
            storage = newValue
        }
    }

    private struct DetailFixture {
        let directory: URL
        let defaultsName: String
        let defaults: UserDefaults
        let library: MusicLibrary
        let sources: SourcesStore
        let manager: SourceManager
        let backfill: MetadataBackfillService
        let scraper: MusicScraperService
        let scraperSettings: ScraperSettingsStore
        let intelligence: MusicIntelligenceService
        let player: AudioPlayerService
        let batchRemoval: SongBatchRemovalService
        let album: Album
        let artist: Artist
        let songs: [Song]
        let previousPlayback: PlaybackState?
        let previousLyrics: LyricsSnapshot?

        @MainActor
        func wrap<V: View>(_ view: V) -> some View {
            NavigationStack {
                view
            }
            .environment(player)
            .environment(library)
            .environment(manager)
            .environment(sources)
            .environment(backfill)
            .environment(scraper)
            .environment(scraperSettings)
            .environment(intelligence)
            .environment(batchRemoval)
            .environment(\.locale, Locale(identifier: "en"))
            .defaultAppStorage(defaults)
        }

        @MainActor
        func cleanup() {
            player.currentSong = nil
            if let previousPlayback { previousPlayback.save() } else { PlaybackState.clear() }
            if let previousLyrics { previousLyrics.save() } else { LyricsSnapshot.clear() }
            defaults.removePersistentDomain(forName: defaultsName)
            try? FileManager.default.removeItem(at: directory)
        }
    }

    private func makeDetailFixture() async throws -> DetailFixture {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("MacUnifiedTable-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let defaultsName = "MacUnifiedSongTableTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsName))
        let previousPlayback = PlaybackState.load()
        let previousLyrics = LyricsSnapshot.load()

        let library = MusicLibrary(storageDirectory: directory.appendingPathComponent("library"))
        await library.whenReady()
        let sources = SourcesStore(storageDirectoryURL: directory.appendingPathComponent("sources"))
        let manager = SourceManager(sourcesProvider: { [] })
        let backfill = MetadataBackfillService(library: library, sourceManager: manager)
        let scraper = MusicScraperService(sourceManager: manager, checkpointDirectory: directory.appendingPathComponent("scrape"))
        let scraperSettings = ScraperSettingsStore(defaults: defaults)
        let intelligence = MusicIntelligenceService(
            settingsStore: AISettingsStore(defaults: defaults, syncsThroughICloud: false),
            lyricsTranscriptionSettingsStore: LyricsTranscriptionSettingsStore(defaults: defaults, syncsThroughICloud: false),
            recommendationReuseDefaults: defaults
        )
        let player = AudioPlayerService(
            library: library,
            playbackSettings: PlaybackSettingsStore(defaults: defaults),
            playbackSessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json")),
            activateAudioSession: { _ in }
        )
        let batchRemoval = SongBatchRemovalService(
            library: library,
            sourceManager: manager,
            sourcesStore: sources,
            player: player
        )

        let songs = [
            Song(
                id: "u-2",
                title: "Gamma Tide",
                albumTitle: "Still Water Studies",
                artistName: "Kieran Vale",
                trackNumber: 1,
                duration: 185,
                fileFormat: .wav,
                filePath: "/demo/01.wav",
                sourceID: "demo-src",
                bitRate: 352,
                sampleRate: 22_050,
                bitDepth: 16,
                year: 2025,
                serverPlayCount: 9
            ),
            Song(
                id: "u-1",
                title: "Alpha Mist",
                albumTitle: "Still Water Studies",
                artistName: "Kieran Vale",
                trackNumber: 2,
                duration: 210,
                fileFormat: .flac,
                filePath: "/demo/02.flac",
                sourceID: "demo-src",
                bitRate: 2_800,
                sampleRate: 96_000,
                bitDepth: 24,
                year: 2025,
                serverPlayCount: 5
            ),
            Song(
                id: "u-3",
                title: "Beta Wave",
                albumTitle: "Still Water Studies",
                artistName: "Kieran Vale",
                trackNumber: 3,
                duration: 142,
                fileFormat: .alac,
                filePath: "/demo/03.m4a",
                sourceID: "demo-src",
                bitRate: 920,
                sampleRate: 44_100,
                bitDepth: 16,
                year: 2025,
                serverPlayCount: 3
            ),
        ]
        library.addSongs(songs)
        await library.waitForPendingIndex()

        let album = try XCTUnwrap(library.catalogAlbums().first)
        let artist = try XCTUnwrap(library.catalogArtists().first)

        return DetailFixture(
            directory: directory,
            defaultsName: defaultsName,
            defaults: defaults,
            library: library,
            sources: sources,
            manager: manager,
            backfill: backfill,
            scraper: scraper,
            scraperSettings: scraperSettings,
            intelligence: intelligence,
            player: player,
            batchRemoval: batchRemoval,
            album: album,
            artist: artist,
            songs: songs,
            previousPlayback: previousPlayback,
            previousLyrics: previousLyrics
        )
    }

    private func fixtureDefaults() throws -> UserDefaults {
        let name = "MacUnifiedSongTableTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { defaults.removePersistentDomain(forName: name) }
        return defaults
    }

    private func mountInWindow<V: View>(_ view: V, width: CGFloat, height: CGFloat) -> NSWindow {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: width, height: height),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: view)
        host.frame = window.contentLayoutRect
        window.contentView = host
        window.orderFront(nil)
        return window
    }

    private func waitUntil(
        in view: NSView,
        timeout: Duration = .seconds(3),
        _ description: String,
        condition: () -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            view.layoutSubtreeIfNeeded()
            if condition() { return }
            await yieldMainRunLoop()
        }
        view.layoutSubtreeIfNeeded()
        XCTAssertTrue(condition(), "Timed out waiting for: \(description)")
    }

    private func yieldMainRunLoop() async {
        await Task.yield()
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    private func mountedColumns(in tableView: NSTableView) -> [MacSongsColumn] {
        tableView.tableColumns.compactMap { MacSongsColumn(rawValue: $0.identifier.rawValue) }
    }

    private func displayedSongID(at row: Int, in tableView: NSTableView, songs: [Song]) -> String? {
        let titleColIdx = tableView.column(withIdentifier: .init(MacSongsColumn.title.rawValue))
        guard titleColIdx >= 0,
              let cell = tableView.view(atColumn: titleColIdx, row: row, makeIfNecessary: true) as? MacSongTitleCellView,
              let title = cell.subviews.compactMap({ $0 as? NSTextField }).first?.stringValue else {
            return nil
        }
        return songs.first(where: { $0.title == title })?.id
    }

    private func displayedTitles(in tableView: NSTableView) -> [String] {
        let titleColIdx = tableView.column(withIdentifier: .init(MacSongsColumn.title.rawValue))
        guard titleColIdx >= 0 else { return [] }
        return (0..<tableView.numberOfRows).compactMap { row in
            guard let cell = tableView.view(atColumn: titleColIdx, row: row, makeIfNecessary: true) as? MacSongTitleCellView else {
                return nil
            }
            return cell.subviews.compactMap { $0 as? NSTextField }.first?.stringValue
        }
    }

    private func findDescendant<T: NSView>(ofType type: T.Type, in root: NSView) -> T? {
        findAllDescendants(ofType: type, in: root).first
    }

    private func findAllDescendants<T: NSView>(ofType type: T.Type, in root: NSView) -> [T] {
        var found: [T] = []
        if let matched = root as? T { found.append(matched) }
        for subview in root.subviews {
            found.append(contentsOf: findAllDescendants(ofType: type, in: subview))
        }
        return found
    }

    private func pressAccessibilityElement(identifier: String, in root: NSObject) -> Bool {
        let pressSelector = #selector(NSAccessibilityProtocol.accessibilityPerformPress)
        var candidates: [NSObject] = []
        visitAccessibilityTree(in: root) { object in
            if axString(object, #selector(NSAccessibilityProtocol.accessibilityIdentifier)) == identifier {
                candidates.append(object)
            }
        }
        for candidate in candidates where candidate.responds(to: pressSelector) {
            typealias PressIMP = @convention(c) (NSObject, Selector) -> ObjCBool
            let imp = unsafeBitCast(candidate.method(for: pressSelector), to: PressIMP.self)
            if imp(candidate, pressSelector).boolValue { return true }
        }
        return false
    }

    private func visitAccessibilityTree(in root: NSObject, _ visit: (NSObject) -> Void) {
        var visited = Set<ObjectIdentifier>()
        func walk(_ object: NSObject) {
            guard visited.insert(ObjectIdentifier(object)).inserted else { return }
            visit(object)
            if let ax = object as? NSAccessibilityProtocol {
                if let children = ax.accessibilityChildren() as? [NSObject] {
                    for child in children { walk(child) }
                }
            } else if object.responds(to: #selector(NSAccessibilityProtocol.accessibilityChildren)),
                      let children = object.perform(#selector(NSAccessibilityProtocol.accessibilityChildren))?.takeUnretainedValue() as? [NSObject] {
                for child in children { walk(child) }
            }
            if let view = object as? NSView {
                for subview in view.subviews { walk(subview) }
            }
        }
        walk(root)
    }

    private func axString(_ object: NSObject, _ selector: Selector) -> String? {
        guard object.responds(to: selector) else { return nil }
        return object.perform(selector)?.takeUnretainedValue() as? String
    }

    private func accessibilityIdentifiers(in root: NSObject) -> Set<String> {
        var identifiers = Set<String>()
        visitAccessibilityTree(in: root) { object in
            if let id = axString(object, #selector(NSAccessibilityProtocol.accessibilityIdentifier)), !id.isEmpty {
                identifiers.insert(id)
            }
        }
        return identifiers
    }

    private func accessibilityTexts(in root: NSObject) -> [String] {
        var texts: [String] = []
        visitAccessibilityTree(in: root) { object in
            for selector in [
                #selector(NSAccessibilityProtocol.accessibilityLabel),
                #selector(NSAccessibilityProtocol.accessibilityTitle),
                #selector(NSAccessibilityProtocol.accessibilityValue),
            ] {
                if let text = axString(object, selector), !text.isEmpty {
                    texts.append(text)
                }
            }
        }
        return texts
    }

    private func accessibilityButtonTexts(in root: NSObject) -> [String] {
        var labels: [String] = []
        visitAccessibilityTree(in: root) { object in
            guard let role = axString(object, #selector(NSAccessibilityProtocol.accessibilityRole)),
                  NSAccessibility.Role(rawValue: role) == .button else { return }
            let parts = [
                axString(object, #selector(NSAccessibilityProtocol.accessibilityLabel)),
                axString(object, #selector(NSAccessibilityProtocol.accessibilityTitle)),
                axString(object, #selector(NSAccessibilityProtocol.accessibilityValue)),
            ]
                .compactMap { $0 }
                .filter { !$0.isEmpty }
            if !parts.isEmpty { labels.append(parts.joined(separator: " ")) }
        }
        return labels
    }
}
