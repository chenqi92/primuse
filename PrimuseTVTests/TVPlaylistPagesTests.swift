#if os(tvOS)
import SwiftUI
import XCTest
import PrimuseKit
@testable import PrimuseTV

/// 歌单页：用带封面的虚构曲库把一级页、「查看全部」按三种卡片样式各画一遍，再画详情页，每一页都要有焦点。
@MainActor
final class TVPlaylistPagesTests: XCTestCase {
    func testPosterPagesShowTheCoverWallAndHaveFocus() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let suite = directory.lastPathComponent
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        var resumeIDs: [String] = []
        defer {
            for id in resumeIDs { PlaylistResumeLedger.shared.remove(playlistID: id) }
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let sources = SourcesStore(storageDirectoryURL: directory)
        try sources.addDurably(MusicSource(id: "posters", name: "Posters", type: .local))
        let library = MusicLibrary(storageDirectory: directory)
        await library.whenReady()
        let store = TVStore(sourcesStore: sources, library: library, defaults: defaults,
                            sessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json")))
        let artDirectory = MetadataAssetStore.shared.artworkDirectoryURL
        try FileManager.default.createDirectory(at: artDirectory, withIntermediateDirectories: true)
        let albums = ["潮汐手记", "离岸灯火", "河畔旅馆", "松针与雪", "无人海峡", "晨雾码头",
                      "纸船夜航", "北岸来信", "山谷回声", "灯塔日记", "午夜邮差", "晴空计划"]
        let titles = ["折纸信封", "慢车", "晚风", "旧唱片", "回声"]
        var songs: [Song] = []
        for (index, album) in albums.enumerated() {
            let file = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased() + ".jpg"
            let url = artDirectory.appendingPathComponent(file)
            let art = try XCTUnwrap(ImageRenderer(content: Self.cover(index)).uiImage?.jpegData(compressionQuality: 0.88))
            try art.write(to: url, options: .withoutOverwriting)
            addTeardownBlock { try? FileManager.default.removeItem(at: url) }
            for track in 0..<3 {
                var song = Song(id: "poster-\(index)-\(track)", title: titles[(index + track) % titles.count] + " \(index + 1)",
                                albumTitle: album, artistName: index % 2 == 0 ? "远湾乐团" : "纸船乐队",
                                trackNumber: track + 1, duration: 200 + Double(index * 7 + track * 13),
                                fileFormat: .flac, filePath: "/posters/\(index)-\(track).flac", sourceID: "posters")
                song.coverArtFileName = file
                songs.append(song)
            }
        }
        library.addSongs(songs)
        await library.waitForPendingIndex()
        let commute = library.createPlaylist(name: "通勤路上", songIDs: songs.map(\.id)).id
        let jazz = library.createPlaylist(name: "午后爵士", songIDs: songs.prefix(15).map(\.id)).id
        _ = library.createPlaylist(name: "深夜写字", songIDs: songs.suffix(20).map(\.id))
        _ = library.createPlaylist(name: "雨天慢车", songIDs: songs.enumerated().filter { $0.offset % 3 == 0 }.map(\.element.id))
        for song in songs.prefix(9) { library.toggleLiked(songID: song.id) }
        defaults.set(true, forKey: LibraryReviewPreferences.enabledKey)
        for (offset, song) in songs.prefix(6).enumerated() {
            library.updateLibraryReview(for: .song(song.id), rating: 5 - offset % 3, comment: "")
        }
        resumeIDs = [commute, jazz]
        PlaylistResumeLedger.shared.save(PlaylistResumePoint(playlistID: jazz, songID: songs[8].id, position: 40,
                                                             duration: 240, updatedAt: Date(timeIntervalSinceNow: -60)))
        PlaylistResumeLedger.shared.save(PlaylistResumePoint(playlistID: commute, songID: songs[11].id, position: 133,
                                                             duration: 240))

        for style in TVPlaylistCardStyle.allCases {
            defaults.set(style.rawValue, forKey: TVPlaylistCardStyle.storageKey)
            // 封套和碟片不用等封面从磁盘解出来。
            let settling: Duration = style == .mosaic ? .seconds(6) : .seconds(3)
            try await checkPage(TVPlaylistsView(focusRequest: 1), named: "PosterIndex-\(style.rawValue)",
                                store: store, defaults: defaults, settling: settling)
            try await checkPage(TVPrivatePlaylistsView(), named: "PosterAll-\(style.rawValue)",
                                store: store, defaults: defaults, settling: settling)
        }
        let playlist = try XCTUnwrap(store.normalPlaylists.first { $0.id == commute })
        try await checkPage(TVPlaylistDetailView(playlist: playlist, openPlayer: {}), named: "PosterDetail",
                            store: store, defaults: defaults)
    }

    // MARK: - Entering the page from the tab bar

    func testEntryFocusUsesOpenOnlyWhenTheStageHasNothingToPlay() {
        let liked = TVPlaylist(id: "liked", name: "Liked", kind: .liked, count: 0, artworkSignature: "liked",
                               artworkCandidates: [])
        func feature(_ ids: [String], offer: PlaylistResumePolicy.Offer? = nil) -> TVPlaylistFeature {
            TVPlaylistFeature(playlist: liked, songIDs: ids, offer: offer, resumeTitle: nil,
                              wall: TVPlaylistWallScan(), inProgress: [])
        }
        XCTAssertEqual(feature([]).entryFocusID, TVPlaylistsStage.FocusID.open)
        XCTAssertEqual(feature(["a"]).entryFocusID, TVPlaylistsStage.FocusID.primary)
        let offer = PlaylistResumePolicy.Offer(songID: "b", index: 1, position: 40, prompts: true)
        XCTAssertEqual(feature(["a", "b"], offer: offer).entryFocusID, TVPlaylistsStage.FocusID.primary)
    }

    func testEntryRequestLapsesOnlyWhenTheUserMovesInsideThePage() {
        var entry = TVPlaylistsEntryRequest()
        XCTAssertFalse(entry.isPending, "No request")
        entry.begin(1, focused: nil)
        XCTAssertTrue(entry.isPending)
        entry.focusMoved(to: "card.a", target: nil)
        entry.focusMoved(to: nil, target: nil)
        entry.focusMoved(to: "card.a", target: nil)
        XCTAssertTrue(entry.isPending, "The press that enters the page also lands somewhere")
        entry.begin(1, focused: "card.b")
        entry.focusMoved(to: "stage", target: "stage")
        XCTAssertTrue(entry.isPending, "Beginning again and reaching the target are not user moves")
        entry.focusMoved(to: "card.b", target: nil)
        XCTAssertFalse(entry.isPending)
        entry.begin(1, focused: nil)
        XCTAssertFalse(entry.isPending, "A lapsed request does not come back")

        entry.begin(2, focused: "card.a")
        XCTAssertTrue(entry.isPending)
        entry.focusMoved(to: "card.b", target: nil)
        XCTAssertFalse(entry.isPending, "The landing can precede the request")
        entry.begin(3, focused: nil)
        entry.settle()
        XCTAssertFalse(entry.isPending)
        entry.begin(4, focused: nil)
        entry.begin(0, focused: nil)
        XCTAssertFalse(entry.isPending, "Withdrawn when focus returns to the tab bar or another tab is shown")
    }

    func testEntryRequestDoesNotUndoAMoveAwayFromItsTarget() {
        let cases: [(landing: String?, next: String)] = [(nil, "card.a"), ("card.a", "card.a"), ("card.a", "card.b")]
        for (landing, next) in cases {
            var entry = TVPlaylistsEntryRequest()
            entry.begin(1, focused: landing)
            entry.focusMoved(to: "stage", target: "stage")
            entry.focusMoved(to: nil, target: "stage")
            XCTAssertTrue(entry.isPending, "Neither reaching the target nor losing focus altogether is a user move")
            entry.focusMoved(to: next, target: "stage")
            XCTAssertFalse(entry.isPending, "From \(landing ?? "nowhere") to the stage, then to \(next)")
        }

        var entry = TVPlaylistsEntryRequest()
        entry.begin(1, focused: nil)
        for _ in 0..<2 { entry.focusMoved(to: "card.a", target: "open") }
        XCTAssertTrue(entry.isPending, "Resting on the first landing while the target is not ready is not a move")
        entry.focusMoved(to: "open", target: "open")
        entry.focusMoved(to: "open", target: "primary")
        XCTAssertTrue(entry.isPending, "The target changed under focus")
        entry.focusMoved(to: "primary", target: "primary")
        XCTAssertTrue(entry.isPending)
        entry.focusMoved(to: "open", target: "primary")
        XCTAssertFalse(entry.isPending)
    }

    func testMovingOnAsSoonAsTheStageHasFocusIsKept() async throws {
        for returnsToLanding in [true, false] {
            let probe = EntryProbe()
            try await withHost(EntryHarness(probe: probe)) {
                try await wait { probe.focused != nil }
                let landing = try XCTUnwrap(probe.focused)
                let next = returnsToLanding ? landing : (landing == "a" ? "b" : "a")
                probe.moveFromStage = next
                probe.target = "stage"
                try await wait { probe.moveFromStage == nil }
                XCTAssertNil(probe.moveFromStage, "The stage never had focus")
                try await Task.sleep(for: .milliseconds(600))
                XCTAssertEqual(probe.focused, next, "returnsToLanding=\(returnsToLanding)")
            }
        }
    }

    func testEntryFocusWaitsForTheStage() async throws {
        let probe = EntryProbe()
        try await withHost(EntryHarness(probe: probe)) {
            try await wait { probe.focused != nil }
            XCTAssertNotNil(probe.focused)
            probe.target = "stage"
            try await wait { probe.focused == "stage" }
            XCTAssertEqual(probe.focused, "stage", "The request must outlive the wait for the stage")
        }
    }

    func testLateStageDoesNotTakeFocusBack() async throws {
        enum Interruption: CaseIterable { case moved, withdrawn, covered }
        for interruption in Interruption.allCases {
            let probe = EntryProbe()
            try await withHost(EntryHarness(probe: probe)) {
                try await wait { probe.focused != nil }
                let landing = try XCTUnwrap(probe.focused)
                let other = landing == "a" ? "b" : "a"
                let expected = interruption == .moved ? other : landing
                switch interruption {
                case .moved:
                    probe.move = expected
                    try await wait { probe.focused == expected }
                    XCTAssertEqual(probe.focused, expected)
                case .withdrawn:
                    probe.request = 0
                case .covered:
                    probe.isCovered = true
                    try await Task.sleep(for: .milliseconds(100))
                    probe.isCovered = false
                }
                try await Task.sleep(for: .milliseconds(100))
                probe.target = "stage"
                try await Task.sleep(for: .milliseconds(600))
                XCTAssertEqual(probe.focused, expected, "\(interruption)")
            }
        }
    }

    // MARK: - Resuming far down a long playlist

    func testRowWindowStaysBoundedAroundTheResumedRow() {
        func rows(_ target: Int?, of count: Int) -> Range<Int> {
            TVPlaylistRowWindow(revealing: target, totalCount: count).rows(totalCount: count)
        }
        // Near the top nothing changes: one unbroken list from the first row, as far as the shared policy asks for.
        for target in [0, 36, 44, 45, 119] {
            XCTAssertEqual(
                rows(target, of: 20_001),
                0..<TVLongListPagingPolicy.initialLimit(revealing: target, totalCount: 20_001), "\(target)"
            )
        }
        XCTAssertEqual(rows(36, of: 20_001), 0..<60)
        XCTAssertEqual(rows(36, of: 40), 0..<40)
        XCTAssertEqual(rows(120, of: 20_001), 90..<150)
        XCTAssertEqual(rows(5_000, of: 20_001), 4_970..<5_030)
        XCTAssertEqual(rows(5_000, of: 5_001), 4_970..<5_001)
        XCTAssertEqual(rows(20_000, of: 40_000), 19_970..<20_030)
        XCTAssertEqual(rows(20_000, of: 20_001), 19_970..<20_001)
        // No resume, or a position that is not in the list: the first page.
        for target in [nil, -1, 20_001] { XCTAssertEqual(rows(target, of: 20_001), 0..<60) }
        XCTAssertEqual(rows(nil, of: 0), 0..<0)
    }

    func testRowWindowReachesEveryRowInBothDirections() {
        for (target, count) in [(36, 5_001), (5_000, 5_001), (5_000, 20_001), (20_000, 20_001), (20_000, 25_000)] {
            var window = TVPlaylistRowWindow(revealing: target, totalCount: count)
            var row = target
            var gaps = 0
            var largestLead = 0
            while row < count - 1 {
                window.focus(row, totalCount: count)
                let shown = window.rows(totalCount: count)
                if !shown.contains(row + 1) { gaps += 1 }
                largestLead = max(largestLead, shown.upperBound - row)
                row += 1
            }
            XCTAssertEqual(gaps, 0, "Moving down from \(target) of \(count)")
            XCTAssertLessThanOrEqual(
                largestLead, TVLongListPagingPolicy.pageSize + TVLongListPagingPolicy.focusTriggerDistance
            )
            XCTAssertEqual(window.rows(totalCount: count).upperBound, count)

            window = TVPlaylistRowWindow(revealing: target, totalCount: count)
            var shown = window.rows(totalCount: count)
            while shown.lowerBound > 0 {
                let next = window.revealEarlier(totalCount: count)
                let grown = window.rows(totalCount: count)
                XCTAssertEqual(next, shown.lowerBound - 1, "Focus continues on the row directly above")
                XCTAssertEqual(grown.upperBound, shown.upperBound, "Rows already there stay")
                XCTAssertLessThan(grown.lowerBound, shown.lowerBound)
                XCTAssertLessThanOrEqual(shown.lowerBound - grown.lowerBound, TVLongListPagingPolicy.pageSize)
                guard grown.lowerBound < shown.lowerBound else { return }
                shown = grown
            }
            XCTAssertNil(window.revealEarlier(totalCount: count))
        }
    }

    func testRowWindowFollowsListChangesWithoutTakingRowsFromTheUser() {
        var window = TVPlaylistRowWindow(revealing: 5_000, totalCount: 20_001)
        XCTAssertEqual(window.rows(totalCount: 4_975), 4_970..<4_975)
        XCTAssertEqual(window.rows(totalCount: 100), 40..<100, "Shrunk past the window: its last page")
        XCTAssertEqual(window.rows(totalCount: 10), 0..<10)
        XCTAssertEqual(window.rows(totalCount: 0), 0..<0)

        window.follow(5_003, totalCount: 20_004, keepsRows: true)
        XCTAssertEqual(window.rows(totalCount: 20_004), 4_970..<5_030)
        window.follow(5_040, totalCount: 20_041, keepsRows: true)
        XCTAssertEqual(window.rows(totalCount: 20_041), 4_970..<5_090, "Just below: extended")
        let before = window
        window.follow(12_000, totalCount: 20_041, keepsRows: true)
        window.follow(20_041, totalCount: 20_041, keepsRows: false)
        XCTAssertEqual(window, before, "Neither a far jump while the user is in the list nor an invalid row moves it")
        window.follow(12_000, totalCount: 20_041, keepsRows: false)
        XCTAssertEqual(window.rows(totalCount: 20_041), 11_970..<12_030)
    }

    func testRepeatedSongsKeepTheirOwnRowsAroundADeepResume() throws {
        var rows = (0..<20_001).map { "song-\($0)" }
        rows[4_959] = "song-4960"
        rows[4_990] = "song-5000"
        rows[5_010] = "song-5000"
        let content = TVPlaylistDetailContent(rows: rows, wall: TVPlaylistWallScan())
        XCTAssertEqual(content.songIDs, rows, "The playback queue is the whole list, not the window")
        let point = PlaylistResumePoint(playlistID: "deep", songID: "song-5000", position: 40, duration: 240)
        let offer = try XCTUnwrap(PlaylistResumePolicy.offer(point: point, songIDs: rows, currentSongID: nil))
        XCTAssertEqual(offer.index, 4_990, "A repeated song resumes at its first position")
        XCTAssertEqual(content.visibleOffer(offer), offer)
        let shown = TVPlaylistRowWindow(revealing: offer.index, totalCount: rows.count).rows(totalCount: rows.count)
        XCTAssertEqual(shown, 4_960..<5_020)
        XCTAssertEqual(shown.filter { rows[$0] == "song-5000" }, [4_990, 5_000, 5_010])

        let list = EarlierRowDriver(revealing: offer.index, count: rows.count)
        list.arrive(fromRow: true)
        XCTAssertEqual(list.earlier.transfer?.target, 4_959, "The same song on both sides of the edge is still two rows")
    }

    // MARK: - Passing focus up to the previous page

    func testFailedTransferEndsAndPressingRetriesTheSameRow() async throws {
        let list = EarlierRowDriver(revealing: 5_000, count: 20_001)
        list.arrive(fromRow: true)
        let grown = list.window
        XCTAssertEqual(list.rows, 4_910..<5_030)
        for _ in 0..<3 {
            let running = list.earlier
            XCTAssertEqual(running.transfer?.target, 4_969)
            list.press()
            XCTAssertEqual(list.earlier, running, "Pressing while it runs does not start another")
            let movedOn = try await list.run()
            XCTAssertFalse(movedOn)
            XCTAssertEqual(list.pauses, 3 * TVPlaylistEarlierRow.Transfer.attempts)
            XCTAssertEqual(list.steps, (0..<TVPlaylistEarlierRow.Transfer.attempts).flatMap { _ in ["scroll 4969", "focus 4969"] })
            XCTAssertNil(list.earlier.transfer, "Nothing keeps running while focus rests on the row")
            list.press()
            XCTAssertNotEqual(list.earlier.transfer, running.transfer, "A retry has to run again")
            XCTAssertEqual(list.window, grown, "A retry does not add another page")
        }

        list.leave()
        list.arrive(fromRow: false)
        XCTAssertNil(list.earlier.transfer, "Coming back from outside the list does not add a page by itself")
        XCTAssertEqual(list.window, grown)
        list.press()
        XCTAssertEqual(list.earlier.transfer?.target, 4_969)
        list.leave()
        list.arrive(fromRow: true)
        XCTAssertEqual(list.earlier.transfer?.target, 4_909, "Moving up from the first row there is continues above it")
        XCTAssertEqual(list.rows, 4_850..<5_030)
    }

    func testTransferNeverTakesFocusBackOnceItHasMovedOn() async throws {
        for pause in 1...(3 * TVPlaylistEarlierRow.Transfer.attempts) {
            let list = EarlierRowDriver(revealing: 5_000, count: 20_001)
            list.arrive(fromRow: true)
            let movedOn = try await list.run(leavingAtPause: pause)
            XCTAssertTrue(movedOn, "\(pause)")
            XCTAssertEqual(list.pauses, pause, "It ends at once")
            // Every third pause follows a focus attempt without a step of its own.
            XCTAssertEqual(list.steps.count, (pause - 1) - (pause - 1) / 3, "No scroll or focus after pause \(pause)")
            XCTAssertNil(list.earlier.transfer)
            XCTAssertTrue(list.earlier.isShown(above: list.rows), "There is still something above")
        }
    }

    func testEarlierRowStaysAtTheTopOnlyWhileItHasFocus() async throws {
        let list = EarlierRowDriver(revealing: 151, count: 20_001)
        for (target, start) in [(120, 61), (60, 1), (0, 0)] {
            list.leave()
            list.arrive(fromRow: true)
            XCTAssertEqual(list.earlier.transfer?.target, target)
            XCTAssertEqual(list.rows, start..<181)
        }
        let movedOn = try await list.run()
        XCTAssertFalse(movedOn)
        XCTAssertNil(list.earlier.transfer)
        XCTAssertTrue(list.earlier.isShown(above: list.rows), "It still has focus")
        list.press()
        XCTAssertEqual(list.earlier.transfer?.target, 0, "The first row can be retried with nothing left above")
        let retried = try await list.run(leavingAtPause: 3)
        XCTAssertTrue(retried)
        XCTAssertEqual(list.rows, 0..<181)
        XCTAssertFalse(list.earlier.isShown(above: list.rows))
    }

    func testEarlierRowSurvivesAListThatShrinksUnderIt() {
        let list = EarlierRowDriver(revealing: 5_000, count: 20_001)
        list.arrive(fromRow: false)
        XCTAssertNil(list.earlier.transfer, "Entering the list next to it only focuses it")
        list.count = 10
        XCTAssertEqual(list.rows, 0..<10)
        XCTAssertTrue(list.earlier.isShown(above: list.rows))
        list.press()
        XCTAssertEqual(list.earlier.transfer?.target, 0)
        list.leave()
        XCTAssertFalse(list.earlier.isShown(above: list.rows))
    }

    func testMovingUpCrossesTheFirstRowAndRemovesTheEarlierRow() async throws {
        let probe = RowsProbe()
        try await withHost(RowsHarness(count: 20_001, revealing: 151, probe: probe)) {
            try await Task.sleep(for: .milliseconds(500))
            probe.move = "151"
            try await wait { probe.focused == "151" }
            XCTAssertEqual(probe.focused, "151")
            for target in ["120", "60", "0"] {
                probe.move = TVPlaylistRowsFocus.earlier
                try await wait { probe.focused == target }
                XCTAssertEqual(probe.focused, target)
                // Already focused; makes the next request a change.
                probe.move = target
                try await Task.sleep(for: .milliseconds(100))
            }
            try await wait { (probe.firstRowTop ?? 1) < 1 }
            XCTAssertEqual(try XCTUnwrap(probe.firstRowTop), 0, accuracy: 1, "Nothing is left above the first row")
            try await Task.sleep(for: .milliseconds(500))
            XCTAssertEqual(probe.focused, "0")
            XCTAssertLessThan(try XCTUnwrap(probe.built.max()), 181)
        }
    }

    /// `TVPlaylistRows` without views: focus moves when the test says so, and time is a count of pauses.
    @MainActor private final class EarlierRowDriver {
        var count: Int
        private(set) var window: TVPlaylistRowWindow
        private(set) var earlier = TVPlaylistEarlierRow()
        private(set) var pauses = 0
        private(set) var steps: [String] = []

        var rows: Range<Int> { window.rows(totalCount: count) }

        init(revealing: Int, count: Int) {
            self.count = count
            window = TVPlaylistRowWindow(revealing: revealing, totalCount: count)
        }

        func arrive(fromRow: Bool) { earlier.focusArrived(fromRow: fromRow, window: &window, totalCount: count) }
        func leave() { earlier.focusLeft() }
        func press() { earlier.reveal(in: &window, totalCount: count) }

        /// Runs the current transfer. Focus stays on the "earlier" row, or leaves it during the given pause.
        func run(leavingAtPause leaving: Int? = nil) async throws -> Bool {
            let transfer = try XCTUnwrap(earlier.transfer)
            pauses = 0
            steps = []
            let movedOn = try await transfer.run(
                isCurrent: { self.earlier.transfer == transfer },
                pause: {
                    self.pauses += 1
                    if self.pauses == leaving { self.leave() }
                },
                scroll: { self.steps.append("scroll \($0)") },
                focus: { self.steps.append("focus \($0)") }
            )
            if !movedOn { earlier.transferFailed(transfer) }
            return movedOn
        }
    }

    func testDeepResumeBuildsOnlyNearbyRowsAndContinuesUpwards() async throws {
        let probe = RowsProbe()
        try await withHost(RowsHarness(count: 20_001, revealing: 20_000, probe: probe)) {
            try await Task.sleep(for: .milliseconds(500))
            XCTAssertTrue(probe.built.contains(20_000), "The resumed row must be there to take focus")
            XCTAssertGreaterThanOrEqual(try XCTUnwrap(probe.built.min()), 19_970)
            probe.move = "20000"
            try await wait { probe.focused == "20000" }
            XCTAssertEqual(probe.focused, "20000")
            probe.move = TVPlaylistRowsFocus.earlier
            try await wait { probe.focused == "19969" }
            XCTAssertEqual(probe.focused, "19969", "Moving up past the window continues with the row directly above it")
            XCTAssertGreaterThanOrEqual(try XCTUnwrap(probe.built.min()), 19_910)
        }
    }

    @Observable final class EntryProbe {
        var request = 1
        var target: String?
        var isCovered = false
        var move: String?
        /// Where to move once, as soon as the stage reports focus: before the entry request looks again.
        @ObservationIgnored var moveFromStage: String?
        @ObservationIgnored var focused: String?
    }

    private struct EntryHarness: View {
        let probe: EntryProbe
        @FocusState private var focused: String?

        var body: some View {
            VStack(spacing: 40) {
                if let target = probe.target {
                    Button("Stage") {}.focused($focused, equals: target)
                }
                Button("A") {}.focused($focused, equals: "a")
                Button("B") {}.focused($focused, equals: "b")
            }
            .modifier(TVPlaylistsEntryFocus(request: probe.request, target: probe.target,
                                            isCovered: probe.isCovered, focus: $focused))
            .onChange(of: probe.move) { _, id in focused = id }
            .onChange(of: focused, initial: true) { _, id in
                probe.focused = id
                if let id, id == probe.target, let next = probe.moveFromStage {
                    probe.moveFromStage = nil
                    focused = next
                }
            }
        }
    }

    @Observable final class RowsProbe {
        var move: String?
        @ObservationIgnored var focused: String?
        @ObservationIgnored var built: Set<Int> = []
        /// Distance of row 0 from the top of the list: zero unless the "earlier" row is above it.
        @ObservationIgnored var firstRowTop: CGFloat?
    }

    private struct RowsHarness: View {
        let count: Int
        let revealing: Int
        let probe: RowsProbe
        @FocusState private var focused: String?

        var body: some View {
            ScrollViewReader { proxy in
                ScrollView(.vertical, showsIndicators: false) {
                    TVPlaylistRows(count: count, revealing: revealing, scroll: proxy, focus: $focused) { index, onFocus in
                        let _ = probe.built.insert(index)
                        TVFocusButton(scale: 1, lift: 0, onFocusChanged: onFocus,
                                      focusBinding: $focused, focusID: "\(index)") { _ in
                            Text(verbatim: "\(index)").frame(maxWidth: .infinity, minHeight: 90)
                        }
                        .onGeometryChange(for: CGFloat.self) { $0.frame(in: .named("rows")).minY } action: { top in
                            if index == 0 { probe.firstRowTop = top }
                        }
                    }
                    .coordinateSpace(.named("rows"))
                }
                .task {
                    try? await Task.sleep(for: .milliseconds(120))
                    proxy.scrollTo(revealing, anchor: .center)
                }
            }
            .onChange(of: probe.move) { _, id in focused = id }
            .onChange(of: focused, initial: true) { _, id in probe.focused = id }
        }
    }

    private func withHost<Page: View>(_ page: Page, run: @MainActor () async throws -> Void) async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        for _ in 0..<60 where scene.activationState != .foregroundActive {
            try await Task.sleep(for: .milliseconds(50))
        }
        let previous = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        let host = UIHostingController(rootView: page)
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.layoutIfNeeded()
        window.setNeedsFocusUpdate()
        window.updateFocusIfNeeded()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKeyAndVisible()
        }
        try await run()
    }

    /// Returns once `done` holds, or after six seconds; the caller asserts the outcome.
    private func wait(until done: @MainActor () -> Bool) async throws {
        for _ in 0..<120 {
            if done() { return }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    /// 一张虚构专辑的封面：两种取色的渐变、一个圆，隔几张加斜条纹。
    private static func cover(_ index: Int) -> some View {
        let hues: [Double] = [0.97, 0.47, 0.12, 0.75, 0.58, 0.04, 0.33, 0.86, 0.52, 0.08, 0.66, 0.2]
        let hue = hues[index % hues.count]
        return ZStack {
            LinearGradient(colors: [Color(hue: hue, saturation: 0.62, brightness: 0.82),
                                    Color(hue: (hue + 0.18).truncatingRemainder(dividingBy: 1), saturation: 0.55, brightness: 0.32)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
            if index % 3 == 1 {
                HStack(spacing: 28) {
                    ForEach(0..<14, id: \.self) { _ in Rectangle().fill(.white.opacity(0.14)).frame(width: 26) }
                }
                .rotationEffect(.degrees(45))
            }
            Circle()
                .fill(Color(hue: (hue + 0.5).truncatingRemainder(dividingBy: 1), saturation: 0.45, brightness: 0.95))
                .frame(width: 200 + CGFloat(index % 4) * 30)
                .offset(x: index % 2 == 0 ? -110 : 120, y: index % 3 == 0 ? -120 : 90)
        }
        .frame(width: 600, height: 600)
        .clipped()
    }

    private func checkPage<Page: View>(_ page: Page, named name: String, store: TVStore,
                                       defaults: UserDefaults, settling: Duration = .seconds(6)) async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        let host = UIHostingController(rootView: page
            .defaultAppStorage(defaults)
            .environment(store).environment(TVThemeState.shared)
            .environment(TVAppearanceState()).environment(MusicIntelligenceService())
            .preferredColorScheme(.dark))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKeyAndVisible()
        }
        // 封面要从磁盘解图、取色：多等一会儿再拍（编译机负载高时解图更慢）。
        try await Task.sleep(for: settling)
        host.view.layoutIfNeeded()
        for _ in 0..<40 {
            if UIFocusSystem.focusSystem(for: host.view)?.focusedItem != nil { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertNotNil(UIFocusSystem.focusSystem(for: host.view)?.focusedItem, name)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 0.65
        let image = UIGraphicsImageRenderer(bounds: host.view.bounds, format: format).image { _ in
            host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
        }
        let attachment = XCTAttachment(image: image)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
#endif
