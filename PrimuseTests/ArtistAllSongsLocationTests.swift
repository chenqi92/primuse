import Foundation
import PrimuseKit
import SwiftUI
import UIKit
import XCTest
@testable import Primuse

/// 艺人「全部歌曲」定位一首远处的歌(4,000 首里的第 3,990 首):进页面时歌还在读、行晚一步才到;
/// 换一首再换回来(重试);横过来之后再定位。每一步那一行都要滚出来点亮,重试有上限,露出来或手指一拖就不再要。
@MainActor
final class ArtistAllSongsLocationTests: XCTestCase {
    func testCancelledLocationCannotReplaceANewerSelection() async {
        let location = SongListLocation()
        defer { location.cancel() }
        let pending = Task { await location.locateUntilRevealed("previous", retryPauses: []) }
        pending.cancel()
        location.locate("current")
        let attempts = await pending.value
        XCTAssertEqual(attempts, 0)
        XCTAssertEqual(location.request?.songID, "current")
    }

    func testLocateUntilRevealedRetriesBoundedAndStopsOnceRevealedOrDragged() async throws {
        let pauses: [Duration] = [.milliseconds(20), .milliseconds(20), .milliseconds(20)]
        let unseen = SongListLocation()
        defer { unseen.cancel() }
        let unseenAttempts = await unseen.locateUntilRevealed("far-away", retryPauses: pauses)
        XCTAssertEqual(unseenAttempts, pauses.count + 1, "a row that never shows up is requested a bounded number of times")
        XCTAssertTrue(unseen.needsScroll)
        XCTAssertEqual(unseen.request?.songID, "far-away")

        let revealed = SongListLocation()
        defer { revealed.cancel() }
        let revealing = Task {
            await revealed.locateUntilRevealed("far-away", retryPauses: [.milliseconds(80), .milliseconds(80)])
        }
        for _ in 0..<100 where revealed.request == nil { await Task.yield() }
        revealed.visibilityChanged("far-away", visible: true)
        let revealedAttempts = await revealing.value
        XCTAssertEqual(revealedAttempts, 1, "once the row is visible nothing is requested again")
        XCTAssertEqual(revealed.highlightedSongID, "far-away")

        let dragged = SongListLocation()
        let dragging = Task {
            await dragged.locateUntilRevealed("far-away", retryPauses: [.milliseconds(80), .milliseconds(80)])
        }
        for _ in 0..<100 where dragged.request == nil { await Task.yield() }
        dragged.cancel()
        let draggedAttempts = await dragging.value
        XCTAssertEqual(draggedAttempts, 1)
        XCTAssertNil(dragged.request, "a late retry must not undo the drag that cancelled the location")

        let visible = SongListLocation()
        defer { visible.cancel() }
        visible.visibilityChanged("current", visible: true)
        let visibleAttempts = await visible.locateUntilRevealed("current", retryPauses: pauses)
        XCTAssertEqual(visibleAttempts, 1, "a visible row is highlighted without scrolling or retrying")
        XCTAssertFalse(visible.needsScroll)
        XCTAssertEqual(visible.highlightedSongID, "current")

        let total = SongListLocation.locateRetryPauses.reduce(Duration.zero, +)
        XCTAssertLessThan(total, .seconds(1), "the retries stop within a second")
    }

    /// 与艺人「全部歌曲」同一种行:懒加载、能多选,滚动身份经 `songSelectableLocationRow` 挂在多选外层。
    /// 身份留在多选的 `HStack` 里时懒加载列表找不到还没建出来的行,定位停在第一首(QA 见到的 0000)。
    func testSelectableLazyRowsAreLocatedOnEntryRetryAndAfterRotation() async throws {
        let location = SongListLocation()
        let rows = SelectableLocationFixtureRows()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let original = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        let host = UIHostingController(rootView: SelectableLocationFixture(location: location, rows: rows))
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.frame = window.bounds
        defer {
            location.cancel()
            window.isHidden = true
            window.rootViewController = nil
            original?.makeKeyAndVisible()
        }

        // 进页面就要定位,行 60 毫秒后才到(艺人的歌还在从曲库目录读)。
        let entry = Task { await location.locateUntilRevealed("row-3990") }
        try await Task.sleep(for: .milliseconds(60))
        rows.ids = (0..<4_000).map { "row-\($0)" }
        _ = await entry.value
        try await waitForHighlight("row-3990", in: location, step: "entry")

        for target in ["row-12", "row-3990"] {
            await location.locateUntilRevealed(target)
            try await waitForHighlight(target, in: location, step: "retry \(target)")
        }

        window.frame = CGRect(x: 0, y: 0, width: 844, height: 390)
        host.view.frame = window.bounds
        try await Task.sleep(for: .milliseconds(150))
        await location.locateUntilRevealed("row-3990")
        try await waitForHighlight("row-3990", in: location, step: "after rotation")
    }

    private func waitForHighlight(_ songID: String, in location: SongListLocation, step: String) async throws {
        for _ in 0..<200 where location.highlightedSongID != songID {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(location.highlightedSongID, songID, "\(step): the located row scrolled into view")
        XCTAssertFalse(location.needsScroll, step)
    }
}

@MainActor
@Observable
private final class SelectableLocationFixtureRows {
    var ids: [String] = []
}

private struct SelectableLocationFixture: View {
    let location: SongListLocation
    let rows: SelectableLocationFixtureRows
    @State private var selection = SongSelectionModel()

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(Array(rows.ids.enumerated()), id: \.element) { index, songID in
                    Text(verbatim: songID)
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .padding(.horizontal, 16)
                        .songSelectableLocationRow(
                            songID, selection: selection, identifier: "fixture.\(songID)", orderedIDs: { rows.ids }
                        )
                    if index != rows.ids.count - 1 { Divider() }
                }
            }
        }
        .songLocationReader(location, revision: rows.ids.count)
    }
}

/// 歌曲页与文件夹页共用的下拉刷新(`songListPullToRefresh`):进出多选时列表还是同一张、停在原处,多选时下拉不刷新。
@MainActor
final class SongListPullToRefreshSelectionTests: XCTestCase {
    func testSelectingKeepsTheSameScrollViewAndOffset() async throws {
        for available in [true, false] {
            let selection = SongSelectionModel()
            let probe = SongListRefreshProbe()
            let host = try show(
                SongListRefreshFixture(selection: selection, probe: probe)
                    .songListPullToRefresh(selection: selection)
                    .environment(\.manualCatalogCheckAvailable, available)
            )
            let scrollView = try XCTUnwrap(firstScrollView(in: host.view))
            scrollView.setContentOffset(CGPoint(x: 0, y: 12_000), animated: false)
            try await waitUntil { probe.offset > 11_000 }
            XCTAssertEqual(probe.offersRefresh, available)

            for active in [true, false] {
                if active { selection.activate(seed: "row-300") } else { selection.deactivate() }
                try await waitUntil { probe.isSelecting == active }
                host.view.layoutIfNeeded()
                XCTAssertTrue(firstScrollView(in: host.view) === scrollView,
                              "source available \(available), selecting \(active): the list was rebuilt")
                XCTAssertEqual(scrollView.contentOffset.y, 12_000, accuracy: 1)
            }
            XCTAssertEqual(probe.appearances, 1)
        }
    }

    func testPullingWhileSelectingRefreshesNothing() async throws {
        let selection = SongSelectionModel()
        let probe = SongListRefreshProbe()
        _ = try show(
            SongListRefreshFixture(selection: selection, probe: probe)
                .serverCatalogPullToRefresh(shouldRefresh: { !selection.isActive }, alsoRefresh: { probe.refreshes += 1 })
                .environment(\.manualCatalogCheckAvailable, false)
        )
        try await waitUntil { probe.refresh != nil }
        let refresh = try XCTUnwrap(probe.refresh)
        selection.activate()
        await refresh()
        XCTAssertEqual(probe.refreshes, 0, "a pull during selection must not start a refresh")
        selection.deactivate()
        await refresh()
        XCTAssertEqual(probe.refreshes, 1, "the same pull works again after selection ends")
    }

    private func show(_ view: some View) throws -> UIViewController {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let original = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        let host = UIHostingController(rootView: view)
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.frame = window.bounds
        host.view.layoutIfNeeded()
        addTeardownBlock { @MainActor in
            window.isHidden = true
            window.rootViewController = nil
            original?.makeKeyAndVisible()
        }
        return host
    }

    private func firstScrollView(in view: UIView) -> UIScrollView? {
        if let scrollView = view as? UIScrollView { return scrollView }
        for subview in view.subviews {
            if let found = firstScrollView(in: subview) { return found }
        }
        return nil
    }

    private func waitUntil(_ condition: @MainActor () -> Bool) async throws {
        for _ in 0..<200 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition())
    }
}

@MainActor
private final class SongListRefreshProbe {
    var offset: CGFloat = 0
    var isSelecting = false
    var appearances = 0
    var refreshes = 0
    var refresh: RefreshAction?
    var offersRefresh: Bool { refresh != nil }
}

private struct SongListRefreshFixture: View {
    let selection: SongSelectionModel
    let probe: SongListRefreshProbe
    @State private var position = ScrollPosition(idType: Int.self)
    @Environment(\.refresh) private var refresh

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(0..<4_000, id: \.self) { index in
                    Text(verbatim: "row-\(index)").frame(maxWidth: .infinity, minHeight: 44, maxHeight: 44)
                }
            }
            .scrollTargetLayout()
        }
        .scrollPosition($position)
        .onScrollGeometryChange(for: CGFloat.self) { $0.contentOffset.y } action: { _, offset in probe.offset = offset }
        .onChange(of: selection.isActive) { _, active in probe.isSelecting = active }
        .onAppear {
            probe.appearances += 1
            probe.refresh = refresh
        }
    }
}

/// 从艺人起播(艺人页全部播放、随机、常听歌曲,「全部歌曲」里点一首,资料库里艺人的菜单)跳过「不喜欢」的歌,
/// 和整张专辑、整个歌单同一条规则:点的那一首照放、起点按跳过之后的位置算,歌全是不喜欢的照常放。
@MainActor
final class ArtistPlaybackDislikeTests: XCTestCase {
    private func song(_ id: String, playable: Bool = true) -> Song {
        Song(
            id: id, title: "Title \(id)", duration: playable ? 180 : 0,
            fileFormat: .flac, filePath: playable ? "/Music/\(id).flac" : "", sourceID: "source-a"
        )
    }

    func testPlayAllSkipsDislikedSongsInTheBatchAndAcrossAllIDs() throws {
        let batch = try XCTUnwrap(ArtistPlaybackQueue.songs(["a", "b", "c", "d"].map { song($0) }, disliked: ["b", "d"]))
        XCTAssertEqual(batch.queue.map(\.id), ["a", "c"], "the loaded batch keeps its order without the disliked songs")
        XCTAssertEqual(batch.index, 0)

        let whole = try XCTUnwrap(ArtistPlaybackQueue.ids(["a", "b", "c", "d"], disliked: ["a", "c"]))
        XCTAssertEqual(whole.queue, ["b", "d"], "an artist past one batch is filtered by ID")
        XCTAssertEqual(whole.index, 0)
    }

    func testTappedSongPlaysEvenWhenDislikedAndStartsAtItsPositionAfterTheSkip() throws {
        let songs = ["a", "b", "c", "d", "e"].map { song($0) }
        let dislikedTap = try XCTUnwrap(ArtistPlaybackQueue.songs(songs, disliked: ["a", "b", "d"], startingAt: "d"))
        XCTAssertEqual(dislikedTap.queue.map(\.id), ["c", "d", "e"])
        XCTAssertEqual(dislikedTap.index, 1, "the start index is counted after the other disliked songs are skipped")

        let likedTap = try XCTUnwrap(ArtistPlaybackQueue.songs(songs, disliked: ["a", "b"], startingAt: "e"))
        XCTAssertEqual(likedTap.queue.map(\.id), ["c", "d", "e"])
        XCTAssertEqual(likedTap.index, 2)

        let ids = ["a", "b", "c", "d", "e"]
        let wholeTap = try XCTUnwrap(ArtistPlaybackQueue.ids(ids, disliked: ["a", "c"], startingAt: "c"))
        XCTAssertEqual(wholeTap.queue, ["b", "c", "d", "e"])
        XCTAssertEqual(wholeTap.index, 1)
        XCTAssertNil(
            ArtistPlaybackQueue.ids(ids, disliked: ["a"], startingAt: "elsewhere"),
            "a song missing from the IDs falls back to the loaded batch"
        )
    }

    func testAllDislikedStillPlaysAndUnplayableSongsAreDroppedFirst() throws {
        let songs = [song("a"), song("b"), song("x", playable: false)]
        let allDisliked = try XCTUnwrap(ArtistPlaybackQueue.songs(songs, disliked: ["a", "b"]))
        XCTAssertEqual(allDisliked.queue.map(\.id), ["a", "b"], "pressing play on an all-disliked artist still plays")
        let allDislikedIDs = try XCTUnwrap(ArtistPlaybackQueue.ids(["a", "b"], disliked: ["a", "b"]))
        XCTAssertEqual(allDislikedIDs.queue, ["a", "b"])

        let tappedInAllDisliked = try XCTUnwrap(ArtistPlaybackQueue.songs(songs, disliked: ["a", "b"], startingAt: "b"))
        XCTAssertEqual(tappedInAllDisliked.queue.map(\.id), ["b"], "same as albums: the tapped song is kept, the others skipped")
        XCTAssertEqual(tappedInAllDisliked.index, 0)

        XCTAssertNil(ArtistPlaybackQueue.songs(songs, disliked: [], startingAt: "x"), "an unplayable tapped song plays nothing")
        XCTAssertNil(ArtistPlaybackQueue.songs([song("x", playable: false)], disliked: []))
        XCTAssertNil(ArtistPlaybackQueue.ids([], disliked: ["a"]))
    }

    func testCollectionMenuSkipsDislikesForArtistsAndLeavesOtherCollectionsUnchanged() {
        XCTAssertTrue(LibraryCollectionMenuItems.skipsDislikes(donation: nil, recentItem: .init(kind: .artist, entityID: "artist")))
        XCTAssertTrue(LibraryCollectionMenuItems.skipsDislikes(donation: .album(id: "album"), recentItem: nil))
        XCTAssertTrue(LibraryCollectionMenuItems.skipsDislikes(donation: .playlist(id: "mixed"), recentItem: nil))
        XCTAssertFalse(
            LibraryCollectionMenuItems.skipsDislikes(donation: .playlist(id: MusicLibrary.dislikedSongsPlaylistID), recentItem: nil),
            "the disliked songs playlist itself still plays everything"
        )
        XCTAssertFalse(LibraryCollectionMenuItems.skipsDislikes(donation: nil, recentItem: nil), "folders and other collections are unchanged")
        XCTAssertFalse(LibraryCollectionMenuItems.skipsDislikes(donation: nil, recentItem: .init(kind: .album, entityID: "album")))
    }
}
