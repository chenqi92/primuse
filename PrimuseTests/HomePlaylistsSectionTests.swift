import PrimuseKit
import SwiftUI
import UIKit
import XCTest
@testable import Primuse

@MainActor
final class HomePlaylistsSectionTests: LibraryReleasedTwinTestCase {
    override func tearDown() async throws {
        for library in libraries {
            await library.stopCatalogMirror()
            library.catalogHost?.mirror.caughtUpCatalog?.close()
        }
        libraries = []
        try await super.tearDown()
    }

    func testPlaylistPoolLimitMatchesConfiguredUpperBoundAndExcludesLikedPlaylist() {
        XCTAssertEqual(
            HomeView.playlistPoolLimit,
            HomeSectionLayoutPolicy.itemCountRange(for: .playlists)?.upperBound
        )
        XCTAssertEqual(HomeView.playlistPoolLimit, 30)

        var created: [Playlist] = []
        for index in 1...35 {
            var playlist = Playlist(name: "Playlist \(index)")
            playlist.updatedAt = Date(timeIntervalSince1970: 1_700_000_000 + Double(index))
            created.append(playlist)
        }
        let liked = Playlist(id: MusicLibrary.likedSongsPlaylistID, name: "Liked")
        let visible = HomeView.homePlaylistTiles([liked] + created, order: .dateUpdated) { _ in 0 }.map(\.playlist)
        XCTAssertEqual(visible.count, 30)
        XCTAssertEqual(visible.first?.name, "Playlist 35")
        XCTAssertEqual(visible.last?.name, "Playlist 6")
        XCTAssertFalse(visible.contains { $0.id == MusicLibrary.likedSongsPlaylistID })
    }

    /// 首页歌单跟歌单页同一个排序方式:自定义顺序不重排,其余几种和歌单页一样排,歌曲数取首页卡片上的数。
    func testHomePlaylistsFollowThePlaylistPageOrder() {
        func playlist(_ name: String, created: Double, updated: Double) -> Playlist {
            var playlist = Playlist(name: name)
            playlist.createdAt = Date(timeIntervalSince1970: created)
            playlist.updatedAt = Date(timeIntervalSince1970: updated)
            return playlist
        }
        // 自定义顺序里 Charlie 排第一;三张里 Bravo 最近更新(服务端同步过),Alpha 最早建、歌最多。
        let charlie = playlist("Charlie", created: 300, updated: 400)
        let alpha = playlist("Alpha", created: 100, updated: 500)
        let bravo = playlist("Bravo", created: 200, updated: 900)
        let listed = [charlie, alpha, bravo]
        let counts = [charlie.id: 5, alpha.id: 40, bravo.id: 12]
        func names(_ order: PlaylistListOrder) -> [String] {
            HomeView.homePlaylistTiles(listed, order: order) { counts[$0] ?? 0 }.map(\.playlist.name)
        }

        XCTAssertEqual(names(.custom), ["Charlie", "Alpha", "Bravo"])
        XCTAssertEqual(names(.name), ["Alpha", "Bravo", "Charlie"])
        XCTAssertEqual(names(.dateAdded), ["Charlie", "Bravo", "Alpha"])
        XCTAssertEqual(names(.dateUpdated), ["Bravo", "Alpha", "Charlie"])
        XCTAssertEqual(names(.songCount), ["Alpha", "Bravo", "Charlie"])
        XCTAssertEqual(
            HomeView.homePlaylistTiles(listed, order: .songCount) { counts[$0] ?? 0 }.map(\.songCount),
            [40, 12, 5]
        )
    }

    func testSongCountOrderWaitsForVisibleCountsIncludingActualZero() async throws {
        let songs = Self.fixture(prefix: "home-sort")
        let (library, _) = try makeTwin("home-sort", songs: songs)
        let one = library.createPlaylist(name: "One", songIDs: [songs[0].id])
        let empty = library.createPlaylist(name: "Empty")
        let two = library.createPlaylist(name: "Two", songIDs: [songs[0].id, songs[1].id])
        await library.waitForCatalogMirror()
        library.playlistVisibleSummaries.removeAll()
        let listed = [one, empty, two]
        XCTAssertEqual(library.songCount(forPlaylist: empty.id), 0)
        let pending = HomeView.PlaylistSection(listed, library: library, order: .songCountFewest)
        XCTAssertTrue(pending.tiles.isEmpty)
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline && !pending.needsRefresh(library, order: .songCountFewest) {
            try await Task.sleep(for: .milliseconds(20))
        }
        let ascending = HomeView.PlaylistSection(listed, library: library, order: .songCountFewest)
        XCTAssertEqual(ascending.tiles.map(\.id), [empty.id, one.id, two.id])
        XCTAssertEqual(ascending.tiles.map(\.songCount), [0, 1, 2])
        XCTAssertFalse(ascending.needsRefresh(library, order: .songCountFewest))
        XCTAssertTrue(ascending.needsRefresh(library, order: .songCount))
        let descending = HomeView.PlaylistSection(listed, library: library, order: .songCount)
        XCTAssertEqual(descending.tiles.map(\.id), [two.id, one.id, empty.id])
    }

    func testFreeformPlaylistsRespectEmptyAndPreviouslyVisibleSnapshots() async throws {
        let (library, _) = try makeTwin("home-hidden", songs: Self.fixture(prefix: "home-hidden"))
        let first = library.createPlaylist(name: "First")
        let second = library.createPlaylist(name: "Second")
        let liked = Playlist(id: MusicLibrary.likedSongsPlaylistID, name: "Liked")
        let block = HomeFreeformBlock(id: "lists", displayStyle: .verticalList, source: .dynamicFeed(.allPlaylists))
        func names(_ snapshot: HomeFreeformSnapshotContext) async -> [String] {
            let result = await HomeFreeformDataResolver.resolve(
                block: block, library: library, snapshot: snapshot, books: nil,
                radioStore: AppServices.shared.radioStationsStore
            )
            return result.items.map(\.title)
        }
        var snapshot = HomeFreeformSnapshotContext()
        snapshot.playlists = [second, first, liked].map { .init(playlist: $0, songCount: 0) }
        let before = await names(snapshot)
        XCTAssertEqual(before, ["Second", "First"])
        let references = [second, first].map { PlaylistGrouping.reference(id: $0.id) }
        defer { PlaylistHiddenState.shared.setHidden(false, references) }
        PlaylistHiddenState.shared.setHidden(true, [references[0]])
        let partial = await names(snapshot)
        XCTAssertEqual(partial, ["First"])
        PlaylistHiddenState.shared.setHidden(true, references)
        let stale = await names(snapshot)
        let refreshed = await names(.init(iosSnapshot: HomeView.HomeSnapshot()))
        XCTAssertTrue(stale.isEmpty)
        XCTAssertTrue(refreshed.isEmpty)
    }

    /// 播放队列里同一首能排好几次。存成歌单只留第一次的位置,已经存坏的老歌单也不能让首页闪退。
    func testQueueWithRepeatedSongsSavedAsPlaylistKeepsTheFreeformHomeWorking() async throws {
        let (library, _) = try makeTwin("home-repeats", songs: Self.fixture(prefix: "home-repeats"))
        let ids = ["home-repeats-blue-1", "home-repeats-blue-2", "home-repeats-blue-3"]
        let queue = [ids[0], ids[1], ids[0], ids[2], ids[1]]
        let playlist = library.createPlaylist(name: "Queue")
        library.replacePlaylistSongs(playlistID: playlist.id, songIDs: queue)
        await library.waitForCatalogMirror()
        XCTAssertEqual(library.rawSongIDs(forPlaylist: playlist.id), ids)

        var snapshot = HomeFreeformSnapshotContext()
        snapshot.playlists = [.init(playlist: playlist, songCount: ids.count)]
        for source in [HomeFreeformBlockSource.dynamicFeed(.allPlaylists), .playlist(playlistID: playlist.id, playlistName: "Queue")] {
            let resolved = await HomeFreeformDataResolver.resolve(
                block: HomeFreeformBlock(id: "lists", displayStyle: .verticalList, source: source),
                library: library, snapshot: snapshot, books: nil, radioStore: AppServices.shared.radioStationsStore
            )
            XCTAssertFalse(resolved.items.isEmpty)
        }
        let songs = await HomeFreeformDataResolver.materializeSongs(ids: queue, library: library)
        XCTAssertEqual(songs.map(\.id), queue)
    }

    func testHomePlaylistsSectionRendersViewAllLinkAndNavigatesToPlaylistList() async throws {
        let suite = "HomePlaylistsNav-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let (_, frozenDirectory) = try await launchFixture("home-playlists", songs: Self.fixture(prefix: "hp"))
        let library = await launch(frozenDirectory, unloaded: false)
        try await waitUntilReady(library)
        _ = library.createPlaylist(name: "Morning Jazz", songIDs: ["hp-blue-1"])
        _ = library.createPlaylist(name: "Night Synth")
        await library.waitForPendingIndex()
        await library.waitForCatalogMirror()

        let sources = SourcesStore(storageDirectoryURL: frozenDirectory.appendingPathComponent("sources", isDirectory: true))
        sources.add(MusicSource(id: Self.sourceA, name: "Fixture A", type: .local))

        let player = AudioPlayerService(
            library: library,
            playbackSettings: PlaybackSettingsStore(defaults: defaults),
            playbackSessionStore: PlaybackSessionStore(url: frozenDirectory.appendingPathComponent("session.json")),
            activateAudioSession: { _ in }
        )
        let cache = HomeInitialSnapshotCacheStore(directory: frozenDirectory, defaultsSuite: suite)

        defaults.set(false, forKey: "primuse.home.showHero")
        defaults.set(PlaylistListOrder.name.rawValue, forKey: PlaylistListOrder.storageKey)
        defaults.set(HomeSectionConfiguration.encode([.playlists]), forKey: HomeSectionConfiguration.orderKey)
        defaults.set(true, forKey: "primuse.home.showPlaylists")
        for key in [
            "primuse.home.showContinueSpaces",
            ListeningIntentService.homeVisibilityKey,
            AlbumRecommendationService.homeVisibilityKey,
            "primuse.home.showContinueListening",
            "primuse.home.showRadio",
            "primuse.home.showBooksInProgress",
            "primuse.home.showAudiobooks",
            "primuse.home.showPodcasts",
            "primuse.home.showQuickAccess",
            "primuse.home.showFolders",
            "primuse.home.showListeningRanking",
            "primuse.home.showForYou",
            "primuse.home.showMusicVideos",
            "primuse.home.showTopArtists",
            "primuse.home.showRecentlyAdded",
            "primuse.home.showRecentlyAddedSongs",
            "primuse.home.showStatsGlimpse",
        ] {
            defaults.set(false, forKey: key)
        }

        let model = HomeView.Model()
        let services = AppServices.shared
        func makeRoot(phase: ScenePhase) -> some View {
            HomeView(model: model, openLibrarySongs: {}, initialSnapshotCache: cache)
                .environment(library)
                .environment(sources)
                .environment(player)
                .environment(RadioStationsStore(storeURL: frozenDirectory.appendingPathComponent("radio.json")))
                .environment(services.sourceManager)
                .environment(services.scanService)
                .environment(services.metadataBackfill)
                .environment(services.scraperService)
                .environment(services.scraperSettingsStore)
                .environment(services.themeService)
                .environment(services.batchRemoval)
                .environment(services.musicIntelligence)
                .environment(services.playbackSettingsStore)
                .environment(services.coverTintProvider)
                .environment(services.updateChecker)
                .environment(services.appleMusic)
                .environment(\.appNavigationMode, .standard)
                .environment(\.scenePhase, phase)
                .defaultAppStorage(defaults)
        }

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let originalWindow = scene.windows.first(where: \.isKeyWindow)
        let window = AccessibilityTreeForTests.makeWindow(in: scene)
        let host = UIHostingController(rootView: makeRoot(phase: .inactive))
        host.safeAreaRegions = []
        window.rootViewController = host
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.makeKeyAndVisible()
        host.view.frame = window.bounds
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            originalWindow?.makeKeyAndVisible()
        }

        try await Task.sleep(for: .milliseconds(100))
        host.rootView = makeRoot(phase: .active)
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()

        var viewAllElement: NSObject?
        let findDeadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < findDeadline {
            host.view.layoutIfNeeded()
            if let found = Self.findElement(in: host.view, identifier: "home.playlists.viewAll") {
                viewAllElement = found
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }

        let discovered = Self.allAccessibilityIdentifiers(in: host.view)
        let link = try XCTUnwrap(
            viewAllElement,
            "Home playlists section header should expose home.playlists.viewAll; prepared=\(model.isPrepared) hasContent=\(model.snapshot.hasContent) playlists=\(model.snapshot.playlists.count) ids=\(discovered)"
        )
        XCTAssertTrue(link.accessibilityActivate(), "Activating home.playlists.viewAll should trigger navigation")

        let pushDeadline = ContinuousClock.now + .seconds(4)
        while ContinuousClock.now < pushDeadline {
            if let nav = Self.navigationController(in: host), nav.viewControllers.count == 2 {
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(
            Self.navigationController(in: host)?.viewControllers.count,
            2,
            "Tapping view-all on Home playlists section should push the playlists page"
        )

        // iPad 侧栏会重建首页视图，但沿用上一次的 Model。
        window.rootViewController = nil
        XCTAssertEqual(model.snapshot.playlists.map(\.playlist.name), ["Kept", "Morning Jazz", "Night Synth"])
        defaults.set(PlaylistListOrder.nameDescending.rawValue, forKey: PlaylistListOrder.storageKey)
        let returned = UIHostingController(rootView: makeRoot(phase: .active))
        window.rootViewController = returned
        let expected = ["Night Synth", "Morning Jazz", "Kept"]
        let deadline = ContinuousClock.now + .seconds(3)
        while ContinuousClock.now < deadline && model.snapshot.playlists.map(\.playlist.name) != expected {
            returned.view.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(model.snapshot.playlists.map(\.playlist.name), expected)
    }

    private static func navigationController(in controller: UIViewController) -> UINavigationController? {
        if let navigation = controller as? UINavigationController { return navigation }
        return controller.children.lazy.compactMap { navigationController(in: $0) }.first
    }

    private static func findElement(in root: NSObject, identifier: String) -> NSObject? {
        allAccessibilityObjects(in: root).first {
            $0.responds(to: NSSelectorFromString("accessibilityIdentifier"))
                && ($0.value(forKey: "accessibilityIdentifier") as? String) == identifier
        }
    }

    private static func allAccessibilityIdentifiers(in root: NSObject) -> [String] {
        allAccessibilityObjects(in: root).compactMap {
            guard $0.responds(to: NSSelectorFromString("accessibilityIdentifier")),
                  let id = $0.value(forKey: "accessibilityIdentifier") as? String,
                  !id.isEmpty else { return nil }
            return id
        }
    }

    private static func allAccessibilityObjects(in root: NSObject) -> [NSObject] {
        var result: [NSObject] = []
        var seen = Set<ObjectIdentifier>()
        func visit(_ object: NSObject) {
            guard seen.insert(ObjectIdentifier(object)).inserted else { return }
            result.append(object)
            let count = object.accessibilityElementCount()
            if count > 0, count < 500 {
                for index in 0..<count {
                    if let child = object.accessibilityElement(at: index) as? NSObject { visit(child) }
                }
            }
            if let view = object as? UIView {
                for subview in view.subviews { visit(subview) }
            }
        }
        visit(root)
        return result
    }
}
