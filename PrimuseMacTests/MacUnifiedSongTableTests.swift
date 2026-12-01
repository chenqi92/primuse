import AppKit
import PrimuseKit
import SwiftUI
import XCTest
@testable import Primuse

@MainActor
final class MacUnifiedSongTableTests: XCTestCase {
    func testRowDensityPersistsRecoversInvalidValuesResetsAndComputesContentWidth() throws {
        let defaults = try fixtureDefaults()
        XCTAssertEqual(MacSongsRowDensity.compact.rowHeight, 34)
        XCTAssertEqual(MacSongsRowDensity.standard.rowHeight, 40)
        XCTAssertEqual(MacSongsRowDensity.relaxed.rowHeight, 48)

        let library = MacSongTableLayout(scope: .library, defaults: defaults)
        let playlist = MacSongTableLayout(scope: .playlist, defaults: defaults)
        XCTAssertEqual(library.rowDensity, .standard)
        XCTAssertEqual(playlist.rowDensity, .standard)

        library.rowDensity = .relaxed
        playlist.rowDensity = .compact

        let restoredLibrary = MacSongTableLayout(scope: .library, defaults: defaults)
        let restoredPlaylist = MacSongTableLayout(scope: .playlist, defaults: defaults)
        XCTAssertEqual(restoredLibrary.rowDensity, .relaxed)
        XCTAssertEqual(restoredPlaylist.rowDensity, .compact)

        defaults.set("invalid-density", forKey: "library.macSongTable.rowDensity.v1")
        let recovered = MacSongTableLayout(scope: .library, defaults: defaults)
        XCTAssertEqual(recovered.rowDensity, .standard)

        let withArtwork = recovered.contentWidth(ordinalWidth: 32, showsArtwork: true)
        let withoutArtwork = recovered.contentWidth(ordinalWidth: 32, showsArtwork: false)
        XCTAssertEqual(withArtwork - withoutArtwork, MacSongTableLayout.artworkWidth + MacSongTableLayout.spacing, accuracy: 0.5)

        restoredLibrary.showsHeader = false
        restoredLibrary.toggle(.artist)
        restoredLibrary.reset()
        XCTAssertEqual(restoredLibrary.rowDensity, .standard)
        XCTAssertTrue(restoredLibrary.showsHeader)
        XCTAssertEqual(restoredLibrary.visibleColumns, MacSongsColumn.defaultVisible)
        XCTAssertTrue(restoredLibrary.visibleColumns.contains(.liked))
        XCTAssertTrue(restoredLibrary.visibleColumns.contains(.plays))
    }

    func testExistingLibraryLayoutMigratesLikedColumnOnceAndRespectsUserHide() throws {
        let defaults = try fixtureDefaults()
        defaults.set(["title", "artist", "duration", "plays"], forKey: "library.macSongTable.visibleColumns.v1")

        let firstLaunch = MacSongTableLayout(scope: .library, defaults: defaults)
        firstLaunch.migrateDefaultLibraryColumnsIfNeeded()
        XCTAssertTrue(firstLaunch.visibleColumns.contains(.liked))
        XCTAssertTrue(firstLaunch.visibleColumns.contains(.plays))

        firstLaunch.toggle(.liked)
        XCTAssertFalse(firstLaunch.visibleColumns.contains(.liked))

        let secondLaunch = MacSongTableLayout(scope: .library, defaults: defaults)
        secondLaunch.migrateDefaultLibraryColumnsIfNeeded()
        XCTAssertFalse(secondLaunch.visibleColumns.contains(.liked), "User choice to hide Like must persist")
    }

    func testFormatCellPillFitsFormatLabelWithoutTruncation() throws {
        let cell = MacSongFormatCellView(frame: NSRect(x: 0, y: 0, width: MacSongsColumn.format.defaultWidth, height: 40))
        for (format, sampleRate) in [("WAV", "22.1 kHz"), ("FLAC", "96 kHz"), ("ALAC", "44.1 kHz")] {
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

    func testArtistAllSongsViewUsesNativeTableSyncedWithSharedAllSongsViewOptions() async throws {
        let snapshot = captureSharedLibraryLayout()
        defer { restoreSharedLibraryLayout(snapshot) }

        let fixture = try await makeDetailFixture()
        defer { fixture.cleanup() }

        let layout = MacSongTableLayout.sharedLibrary
        layout.reset()

        let window = mountInWindow(
            fixture.wrap(ArtistAllSongsView(artist: fixture.artist)),
            width: 1280,
            height: 700
        )
        defer { window.contentView = nil; window.orderOut(nil); window.close() }
        let host = try XCTUnwrap(window.contentView)

        try await settle(host)

        let tableView = try XCTUnwrap(findDescendant(ofType: MacSongNativeTableNSView.self, in: host))
        XCTAssertEqual(tableView.numberOfRows, fixture.songs.count)
        XCTAssertNotNil(tableView.headerView)
        XCTAssertEqual(tableView.rowHeight, MacSongsRowDensity.standard.rowHeight, accuracy: 0.5)
        XCTAssertEqual(mountedColumns(in: tableView), layout.activeColumns)
        XCTAssertTrue(mountedColumns(in: tableView).contains(.liked))
        XCTAssertTrue(mountedColumns(in: tableView).contains(.plays))

        // Verify interactive Like button toggles favorite state without starting playback.
        let likedColIdx = tableView.column(withIdentifier: .init(MacSongsColumn.liked.rawValue))
        XCTAssertGreaterThanOrEqual(likedColIdx, 0)
        let firstSongID = try XCTUnwrap(displayedSongID(at: 0, in: tableView, songs: fixture.songs))
        XCTAssertFalse(fixture.library.isLiked(songID: firstSongID))
        let likedCell = try XCTUnwrap(
            tableView.view(atColumn: likedColIdx, row: 0, makeIfNecessary: true) as? MacSongLikedCellView
        )
        let likeButton = try XCTUnwrap(likedCell.subviews.compactMap { $0 as? NSButton }.first)
        likeButton.performClick(nil)
        try await settle(host)
        XCTAssertTrue(fixture.library.isLiked(songID: firstSongID))
        XCTAssertNil(fixture.player.currentSong, "Clicking Like must not start playback")
        likeButton.performClick(nil)
        try await settle(host)
        XCTAssertFalse(fixture.library.isLiked(songID: firstSongID))

        // Verify Server Play Count renders the song's count.
        let serverPlaysColIdx = tableView.column(withIdentifier: .init(MacSongsColumn.sourcePlays.rawValue))
        XCTAssertGreaterThanOrEqual(serverPlaysColIdx, 0)
        let serverPlaysCell = try XCTUnwrap(
            tableView.view(atColumn: serverPlaysColIdx, row: 0, makeIfNecessary: true) as? MacSongTextCellView
        )
        let serverPlaysText = serverPlaysCell.subviews.compactMap { $0 as? NSTextField }.first?.stringValue
        XCTAssertNotEqual(serverPlaysText, "—")

        // Mutate shared All Songs View Options: toggle columns, reorder, resize, change row height.
        layout.toggle(.artist)
        layout.toggle(.year)
        layout.move(.duration, relativeTo: .album, after: false)
        layout.resize(.title, to: 310)
        layout.saveWidths()
        layout.rowDensity = .relaxed

        try await settle(host)

        XCTAssertEqual(mountedColumns(in: tableView), layout.activeColumns)
        XCTAssertTrue(mountedColumns(in: tableView).contains(.year))
        XCTAssertFalse(mountedColumns(in: tableView).contains(.artist))
        XCTAssertEqual(tableView.rowHeight, MacSongsRowDensity.relaxed.rowHeight, accuracy: 0.5)
        let titleColumn = try XCTUnwrap(tableView.tableColumn(withIdentifier: .init(MacSongsColumn.title.rawValue)))
        XCTAssertEqual(titleColumn.width, 310, accuracy: 0.5)

        // Toggling Show column headers hides and restores NSTableHeaderView.
        layout.showsHeader = false
        try await settle(host)
        XCTAssertNil(tableView.headerView)

        layout.showsHeader = true
        try await settle(host)
        XCTAssertNotNil(tableView.headerView)

        // Clicking Title header sorts ascending, then descending.
        tableView.delegate?.tableView?(tableView, didClick: titleColumn)
        try await settle(host)
        XCTAssertEqual(displayedTitles(in: tableView), ["Alpha Mist", "Beta Wave", "Gamma Tide"])

        tableView.delegate?.tableView?(tableView, didClick: titleColumn)
        try await settle(host)
        XCTAssertEqual(displayedTitles(in: tableView), ["Gamma Tide", "Beta Wave", "Alpha Mist"])

        // Resizing a column inside Artist All Songs syncs back to shared All Songs layout.
        let albumColumn = try XCTUnwrap(tableView.tableColumn(withIdentifier: .init(MacSongsColumn.album.rawValue)))
        albumColumn.width = 265
        NotificationCenter.default.post(
            name: NSTableView.columnDidResizeNotification,
            object: tableView,
            userInfo: ["NSTableColumn": albumColumn]
        )
        XCTAssertEqual(layout.width(.album), 265, accuracy: 0.5)
    }

    func testAlbumDetailViewRespectsSharedAllSongsViewOptions() async throws {
        let snapshot = captureSharedLibraryLayout()
        defer { restoreSharedLibraryLayout(snapshot) }

        let fixture = try await makeDetailFixture()
        defer { fixture.cleanup() }

        let layout = MacSongTableLayout.sharedLibrary
        layout.reset()
        layout.toggle(.artist)
        layout.toggle(.year)
        layout.showsHeader = true
        layout.rowDensity = .relaxed

        let window = mountInWindow(
            fixture.wrap(AlbumDetailView(album: fixture.album)),
            width: 1280,
            height: 760
        )
        defer { window.contentView = nil; window.orderOut(nil); window.close() }
        let host = try XCTUnwrap(window.contentView)

        try await settle(host)

        let ids = accessibilityIdentifiers(in: host)
        XCTAssertTrue(ids.contains("albumDetail.viewOptions"), "Expected View Options button in \(ids)")
        XCTAssertTrue(ids.contains("songTable.header.title"), "Expected title column header in \(ids)")
        XCTAssertTrue(ids.contains("songTable.header.liked"), "Expected liked column header in \(ids)")
        XCTAssertTrue(ids.contains("songTable.header.plays"), "Expected plays column header in \(ids)")
        XCTAssertTrue(ids.contains("songTable.header.year"), "Expected year column header enabled by View Options in \(ids)")
        XCTAssertTrue(ids.contains("songTable.header.bitRate"), "Expected bitRate column header in \(ids)")
        XCTAssertFalse(ids.contains("songTable.header.artist"), "Hidden artist column must not appear in \(ids)")

        layout.showsHeader = false
        try await settle(host)

        let hiddenHeaderIDs = accessibilityIdentifiers(in: host)
        XCTAssertFalse(hiddenHeaderIDs.contains("songTable.header.title"), "Header must hide when showsHeader is false")
    }

    func testArtistDetailTopSongsRespectsSharedAllSongsViewOptions() async throws {
        let snapshot = captureSharedLibraryLayout()
        defer { restoreSharedLibraryLayout(snapshot) }

        let fixture = try await makeDetailFixture()
        defer { fixture.cleanup() }

        let layout = MacSongTableLayout.sharedLibrary
        layout.reset()
        layout.toggle(.album)
        layout.toggle(.year)
        layout.showsHeader = true
        layout.rowDensity = .compact

        let window = mountInWindow(
            fixture.wrap(ArtistDetailView(artist: fixture.artist)),
            width: 1280,
            height: 760
        )
        defer { window.contentView = nil; window.orderOut(nil); window.close() }
        let host = try XCTUnwrap(window.contentView)

        try await settle(host)

        let ids = accessibilityIdentifiers(in: host)
        XCTAssertTrue(ids.contains("artistDetail.viewOptions"), "Expected View Options button in \(ids)")
        XCTAssertTrue(ids.contains("songTable.header.title"), "Expected title column header in \(ids)")
        XCTAssertTrue(ids.contains("songTable.header.liked"), "Expected liked column header in \(ids)")
        XCTAssertTrue(ids.contains("songTable.header.plays"), "Expected plays column header in \(ids)")
        XCTAssertTrue(ids.contains("songTable.header.year"), "Expected year column header enabled by View Options in \(ids)")
        XCTAssertTrue(ids.contains("songTable.header.bitDepth"), "Expected bitDepth column header in \(ids)")
        XCTAssertFalse(ids.contains("songTable.header.album"), "Hidden album column must not appear in \(ids)")

        layout.showsHeader = false
        try await settle(host)

        let hiddenHeaderIDs = accessibilityIdentifiers(in: host)
        XCTAssertFalse(hiddenHeaderIDs.contains("songTable.header.title"), "Header must hide when showsHeader is false")
    }

    func testLinkAndLikedCellsHitTestOnlyInteractiveTargetBounds() throws {
        let linkCell = MacSongLinkTextCellView(frame: NSRect(x: 0, y: 0, width: 220, height: 40))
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

        let likedCell = MacSongLikedCellView(frame: NSRect(x: 0, y: 0, width: 64, height: 40))
        var toggleCount = 0
        likedCell.configure(songID: "s-1", isLiked: false, isInteractive: true) {
            toggleCount += 1
        }
        likedCell.layoutSubtreeIfNeeded()
        let likedButton = try XCTUnwrap(likedCell.subviews.compactMap { $0 as? NSButton }.first)
        XCTAssertTrue(likedCell.hitTest(NSPoint(x: 32, y: 20)) === likedButton)
        likedButton.performClick(nil)
        XCTAssertEqual(toggleCount, 1)

        likedCell.configure(songID: "s-1", isLiked: true, isInteractive: false) {
            toggleCount += 1
        }
        likedCell.layoutSubtreeIfNeeded()
        XCTAssertNil(likedCell.hitTest(NSPoint(x: 32, y: 20)), "Disabled Like cell during batch selection must pass clicks to row")
        likedButton.performClick(nil)
        XCTAssertEqual(toggleCount, 1)
    }

    func testArtistAllSongsClickableAlbumAndArtistCellsNavigateWithoutPlaying() async throws {
        let snapshot = captureSharedLibraryLayout()
        defer { restoreSharedLibraryLayout(snapshot) }

        let fixture = try await makeDetailFixture()
        defer { fixture.cleanup() }

        let layout = MacSongTableLayout.sharedLibrary
        layout.reset()

        var openedAlbums: [Album] = []
        let albumObserver = NotificationCenter.default.addObserver(
            forName: .primuseDetailOpenAlbum, object: nil, queue: nil
        ) { note in
            if let album = note.object as? Album {
                MainActor.assumeIsolated { openedAlbums.append(album) }
            }
        }
        defer { NotificationCenter.default.removeObserver(albumObserver) }

        var openedArtists: [Artist] = []
        let artistObserver = NotificationCenter.default.addObserver(
            forName: .primuseDetailOpenArtist, object: nil, queue: nil
        ) { note in
            if let artist = note.object as? Artist {
                MainActor.assumeIsolated { openedArtists.append(artist) }
            }
        }
        defer { NotificationCenter.default.removeObserver(artistObserver) }

        var inlineBackCount = 0
        let window = mountInWindow(
            fixture.wrap(ArtistAllSongsView(artist: fixture.artist, onMacInlineBack: { inlineBackCount += 1 })),
            width: 1280,
            height: 700
        )
        defer { window.contentView = nil; window.orderOut(nil); window.close() }
        let host = try XCTUnwrap(window.contentView)

        try await settle(host)

        let tableView = try XCTUnwrap(findDescendant(ofType: MacSongNativeTableNSView.self, in: host))

        let albumColIdx = tableView.column(withIdentifier: .init(MacSongsColumn.album.rawValue))
        XCTAssertGreaterThanOrEqual(albumColIdx, 0)
        let albumCell = try XCTUnwrap(
            tableView.view(atColumn: albumColIdx, row: 0, makeIfNecessary: true) as? MacSongLinkTextCellView
        )
        let albumButton = try XCTUnwrap(albumCell.subviews.compactMap { $0 as? NSButton }.first)
        albumButton.performClick(nil)
        XCTAssertEqual(openedAlbums.map(\.id), [fixture.album.id])
        XCTAssertNil(fixture.player.currentSong, "Clicking album link must not start playback")

        let artistColIdx = tableView.column(withIdentifier: .init(MacSongsColumn.artist.rawValue))
        XCTAssertGreaterThanOrEqual(artistColIdx, 0)
        let artistCell = try XCTUnwrap(
            tableView.view(atColumn: artistColIdx, row: 0, makeIfNecessary: true) as? MacSongLinkTextCellView
        )
        let artistButton = try XCTUnwrap(artistCell.subviews.compactMap { $0 as? NSButton }.first)
        artistButton.performClick(nil)
        XCTAssertEqual(inlineBackCount, 1, "Clicking the current artist inside ArtistAllSongsView pops back to ArtistDetailView")
        XCTAssertTrue(openedArtists.isEmpty)
        XCTAssertNil(fixture.player.currentSong, "Clicking artist link must not start playback")

        let song = try XCTUnwrap(fixture.library.song(id: "u-1"))
        XCTAssertEqual(MacSongTableNavigation.targetArtist(for: song, in: fixture.library)?.id, fixture.artist.id)
        XCTAssertEqual(MacSongTableNavigation.targetAlbum(for: song, in: fixture.library)?.id, fixture.album.id)
        XCTAssertTrue(MacSongTableNavigation.openArtist(for: song, in: fixture.library))
        XCTAssertEqual(openedArtists.map(\.id), [fixture.artist.id])
    }

    // MARK: - Helpers

    private struct SharedLayoutSnapshot {
        let visibleColumns: Set<MacSongsColumn>
        let columnOrder: [MacSongsColumn]
        let showsHeader: Bool
        let rowDensity: MacSongsRowDensity
        let widths: [MacSongsColumn: CGFloat]
    }

    private func captureSharedLibraryLayout() -> SharedLayoutSnapshot {
        let layout = MacSongTableLayout.sharedLibrary
        return SharedLayoutSnapshot(
            visibleColumns: layout.visibleColumns,
            columnOrder: layout.columnOrder,
            showsHeader: layout.showsHeader,
            rowDensity: layout.rowDensity,
            widths: Dictionary(uniqueKeysWithValues: MacSongsColumn.allCases.map { ($0, layout.width($0)) })
        )
    }

    private func restoreSharedLibraryLayout(_ snapshot: SharedLayoutSnapshot) {
        let layout = MacSongTableLayout.sharedLibrary
        layout.visibleColumns = snapshot.visibleColumns
        layout.columnOrder = snapshot.columnOrder
        layout.showsHeader = snapshot.showsHeader
        layout.rowDensity = snapshot.rowDensity
        for (column, width) in snapshot.widths {
            layout.resize(column, to: width)
        }
        layout.saveWidths()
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

    private func settle(_ view: NSView) async throws {
        view.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(160))
        view.layoutSubtreeIfNeeded()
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
        if let matched = root as? T { return matched }
        for subview in root.subviews {
            if let found = findDescendant(ofType: type, in: subview) { return found }
        }
        return nil
    }

    private func accessibilityIdentifiers(in root: NSObject) -> Set<String> {
        var visited = Set<ObjectIdentifier>()
        var identifiers = Set<String>()
        func collect(_ object: NSObject) {
            guard visited.insert(ObjectIdentifier(object)).inserted else { return }
            if let ax = object as? NSAccessibilityProtocol {
                if let id = ax.accessibilityIdentifier(), !id.isEmpty {
                    identifiers.insert(id)
                }
                if let children = ax.accessibilityChildren() as? [NSObject] {
                    for child in children { collect(child) }
                }
            } else {
                if object.responds(to: #selector(NSAccessibilityProtocol.accessibilityIdentifier)),
                   let id = object.perform(#selector(NSAccessibilityProtocol.accessibilityIdentifier))?.takeUnretainedValue() as? String,
                   !id.isEmpty {
                    identifiers.insert(id)
                }
                if object.responds(to: #selector(NSAccessibilityProtocol.accessibilityChildren)),
                   let children = object.perform(#selector(NSAccessibilityProtocol.accessibilityChildren))?.takeUnretainedValue() as? [NSObject] {
                    for child in children { collect(child) }
                }
            }
            if let view = object as? NSView {
                for subview in view.subviews { collect(subview) }
            }
        }
        collect(root)
        return identifiers
    }
}
