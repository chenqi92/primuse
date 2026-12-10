import AppKit
import PrimuseKit
import XCTest
@testable import Primuse

@MainActor
final class MacAlbumTableRowsCacheTests: XCTestCase {
    func testAlbumRowsRebuildOnlyWhenAlbumTracksCompletionOrDensityChange() {
        let songs: [Song] = (0..<120).map { idx in
            Song(
                id: "box-\(idx)", title: "Box Track \(idx + 1)",
                albumTitle: "Complete Archive Box", artistName: "Kieran Vale",
                trackNumber: idx % 30 + 1, discNumber: idx / 30 + 1, duration: 180,
                fileFormat: .flac, filePath: "/demo/box-\(idx).flac", sourceID: "demo-src"
            )
        }
        let discs: [(number: Int, title: String, songs: [Song])] = (1...4).map { disc in
            (disc, "Disc \(disc)", songs.filter { $0.discNumber == disc })
        }
        let cache = MacAlbumTableRowsCache()
        var builds = 0
        func rows(
            albumID: String = "album-1", songCount: Int = 120,
            completion: AppleMusicAlbumCompletion? = nil, rowHeight: CGFloat = MacSongsRowDensity.standard.rowHeight
        ) -> MacAlbumTableRows {
            cache.rows(albumID: albumID, songs: nil, songCount: songCount, completion: completion, rowHeight: rowHeight) {
                builds += 1
                return discs
            }
        }

        XCTAssertEqual(rows().rows.count, 124, "Four disc headers plus 120 tracks")
        for _ in 0..<16 { _ = rows() }
        XCTAssertEqual(builds, 1, "Body passes while scrolling must reuse the grouped rows")

        _ = rows(rowHeight: MacSongsRowDensity.relaxed.rowHeight)
        XCTAssertEqual(builds, 2, "Changing row density rebuilds the rows")
        _ = rows(albumID: "album-2", rowHeight: MacSongsRowDensity.relaxed.rowHeight)
        XCTAssertEqual(builds, 3, "Another album rebuilds the rows")
        _ = rows(albumID: "album-2", songCount: 119, rowHeight: MacSongsRowDensity.relaxed.rowHeight)
        XCTAssertEqual(builds, 4, "A changed track list rebuilds the rows")

        let completion = AppleMusicAlbumCompletion(songs: Array(songs.prefix(3)), catalogOnlySongIDs: ["box-2"])
        _ = rows(albumID: "album-2", songCount: 119, completion: completion, rowHeight: MacSongsRowDensity.relaxed.rowHeight)
        _ = rows(albumID: "album-2", songCount: 119, completion: completion, rowHeight: MacSongsRowDensity.relaxed.rowHeight)
        XCTAssertEqual(builds, 5, "Apple Music completion rebuilds once, then reuses the rows")
    }

    func testSongTitleCellRendersShortAndMediumTitlesWithoutEllipsisAndKeepsTrailingBadgesAdjacent() throws {
        _ = NSApplication.shared
        let samples = ["潮汐", "王菲", "月牙湾", "今生今世", "让我欢喜让我忧", "A.I.N.Y. 爱你"]
        for title in samples {
            for isCompact in [false, true] {
                for isEmphasized in [false, true] {
                    for (isExplicit, isLiked) in [(false, false), (false, true), (true, true)] {
                        let cell = MacSongTitleCellView(frame: NSRect(x: 0, y: 0, width: 240, height: 36))
                        cell.appearance = NSAppearance(named: .aqua)
                        cell.configure(
                            title: title,
                            isEmphasized: isEmphasized,
                            isExplicit: isExplicit,
                            isLiked: isLiked,
                            isCompact: isCompact
                        )
                        cell.layoutSubtreeIfNeeded()

                        let reference = makeReferenceTitleField(
                            title: title,
                            isCompact: isCompact,
                            isEmphasized: isEmphasized
                        )
                        let requiredWidth = ceil(try XCTUnwrap(reference.cell).cellSize(
                            forBounds: NSRect(x: 0, y: 0, width: 10_000, height: 10_000)
                        ).width)

                        if !isLiked && (!isExplicit || isCompact) {
                            XCTAssertEqual(cell.titleLabelFrame.width, 240, accuracy: 0.01)
                        } else {
                            XCTAssertGreaterThanOrEqual(cell.titleLabelFrame.width, requiredWidth, "\(title) must keep AppKit cell inset room")
                            if isExplicit && !isCompact {
                                XCTAssertEqual(cell.explicitIconFrame.minX, cell.titleLabelFrame.maxX + 5, accuracy: 0.5)
                            }
                            if isLiked {
                                let expectedHeartX = (isExplicit && !isCompact)
                                    ? cell.explicitIconFrame.maxX + 5
                                    : cell.titleLabelFrame.maxX + 5
                                XCTAssertEqual(cell.heartIconFrame.minX, expectedHeartX, accuracy: 0.5)
                            }
                        }

                        let cropWidth = Int(requiredWidth)
                        let cellPixels = try rasterizeRegion(of: cell, width: cropWidth, height: 36)
                        let refContainer = NSView(frame: NSRect(x: 0, y: 0, width: 240, height: 36))
                        refContainer.appearance = NSAppearance(named: .aqua)
                        reference.frame = NSRect(x: 0, y: (36 - 16) / 2, width: 240, height: 16)
                        refContainer.addSubview(reference)
                        refContainer.layoutSubtreeIfNeeded()
                        let refPixels = try rasterizeRegion(of: refContainer, width: cropWidth, height: 36)
                        XCTAssertEqual(cellPixels, refPixels, "\(title) truncated when wide enough (compact=\(isCompact), emphasized=\(isEmphasized), liked=\(isLiked))")
                    }
                }
            }
        }

        let narrow = MacSongTitleCellView(frame: NSRect(x: 0, y: 0, width: 72, height: 36))
        narrow.configure(title: "让我欢喜让我忧", isEmphasized: false, isExplicit: true, isLiked: true, isCompact: false)
        narrow.layoutSubtreeIfNeeded()
        XCTAssertLessThanOrEqual(narrow.heartIconFrame.maxX, 72.01)
        XCTAssertEqual(narrow.titleLabelFrame.width, 72 - (13 + 5 + 11 + 5), accuracy: 0.01)
    }

    func testSongTitleCellMarksDislikedSongWhereTheLikeMarkGoes() {
        _ = NSApplication.shared
        let cell = MacSongTitleCellView(frame: NSRect(x: 0, y: 0, width: 240, height: 36))
        cell.appearance = NSAppearance(named: .aqua)
        cell.configure(title: "潮汐", isEmphasized: false, isExplicit: false, isLiked: false, isCompact: false, isDisliked: true)
        cell.layoutSubtreeIfNeeded()
        XCTAssertLessThan(cell.titleLabelFrame.width, 240, "A disliked title leaves room for its mark")
        XCTAssertEqual(cell.heartIconFrame.minX, cell.titleLabelFrame.maxX + 5, accuracy: 0.5)

        cell.configure(title: "潮汐", isEmphasized: false, isExplicit: false, isLiked: false, isCompact: false, isDisliked: false)
        cell.layoutSubtreeIfNeeded()
        XCTAssertEqual(cell.titleLabelFrame.width, 240, accuracy: 0.01, "An ordinary title takes the whole cell again")
    }

    func testNativeTableHeaderAndBottomInsetGeometryOnResetVisibilityAndLocate() throws {
        _ = NSApplication.shared
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("NativeTableGeom-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let suiteName = "primuse.test.nativeGeom.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: tempDir)
        }

        let songs: [Song] = (0..<50).map { idx in
            let code = String(format: "%02d", idx)
            return Song(
                id: "song-\(code)", title: "Track \(code)", albumTitle: "Album",
                artistName: "Artist", fileFormat: .flac, filePath: "/\(code).flac", sourceID: "local"
            )
        }
        let library = MusicLibrary(storageDirectory: tempDir.appendingPathComponent("Lib"))
        let manager = SourceManager(sourcesProvider: { [] })
        let selection = SongSelectionModel()
        let layout = MacSongTableLayout(scope: .library, defaults: defaults)
        let chrome = MacSongScrollChromeModel()
        chrome.heroHeight = 200

        func makeConfig(resetKey: String, isCompact: Bool = false, locate: MacSongNativeLocateRequest? = nil) -> MacSongNativeTableConfig {
            MacSongNativeTableConfig(
                rowCount: songs.count, rowRevision: 1, loadedGeneration: 1, visualRevision: 1,
                isCompact: isCompact, rowHeight: isCompact ? 24 : 40, showsRowNumbers: true, ordinalWidth: 36,
                showsHeader: true, columns: layout.activeColumns, columnWidths: [:],
                sortOrder: .title, currentSongID: nil, locatedSongID: nil,
                selectionIsActive: false, selectionRevision: 0, locale: Locale(identifier: "en"),
                playCountsBySongID: [:], isSongDownloaded: { _ in false }, sourceLookup: [:],
                resetKey: resetKey, locateRequest: locate, chromeModel: chrome,
                tableLayout: layout, library: library, sourceManager: manager, selection: selection,
                songAt: { songs.indices.contains($0) ? songs[$0] : nil },
                cachedSongAt: { songs.indices.contains($0) ? songs[$0] : nil },
                orderedSongIDs: { songs.map(\.id) },
                resolveAllSongIDs: { $0(songs.map(\.id)) },
                resolveRangeSongIDs: { range, done in done(songs[range].map(\.id)) },
                onPrefetchRange: { _ in }, onPlay: { _ in }, onSort: { _ in },
                buildContextMenu: { _ in NSMenu() }, onScrollInteractionChanged: { _ in },
                onLocateRevealed: { _, _ in }
            )
        }

        let scrollView = MacSongNativeScrollView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        scrollView.hasVerticalScroller = true
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.contentInsets = NSEdgeInsets(top: 0, left: 0, bottom: 112, right: 0)
        scrollView.chromeModel = chrome
        let tableView = MacSongNativeTableNSView(frame: NSRect(x: 0, y: 0, width: 800, height: 2_000))
        tableView.style = .plain
        tableView.rowHeight = 40
        tableView.intercellSpacing = NSSize(width: MacSongTableLayout.spacing, height: 0)
        scrollView.documentView = tableView
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = scrollView
        defer { window.contentView = nil; window.close() }

        let coordinator = MacSongNativeTableView.Coordinator(config: makeConfig(resetKey: "k1"))
        coordinator.attach(scrollView: scrollView, tableView: tableView)
        coordinator.apply(config: makeConfig(resetKey: "k1"), reduceMotion: true)
        window.contentView?.layoutSubtreeIfNeeded()

        XCTAssertEqual(scrollView.topRestingOriginY, -30, accuracy: 0.5)
        XCTAssertTrue(coordinator.isSongVisible("song-00"))
        // Row 12 (y = 480..<520) sits behind the 112pt bottom playback bar when resting at y = -30 (visibleBottom = 458).
        XCTAssertFalse(coordinator.isSongVisible("song-12"), "Rows occluded by the bottom playback bar must not report visible")

        // Scroll deep and collapse hero, then change resetKey (e.g. source filter chip): must return to -30, not 0.
        scrollView.contentView.setBoundsOrigin(NSPoint(x: 0, y: 400))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        chrome.clampedVerticalOffset = 200
        coordinator.apply(config: makeConfig(resetKey: "k2"), reduceMotion: true)
        XCTAssertEqual(scrollView.contentView.bounds.origin.y, -30, accuracy: 0.5, "Reset must leave row 0 below the 30pt header")
        XCTAssertEqual(chrome.clampedVerticalOffset, 0, accuracy: 0.5)
        XCTAssertTrue(coordinator.isSongVisible("song-00"))

        // Locate row 12: must bring it into the unobscured area between the 30pt header and 112pt bottom bar.
        let locateRow12 = MacSongNativeLocateRequest(requestID: UUID(), songID: "song-12", rowIndex: 12)
        coordinator.apply(config: makeConfig(resetKey: "k2", locate: locateRow12), reduceMotion: true)
        XCTAssertTrue(coordinator.isSongVisible("song-12"))

        // Locate row 0: must clamp to -30 rather than 0 so the header never covers row 0.
        let locateRow0 = MacSongNativeLocateRequest(requestID: UUID(), songID: "song-00", rowIndex: 0)
        coordinator.apply(config: makeConfig(resetKey: "k2", locate: locateRow0), reduceMotion: true)
        XCTAssertEqual(scrollView.contentView.bounds.origin.y, -30, accuracy: 0.5)
        XCTAssertTrue(coordinator.isSongVisible("song-00"))

        // Compact mode: columns + N * intercellSpacing must fit inside the viewport at both wide and narrow widths.
        for width: CGFloat in [820, 600] {
            window.setContentSize(NSSize(width: width, height: 600))
            scrollView.frame = NSRect(x: 0, y: 0, width: width, height: 600)
            coordinator.apply(config: makeConfig(resetKey: "k2", isCompact: true), reduceMotion: true)
            window.contentView?.layoutSubtreeIfNeeded()
            let lastColMaxX = tableView.rect(ofColumn: tableView.numberOfColumns - 1).maxX
            XCTAssertLessThanOrEqual(lastColMaxX, scrollView.contentSize.width + 0.5, "Compact columns overflowed at width=\(width)")
        }
    }

    func testControlClickDoesNotTriggerPlayAndArtworkCellRefreshesUpdatedCoverReference() throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 200),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let tableView = MacSongNativeTableNSView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
        let col = NSTableColumn(identifier: .init("c")); col.width = 300
        tableView.addTableColumn(col)
        tableView.rowHeight = 40
        final class OneRowSource: NSObject, NSTableViewDataSource {
            func numberOfRows(in tableView: NSTableView) -> Int { 2 }
        }
        let source = OneRowSource()
        tableView.dataSource = source
        window.contentView = tableView
        defer { window.contentView = nil; window.close() }
        tableView.reloadData()
        window.contentView?.layoutSubtreeIfNeeded()

        var clickedRows: [Int] = []
        var menuRequestedRows: [Int] = []
        tableView.onClickRow = { row, _, _, _ in clickedRows.append(row) }
        tableView.onBuildMenuForRow = { row in
            menuRequestedRows.append(row)
            return nil
        }

        let row0PointInTable = NSPoint(x: 40, y: 20)
        let windowPoint = tableView.convert(row0PointInTable, to: nil)
        let controlClick = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown, location: windowPoint, modifierFlags: [.control],
            timestamp: 0, windowNumber: window.windowNumber, context: nil,
            eventNumber: 1, clickCount: 1, pressure: 1
        ))
        tableView.mouseDown(with: controlClick)
        XCTAssertTrue(clickedRows.isEmpty, "Control-click must open the context menu rather than playing the row")
        XCTAssertEqual(menuRequestedRows, [0])

        let plainClick = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown, location: windowPoint, modifierFlags: [],
            timestamp: 0, windowNumber: window.windowNumber, context: nil,
            eventNumber: 2, clickCount: 1, pressure: 1
        ))
        tableView.mouseDown(with: plainClick)
        XCTAssertEqual(clickedRows, [0])

        // Same song ID receiving a new coverArtFileName must replace the displayed artwork immediately.
        let imgA = NSImage(size: NSSize(width: 28, height: 28))
        let imgB = NSImage(size: NSSize(width: 28, height: 28))
        let songID = "cover-swap-\(UUID().uuidString)"
        let songA = Song(id: songID, title: "A", fileFormat: .flac, filePath: "/a.flac", sourceID: "s", coverArtFileName: "old.jpg")
        let songB = Song(id: songID, title: "A", fileFormat: .flac, filePath: "/a.flac", sourceID: "s", coverArtFileName: "new.jpg")
        CachedArtworkView.cacheMemorySongArtwork(imgA, coverRef: songA.coverArtFileName, songID: songID, size: 28, sourceID: "s", filePath: "/a.flac", fileFormat: .flac)
        CachedArtworkView.cacheMemorySongArtwork(imgB, coverRef: songB.coverArtFileName, songID: songID, size: 28, sourceID: "s", filePath: "/a.flac", fileFormat: .flac)

        let manager = SourceManager(sourcesProvider: { [] })
        let cell = MacSongArtworkCellView(frame: NSRect(x: 0, y: 0, width: 28, height: 28))
        cell.configure(song: songA, sourceManager: manager)
        XCTAssertTrue(cell.displayedArtworkImage === imgA)
        cell.configure(song: songB, sourceManager: manager)
        XCTAssertTrue(cell.displayedArtworkImage === imgB, "Updated coverArtFileName for the same song ID must not be short-circuited")
    }

    func testCatalogSongListPrefetchAdvancesMaterializedRevisionWithoutAdvancingLoadedRevision() async throws {
        final class Owner: LibraryCatalogOwner {
            func catalogWorkAllowed() -> Bool { true }
            func catalogIncrementalApplyAllowed() -> Bool { true }
            func catalogReadabilityDidChange(_ readable: Bool) {}
        }

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("CatalogPrefetchRev-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let songs: [Song] = (0..<420).map { idx in
            let code = String(format: "%03d", idx)
            return Song(id: "cat-\(code)", title: "Song \(code)", fileFormat: .flac, filePath: "/\(code).flac", sourceID: "src")
        }
        let catalog = try LibraryCatalog(path: dir.appendingPathComponent("library-catalog.sqlite").path)
        _ = try catalog.apply(upserts: songs)
        try catalog.markAuthoritative(minimumSongsContentRevision: try catalog.songsContentRevision())
        let host = LibraryCatalogHost(directory: dir, startDelay: .zero, log: { _ in })
        let owner = Owner()
        host.link.owner = owner
        await host.mirror.waitUntilIdle()
        for _ in 0..<5 { await Task.yield() }
        let list = SongListCatalogList()
        defer {
            list.reset()
            Task { await host.mirror.stop() }
            try? FileManager.default.removeItem(at: dir)
        }

        let key = SongListCatalogList.Key(order: .title, scope: .visibleMusic, baseScope: .visibleMusic)
        let prepared = await list.prepare(key: key, host: host)
        XCTAssertTrue(prepared)
        for _ in 0..<80 where list.cachedSong(at: 0) == nil {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertNotNil(list.cachedSong(at: 0))
        XCTAssertNil(list.cachedSong(at: 380))

        let loadedBefore = list.loadedRevision
        let materializedBefore = list.materializedRevision
        list.prefetch(visibleRange: 300..<320)
        for _ in 0..<80 where list.cachedSong(at: 380) == nil {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertNotNil(list.cachedSong(at: 380))
        XCTAssertGreaterThan(list.materializedRevision, materializedBefore, "Downloaded column probe must observe newly materialized pages")
        XCTAssertEqual(list.loadedRevision, loadedBefore, "Proactive prefetch must not bump loadedRevision when no placeholder was hit")
    }

    func testNativeHeaderHoverRevealDividersAndColumnTextAlignment() throws {
        _ = NSApplication.shared
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("NativeHeaderStyle-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let suiteName = "primuse.test.nativeHeaderStyle.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: tempDir)
        }

        let song = Song(
            id: "s1", title: "心如刀割", albumTitle: "Album", artistName: "文静宁",
            duration: 355, fileFormat: .wav, filePath: "/s1.wav", sourceID: "local"
        )
        let library = MusicLibrary(storageDirectory: tempDir.appendingPathComponent("Lib"))
        let manager = SourceManager(sourcesProvider: { [] })
        let selection = SongSelectionModel()
        let layout = MacSongTableLayout(scope: .library, defaults: defaults)
        layout.visibleColumns = [.title, .artist, .liked, .duration]
        let chrome = MacSongScrollChromeModel()

        let config = MacSongNativeTableConfig(
            rowCount: 1, rowRevision: 1, loadedGeneration: 1, visualRevision: 1,
            isCompact: false, rowHeight: 40, showsRowNumbers: true, ordinalWidth: 28,
            showsHeader: true, columns: layout.activeColumns, columnWidths: layout.columnWidths,
            sortOrder: .formatDescending, currentSongID: nil, locatedSongID: nil,
            selectionIsActive: false, selectionRevision: 0, locale: Locale(identifier: "zh-Hans"),
            playCountsBySongID: [:], isSongDownloaded: { _ in false }, sourceLookup: [:],
            resetKey: "header-style", locateRequest: nil, chromeModel: chrome,
            tableLayout: layout, library: library, sourceManager: manager, selection: selection,
            songAt: { $0 == 0 ? song : nil }, cachedSongAt: { $0 == 0 ? song : nil },
            orderedSongIDs: { [song.id] }, resolveAllSongIDs: { $0([song.id]) },
            resolveRangeSongIDs: { _, done in done([song.id]) },
            onPrefetchRange: { _ in }, onPlay: { _ in }, onSort: { _ in },
            buildContextMenu: { _ in NSMenu() }, onScrollInteractionChanged: { _ in },
            onLocateRevealed: { _, _ in }
        )

        let scrollView = MacSongNativeScrollView(frame: NSRect(x: 0, y: 0, width: 960, height: 320))
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        let tableView = MacSongNativeTableNSView(frame: NSRect(x: 0, y: 0, width: 960, height: 320))
        tableView.style = .plain
        tableView.backgroundColor = .clear
        tableView.rowHeight = 40
        tableView.intercellSpacing = NSSize(width: MacSongTableLayout.spacing, height: 0)
        scrollView.documentView = tableView

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 960, height: 320),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.appearance = NSAppearance(named: .darkAqua)
        window.isReleasedWhenClosed = false
        window.contentView = scrollView
        defer { window.contentView = nil; window.close() }

        let coordinator = MacSongNativeTableView.Coordinator(config: config)
        coordinator.attach(scrollView: scrollView, tableView: tableView)
        coordinator.apply(config: config, reduceMotion: true)
        window.contentView?.layoutSubtreeIfNeeded()

        let headerView = try XCTUnwrap(tableView.headerView as? MacSongNativeHeaderView)
        let ordIdx = tableView.column(withIdentifier: .init("pm.col.ordinal"))
        let titleIdx = tableView.column(withIdentifier: .init(MacSongsColumn.title.rawValue))
        let artistIdx = tableView.column(withIdentifier: .init(MacSongsColumn.artist.rawValue))
        let likedIdx = tableView.column(withIdentifier: .init(MacSongsColumn.liked.rawValue))
        let durationIdx = tableView.column(withIdentifier: .init(MacSongsColumn.duration.rawValue))
        XCTAssertTrue([ordIdx, titleIdx, artistIdx, likedIdx, durationIdx].allSatisfy { $0 >= 0 })

        // 1. Column header text boxes align with body cell glyph edges across ordinal, left, center, and right columns.
        let ordHeaderCell = try XCTUnwrap(tableView.tableColumns[ordIdx].headerCell as? MacSongNativeHeaderCell)
        let ordHeaderBox = ordHeaderCell.contentTextRect(for: headerView.headerRect(ofColumn: ordIdx))
        let ordBodyFrame = tableView.frameOfCell(atColumn: ordIdx, row: 0)
        XCTAssertEqual(ordHeaderBox.minX, ordBodyFrame.minX + 10 + 2, accuracy: 0.5)

        let artistHeaderCell = try XCTUnwrap(tableView.tableColumns[artistIdx].headerCell as? MacSongNativeHeaderCell)
        let artistHeaderBox = artistHeaderCell.contentTextRect(for: headerView.headerRect(ofColumn: artistIdx))
        let artistBodyFrame = tableView.frameOfCell(atColumn: artistIdx, row: 0)
        XCTAssertEqual(artistHeaderBox.minX, artistBodyFrame.minX + 2, accuracy: 0.5)

        let likedHeaderCell = try XCTUnwrap(tableView.tableColumns[likedIdx].headerCell as? MacSongNativeHeaderCell)
        let likedHeaderBox = likedHeaderCell.contentTextRect(for: headerView.headerRect(ofColumn: likedIdx))
        let likedBodyFrame = tableView.frameOfCell(atColumn: likedIdx, row: 0)
        XCTAssertEqual(likedHeaderBox.midX, likedBodyFrame.midX, accuracy: 0.5)

        let durationHeaderCell = try XCTUnwrap(tableView.tableColumns[durationIdx].headerCell as? MacSongNativeHeaderCell)
        let durationHeaderBox = durationHeaderCell.contentTextRect(for: headerView.headerRect(ofColumn: durationIdx))
        let durationBodyFrame = tableView.frameOfCell(atColumn: durationIdx, row: 0)
        XCTAssertEqual(durationHeaderBox.maxX, durationBodyFrame.maxX - 2, accuracy: 0.5)

        // 2. Idle state hides all vertical dividers; hovering header reveals subtle inter-column handles without trailing tail.
        XCTAssertEqual(headerView.dividerState(forColumn: titleIdx), .hidden)
        XCTAssertEqual(headerView.dividerState(forColumn: durationIdx), .hidden)

        let titleEdgeX = headerView.headerRect(ofColumn: titleIdx).maxX
        let durationEdgeX = headerView.headerRect(ofColumn: durationIdx).maxX
        let sampleX = Int(round(titleEdgeX)) - 1

        func sampleLuma(in pixels: [UInt8], x: Int, yFromTop: Int, width: Int) -> Int {
            let offset = (yFromTop * width + x) * 4
            return Int(pixels[offset]) + Int(pixels[offset + 1]) + Int(pixels[offset + 2])
        }

        let w = Int(headerView.bounds.width)
        let h = Int(headerView.bounds.height)
        let idlePixels = try rasterizeRegion(of: headerView, width: w, height: h)
        let bgLuma = sampleLuma(in: idlePixels, x: 12, yFromTop: 15, width: w)
        let topEdgeLuma = sampleLuma(in: idlePixels, x: 120, yFromTop: 0, width: w)
        let idleDividerLuma = sampleLuma(in: idlePixels, x: sampleX, yFromTop: 15, width: w)
        XCTAssertEqual(topEdgeLuma, bgLuma, "Header top edge must not render a secondary horizontal border")
        XCTAssertEqual(idleDividerLuma, bgLuma, "Vertical column dividers must stay hidden while pointer is outside the header")

        // Bottom hairline respects PMSpace.xxxl horizontal inset.
        let outsideInsetBottomLuma = sampleLuma(in: idlePixels, x: 12, yFromTop: h - 1, width: w)
        let insideInsetBottomLuma = sampleLuma(in: idlePixels, x: 120, yFromTop: h - 1, width: w)
        XCTAssertEqual(outsideInsetBottomLuma, bgLuma)
        XCTAssertGreaterThan(insideInsetBottomLuma, bgLuma)

        headerView.updatePointerLocation(NSPoint(x: 80, y: 15), inside: true)
        XCTAssertEqual(headerView.dividerState(forColumn: titleIdx), .subtle)
        XCTAssertEqual(headerView.dividerState(forColumn: artistIdx), .subtle)
        XCTAssertEqual(headerView.dividerState(forColumn: durationIdx), .hidden, "Last visible column must not show a trailing divider until its resize handle is targeted")

        let hoverPixels = try rasterizeRegion(of: headerView, width: w, height: h)
        let subtleDividerLuma = sampleLuma(in: hoverPixels, x: sampleX, yFromTop: 15, width: w)
        XCTAssertGreaterThan(subtleDividerLuma, bgLuma)
        // Subtle divider (10% white) must stay substantially dimmer than PMColor.textFaint (~42% white, luma > 280).
        XCTAssertLessThan(subtleDividerLuma, 200, "Header divider must never outshine faint header label text")

        // 3. Targeting a column resize edge highlights that specific handle, including on the trailing column.
        headerView.updatePointerLocation(NSPoint(x: titleEdgeX, y: 15), inside: true)
        XCTAssertEqual(headerView.dividerState(forColumn: titleIdx), .hoveredHandle)
        let handlePixels = try rasterizeRegion(of: headerView, width: w, height: h)
        let activeHandleLuma = sampleLuma(in: handlePixels, x: sampleX, yFromTop: 15, width: w)
        XCTAssertGreaterThan(activeHandleLuma, subtleDividerLuma)

        headerView.updatePointerLocation(NSPoint(x: durationEdgeX - 2, y: 15), inside: true)
        XCTAssertEqual(headerView.dividerState(forColumn: durationIdx), .hoveredHandle)

        headerView.updatePointerLocation(NSPoint(x: 80, y: -10), inside: false)
        XCTAssertEqual(headerView.dividerState(forColumn: titleIdx), .hidden)
    }

    func testSidebarInstantPressAndBoundedWarmCatalogPool() async throws {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 200, height: 40),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        let pressView = MacSidebarInstantPressOverlay.PressNSView(frame: NSRect(x: 0, y: 0, width: 200, height: 40))
        var pressCount = 0
        pressView.onPress = { pressCount += 1 }
        window.contentView = pressView
        defer { window.contentView = nil; window.close() }

        let rightDown = try XCTUnwrap(NSEvent.mouseEvent(
            with: .rightMouseDown, location: NSPoint(x: 30, y: 20), modifierFlags: [],
            timestamp: 0, windowNumber: window.windowNumber, context: nil,
            eventNumber: 10, clickCount: 1, pressure: 1
        ))
        NSApp.postEvent(rightDown, atStart: true)
        _ = NSApp.nextEvent(matching: .any, until: .distantPast, inMode: .default, dequeue: true)
        XCTAssertNil(pressView.hitTest(NSPoint(x: 30, y: 20)))
        XCTAssertEqual(pressCount, 0, "Right-click must never trigger sidebar route selection")

        let ctrlLeftDown = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown, location: NSPoint(x: 30, y: 20), modifierFlags: [.control],
            timestamp: 0, windowNumber: window.windowNumber, context: nil,
            eventNumber: 11, clickCount: 1, pressure: 1
        ))
        NSApp.postEvent(ctrlLeftDown, atStart: true)
        _ = NSApp.nextEvent(matching: .any, until: .distantPast, inMode: .default, dequeue: true)
        XCTAssertNil(pressView.hitTest(NSPoint(x: 30, y: 20)))
        XCTAssertEqual(pressCount, 0, "Control-click must leave context menus undisturbed")

        let plainLeftDown = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown, location: NSPoint(x: 30, y: 20), modifierFlags: [],
            timestamp: 0, windowNumber: window.windowNumber, context: nil,
            eventNumber: 12, clickCount: 1, pressure: 1
        ))
        NSApp.postEvent(plainLeftDown, atStart: true)
        _ = NSApp.nextEvent(matching: .any, until: .distantPast, inMode: .default, dequeue: true)
        XCTAssertNil(pressView.hitTest(NSPoint(x: 30, y: 20)))
        XCTAssertNil(pressView.hitTest(NSPoint(x: 30, y: 20)), "Repeated hitTest for the same eventNumber must deduplicate")
        XCTAssertEqual(pressCount, 1, "Plain leftMouseDown must immediately fire route selection once")

        // Bounded first-page catalog warm pool verification: trims deep pages on route exit and restores synchronously.
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("WarmPool-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let library = MusicLibrary(storageDirectory: tempDir.appendingPathComponent("Lib"))
        let songs: [Song] = (0..<120).map { idx in
            let code = String(format: "%03d", idx)
            return Song(
                id: "warm-\(code)", title: "Song \(code)", albumTitle: "Album \(idx / 10)",
                artistName: "Artist \(idx / 5)", fileFormat: .flac, filePath: "/\(code).flac", sourceID: "local"
            )
        }
        await library.whenReady()
        library.addSongs(songs, affectedSourceIDs: ["local"])
        await library.waitForCatalogMirror()
        for _ in 0..<50 where library.catalogHost?.revisions.isReadable != true {
            try await Task.sleep(for: .milliseconds(20))
        }
        let host = try XCTUnwrap(library.catalogHost)
        let key = SongListCatalogList.Key(order: .title, scope: .visibleMusic, baseScope: .visibleMusic)

        let firstVisit = SongListCatalogList()
        let prepared = await firstVisit.prepare(key: key, host: host)
        XCTAssertTrue(prepared)
        firstVisit.prefetch(visibleRange: 0..<120)
        for _ in 0..<60 where firstVisit.materializedSongs().count < 120 {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(firstVisit.materializedSongs().count, 120)

        host.warmPool.parkAll()
        XCTAssertLessThanOrEqual(firstVisit.materializedSongs().count, LibraryCatalogWarmPool.songFirstPageLimit)
        XCTAssertNotNil(firstVisit.cachedSong(at: 0))

        let revisit = SongListCatalogList()
        XCTAssertTrue(revisit.adoptWarmOrIsCurrentOrPending(key, host: host), "Revisit must adopt warm slot synchronously on frame 0")
        XCTAssertTrue(revisit.hasCurrent)
        XCTAssertEqual(revisit.count, 120)
        XCTAssertEqual(revisit.baseCount, 120)
        XCTAssertNotNil(revisit.cachedSong(at: 0))
    }

    private func makeReferenceTitleField(title: String, isCompact: Bool, isEmphasized: Bool) -> NSTextField {
        let field = NSTextField(labelWithString: title)
        field.font = .systemFont(ofSize: isCompact ? 12 : 12.5, weight: isEmphasized ? .semibold : .medium)
        field.textColor = isEmphasized ? NSColor(PMColor.brand) : NSColor(PMColor.text)
        field.alignment = .left
        field.lineBreakMode = .byTruncatingTail
        field.maximumNumberOfLines = 1
        field.cell?.truncatesLastVisibleLine = true
        field.isBezeled = false
        field.drawsBackground = false
        field.isEditable = false
        field.isSelectable = false
        return field
    }

    private func rasterizeRegion(of view: NSView, width: Int, height: Int) throws -> [UInt8] {
        let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
        let cgImage = try XCTUnwrap(rep.cgImage)
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        try pixels.withUnsafeMutableBytes { buffer in
            let context = try XCTUnwrap(CGContext(
                data: buffer.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            context.setFillColor(NSColor.white.cgColor)
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: view.bounds.width, height: view.bounds.height))
        }
        return pixels
    }
}
