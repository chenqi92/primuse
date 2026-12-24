import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// 资料库首页「播客」一行的小封面、首页播客那一块的资料库节目在主线程外读好留在模型里,视图求值只拿这一份。
@MainActor
final class LibraryHubPodcastPreviewTests: XCTestCase {
    private var cleanups: [() -> Void] = []

    override func tearDown() {
        cleanups.forEach { $0() }
        cleanups.removeAll()
        super.tearDown()
    }

    private func makeDirectory() -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("hub-podcast-preview-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        cleanups.append { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    private func episode(_ id: String, show: String, sourceID: String) -> Song {
        Song(id: id, title: id, albumID: show, albumTitle: show, duration: 240, fileFormat: .flac,
             filePath: "/audiobookshelf/items/\(show)/episodes/\(id).flac", sourceID: sourceID, genre: "Podcast")
    }

    private func waitUntil(_ condition: () -> Bool, timeout: Duration = .seconds(10)) async {
        let deadline = ContinuousClock.now + timeout
        while !condition(), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    func testPreviewIsReadOnceForRepeatedEvaluationsAndFollowsCatalogAndSourceChanges() async throws {
        let library = MusicLibrary(storageDirectory: makeDirectory())
        let sourceID = UUID().uuidString
        let alpha = [episode("alpha-1", show: "Alpha", sourceID: sourceID), episode("alpha-2", show: "Alpha", sourceID: sourceID)]
        library.addSongs(alpha)
        await library.waitForPendingIndex()
        let direct = await library.localPodcastPreviewSongsOffTheMain()
        XCTAssertEqual(direct?.map(\.id), ["alpha-1"])
        XCTAssertEqual(library.localPodcastShowCount, 1)

        let preview = LibraryHubPodcastPreview.shared(for: library)
        XCTAssertTrue(preview === LibraryHubPodcastPreview.shared(for: library))
        XCTAssertEqual(preview.currentEpisodes, [])
        await waitUntil { preview.episodes.map(\.id) == ["alpha-1"] }
        XCTAssertEqual(preview.episodes.map(\.id), ["alpha-1"])
        // 一次首页重画里这一行会被求值好几遍:输入没变就不再读目录。
        for _ in 0..<50 { _ = preview.currentEpisodes }
        XCTAssertEqual(preview.startedReads, 1)

        // 同一个源再入库一次要带上原来的歌(默认按源整份替换)。
        library.addSongs(alpha + [episode("beta-1", show: "Beta", sourceID: sourceID)])
        await library.waitForPendingIndex()
        let shownWhileReading = preview.currentEpisodes
        XCTAssertEqual(shownWhileReading.map(\.id), ["alpha-1"])
        // 视图跟着目录修订号重画时会再问一次(书的分组可能晚一步到):这里照样每轮问一次。
        await waitUntil { preview.currentEpisodes.count == 2 }
        XCTAssertEqual(preview.episodes.map(\.id), ["alpha-1", "beta-1"])
        XCTAssertGreaterThanOrEqual(preview.startedReads, 2)

        library.updateDisabledSourceIDs([sourceID])
        await library.waitForPendingIndex()
        await waitUntil { preview.currentEpisodes.isEmpty }
        XCTAssertEqual(preview.episodes, [])
    }

    // MARK: - 首页播客那一块(#601)

    private func day(_ value: Double) -> Date { Date(timeIntervalSinceReferenceDate: value * 86_400) }

    /// Audiobookshelf 播客库里的一集:发布日期记在 `dateAdded` 上。
    private func published(_ id: String, show: String, day: Double, sourceID: String = "server") -> Song {
        var song = episode(id, show: show, sourceID: sourceID)
        song.dateAdded = self.day(day)
        return song
    }

    private func libraryShow(_ title: String, day: Double) -> HomeLibraryPodcastShow {
        let id = title.lowercased()
        return HomeLibraryPodcastShow(
            LibraryCatalogPodcastShow(id: id, title: title, episodeCount: 1, newestEpisodeIDs: [id + "-1"]),
            newestEpisode: published(id + "-1", show: title, day: day)
        )
    }

    private func subscribedEpisode(_ id: String, day: Double) throws -> PodcastEpisode {
        PodcastEpisode(
            id: "podcast:" + id, showID: "harbour", guid: id, title: id, publishedAt: self.day(day),
            enclosureURL: try XCTUnwrap(URL(string: "https://example.invalid/\(id).mp3")), firstSeenAt: self.day(day)
        )
    }

    func testHomeLibraryPodcastShowsFollowTheCatalogNewestEpisodeFirst() async throws {
        let library = MusicLibrary(storageDirectory: makeDirectory())
        let sourceID = UUID().uuidString
        let first = [
            published("alpha-new", show: "Alpha", day: 9_300, sourceID: sourceID),
            published("alpha-old", show: "Alpha", day: 9_100, sourceID: sourceID),
            published("beta-1", show: "Beta", day: 9_200, sourceID: sourceID),
        ]
        library.addSongs(first)
        await library.waitForPendingIndex()

        let model = HomeLibraryPodcastShows.shared(for: library)
        XCTAssertTrue(model === HomeLibraryPodcastShows.shared(for: library))
        XCTAssertNil(model.shows, "没读到之前不能当成没有节目,否则首页先闪一下邀请卡")
        await waitUntil { model.follow(); return model.shows?.count == 2 }
        XCTAssertEqual(model.shows?.map(\.title), ["Alpha", "Beta"])
        XCTAssertEqual(model.shows?.map(\.newestEpisode.id), ["alpha-new", "beta-1"])
        XCTAssertEqual(model.shows?.map(\.newestDate), [day(9_300), day(9_200)])
        XCTAssertEqual(model.shows?.map(\.episodeCount), [2, 1])

        // 曲库没变时首页重画多少遍都不再读目录。
        model.follow()
        let reads = model.startedReads
        for _ in 0..<50 { model.follow() }
        XCTAssertEqual(model.startedReads, reads)

        // 另一档出了更新的一集:重新排到前面。同一个源再入库一次要带上原来的歌(默认按源整份替换)。
        let generation = model.generation
        library.addSongs(first + [published("beta-2", show: "Beta", day: 9_400, sourceID: sourceID)])
        await library.waitForPendingIndex()
        await waitUntil { model.follow(); return model.shows?.first?.newestEpisode.id == "beta-2" }
        XCTAssertEqual(model.shows?.map(\.newestEpisode.id), ["beta-2", "alpha-new"])
        XCTAssertGreaterThan(model.generation, generation)

        library.updateDisabledSourceIDs([sourceID])
        await library.waitForPendingIndex()
        await waitUntil { model.follow(); return model.shows?.isEmpty == true }
        XCTAssertEqual(model.shows, [])
    }

    func testHomePodcastShelfShowsLibraryShowsAndInvitesOnlyWhenThereIsNothing() throws {
        func shelf(_ latest: [PodcastEpisode], subscribed: Bool, _ shows: [HomeLibraryPodcastShow]?, limit: Int = 10) -> HomePodcastShelf {
            HomePodcastShelf(
                latest: latest, subscriptionsLoaded: true, hasSubscriptions: subscribed, libraryShows: shows, limit: limit
            )
        }
        let shows = [libraryShow("Alpha", day: 9_300), libraryShow("Beta", day: 9_100)]

        let libraryOnly = shelf([], subscribed: false, shows)
        XCTAssertEqual(libraryOnly.content, .cards)
        XCTAssertEqual(libraryOnly.cards.map(\.id), ["library:alpha", "library:beta"])
        XCTAssertEqual(shelf([], subscribed: false, []).content, .invitation)
        XCTAssertEqual(shelf([], subscribed: false, nil).content, .loading)
        XCTAssertEqual(shelf([], subscribed: true, []).content, .caughtUp)

        let latest = try [subscribedEpisode("tide", day: 9_400), subscribedEpisode("drift", day: 9_200)]
        let both = shelf(latest, subscribed: true, shows)
        XCTAssertEqual(
            both.cards.map(\.id),
            ["episode:podcast:tide", "library:alpha", "episode:podcast:drift", "library:beta"]
        )
        guard case .episode(_, let continuing)? = both.cards.first else { return XCTFail("第一张应当是订阅的单集") }
        XCTAssertEqual(continuing.map(\.id), ["podcast:drift"])
        XCTAssertEqual(shelf(latest, subscribed: true, shows, limit: 3).cards.count, 3)
    }

    func testFreeformPodcastBlockListsLibraryShowsAndRefreshesOnceTheyAreRead() async throws {
        let shows = [libraryShow("Alpha", day: 9_300), libraryShow("Beta", day: 9_100)]
        let items = HomeFreeformDataResolver.podcastItems(subscribed: [], library: shows, limit: 4, tintHex: nil)
        XCTAssertEqual(items.map(\.title), ["Alpha", "Beta"])
        XCTAssertEqual(items.first?.coverSongs.map(\.id), ["alpha-1"])
        guard case .libraryPodcastShow(let showID)? = items.first?.payload else { return XCTFail("点开应当进资料库节目") }
        XCTAssertEqual(showID, "alpha")

        let subscribed = try (1...6).map { index in
            PodcastShow(
                id: "show-\(index)", feedURL: try XCTUnwrap(URL(string: "https://example.invalid/\(index).xml")),
                title: "Harbour \(index)", subscribedAt: day(9_000)
            )
        }
        let shared = HomeFreeformDataResolver.podcastItems(subscribed: subscribed, library: shows, limit: 6, tintHex: nil)
        XCTAssertEqual(shared.map(\.id), (1...4).map { "podcast:show-\($0)" } + ["libraryPodcast:alpha", "libraryPodcast:beta"])

        // 区块按这个串决定要不要重新求值:资料库节目读好时必须变,否则停在读到之前的空块上。
        let library = MusicLibrary(storageDirectory: makeDirectory())
        library.addSongs([published("alpha-1", show: "Alpha", day: 9_300)])
        await library.waitForPendingIndex()
        let block = HomeFreeformBlock(source: .dynamicFeed(.podcasts))
        let before = HomeFreeformDataResolver.podcastRevision(for: block, library: library)
        let model = HomeLibraryPodcastShows.shared(for: library)
        await waitUntil { model.follow(); return model.shows?.isEmpty == false }
        XCTAssertNotEqual(HomeFreeformDataResolver.podcastRevision(for: block, library: library), before)
        let other = HomeFreeformBlock(source: .dynamicFeed(.audiobooks))
        XCTAssertEqual(HomeFreeformDataResolver.podcastRevision(for: other, library: library), "")
    }

    func testPlaylistListIsFilteredOnceUntilPlaylistsOrHiddenMirrorsChange() async throws {
        let library = MusicLibrary(storageDirectory: makeDirectory())
        library.addSongs([Song(id: "remote", title: "Remote", fileFormat: .mp3, filePath: "/songs/remote.mp3", sourceID: "server-a")])
        await library.waitForPendingIndex()
        let first = library.createPlaylist(name: "First")
        let mirrorID = ServerPlaylistIdentity.playlistID(sourceID: "server-a", serverPlaylistID: "favorites")
        library.ensurePlaylist(id: mirrorID, name: "favorites")
        library.replaceMirrorPlaylistSongs(playlistID: mirrorID, songIDs: ["remote"], coverArtPath: nil)
        let listed = library.playlists
        let before = library.playlistListingMemo.computeCount
        for _ in 0..<50 { XCTAssertEqual(library.playlists, listed) }
        XCTAssertEqual(library.playlistListingMemo.computeCount, before)
        XCTAssertTrue(Set(listed.map(\.id)).isSuperset(of: [first.id, mirrorID]))

        XCTAssertTrue(library.renamePlaylist(id: first.id, to: "Renamed"))
        let renamed = library.playlists
        XCTAssertEqual(renamed.first { $0.id == first.id }?.name, "Renamed")
        let afterRename = library.playlistListingMemo.computeCount
        XCTAssertGreaterThan(afterRename, before)
        for _ in 0..<10 { XCTAssertEqual(library.playlists, renamed) }
        XCTAssertEqual(library.playlistListingMemo.computeCount, afterRename)

        library.hideMirrorPlaylist(id: mirrorID)
        let afterHide = Set(library.playlists.map(\.id))
        XCTAssertTrue(afterHide.contains(first.id))
        XCTAssertFalse(afterHide.contains(mirrorID))
        XCTAssertGreaterThan(library.playlistListingMemo.computeCount, afterRename)
        let hidden = try XCTUnwrap(library.hiddenMirrorPlaylists(forSourceID: "server-a").first)
        library.restoreHiddenMirrorPlaylist(hidden)
        XCTAssertTrue(Set(library.playlists.map(\.id)).contains(mirrorID))
    }
}
