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
        let visible = PlaylistHiddenState.shared
            .visible(([liked] + created).filter { $0.id != MusicLibrary.likedSongsPlaylistID })
            .sorted { $0.updatedAt > $1.updatedAt }
            .prefix(HomeView.playlistPoolLimit)
        XCTAssertEqual(visible.count, 30)
        XCTAssertEqual(visible.first?.name, "Playlist 35")
        XCTAssertEqual(visible.last?.name, "Playlist 6")
        XCTAssertFalse(visible.contains { $0.id == MusicLibrary.likedSongsPlaylistID })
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
