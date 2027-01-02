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
        resetKey: String = "wave3",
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
            resetKey: resetKey,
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

    /// 扫描每写进一批列表就重查一次:键盘焦点跟着那首歌走,不回到最上面;它不在了就留在原处,换了筛选条件才从头来。
    func testTheFocusedRowFollowsItsSongWhenTheListIsReadAgain() async throws {
        let songs = (0..<5).map { makeSong(id: "s-\($0)") }
        let library = try await makeCatalogLibrary(prefix: "w3-table-focus", songs: songs)
        let selection = SongSelectionModel()
        func config(_ songs: [Song], revision: Int, resetKey: String = "wave3") -> MacSongNativeTableConfig {
            makeTableConfig(songs: songs, rowRevision: revision, resetKey: resetKey, library: library, selection: selection) {
                songs.map(\.id)
            }
        }
        let coordinator = MacSongNativeTableView.Coordinator(config: config(songs, revision: 1))
        let scrollView = MacSongNativeScrollView()
        let tableView = MacSongNativeTableNSView()
        scrollView.documentView = tableView
        coordinator.attach(scrollView: scrollView, tableView: tableView)
        coordinator.apply(config: config(songs, revision: 1), reduceMotion: true)

        coordinator.selectRowForContextMenu(3, song: songs[3])
        XCTAssertEqual(tableView.focusedRow, 3, "Right-clicking a row must synchronize tableView.focusedRow")

        // 前面多了两首:焦点还在那首歌上。
        coordinator.apply(config: config([makeSong(id: "n-0"), makeSong(id: "n-1")] + songs, revision: 2), reduceMotion: true)
        XCTAssertEqual(tableView.focusedRow, 5)
        XCTAssertEqual(tableView.focusedSongID, "s-3")
        XCTAssertNil(tableView.hoveredRow, "structureChanged reload must clear stale hoveredRow")

        // 那首歌没了:留在原来的位置,不超出末尾。
        coordinator.apply(config: config(Array(songs.prefix(2)), revision: 3), reduceMotion: true)
        XCTAssertEqual(tableView.focusedRow, 1)

        // 换了来源、筛选、查找词:列表回到最上面,焦点也从头来。
        coordinator.apply(config: config(songs, revision: 4, resetKey: "filtered"), reduceMotion: true)
        XCTAssertNil(tableView.focusedRow)

        // 歌曲页没有「从歌单移除」:删除键什么也不做,不会忽然进多选。
        tableView.focusedRow = 0
        XCTAssertFalse(coordinator.handleKeyDelete())
        XCTAssertFalse(selection.isActive)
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

    /// 目录里查过不在了的才从选中里去掉;⇧ 连选的底子里也一起去掉,往回收的时候不会又选上。
    func testOnlySongsThatAreGoneLeaveTheSelection() {
        let ordered = (0..<8).map { "s-\($0)" }
        let selection = SongSelectionModel()
        selection.activate(seed: "s-0")
        selection.toggle("s-2")
        selection.selectRange(to: "s-5", in: ordered)
        selection.prune(removing: ["s-0", "s-4", "never-selected"])
        XCTAssertEqual(selection.selectedIDs, ["s-2", "s-3", "s-5"])
        XCTAssertTrue(selection.isActive)

        selection.selectRange(to: "s-3", in: ordered)
        XCTAssertEqual(selection.selectedIDs, ["s-2", "s-3"], "A song that is gone must not come back with the next range")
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
        XCTAssertEqual(MacSongRatingLookup.rating(for: songs[2], in: library), 5)
        XCTAssertNil(MacSongRatingLookup.rating(for: songs[0], in: library))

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

    /// 表格里的星级是查表得来的:改了、清了马上看得到,绑在服务端条目上的和资料库自己算的一样。
    func testTheIndexedRatingAgreesWithTheLibrary() async throws {
        let songs = ["own", "shared-a", "shared-b", "moved", "comment"].map { makeSong(id: $0) }
        let library = try await makeCatalogLibrary(prefix: "w3-rating-index", songs: songs)
        func agree(_ step: String, line: UInt = #line) {
            for song in songs {
                XCTAssertEqual(
                    MacSongRatingLookup.rating(for: song, in: library),
                    library.libraryReview(for: .song(song.id), song: song)?.rating, "\(step): \(song.id)", line: line
                )
            }
        }
        library.updateLibraryReview(for: .song("own"), rating: 4, comment: "")
        library.updateLibraryReview(for: .song("comment"), rating: nil, comment: "Listen again")
        agree("local ratings")
        XCTAssertEqual(MacSongRatingLookup.rating(for: songs[0], in: library), 4)

        // 两首本机的歌是服务端的同一首;另一首的评分是在换账号之前打的。
        let shared = ServerSongRatingTarget(sourceID: "src-local", itemID: "item-1", accountFingerprint: "now")
        let current = ServerSongRatingTarget(sourceID: "src-local", itemID: "item-2", accountFingerprint: "now")
        let previous = ServerSongRatingTarget(sourceID: "src-local", itemID: "item-2", accountFingerprint: "before")
        library.serverRatingTargetProvider = {
            switch $0.id {
            case "shared-a", "shared-b": shared
            case "moved": current
            default: nil
            }
        }
        library.applyServerObservedRating(3, to: .song("shared-a"), target: shared)
        library.applyServerObservedRating(5, to: .song("moved"), target: previous)
        agree("bound ratings")
        XCTAssertEqual(MacSongRatingLookup.rating(for: songs[2], in: library), 3, "The other copy of the same server song")
        XCTAssertNil(MacSongRatingLookup.rating(for: songs[3], in: library), "A rating from another account is not this one's")

        library.updateLibraryReview(for: .song("shared-b"), rating: 1, comment: "")
        library.updateLibraryReview(for: .song("own"), rating: nil, comment: "")
        agree("changed ratings")
        XCTAssertNil(MacSongRatingLookup.rating(for: songs[0], in: library))
    }

    /// 不走目录的那份列表按评分排:没变就不重排(行版本不变,表格不整张重载),改了评分才换新的。
    func testRowsSortedByRatingAreArrangedAgainOnlyWhenSomethingChanged() async throws {
        let songs = (0..<4).map { makeSong(id: "o-\($0)") }
        let library = try await makeCatalogLibrary(prefix: "w3-rating-rows", songs: songs)
        library.updateLibraryReview(for: .song("o-1"), rating: 2, comment: "")
        library.updateLibraryReview(for: .song("o-3"), rating: 5, comment: "")
        let rows = songs.map { SongListRowIdentity(id: $0.id, offset: 0) }
        let order = MacSongRatingRowOrder()

        let first = order.arranged(rows, in: library, order: .descending)
        XCTAssertEqual(first.ids, ["o-3", "o-1", "o-2", "o-0"])
        XCTAssertEqual(first.rows.map(\.id), first.ids)
        XCTAssertLessThan(first.revision, 0)
        XCTAssertEqual(order.arranged(rows, in: library, order: .descending).revision, first.revision)

        library.updateLibraryReview(for: .song("o-0"), rating: 4, comment: "")
        let second = order.arranged(rows, in: library, order: .descending)
        XCTAssertEqual(second.ids, ["o-3", "o-0", "o-1", "o-2"])
        XCTAssertNotEqual(second.revision, first.revision)

        let ascending = order.arranged(Array(rows.dropLast()), in: library, order: .ascending)
        XCTAssertEqual(ascending.ids, ["o-1", "o-0", "o-2"])
        XCTAssertNotEqual(ascending.revision, second.revision)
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

    func testTheChosenArtistStaysUntilTheConditionsExcludeThem() {
        let chosen = Artist(id: "art-nora", name: "Nora Sample", albumCount: 2, songCount: 20)
        let first = Artist(id: "art-boats", name: "Paper Boats", albumCount: 3, songCount: 30)
        let everyone = ArtistCatalogKey(search: "")
        func shown(
            _ key: ArtistCatalogKey, count: Int = 500, chosen: Artist? = chosen, chosenUnder: ArtistCatalogKey? = everyone,
            liked: Set<String> = []
        ) -> String? {
            ArtistListView.resolveCatalogSelection(
                count: count, chosen: chosen, chosenKey: chosenUnder, shownKey: key,
                isLiked: { liked.contains($0.id) }, firstItem: { first }
            )?.id
        }

        XCTAssertEqual(shown(everyone, chosen: nil), first.id, "Nobody chosen yet: the first one")
        XCTAssertEqual(shown(everyone), chosen.id, "The row may be far off screen")
        XCTAssertNil(shown(ArtistCatalogKey(search: "zzzzz"), count: 0), "Nothing found: nobody, not the previous artist")

        XCTAssertEqual(shown(ArtistCatalogKey(search: "nora")), chosen.id)
        XCTAssertEqual(shown(ArtistCatalogKey(search: "boats")), first.id)
        XCTAssertEqual(shown(everyone), chosen.id, "Clearing the search returns to the chosen artist")

        // 喜欢的账本每变一次键就变一次,不算换了条件;就在「只看喜欢」里选的,后来取消了喜欢也不从眼前换走。
        let liked = ArtistCatalogKey(search: "", likedRevision: 4), likedLater = ArtistCatalogKey(search: "", likedRevision: 5)
        XCTAssertEqual(shown(liked), first.id)
        XCTAssertEqual(shown(liked, liked: [chosen.id]), chosen.id)
        XCTAssertEqual(shown(likedLater, chosenUnder: liked), chosen.id)
    }

    // MARK: - LIB-P1-8: Large-library discipline (streaming offline probe, complete selection, search)

    func testPlaylistCatalogStreamingOfflineProbeShortCircuitsAndHandlesRemoteOnly() async throws {
        let localSource = MusicSource(id: "src-local-w3", name: "Local", type: .local)
        let remoteSource = MusicSource(id: "src-remote-w3", name: "Remote", type: .navidrome)
        let mixedSongs = (0..<12).map { index in
            makeSong(
                id: "off-\(index)",
                // 排在后面的那一批里:不能只看前面几首就说「没有」。
                sourceID: index == 10 ? localSource.id : remoteSource.id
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

    /// 五千首是一次最多物化多少行,不是能选多少首:全选、⇧ 连选、批量操作的先后在更大的曲库里也一首不少。
    func testSelectingAllAndRangesAreCompleteAboveTheMaterialisationLimit() async throws {
        let count = LibraryScale.maxMaterializedRows + 200
        let songs = (0..<count).map { index in
            makeSong(
                id: String(format: "sel-%05d", index), title: String(format: "Title %05d", index),
                coverArtFileName: index == 5 ? "cover-5.jpg" : nil
            )
        }
        let expected = songs.map(\.id)
        let library = try await makeCatalogLibrary(prefix: "w3-song-sel", songs: songs)
        let host = try XCTUnwrap(library.catalogHost)

        let catalogList = SongListCatalogList()
        let key = SongListCatalogList.Key(order: .title, scope: .visibleMusic, baseScope: .visibleMusic)
        let prepared = await catalogList.prepare(key: key, host: host)
        XCTAssertTrue(prepared)
        XCTAssertEqual(catalogList.coverSong?.id, "sel-00005", "loadSummary must resolve first covered song via bounded LIMIT 1 probe")

        let everything = await catalogList.orderedSongIDs()
        XCTAssertEqual(everything, expected)
        let range = await catalogList.orderedSongIDs(in: 10...(count - 5))
        XCTAssertEqual(range, Array(expected[10...(count - 5)]))
        let kept = await catalogList.existingSongIDs(among: ["sel-00000", "sel-05100", "missing-id"])
        XCTAssertEqual(kept, ["sel-00000", "sel-05100"])

        // 多选进行中页面留着的那一份,和「全选」去目录里取的那一份,都要全。
        let loaded = expectation(description: "selection IDs loaded")
        catalogList.selectionIDsDidLoad = { loaded.fulfill() }
        catalogList.setWantsSelectionIDs(true)
        await fulfillment(of: [loaded], timeout: 10)
        catalogList.selectionIDsDidLoad = nil
        XCTAssertEqual(catalogList.selectionIDs, expected)

        let selection = SongSelectionModel()
        selection.activate(seed: "sel-00000")
        let resolved = expectation(description: "selectAllResolver resolves catalog IDs")
        selection.selectAllResolver = { [catalogList] done in
            Task { @MainActor in
                done(await catalogList.orderedSongIDs() ?? [])
                resolved.fulfill()
            }
        }
        selection.selectAll(Array(selection.selectedIDs))
        await fulfillment(of: [resolved], timeout: 10)
        XCTAssertEqual(selection.selectedIDs, Set(expected))

        // 选了五千多首以后有歌不在列表里了:只去掉那几首。
        selection.toggle("not-in-the-library")
        await catalogList.dropVanishedSongs(from: selection)
        XCTAssertEqual(selection.selectedIDs, Set(expected))
        catalogList.reset()
    }

    func testSearchCatalogSpokenBooksAndAsyncMatchingArtists() async throws {
        let musicSong = makeSong(id: "sr-m1", title: "Low Tide", albumTitle: "Quiet Harbour", artistName: "Nora Sample")
        let secondArtistSong = makeSong(id: "sr-m2", title: "Paper Lantern", albumTitle: "Night Ferry", artistName: "Paper Boats")
        let library = try await makeCatalogLibrary(prefix: "w3-search-artists", songs: [musicSong, secondArtistSong])

        let spokenSnapshot = await SearchCatalogSupport.catalogSpokenBooks(library)
        XCTAssertNotNil(spokenSnapshot)

        let firstIDs = library.artistIDs(for: musicSong)
        let secondIDs = library.artistIDs(for: secondArtistSong)
        let semanticExtra = Artist(id: "semantic-only", name: "Lantern Road", albumCount: 1, songCount: 5)
        let resolved = await SearchCatalogSupport.resolveMatchingArtists(
            keywordArtists: [Artist(id: firstIDs[0], name: "Nora Sample")],
            songArtistIDs: firstIDs + secondIDs,
            semanticArtists: [semanticExtra],
            library: library
        )
        XCTAssertEqual(resolved.map(\.name), ["Nora Sample", "Paper Boats", "Lantern Road"])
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

/// 「歌曲」页工具条里的查找框:打字会让页面从目录换成平铺、清空又换回目录,查找框自己始终是同一个,焦点和光标不丢。
@MainActor
final class MacSongsFilterFocusTests: XCTestCase {
    private static let sourceID = "filter-focus-shelf"
    private var restoresDefaults: [(key: String, value: Any?)] = []

    override func tearDown() async throws {
        for saved in restoresDefaults { UserDefaults.standard.set(saved.value, forKey: saved.key) }
        restoresDefaults.removeAll()
        try await super.tearDown()
    }

    func testTypingInAFolderKeepsTheSameFieldFocusedIntoTheFlatListAndBack() async throws {
        let untouched = try await openFolderPage()
        let depth = try await levelsToTheTop(of: untouched)
        untouched.close()
        XCTAssertGreaterThan(depth, 0, "the page has to start inside a folder")

        let page = try await openFolderPage()
        defer { page.close() }
        let (field, editor) = try focusFilter(in: page)

        for (typed, text, matches) in [("r", "r", 7), ("iver", "river", 7), (" 3", "river 3", 1)] {
            for character in typed { insert(String(character), into: editor) }
            try await waitUntil("\(matches) songs match \(text)", in: page) { page.flatRowCount == matches }
            try assertEditing(page, field, editor, text: text, caret: text.utf16.count)
        }
        // 光标在中间时接着打,也还在原来的位置上。
        editor.setSelectedRange(NSRange(location: 1, length: 0))
        insert("x", into: editor)
        try await waitUntil("nothing matches", in: page) { page.flatRowCount == nil }
        try assertEditing(page, field, editor, text: "rxiver 3", caret: 2)
        editor.deleteBackward(nil)
        try await waitUntil("the match is back", in: page) { page.flatRowCount == 1 }
        editor.setSelectedRange(NSRange(location: 7, length: 0))

        // 一个字一个字删到空:回到目录,焦点还在。
        for _ in 0..<7 { editor.deleteBackward(nil) }
        try await waitUntil("back in the folder", in: page) { page.showsFolder }
        try assertEditing(page, field, editor, text: "", caret: 0)

        // 不用再点一次就能接着打;Esc 清空也一样。
        insert("r", into: editor)
        try await waitUntil("flat again", in: page) { page.flatRowCount == 7 }
        try assertEditing(page, field, editor, text: "r", caret: 1)
        editor.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        try await waitUntil("Escape goes back to the folder", in: page) { page.showsFolder }
        try assertEditing(page, field, editor, text: "", caret: 0)

        let depthAfter = try await levelsToTheTop(of: page)
        XCTAssertEqual(depthAfter, depth, "the same folder is open as before the search")
    }

    func testTheClearButtonGoesBackToTheFolderAndKeepsTheFieldFocused() async throws {
        let page = try await openFolderPage()
        defer { page.close() }
        let (field, editor) = try focusFilter(in: page)
        insert("r", into: editor)
        try await waitUntil("flat", in: page) { page.flatRowCount == 7 }
        try clickClear(beside: field, in: page)
        try await waitUntil("clearing goes back to the folder", in: page) { page.showsFolder }
        try assertEditing(page, field, editor, text: "", caret: 0)
    }

    func testStartingInTheFlatListKeepsTheFieldToo() async throws {
        let page = try await openPage(mode: .flat)
        defer { page.close() }
        try await waitUntil("the whole library is listed", in: page) { page.flatRowCount == 127 }
        let (field, editor) = try focusFilter(in: page)
        insert("r", into: editor)
        try await waitUntil("filtered", in: page) { page.flatRowCount == 7 }
        try assertEditing(page, field, editor, text: "r", caret: 1)
        editor.deleteBackward(nil)
        try await waitUntil("everything again", in: page) { page.flatRowCount == 127 }
        try assertEditing(page, field, editor, text: "", caret: 0)
    }

    /// 组字时不筛选,页面不动;上一个字刚上屏、列表还在取,下一个字已经在组了,这时换成平铺也不打断它。
    func testAnInputMethodCompositionSurvivesTheSwitch() async throws {
        let page = try await openFolderPage()
        defer { page.close() }
        let (field, editor) = try focusFilter(in: page)
        let anywhere = NSRange(location: NSNotFound, length: 0)

        editor.setMarkedText("r", selectedRange: NSRange(location: 1, length: 0), replacementRange: anywhere)
        for _ in 0..<10 { try await settle(page) }
        XCTAssertTrue(page.showsFolder, "letters that are still being composed do not filter")
        XCTAssertEqual(editor.markedRange(), NSRange(location: 0, length: 1))
        editor.insertText("r", replacementRange: anywhere)
        editor.setMarkedText("ri", selectedRange: NSRange(location: 2, length: 0), replacementRange: anywhere)
        try await waitUntil("flat", in: page) { page.flatRowCount == 7 }
        try assertEditing(page, field, editor, text: "rri", caret: 3)
        XCTAssertEqual(editor.markedRange(), NSRange(location: 1, length: 2), "the composition is still open")
        editor.insertText(" 日", replacementRange: anywhere)
        try await waitUntil("the chosen character filters", in: page) { page.flatRowCount == 1 }
        XCTAssertFalse(editor.hasMarkedText())
        try assertEditing(page, field, editor, text: "r 日", caret: 3)
    }

    func testAFieldLeftOnPurposeIsNotFocusedAgain() async throws {
        let page = try await openFolderPage()
        defer { page.close() }
        let (field, editor) = try focusFilter(in: page)
        insert("r", into: editor)
        // 页面还没换完就离开查找框。
        XCTAssertTrue(page.window.makeFirstResponder(nil))
        try await waitUntil("flat", in: page) { page.flatRowCount == 7 }
        for _ in 0..<10 { try await settle(page) }
        XCTAssertNil(field.currentEditor(), "switching to the flat list must not take the focus back")
        XCTAssertTrue(page.window.firstResponder === page.window)
        XCTAssertEqual(field.stringValue, "r")

        // 不在框里时点清空,回到目录也不抢。
        try clickClear(beside: field, in: page)
        try await waitUntil("back in the folder", in: page) { page.showsFolder }
        for _ in 0..<10 { try await settle(page) }
        XCTAssertNil(field.currentEditor(), "going back to the folder must not take the focus back")
        XCTAssertTrue(page.filterField === field)
    }

    /// 整个库都标了「其他」,平铺里一首也没有:打了字查找框也还在,清得掉,回得去。
    func testALibraryThatOnlyShowsInFoldersKeepsTheFieldToo() async throws {
        let page = try await openFolderPage()
        defer { page.close() }
        // 标签表是宿主 App 共用的,它会按自己的源重登一遍:打完标签马上归类。
        let tags = SpokenWordStore.shared
        defer { tags.setSpokenWordFolder(false, sourceID: Self.sourceID, path: "/music") }
        tags.updateFolderTagSources([MusicSource(id: Self.sourceID, name: "Attic Shelf", type: .webdav)], pruningStaleTags: false)
        tags.setFolderKind(.folderOnly, sourceID: Self.sourceID, path: "/music")
        page.library.refreshContentClassification()
        XCTAssertEqual(page.library.folderOnlySongIDs.count, 127, "no song is left in the music lists")
        let (field, editor) = try focusFilter(in: page)
        let inFolders = page.distanceFromTop(of: field)
        insert("r", into: editor)
        // 平铺的页头多一行来源筛选,工具条低一截。
        try await waitUntil("the empty flat list", in: page) { page.distanceFromTop(of: field) > inFolders + 10 }
        try assertEditing(page, field, editor, text: "r", caret: 1)
        editor.deleteBackward(nil)
        try await waitUntil("back in the folders", in: page) { abs(page.distanceFromTop(of: field) - inFolders) < 0.75 }
        try assertEditing(page, field, editor, text: "", caret: 0)
    }

    // MARK: - 工具条的位置

    func testTheToolbarScrollsWithTheFolderAndDocksAboveTheFlatList() async throws {
        let page = try await openFolderPage()
        defer { page.close() }
        let (field, editor) = try focusFilter(in: page)
        let folder = try XCTUnwrap(page.longestScrollView)
        XCTAssertFalse(folder is MacSongNativeScrollView)
        let resting = page.distanceFromTop(of: field)
        XCTAssertGreaterThan(resting, 60, "the toolbar sits below the page header")

        // 目录里工具条跟着内容走,一点不差,滚过顶边就没了。
        for offset in [CGFloat(37), 90.5, 600, 0] {
            page.scroll(folder, to: offset)
            try await waitUntil("the toolbar moves with the folder to \(offset)", in: page) {
                abs(page.distanceFromTop(of: field) - (resting - folder.contentView.bounds.minY)) < 0.75
            }
        }

        // 滚到看不见工具条的地方接着打字:换成平铺,工具条回到页头下面。
        page.scroll(folder, to: 600)
        try await settle(page)
        insert("take", into: editor)
        try await waitUntil("flat", in: page) { page.flatRowCount == 120 }
        try await waitUntil("the toolbar is under the header", in: page) { page.distanceFromTop(of: field) > 60 }

        // 平铺里滚下去,工具条停在顶边不再动。
        let table = try XCTUnwrap(page.table?.enclosingScrollView)
        page.scroll(table, to: 900)
        try await waitUntil("the toolbar docks at the top", in: page) { page.distanceFromTop(of: field) < 40 }
        let docked = page.distanceFromTop(of: field)
        XCTAssertGreaterThanOrEqual(docked, 0)
        page.scroll(table, to: 1_800)
        for _ in 0..<5 { try await settle(page) }
        XCTAssertEqual(page.distanceFromTop(of: field), docked, accuracy: 0.5)
        try assertEditing(page, field, editor, text: "take", caret: 4)

        // 清空回到目录:从最上面开始,工具条在页头下面。
        editor.selectAll(nil)
        editor.deleteBackward(nil)
        try await waitUntil("back in the folder", in: page) { page.showsFolder }
        try await waitUntil("the toolbar is where it started", in: page) { abs(page.distanceFromTop(of: field) - resting) < 0.75 }
        try assertEditing(page, field, editor, text: "", caret: 0)
    }

    func testToolbarOffsetFollowsTheFolderButStopsAtTheTopElsewhere() {
        let model = MacSongScrollChromeModel()
        (model.heroHeight, model.inlineScrollOffset, model.clampedVerticalOffset) = (200, 320, 200)
        XCTAssertEqual(model.toolbarOffset(followsContent: true), -120)
        XCTAssertEqual(model.toolbarOffset(followsContent: false), 0)
        model.inlineScrollOffset = -15
        XCTAssertEqual(model.toolbarOffset(followsContent: true), 215, "the bounce at the top moves it down with the page")
        model.startAtTop()
        XCTAssertEqual([true, false].map(model.toolbarOffset), [200, 200])
    }

    // MARK: - 页面
    @MainActor
    private struct Page {
        let window: NSWindow
        let routeSwitch: MacRouteSwitch
        let library: MusicLibrary

        func close() {
            window.orderOut(nil)
            window.contentView = nil
            window.close()
        }

        private func views<T: NSView>(_ type: T.Type) -> [T] {
            func walk(_ view: NSView) -> [T] { ((view as? T).map { [$0] } ?? []) + view.subviews.flatMap(walk) }
            return window.contentView.map(walk) ?? []
        }

        var filterField: NSTextField? { views(NSTextField.self).first { $0.isEditable } }
        var table: MacSongNativeTableNSView? { views(MacSongNativeTableNSView.self).first }
        /// 平铺列表的行数;眼前不是列表(目录、转圈、没有结果)时为 nil。
        var flatRowCount: Int? { table?.numberOfRows }
        /// 眼前是打开着的文件夹:只有这时页面登记了「退一层」。
        var showsFolder: Bool { table == nil && routeSwitch.canPopDetail }
        var longestScrollView: NSScrollView? {
            views(NSScrollView.self).max { ($0.documentView?.frame.height ?? 0) < ($1.documentView?.frame.height ?? 0) }
        }

        func distanceFromTop(of view: NSView) -> CGFloat {
            (window.contentView.map { $0.convert($0.bounds, to: nil).maxY } ?? 0) - view.convert(view.bounds, to: nil).maxY
        }

        func scroll(_ scrollView: NSScrollView, to y: CGFloat) {
            scrollView.contentView.scroll(to: CGPoint(x: 0, y: y))
            scrollView.reflectScrolledClipView(scrollView.contentView)
        }
    }

    private func openFolderPage() async throws -> Page {
        let page = try await openPage(mode: .folder)
        try await waitUntil("the folder of the located song is open", in: page) { page.showsFolder && page.filterField != nil }
        // 打开时会滚到要定位的那首;等它滚完再回到最上面,后面量位置才有准头。
        try await waitUntil("the page scrolled to the located song", in: page) { (page.longestScrollView?.contentView.bounds.minY ?? 0) > 1 }
        for _ in 0..<5 { try await settle(page) }
        page.longestScrollView.map { page.scroll($0, to: 0) }
        try await settle(page)
        return page
    }

    private func openPage(mode: LibrarySongBrowseMode) async throws -> Page {
        setDefault(mode.rawValue, forKey: LibrarySongBrowseModePreference.storageKey)
        setDefault("all", forKey: "library.songFilter.v1")
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("SongsFilterFocus-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let library = closingAtTeardown(MusicLibrary(storageDirectory: folder.appendingPathComponent("library")))
        await library.whenReady()
        let sources = SourcesStore(storageDirectoryURL: folder.appendingPathComponent("sources"))
        sources.add(MusicSource(id: Self.sourceID, name: "Attic Shelf", type: .webdav,
                                extraConfig: MusicSource.encodeScannedDirectories(["/music"], into: nil, type: .webdav)))
        let takes = (1...120).map { song("take-\($0)", "Take \($0)", "/music/Tides/Night/\($0).flac") }
        let others = (1...6).map { song("river-\($0)", "River \($0)", "/music/Hills/\($0).flac") }
            + [song("sun", "River 日", "/music/Hills/7.flac")]
        await library.addSongsAndWaitForCatalog(takes + others)

        let routeSwitch = MacRouteSwitch()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1_100, height: 560),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = FirstClickHostingView(rootView: AnyView(
            FilteredSongsPage(locates: mode == .folder ? "take-1" : nil)
                .environment(library).environment(sources)
                .applyPrimuseEnvironments()
                .environment(\.macDetailBackRouter, routeSwitch)
        ))
        window.orderFront(nil)
        return Page(window: window, routeSwitch: routeSwitch, library: library)
    }

    private func song(_ id: String, _ title: String, _ path: String) -> Song {
        Song(id: id, title: title, albumTitle: "Low Tide", artistName: "Mina Holt", duration: 180,
             fileFormat: .flac, filePath: path, sourceID: Self.sourceID)
    }

    private func setDefault(_ value: Any, forKey key: String) {
        if !restoresDefaults.contains(where: { $0.key == key }) {
            restoresDefaults.append((key, UserDefaults.standard.object(forKey: key)))
        }
        UserDefaults.standard.set(value, forKey: key)
    }

    private func levelsToTheTop(of page: Page) async throws -> Int {
        var levels = 0
        while levels < 8, page.routeSwitch.popDetailIfPossible() {
            levels += 1
            for _ in 0..<20 { try await settle(page) }
        }
        return levels
    }

    // MARK: - 查找框

    /// 前面已经报了失败,后面的步骤没有意义。
    private struct Stopped: Error {}

    private func focusFilter(in page: Page) throws -> (NSTextField, NSTextView) {
        let field = try XCTUnwrap(page.filterField)
        XCTAssertTrue(page.window.makeFirstResponder(field))
        return (field, try XCTUnwrap(field.currentEditor() as? NSTextView))
    }

    private func insert(_ text: String, into editor: NSTextView) {
        editor.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
    }

    private func assertEditing(_ page: Page, _ field: NSTextField, _ editor: NSTextView, text: String, caret: Int,
                               file: StaticString = #filePath, line: UInt = #line) throws {
        var problems: [String] = []
        if page.filterField !== field { problems.append("the filter field was replaced") }
        if field.currentEditor() !== editor { problems.append("editing stopped") }
        if page.window.firstResponder !== editor { problems.append("the keyboard focus moved away") }
        if editor.string != text { problems.append("the text is \"\(editor.string)\", not \"\(text)\"") }
        if editor.selectedRange() != NSRange(location: caret, length: 0) { problems.append("the caret is at \(editor.selectedRange())") }
        guard !problems.isEmpty else { return }
        XCTFail(problems.joined(separator: "; "), file: file, line: line)
        throw Stopped()
    }

    /// 清空键紧挨在输入框右边(间隔 6,图标 11 宽)。
    private func clickClear(beside field: NSTextField, in page: Page) throws {
        XCTAssertTrue(field.window === page.window, "the filter field was replaced")
        let frame = field.convert(field.bounds, to: nil)
        let point = NSPoint(x: frame.maxX + 12, y: frame.midY)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            NSApp.postEvent(try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: page.window.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
                pressure: type == .leftMouseDown ? 1 : 0
            )), atStart: false)
        }
        let deadline = Date().addingTimeInterval(0.2)
        while Date() < deadline {
            if let event = NSApp.nextEvent(matching: .any, until: Date().addingTimeInterval(0.01), inMode: .default, dequeue: true) {
                NSApp.sendEvent(event)
            }
        }
    }

    private func settle(_ page: Page) async throws {
        page.window.contentView?.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(20))
    }

    private func waitUntil(_ step: String, in page: Page, file: StaticString = #filePath, line: UInt = #line,
                           _ condition: () -> Bool) async throws {
        for _ in 0..<250 {
            if condition() { return }
            try await settle(page)
        }
        XCTFail("timed out: \(step)", file: file, line: line)
        throw Stopped()
    }
}

private struct FilteredSongsPage: View {
    @State private var request: SongLibraryLocationRequest?

    init(locates songID: String?) {
        _request = State(initialValue: songID.map { SongLibraryLocationRequest(songID: $0) })
    }

    var body: some View { SongListView(locationRequest: $request) }
}

/// 测试窗口不是主窗口,第一下点击也交给内容。
private final class FirstClickHostingView: NSHostingView<AnyView> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
