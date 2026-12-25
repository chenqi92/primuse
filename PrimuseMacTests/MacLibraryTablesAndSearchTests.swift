import AppKit
import Foundation
import PrimuseKit
import SwiftUI
import XCTest
@testable import Primuse

@MainActor
final class MacLibraryTablesAndSearchTests: XCTestCase {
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
            let sourceIDs = Set(songs.map(\.sourceID))
            library.addSongs(songs, affectedSourceIDs: sourceIDs)
        }
        await library.waitForCatalogMirror()
        return library
    }

    private func makeSong(
        id: String,
        title: String? = nil,
        albumTitle: String? = "Album",
        artistName: String? = "Artist",
        sourceID: String = "src-local",
        genre: String? = nil,
        year: Int? = nil,
        coverArtFileName: String? = nil
    ) -> Song {
        var song = Song(
            id: id,
            title: title ?? "Song \(id)",
            albumTitle: albumTitle,
            artistName: artistName,
            duration: 180,
            fileFormat: .flac,
            filePath: "/Music/\(id).flac",
            sourceID: sourceID,
            genre: genre,
            year: year
        )
        song.coverArtFileName = coverArtFileName
        return song
    }

    private func makeTableConfig(
        songs: [Song],
        rowRevision: Int = 1,
        library: MusicLibrary,
        selection: SongSelectionModel,
        orderedSongIDs: @escaping @MainActor () -> [String],
        resolveAllSongIDs: @escaping @MainActor (@escaping @MainActor ([String]) -> Void) -> Void = { _ in },
        resolveRangeSongIDs: @escaping @MainActor (ClosedRange<Int>, @escaping @MainActor ([String]) -> Void) -> Void = { _, _ in }
    ) -> MacSongNativeTableConfig {
        let defaultsSuite = "MacWave3TableTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: defaultsSuite) ?? .standard
        let layout = MacSongTableLayout(scope: .library, defaults: defaults)
        let manager = SourceManager(sourcesProvider: { [] })
        return MacSongNativeTableConfig(
            rowCount: songs.count,
            rowRevision: rowRevision,
            loadedGeneration: 1,
            visualRevision: 1,
            isCompact: false,
            rowHeight: 40,
            showsRowNumbers: true,
            ordinalWidth: 36,
            showsHeader: true,
            columns: layout.activeColumns,
            columnWidths: [:],
            sortOrder: .title,
            currentSongID: nil,
            locatedSongID: nil,
            selectionIsActive: selection.isActive,
            selectionRevision: selection.selectionRevision,
            locale: Locale(identifier: "en"),
            playCountsBySongID: [:],
            isSongDownloaded: { _ in false },
            sourceLookup: [:],
            resetKey: "wave3",
            locateRequest: nil,
            chromeModel: MacSongScrollChromeModel(),
            tableLayout: layout,
            library: library,
            sourceManager: manager,
            selection: selection,
            songAt: { songs.indices.contains($0) ? songs[$0] : nil },
            cachedSongAt: { songs.indices.contains($0) ? songs[$0] : nil },
            orderedSongIDs: orderedSongIDs,
            resolveAllSongIDs: resolveAllSongIDs,
            resolveRangeSongIDs: resolveRangeSongIDs,
            onPrefetchRange: { _ in },
            onPlay: { _ in },
            onSort: { _ in },
            buildContextMenu: { _ in NSMenu() },
            onScrollInteractionChanged: { _ in },
            onLocateRevealed: { _, _ in }
        )
    }

    // MARK: - LIB-P1-1: Native table up-arrow clamping, structureChanged reset, right-click focus

    func testNativeTableUpArrowClampsOutOfBoundsFocusedRow() {
        XCTAssertEqual(MacSongNativeTableNSView.nextRowForUpArrow(previous: 500, count: 3), 2)
        XCTAssertEqual(MacSongNativeTableNSView.nextRowForUpArrow(previous: 2, count: 3), 1)
        XCTAssertEqual(MacSongNativeTableNSView.nextRowForUpArrow(previous: 0, count: 3), 0)
        XCTAssertEqual(MacSongNativeTableNSView.nextRowForUpArrow(previous: nil, count: 3), 0)
        XCTAssertEqual(MacSongNativeTableNSView.nextRowForDownArrow(previous: 500, count: 3), 2)
        XCTAssertEqual(MacSongNativeTableNSView.nextRowForDownArrow(previous: nil, count: 3), 0)
    }

    func testNativeTableStructureChangeResetsFocusAndHoverAndRightClickSyncsFocus() async throws {
        let songs = (0..<5).map { makeSong(id: "s-\($0)") }
        let library = try await makeCatalogLibrary(prefix: "w3-table-focus", songs: songs)
        let selection = SongSelectionModel()
        let config = makeTableConfig(songs: songs, rowRevision: 1, library: library, selection: selection) {
            songs.map(\.id)
        }
        let coordinator = MacSongNativeTableView.Coordinator(config: config)
        let scrollView = MacSongNativeScrollView()
        let tableView = MacSongNativeTableNSView()
        scrollView.documentView = tableView
        coordinator.attach(scrollView: scrollView, tableView: tableView)
        coordinator.apply(config: config, reduceMotion: true)

        coordinator.selectRowForContextMenu(3, song: songs[3])
        XCTAssertEqual(tableView.focusedRow, 3, "Right-clicking a row must synchronize tableView.focusedRow")

        let narrowed = Array(songs.prefix(2))
        let nextConfig = makeTableConfig(songs: narrowed, rowRevision: 2, library: library, selection: selection) {
            narrowed.map(\.id)
        }
        coordinator.apply(config: nextConfig, reduceMotion: true)
        XCTAssertNil(tableView.focusedRow, "structureChanged reload must clear stale focusedRow")
        XCTAssertNil(tableView.hoveredRow, "structureChanged reload must clear stale hoveredRow")
    }

    // MARK: - LIB-P1-2: Shift range anchor pinning, reverse shrink & rapid catalog Shift+↓

    func testShiftRangeSelectionPinsAnchorShrinksOnReverseAndPreservesCommandBase() {
        let ordered = (0..<8).map { "s-\($0)" }
        let selection = SongSelectionModel()

        // Click 0, Cmd-click 2, then Shift-extend 2 -> 5 -> reverse to 3 -> cross anchor to 1.
        selection.selectQuietly("s-0")
        selection.toggle("s-2")
        selection.promoteToBatchIfNeeded()
        XCTAssertEqual(selection.anchorSongID, "s-2")

        selection.selectRange(to: "s-5", in: ordered)
        XCTAssertEqual(selection.anchorSongID, "s-2", "Shift range must not overwrite anchorID")
        XCTAssertEqual(selection.selectedIDs, ["s-0", "s-2", "s-3", "s-4", "s-5"])

        selection.selectRange(to: "s-3", in: ordered)
        XCTAssertEqual(selection.anchorSongID, "s-2")
        XCTAssertEqual(selection.selectedIDs, ["s-0", "s-2", "s-3"], "Reversing Shift direction must shrink selection while preserving Cmd base")

        selection.selectRange(to: "s-1", in: ordered)
        XCTAssertEqual(selection.anchorSongID, "s-2")
        XCTAssertEqual(selection.selectedIDs, ["s-0", "s-1", "s-2"], "Crossing anchor must flip range cleanly")
    }

    func testRapidCatalogShiftArrowsNeverSkipIntermediateRowsAndReverseShrinks() async throws {
        let songs = (0..<6).map { makeSong(id: "cat-\($0)") }
        let library = try await makeCatalogLibrary(prefix: "w3-shift-rapid", songs: songs)
        let selection = SongSelectionModel()
        var pendingRangeRequests: [(ClosedRange<Int>, @MainActor ([String]) -> Void)] = []
        let config = makeTableConfig(
            songs: songs,
            library: library,
            selection: selection,
            orderedSongIDs: { [] },
            resolveRangeSongIDs: { range, done in
                pendingRangeRequests.append((range, done))
            }
        )
        let coordinator = MacSongNativeTableView.Coordinator(config: config)

        // Start from row 2 quietly selected.
        coordinator.handleRowClick(row: 2, modifiers: [], clickCount: 1)
        XCTAssertEqual(coordinator.selectionAnchorRow, 2)
        XCTAssertEqual(selection.selectedIDs, ["cat-2"])

        // Rapid Shift+Down twice (2->3, then 3->4) BEFORE the first async range callback lands.
        coordinator.handleKeyNavigate(previousRow: 2, nextRow: 3, modifiers: .shift)
        XCTAssertEqual(coordinator.selectionAnchorRow, 2, "Anchor row must stay pinned at 2")
        coordinator.handleKeyNavigate(previousRow: 3, nextRow: 4, modifiers: .shift)
        XCTAssertEqual(coordinator.selectionAnchorRow, 2, "Anchor row must still stay pinned at 2")
        XCTAssertEqual(pendingRangeRequests.count, 2)
        XCTAssertEqual(pendingRangeRequests[0].0, 2...3)
        XCTAssertEqual(pendingRangeRequests[1].0, 2...4)

        // Stale first callback is ignored; second callback selects 2, 3, and 4 with zero skipped rows.
        pendingRangeRequests[0].1(["cat-2", "cat-3"])
        XCTAssertEqual(selection.selectedIDs, ["cat-2"], "Superseded generation callback must be ignored")
        pendingRangeRequests[1].1(["cat-2", "cat-3", "cat-4"])
        XCTAssertEqual(selection.selectedIDs, ["cat-2", "cat-3", "cat-4"])

        // Reverse Shift+Up (4->3) must shrink selection back to 2..3.
        coordinator.handleKeyNavigate(previousRow: 4, nextRow: 3, modifiers: .shift)
        XCTAssertEqual(pendingRangeRequests.last?.0, 2...3)
        pendingRangeRequests.last?.1(["cat-2", "cat-3"])
        XCTAssertEqual(selection.selectedIDs, ["cat-2", "cat-3"])
    }

    // MARK: - LIB-P1-3: Rating lookup, star formatting, and catalog/in-memory sorting

    func testSongRatingLookupFormattingAndCatalogSortScores() async throws {
        XCTAssertEqual(MacSongRatingLookup.starText(for: nil), "—")
        XCTAssertEqual(MacSongRatingLookup.starText(for: 0), "—")
        XCTAssertEqual(MacSongRatingLookup.starText(for: 1), "★")
        XCTAssertEqual(MacSongRatingLookup.starText(for: 4), "★★★★")
        XCTAssertEqual(MacSongRatingLookup.starText(for: 5), "★★★★★")
        XCTAssertEqual(MacSongRatingLookup.starText(for: 6), "—")

        let songs = [
            makeSong(id: "r-unrated"),
            makeSong(id: "r-2"),
            makeSong(id: "r-5"),
            makeSong(id: "r-3"),
        ]
        let library = try await makeCatalogLibrary(prefix: "w3-rating", songs: songs)
        library.updateLibraryReview(for: .song("r-2"), rating: 2, comment: "")
        library.updateLibraryReview(for: .song("r-5"), rating: 5, comment: "")
        library.updateLibraryReview(for: .song("r-3"), rating: 3, comment: "")

        let ratings = MacSongRatingLookup.ratingsByID(in: library)
        XCTAssertEqual(ratings, ["r-2": 2, "r-5": 5, "r-3": 3])
        XCTAssertEqual(MacSongRatingLookup.rating(for: songs[2], in: library, cached: ratings), 5)
        XCTAssertNil(MacSongRatingLookup.rating(for: songs[0], in: library, cached: ratings))

        let descMemory = MacSongRatingLookup.sortSongs(songs, ratings: ratings, order: .descending)
        XCTAssertEqual(descMemory.map(\.id), ["r-5", "r-3", "r-2", "r-unrated"])
        let ascMemory = MacSongRatingLookup.sortSongs(songs, ratings: ratings, order: .ascending)
        XCTAssertEqual(ascMemory.map(\.id), ["r-2", "r-3", "r-5", "r-unrated"])

        // Verify sparse rating score encoding on real SQLite LibraryCatalog (zero [Song] materialization).
        let reader = try XCTUnwrap(library.readableCatalogReader)
        let descKey = MacSongRatingLookup.catalogRatingSort(in: library, order: .descending)
        let ascKey = MacSongRatingLookup.catalogRatingSort(in: library, order: .ascending)
        let descCatalogIDs = try await reader.read { catalog -> [String] in
            let rowids = try catalog.songRowList(playCounts: descKey.sortScores, ascending: false, scope: .visibleMusic).rowids
            return try catalog.songIDs(atRowids: Array(rowids)).compactMap { $0 }
        }
        let ascCatalogIDs = try await reader.read { catalog -> [String] in
            let rowids = try catalog.songRowList(playCounts: ascKey.sortScores, ascending: true, scope: .visibleMusic).rowids
            return try catalog.songIDs(atRowids: Array(rowids)).compactMap { $0 }
        }
        XCTAssertEqual(descCatalogIDs, ["r-5", "r-3", "r-2", "r-unrated"])
        XCTAssertEqual(ascCatalogIDs, ["r-2", "r-3", "r-5", "r-unrated"])
    }

    // MARK: - LIB-P1-4: Playlist table rows cache invalidates on offline mode & revision

    func testPlaylistTableRowsCacheInvalidatesOnOfflineModeAndRevisionAndRatingSort() async throws {
        let library = try await makeCatalogLibrary(prefix: "w3-pl-cache", songs: [makeSong(id: "p-1")])
        let cache = MacPlaylistTableRowsCache()
        let contentVersion = library.playlistContentVersion
        var makeCount = 0

        func fetch(
            offlineOnly: Bool,
            offlineRevision: UInt64,
            ratingSort: MacSongRatingSortOrder? = nil,
            reviewRevision: Int = 0
        ) {
            let key = MacPlaylistTableRowsCache.Key(
                content: contentVersion,
                playlistID: "pl-1",
                order: nil,
                playCountsVersion: 0,
                findText: "",
                effectiveOfflineOnly: offlineOnly,
                offlineFilterRevision: offlineRevision,
                ratingSortOrder: ratingSort,
                reviewRevision: reviewRevision
            )
            _ = cache.rows(for: key) {
                makeCount += 1
                return MacPlaylistTableRows(rows: [], songCount: 0, offsets: SongListScrollRowOffsets(rowHeights: [Double]()))
            }
        }

        fetch(offlineOnly: false, offlineRevision: 0)
        fetch(offlineOnly: false, offlineRevision: 0)
        XCTAssertEqual(makeCount, 1, "Identical key must hit cache")

        fetch(offlineOnly: true, offlineRevision: 0)
        XCTAssertEqual(makeCount, 2, "Enabling global/local offline mode must invalidate cache")

        fetch(offlineOnly: true, offlineRevision: 1)
        XCTAssertEqual(makeCount, 3, "Bumping offlineFilterRevision after async offline ID load must invalidate cache")

        fetch(offlineOnly: true, offlineRevision: 1, ratingSort: .descending, reviewRevision: 1)
        XCTAssertEqual(makeCount, 4, "Switching to rating sort must invalidate cache")

        fetch(offlineOnly: true, offlineRevision: 1, ratingSort: .descending, reviewRevision: 2)
        XCTAssertEqual(makeCount, 5, "Updating reviewRevision while sorted by rating must invalidate cache")
    }

    // MARK: - LIB-P1-5: MacHome retry policy & ReleaseDate retry wiring

    func testMacHomeCatalogRetryPolicyAndReleaseDateRetryDelays() {
        let delays = MacHomeCatalogRetryPolicy.retryDelays
        XCTAssertEqual(delays, AlbumGridCatalogKey.retryDelays)
        XCTAssertFalse(delays.isEmpty)

        for attempt in 1...delays.count {
            XCTAssertEqual(MacHomeCatalogRetryPolicy.nextRetryDelay(failureCount: attempt), delays[attempt - 1])
            XCTAssertFalse(MacHomeCatalogRetryPolicy.hasGivenUp(failureCount: attempt))
        }
        XCTAssertNil(MacHomeCatalogRetryPolicy.nextRetryDelay(failureCount: delays.count + 1))
        XCTAssertTrue(MacHomeCatalogRetryPolicy.hasGivenUp(failureCount: delays.count + 1))

        let model = MacHomeView.Model()
        XCTAssertEqual(model.catalogFailureCount, 0)
        XCTAssertFalse(model.hasCatalogReadFailed)
        XCTAssertFalse(model.isPrepared)

        let releaseDateList = ReleaseDateCatalogList(retryDelays: AlbumGridCatalogKey.retryDelays)
        XCTAssertFalse(releaseDateList.hasGivenUp)
    }

    // MARK: - LIB-P1-7: ArtistListView catalog selection validation

    func testArtistCatalogSelectionReturnsNilOnEmptyAndRevalidatesOnKeyChange() {
        let radiohead = Artist(id: "art-radiohead", name: "Radiohead", albumCount: 2, songCount: 20)
        let beatles = Artist(id: "art-beatles", name: "The Beatles", albumCount: 3, songCount: 30)
        let allKey = ArtistCatalogKey(search: "")
        let searchBeatlesKey = ArtistCatalogKey(search: "Beatles")
        let searchEmptyKey = ArtistCatalogKey(search: "zzzzz")

        // Empty catalog result must return nil instead of stale cached artist.
        let emptyResult = ArtistListView.resolveCatalogSelection(
            count: 0,
            selectedID: radiohead.id,
            cachedArtist: radiohead,
            cachedKey: allKey,
            activeKey: searchEmptyKey,
            materialized: [],
            firstItem: { nil }
        )
        XCTAssertNil(emptyResult)

        // Key changed and previous selection is absent from new results -> fall back to first new result.
        let narrowedResult = ArtistListView.resolveCatalogSelection(
            count: 1,
            selectedID: radiohead.id,
            cachedArtist: radiohead,
            cachedKey: allKey,
            activeKey: searchBeatlesKey,
            materialized: [beatles],
            firstItem: { beatles }
        )
        XCTAssertEqual(narrowedResult?.id, beatles.id)

        // Key changed but previous selection IS present in new materialized results -> preserve it.
        let stillMatchingResult = ArtistListView.resolveCatalogSelection(
            count: 2,
            selectedID: radiohead.id,
            cachedArtist: nil,
            cachedKey: nil,
            activeKey: ArtistCatalogKey(search: "Radio"),
            materialized: [beatles, radiohead],
            firstItem: { beatles }
        )
        XCTAssertEqual(stillMatchingResult?.id, radiohead.id)

        // Same key and off-screen cached artist -> keep cached artist without scanning unloaded pages.
        let sameKeyOffscreenResult = ArtistListView.resolveCatalogSelection(
            count: 500,
            selectedID: radiohead.id,
            cachedArtist: radiohead,
            cachedKey: allKey,
            activeKey: allKey,
            materialized: [beatles],
            firstItem: { beatles }
        )
        XCTAssertEqual(sameKeyOffscreenResult?.id, radiohead.id)
    }

    // MARK: - LIB-P1-8: Large-library discipline (streaming offline probe, bounded selection, genre model, search)

    func testPlaylistCatalogStreamingOfflineProbeShortCircuitsAndHandlesRemoteOnly() async throws {
        let localSource = MusicSource(id: "src-local-w3", name: "Local", type: .local)
        let remoteSource = MusicSource(id: "src-remote-w3", name: "Remote", type: .navidrome)
        let mixedSongs = (0..<12).map { index in
            makeSong(
                id: "off-\(index)",
                sourceID: index == 1 ? localSource.id : remoteSource.id
            )
        }
        let remoteOnlySongs = (0..<8).map { index in
            makeSong(id: "rem-\(index)", sourceID: remoteSource.id)
        }
        let library = try await makeCatalogLibrary(prefix: "w3-pl-offline", songs: mixedSongs + remoteOnlySongs)
        let manager = SourceManager(sourcesProvider: { [localSource, remoteSource] })
        let localSourceIDs: Set<String> = [localSource.id]

        let hasLocal = await PlaylistListCatalog.hasOfflinePlayableSong(
            songIDs: mixedSongs.map(\.id),
            library: library,
            sourceManager: manager,
            localSourceIDs: localSourceIDs,
            batchSize: 4
        )
        XCTAssertTrue(hasLocal)

        let remoteOnly = await PlaylistListCatalog.hasOfflinePlayableSong(
            songIDs: remoteOnlySongs.map(\.id),
            library: library,
            sourceManager: manager,
            localSourceIDs: localSourceIDs,
            batchSize: 4
        )
        XCTAssertFalse(remoteOnly)
    }

    func testSongListCatalogBoundedSelectionMembershipAndSelectAllResolver() async throws {
        let songs = (0..<12).map { idx in
            makeSong(
                id: String(format: "sel-%02d", idx),
                title: String(format: "Title %02d", idx),
                coverArtFileName: idx == 5 ? "cover-5.jpg" : nil
            )
        }
        let library = try await makeCatalogLibrary(prefix: "w3-song-sel", songs: songs)
        let host = try XCTUnwrap(library.catalogHost)

        let catalogList = SongListCatalogList()
        let key = SongListCatalogList.Key(order: .title, scope: .visibleMusic, baseScope: .visibleMusic)
        let prepared = await catalogList.prepare(key: key, host: host)
        XCTAssertTrue(prepared)
        XCTAssertEqual(catalogList.coverSong?.id, "sel-05", "loadSummary must resolve first covered song via bounded LIMIT 1 probe")

        let bounded = await catalogList.boundedSelectionSongIDs(limit: 5)
        XCTAssertEqual(bounded?.count, 5)

        let kept = await catalogList.existingSongIDs(among: ["sel-00", "sel-05", "missing-id"])
        XCTAssertEqual(kept, ["sel-00", "sel-05"])

        // When Select All is triggered while selectionIDs is nil/pending, selectAllResolver must resolve asynchronously.
        let selection = SongSelectionModel()
        selection.activate(seed: "sel-00")
        let expectation = expectation(description: "selectAllResolver resolves catalog IDs")
        selection.selectAllResolver = { [catalogList] done in
            Task { @MainActor in
                let ids = await catalogList.boundedSelectionSongIDs(limit: 6) ?? []
                done(ids)
                expectation.fulfill()
            }
        }
        selection.selectAll(Array(selection.selectedIDs))
        await fulfillment(of: [expectation], timeout: 3)
        XCTAssertEqual(selection.count, 6)
        catalogList.reset()
    }

    func testGenreDetailCatalogModelLoadsAlbumsAndPagedSongsOffMain() async throws {
        let songs = [
            makeSong(id: "gd-1", title: "Old Track", albumTitle: "Older", artistName: "Band", genre: "Indie", year: 2019),
            makeSong(id: "gd-2", title: "New Track", albumTitle: "Newer", artistName: "Band", genre: "Indie", year: 2024, coverArtFileName: "indie.jpg"),
            makeSong(id: "gd-3", title: "Jazz Track", albumTitle: "Blue", artistName: "Miles", genre: "Jazz", year: 2022),
        ]
        let library = try await makeCatalogLibrary(prefix: "w3-genre-detail", songs: songs)
        let reader = try XCTUnwrap(library.readableCatalogReader)
        let genres = try await reader.read { try $0.genres() }
        let indie = try XCTUnwrap(genres.first { $0.name == "Indie" })

        let model = GenreDetailCatalogModel(genre: indie)
        await model.load(genre: indie, library: library, wantsCoverWall: false)
        defer { model.deactivate() }

        XCTAssertFalse(model.isLoading)
        XCTAssertEqual(model.albums.map(\.title), ["Newer", "Older"])
        XCTAssertEqual(model.displayedHeaderAlbumCount, 2)
        XCTAssertEqual(model.artworkTintSong?.id, "gd-2")

        let ids = await model.orderedSongIDs()
        XCTAssertEqual(Set(ids ?? []), ["gd-1", "gd-2"])
    }

    func testSearchCatalogSpokenBooksAndAsyncMatchingArtists() async throws {
        let musicSong = makeSong(id: "sr-m1", title: "Paranoid Android", albumTitle: "OK Computer", artistName: "Radiohead")
        let secondArtistSong = makeSong(id: "sr-m2", title: "Teardrop", albumTitle: "Mezzanine", artistName: "Massive Attack")
        let library = try await makeCatalogLibrary(prefix: "w3-search-artists", songs: [musicSong, secondArtistSong])

        let spokenSnapshot = await SearchCatalogSupport.catalogSpokenBooks(library)
        XCTAssertNotNil(spokenSnapshot)

        let radioheadIDs = library.artistIDs(for: musicSong)
        let massiveIDs = library.artistIDs(for: secondArtistSong)
        let semanticExtra = Artist(id: "semantic-only", name: "Portishead", albumCount: 1, songCount: 5)
        let resolved = await SearchCatalogSupport.resolveMatchingArtists(
            keywordArtists: [Artist(id: radioheadIDs[0], name: "Radiohead")],
            songArtistIDs: radioheadIDs + massiveIDs,
            semanticArtists: [semanticExtra],
            library: library
        )
        XCTAssertEqual(resolved.map(\.name), ["Radiohead", "Massive Attack", "Portishead"])
    }

    // MARK: - LIB-P1-12: macOS search total count includes all visible sections

    func testMacSearchTotalResultCountIncludesAllVisibleSections() {
        let nonSongOnly = MacSearchTotalCountInputs(
            songCount: 0,
            shelfAlbumCount: 0,
            semanticAlbumCount: 2,
            artistCount: 0,
            appleMusicCount: 0,
            serverSearchCount: 0,
            playlistCount: 3,
            folderCount: 1,
            radioCount: 4,
            spokenWordCount: 2,
            ambientCount: 1
        )
        XCTAssertEqual(nonSongOnly.total, 13, "All chip must include playlists, folders, radio, spoken word, ambient, and semantic albums")

        let combined = MacSearchTotalCountInputs(
            songCount: 5,
            shelfAlbumCount: 2,
            semanticAlbumCount: 1,
            artistCount: 3,
            appleMusicCount: 4,
            serverSearchCount: 6,
            playlistCount: 2,
            folderCount: 1,
            radioCount: 2,
            spokenWordCount: 1,
            ambientCount: 1
        )
        XCTAssertEqual(combined.total, 28)
    }
}
