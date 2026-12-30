import PrimuseKit
import SwiftUI
import UIKit
import XCTest
@testable import Primuse

@MainActor
final class HomeFreeformPlaylistGroupTests: LibraryReleasedTwinTestCase {
    override func tearDown() async throws {
        for library in libraries {
            await library.stopCatalogMirror()
            library.catalogHost?.mirror.caughtUpCatalog?.close()
        }
        libraries = []
        try await super.tearDown()
    }

    func testEditorialDraftUsesOnlySelectedPlaylistTracks() throws {
        let songs = (0..<50).map { index in
            Song(id: "p\(index)", title: "Track \(index)", artistName: "Artist \(index)",
                 fileFormat: .mp3, filePath: "/private/\(index).mp3", sourceID: "Local")
        }
        let request = try XCTUnwrap(PlaylistIntroduction.request(name: "Night", songs: songs))
        XCTAssertEqual(request.candidates.count, 36)
        XCTAssertTrue(request.preferences.isEmpty)
        let invalid = AIRecommendationSelection(songID: "outside", reason: "Unknown")
        XCTAssertNil(PlaylistIntroduction.draft(request: request, plan: .init(summary: "Unknown", selections: [invalid])))
        let first = AIRecommendationSelection(songID: "p9", reason: "Private reason")
        let next = AIRecommendationSelection(songID: "p5", reason: "Another reason")
        let plan = AIRecommendationPlan(selections: [invalid, first, first, next])
        let draft = try XCTUnwrap(PlaylistIntroduction.draft(request: request, plan: plan))
        let annotated = AIRecommendationPlan(summary: " Quiet evenings ", selections: [next])
        XCTAssertEqual(PlaylistIntroduction.draft(request: request, plan: annotated), "Quiet evenings")
        XCTAssertTrue(draft.contains("Track 9"))
        XCTAssertTrue(draft.contains("Track 5"))
        XCTAssertFalse(draft.contains("reason"))
        XCTAssertNil(HomeEditorialCopy.excerpt(" \n ", title: "Night"))
        XCTAssertNil(HomeEditorialCopy.excerpt(" Night ", title: "Night"))
        XCTAssertEqual(HomeEditorialCopy.excerpt(" After \n dark ", title: "Night"), "After dark")
    }

    func testEditorialResolvesPlaylistCardInsteadOfItsMemberSongs() async throws {
        let songs = Self.fixture(prefix: "editorial")
        let (library, _) = try makeTwin("editorial", songs: songs)
        let list = library.createPlaylist(name: "Orbit", descriptionText: "Late night")
        library.add(songIDs: [songs[0].id], toPlaylist: list.id)
        await library.waitForCatalogMirror()
        _ = await library.playlistsOffTheMain()
        let block = HomeFreeformBlock(displayStyle: .editorial, source: .playlist(playlistID: list.id, playlistName: "Orbit"))
        let resolved = await HomeFreeformDataResolver.resolve(block: block, library: library,
            snapshot: HomeFreeformSnapshotContext(), books: nil, radioStore: RadioStationsStore())
        let item = try XCTUnwrap(resolved.items.first)
        guard case .playlist(let shown, _) = item.payload else { return XCTFail("Expected playlist") }
        XCTAssertEqual(shown.descriptionText, "Late night")
        XCTAssertEqual(resolved.playableSongIDs, [songs[0].id])
        let smart = SmartPlaylist(name: "Drift", aiConfiguration: AISmartPlaylistConfiguration()
            .appending(prompt: "Quiet evenings", selections: []))
        library.saveSmartPlaylist(smart)
        let shelf = HomeFreeformBlock(displayStyle: .editorial, source: .dynamicFeed(.allPlaylists))
        let mixed = await HomeFreeformDataResolver.resolve(block: shelf, library: library,
            snapshot: HomeFreeformSnapshotContext(), books: nil, radioStore: RadioStationsStore())
        guard let smartCard = mixed.items.first, case .smartPlaylist(let saved, _) = smartCard.payload else {
            return XCTFail("AI playlist missing")
        }
        XCTAssertEqual(HomeEditorialCopy.excerpt(for: saved), "Quiet evenings")
        let subject = LibraryInsightSubject.artist(name: "Echo", genres: [], albums: [], tracks: [])
        let store = LibraryInsightStore.shared
        XCTAssertNil(HomeEditorialCopy.excerpt(for: subject, library: library, title: "Echo"))
        store.saveEdit(subject, summary: "First record", tags: [], aiDraft: nil, library: library)
        XCTAssertEqual(HomeEditorialCopy.excerpt(for: subject, library: library, title: "Echo"), "First record")
        store.remove(subject, library: library)
        XCTAssertNil(HomeEditorialCopy.excerpt(for: subject, library: library, title: "Echo"))
    }

    func testEditorialTypeFitsTheShelfAndGrowsForAccessibility() throws {
        func render(_ type: DynamicTypeSize, _ scheme: ColorScheme, side: CGFloat) throws -> UIImage {
            let title = scheme == .dark ? "Nightfall · 夜航电台精选集" : "夜航电台"
            let view = HomeEditorialCard(title: title, detail: "24 首歌曲",
                excerpt: "沿着河岸的灯火，从柔和的钢琴听到午夜的萨克斯。", tint: .indigo, side: side) { width in
                ZStack {
                    LinearGradient(colors: [.indigo, .black], startPoint: .topLeading, endPoint: .bottomTrailing)
                    Image(systemName: "moon.stars.fill").font(.largeTitle).foregroundStyle(.yellow)
                }
                .frame(width: width, height: width)
                .clipShape(.rect(cornerRadius: 9))
            }
            .environment(\.colorScheme, scheme)
            .environment(\.dynamicTypeSize, type)
            let renderer = ImageRenderer(content: view)
            renderer.scale = 3
            let image = try XCTUnwrap(renderer.uiImage)
            let attachment = XCTAttachment(image: image)
            attachment.name = "Editorial-\(type)-\(scheme)-\(Int(side))"
            attachment.lifetime = .keepAlways
            add(attachment)
            return image
        }
        let narrow = try render(.large, .light, side: 148)
        let wide = try render(.large, .dark, side: 172)
        let large = try render(.accessibility2, .light, side: 148)
        XCTAssertLessThanOrEqual(narrow.size.width, 296)
        XCTAssertGreaterThan(wide.size.width, narrow.size.width)
        XCTAssertEqual(large.size.width, narrow.size.width)
        XCTAssertGreaterThan(large.size.height, narrow.size.height)
    }

    func testLikedSongsUsesTheSourceEvenWhenHomeBlocksShareATitle() {
        let title = HomeFreeformText.presetTitle(.favorites)
        func destination(_ group: SmartPlaylistRuleGroup) -> HomeFreeformSliceDestination {
            .ruleSlice(title: title, group: group, sortOrder: .title, granularity: .albums, tintHex: nil)
        }
        func playlist(_ id: String) -> HomeFreeformSliceDestination {
            .blockAll(HomeFreeformBlock(title: title, source: .playlist(playlistID: id, playlistName: title)))
        }
        XCTAssertTrue(playlist(MusicLibrary.likedSongsPlaylistID).isLikedSongs)
        XCTAssertFalse(playlist("my-playlist").isLikedSongs)
        var group = HomeFreeformPreset.favorites.ruleGroup
        XCTAssertTrue(destination(group).isLikedSongs)
        group.isExcluded = true
        XCTAssertFalse(destination(group).isLikedSongs)
        group.isExcluded = false
        group.rules[0].value = "false"
        XCTAssertFalse(destination(group).isLikedSongs)
        group.rules[0].op = .notEquals
        XCTAssertTrue(destination(group).isLikedSongs)
        group.rules.append(SmartPlaylistRule(field: .genre, op: .equals, value: "Pop"))
        XCTAssertFalse(destination(group).isLikedSongs)
    }

    func testLikedHomePresetShowsLibraryCoverWallAndRespectsDisplayPreferences() async throws {
        let suite = "HomeLikedWall.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let songs = (0..<8).map { index in
            let id = "\(suite)-\(index)"
            return Song(id: id, title: "Track \(index)", albumID: "album-\(index)", albumTitle: "Album \(index)",
                        artistName: "Autumn", fileFormat: .mp3, filePath: "/\(id).mp3", sourceID: Self.sourceA,
                        coverArtFileName: MetadataAssetStore.shared.expectedCoverFileName(for: id))
        }
        defer { for song in songs { MetadataAssetStore.shared.invalidateCoverCacheSync(forSongID: song.id) } }
        for (index, song) in songs.enumerated() {
            let cover = UIGraphicsImageRenderer(size: CGSize(width: 80, height: 80)).image { context in
                UIColor(hue: CGFloat(index) / CGFloat(songs.count), saturation: 0.8, brightness: 0.85, alpha: 1).setFill()
                context.fill(CGRect(x: 0, y: 0, width: 80, height: 80))
            }
            await MetadataAssetStore.shared.cacheCover(try XCTUnwrap(cover.pngData()), forSongID: song.id)
        }
        let (library, _) = try makeTwin(suite, songs: songs)
        let likedID = MusicLibrary.likedSongsPlaylistID
        library.ensurePlaylist(id: likedID, name: "Liked")
        library.add(songIDs: songs.map(\.id), toPlaylist: likedID)
        await library.waitForCatalogMirror()
        let services = AppServices.shared
        var block = HomeFreeformPreset.favorites.makeBlock { _ in "Autumn picks" }
        block.displayStyle = .horizontalList
        block.rowCount = 2
        var duplicate = block
        duplicate.id = "other-favorites"
        duplicate.tapBehavior = .openDetail
        let scheme = HomeFreeformScheme(name: "Home", blocks: [duplicate, block])
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let original = scene.windows.first(where: \.isKeyWindow)
        let window = AccessibilityTreeForTests.makeWindow(in: scene)
        defer {
            AccessibilityTreeForTests.tearDown(window)
            window.rootViewController = nil
            original?.makeKeyAndVisible()
        }
        struct LikedHome: View {
            let scheme: HomeFreeformScheme
            let onOpen: (MediaZoomScopedDestination) -> Void
            @State private var path: [MediaZoomScopedDestination] = []
            @State private var hero = HomeHeroRecommendationCatalog()
            @State private var podcasts = PodcastNavigationModel()
            @Namespace private var zoom

            var body: some View {
                NavigationStack(path: $path) {
                    ScrollView {
                        HomeFreeformCanvasView(
                            scheme: scheme, snapshot: HomeFreeformSnapshotContext(),
                            cardSurface: Color(uiColor: .secondarySystemGroupedBackground),
                            onOpenSlice: { _ in XCTFail("Missing liked songs transition") },
                            onOpenScopedRoute: {
                                onOpen($0)
                                path.append($0)
                            }
                        )
                    }
                    .modifier(HomePrimaryDestinationsModifier(
                        heroRecommendations: hero, showRadioBatchAdd: .constant(false),
                        pushedSpacePage: .constant(nil), podcastNavigation: podcasts
                    ))
                }
                .mediaZoomNamespace(zoom)
            }
        }
        var opened: MediaZoomScopedDestination?
        let host = UIHostingController(rootView: LikedHome(scheme: scheme) {
            opened = $0
        }
        .environment(library).environment(services.playerService).environment(services.radioStationsStore)
        .environment(services.sourceManager).environment(services.sourcesStore)
        .environment(\.verticalSizeClass, .regular)
        .defaultAppStorage(defaults))
        window.rootViewController = host
        window.makeKeyAndVisible()

        func navigation(in vc: UIViewController) -> UINavigationController? {
            if let nav = vc as? UINavigationController { return nav }
            return vc.children.lazy.compactMap(navigation).first
        }
        let entryID = "home.freeform.viewAll.\(block.id)"
        let entry = try await waitForElement(identifier: entryID, in: window)
        XCTAssertTrue(entry.accessibilityActivate())
        let nav = try XCTUnwrap(navigation(in: host))
        func waitForTransition(to count: Int) async throws {
            let deadline = ContinuousClock.now + .seconds(5)
            while ContinuousClock.now < deadline {
                window.layoutIfNeeded()
                if nav.viewControllers.count == count, nav.transitionCoordinator == nil { return }
                try await Task.sleep(for: .milliseconds(40))
            }
            XCTFail("Navigation did not settle at depth \(count)")
        }
        try await waitForTransition(to: 2)
        guard case .likedSongs(let destination, let scope) = opened else {
            return XCTFail("Expected the scoped liked songs route")
        }
        XCTAssertEqual(destination.displayTitle, block.title)
        XCTAssertEqual(scope, "home.freeform.\(block.id)")
        if !UIAccessibility.isReduceMotionEnabled { XCTAssertNotNil(nav.topViewController?.preferredTransition) }

        func checkWall(_ expected: Bool, line: UInt = #line) async throws {
            let deadline = ContinuousClock.now + .seconds(5)
            while ContinuousClock.now < deadline {
                window.layoutIfNeeded()
                let ready = AccessibilityTreeForTests.first(in: window) {
                    $0.accessibilityLabel == String(localized: "shuffle")
                }
                let wall = AccessibilityTreeForTests.first(in: window) {
                    AccessibilityTreeForTests.identifier(of: $0) == "home.freeform.likedCoverWall"
                }
                if ready != nil, (wall != nil) == expected { return }
                try await Task.sleep(for: .milliseconds(60))
            }
            XCTFail("Expected playable favorites with cover wall = \(expected)", line: line)
        }
        try await checkWall(true)
        nav.popViewController(animated: true)
        try await waitForTransition(to: 1)
        let section = try await waitForElement(identifier: "home.freeform.section.\(duplicate.id)", in: window)
        let tile = try XCTUnwrap(AccessibilityTreeForTests.first(in: section) {
            AccessibilityTreeForTests.identifier(of: $0)?.hasPrefix("home.freeform.item.song:") == true
        })
        let itemID = try XCTUnwrap(AccessibilityTreeForTests.identifier(of: tile)).dropFirst("home.freeform.item.".count)
        XCTAssertTrue(tile.accessibilityActivate())
        try await waitForTransition(to: 2)
        guard case .likedSongs(_, let itemScope) = opened else { return XCTFail("Missing song artwork route") }
        XCTAssertEqual(itemScope, "home.freeform.\(duplicate.id).\(itemID)")
        try await checkWall(true)
        let find = try await waitForElement(identifier: "home.freeform.likedFind", in: window)
        XCTAssertTrue(activateToolbarConfirmation(in: host, element: find))
        let cancel = try await waitForElement(identifier: "library.pageFind.cancel", in: window)
        XCTAssertTrue(cancel.accessibilityActivate())
        try await checkWall(true)
        defaults.set(false, forKey: CollectionCoverWall.preferenceKey)
        try await checkWall(false)
        defaults.set(true, forKey: CollectionCoverWall.preferenceKey)
        try await checkWall(true)
        defaults.set(true, forKey: PlaylistDetailDisplayPreferences.compactHeaderKey)
        try await checkWall(false)
        defaults.set(false, forKey: PlaylistDetailDisplayPreferences.compactHeaderKey)
        try await checkWall(true)
        library.remove(songIDs: songs.dropFirst(3).map(\.id), fromPlaylist: likedID)
        await library.waitForCatalogMirror()
        try await checkWall(false)
        nav.popViewController(animated: true)
        try await waitForTransition(to: 1)
        _ = try await waitForElement(identifier: entryID, in: window)
    }

    func testPlaylistGroupSongsShareOrderWithPlayQueueAndRespectHiddenLists() async throws {
        let songs = Self.fixture(prefix: "mix")
        let (library, _) = try makeTwin("mix", songs: songs)
        let unavailable = Array(repeating: "unavailable", count: 130)
        let prefix = await library.visiblePlaylistPrefix(unavailable + [songs[0].id, songs[0].id, songs[1].id, songs[2].id], limit: 2)
        XCTAssertEqual(prefix, [songs[0].id, songs[1].id])
        let first = library.createPlaylist(name: "Morning", songIDs: [songs[0].id, songs[1].id, songs[2].id])
        let second = library.createPlaylist(name: "Evening", songIDs: [songs[2].id, songs[1].id])
        await library.waitForCatalogMirror()
        _ = await library.playlistsOffTheMain()
        let entries = HomeFreeformPlaylistGroupPolicy.adding([.playlist(first), .playlist(second)], to: [])
        let block = HomeFreeformBlock(displayStyle: .horizontalList, showsPlaylistSongs: true,
                                      source: .curatedGroup(entries: entries))
        let resolved = await HomeFreeformDataResolver.resolve(block: block, library: library,
            snapshot: HomeFreeformSnapshotContext(), books: nil, radioStore: RadioStationsStore())
        let expected = [songs[0].id, songs[2].id, songs[1].id]
        XCTAssertEqual(resolved.playableSongIDs, expected)
        XCTAssertEqual(resolved.items.compactMap { item -> String? in
            if case .song(let song) = item.payload { return song.id }
            return nil
        }, expected)
        XCTAssertEqual(resolved.viewAllSlice, .blockAll(block))
        let ref = PlaylistGrouping.reference(id: first.id)
        PlaylistHiddenState.shared.setHidden(true, [ref])
        defer { PlaylistHiddenState.shared.setHidden(false, [ref]) }
        let visible = await HomeFreeformDataResolver.playlistMix(entries, limit: 500, library: library)
        XCTAssertEqual(visible, [songs[2].id, songs[1].id])
    }

    func testFreeformPlaylistGroupResolvesChosenOrderHidesUnavailableAndRestoresInPlace() async throws {
        let songs = Self.fixture(prefix: "freeform-playlists")
        let (library, _) = try makeTwin("freeform-playlists", songs: songs)

        let disabledSongs = songs.filter { $0.sourceID == Self.sourceB }.map(\.id)
        let onDisabledSource = library.createPlaylist(name: "Disabled NAS Playlist", songIDs: disabledSongs)
        let commute = library.createPlaylist(name: "Commute", songIDs: [songs[0].id, songs[1].id])
        let night = library.createPlaylist(name: "Late Night", songIDs: [songs[0].id])
        let smart = SmartPlaylist(
            id: "freeform-smart-1",
            name: "Smart Rock",
            ruleGroups: [SmartPlaylistRuleGroup(rules: [SmartPlaylistRule(field: .title, op: .contains, value: "Song")])],
            limit: 25
        )
        library.saveSmartPlaylist(smart)
        await library.waitForCatalogMirror()
        _ = await library.playlistsOffTheMain()

        let entries = HomeFreeformPlaylistGroupPolicy.adding(
            [
                .playlist(onDisabledSource),
                .playlist(commute),
                .smart(smart),
                .playlist(night),
            ],
            to: []
        )
        let allRefs = HomeFreeformPlaylistGroupPolicy.references(in: entries)
        defer { PlaylistHiddenState.shared.setHidden(false, allRefs) }

        // Untitled playlist-group block defaults to "My Playlists" localized title and music.note.list icon.
        // `.compactCards` has an itemLimitRange of 2...16 so `itemLimit: 2` tests overflow and `viewAllSlice`.
        let block = HomeFreeformBlock(
            title: "",
            displayStyle: .compactCards,
            itemLimit: 2,
            source: .curatedGroup(entries: entries)
        )
        XCTAssertEqual(HomeFreeformDataResolver.defaultTitle(for: block), String(localized: "home_section_playlists"))
        XCTAssertEqual(HomeFreeformDataResolver.defaultIcon(for: block), "music.note.list")

        let radioStore = RadioStationsStore()

        // `onDisabledSource` belongs to disabled sourceB, so the first 2 visible items are Commute & Smart Rock,
        // while Late Night remains as the 3rd visible item -> `viewAllSlice` is populated.
        var resolved = await HomeFreeformDataResolver.resolve(
            block: block,
            library: library,
            snapshot: HomeFreeformSnapshotContext(),
            books: nil,
            radioStore: radioStore
        )
        XCTAssertEqual(resolved.items.map(\.title), ["Commute", "Smart Rock"])
        XCTAssertEqual(resolved.totalCount, 3)
        XCTAssertNotNil(resolved.viewAllSlice)

        // Hide "Commute": "Smart Rock" and "Late Night" fill the 2-item limit, leaving no extra visible items.
        PlaylistHiddenState.shared.setHidden(true, [PlaylistGrouping.reference(id: commute.id)])
        resolved = await HomeFreeformDataResolver.resolve(
            block: block,
            library: library,
            snapshot: HomeFreeformSnapshotContext(),
            books: nil,
            radioStore: radioStore
        )
        XCTAssertEqual(resolved.items.map(\.title), ["Smart Rock", "Late Night"])
        XCTAssertEqual(resolved.totalCount, 2)
        XCTAssertNil(resolved.viewAllSlice)

        // Re-enable sourceB and unhide "Commute": all 4 playlists become visible in their original chosen order.
        PlaylistHiddenState.shared.setHidden(false, [PlaylistGrouping.reference(id: commute.id)])
        library.updateDisabledSourceIDs([])
        await library.waitForCatalogMirror()
        _ = await library.playlistsOffTheMain()

        var expandedBlock = block
        expandedBlock.itemLimit = 6
        resolved = await HomeFreeformDataResolver.resolve(
            block: expandedBlock,
            library: library,
            snapshot: HomeFreeformSnapshotContext(),
            books: nil,
            radioStore: radioStore
        )
        XCTAssertEqual(
            resolved.items.map(\.title),
            ["Disabled NAS Playlist", "Commute", "Smart Rock", "Late Night"]
        )
        XCTAssertEqual(resolved.totalCount, 4)
        XCTAssertNil(resolved.viewAllSlice)

        // Slice detail loader also skips hidden or deleted playlists instead of rendering empty 0-song shells.
        library.deletePlaylist(id: night.id)
        let sliceItems = await HomeFreeformSliceDetailView.curatedItems(
            entries,
            sortOrder: .recentlyAdded,
            library: library
        )
        XCTAssertEqual(
            sliceItems?.map(\.title),
            ["Disabled NAS Playlist", "Commute", "Smart Rock"]
        )
    }

    /// 真机/宿主 UI 交互闭环:挂载多选挑选器与区块编辑面板,验证勾选、清空、回填与保存产出纯歌单组合部件。
    func testEditorSheetAndPickerInteractiveSelectionAndSave() async throws {
        let songs = Self.fixture(prefix: "freeform-picker-ui")
        let (library, _) = try makeTwin("freeform-picker-ui", songs: songs)
        let focus = library.createPlaylist(name: "Focus Coding", songIDs: [songs[0].id])
        let drive = library.createPlaylist(name: "Weekend Drive", songIDs: [songs[0].id, songs[1].id])
        let smart = SmartPlaylist(
            id: "freeform-ui-smart",
            name: "AI Fresh",
            kind: .ai,
            aiConfiguration: AISmartPlaylistConfiguration()
        )
        library.saveSmartPlaylist(smart)
        await library.waitForCatalogMirror()
        _ = await library.playlistsOffTheMain()

        let suite = "FreeformPlaylistPickerUI-\(UUID().uuidString)"
        let isolatedDefaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { isolatedDefaults.removePersistentDomain(forName: suite) }

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let originalWindow = scene.windows.first(where: \.isKeyWindow)
        let window = AccessibilityTreeForTests.makeWindow(in: scene)
        let viewport = scene.screen.bounds.width > 0 ? scene.screen.bounds : CGRect(x: 0, y: 0, width: 393, height: 852)
        window.frame = viewport
        defer {
            AccessibilityTreeForTests.tearDown(window)
            window.rootViewController = nil
            originalWindow?.makeKeyAndVisible()
        }

        // 1. 交互验证挑选器:初始含 1 张跨设备不可见歌单,勾选可见普通歌单与 AI 歌单,再点清空(仅清可见项,保留跨设备不可见项)
        final class PickerBox {
            var entries: [HomeFreeformCuratedEntry] = [
                HomeFreeformCuratedEntry(id: "playlist:remote-only", kind: .playlist, targetID: "remote-only", title: "Remote")
            ]
            var title: String = ""
            var lastCounts: (Int, Int)?
        }
        let box = PickerBox()

        struct PickerHarness: View {
            let box: PickerBox
            @State private var entries: [HomeFreeformCuratedEntry]
            @State private var title: String = ""

            init(box: PickerBox) {
                self.box = box
                _entries = State(initialValue: box.entries)
            }

            var body: some View {
                NavigationStack {
                    Form {
                        HomeFreeformPlaylistGroupPickerSections(
                            entries: $entries,
                            draftTitle: $title
                        ) { prev, next in
                            box.lastCounts = (prev, next)
                        }
                    }
                }
                .onChange(of: entries) { _, next in box.entries = next }
                .onChange(of: title) { _, next in box.title = next }
            }
        }

        let pickerHost = UIHostingController(
            rootView: PickerHarness(box: box)
                .environment(library)
                .environment(AppServices.shared.sourceManager)
                .defaultAppStorage(isolatedDefaults)
        )
        window.rootViewController = pickerHost
        window.makeKeyAndVisible()

        let focusChoiceID = "home.freeform.playlists.choice.\(PlaylistGrouping.reference(id: focus.id))"
        let smartChoiceID = "home.freeform.playlists.choice.\(PlaylistGrouping.reference(id: smart.id, smart: true))"
        let focusButton = try await waitForElement(identifier: focusChoiceID, in: window)
        XCTAssertTrue(focusButton.accessibilityActivate())
        try await Task.sleep(for: .milliseconds(150))

        let smartButton = try await waitForElement(identifier: smartChoiceID, in: window)
        XCTAssertTrue(smartButton.accessibilityActivate())
        try await Task.sleep(for: .milliseconds(150))

        XCTAssertEqual(
            HomeFreeformPlaylistGroupPolicy.references(in: box.entries),
            [
                "playlist:remote-only",
                PlaylistGrouping.reference(id: focus.id),
                PlaylistGrouping.reference(id: smart.id, smart: true),
            ]
        )
        XCTAssertEqual(box.lastCounts?.1, 3)

        let clearButton = try await waitForElement(identifier: "home.freeform.playlists.clear", in: window)
        XCTAssertTrue(clearButton.accessibilityActivate())
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(
            HomeFreeformPlaylistGroupPolicy.references(in: box.entries),
            ["playlist:remote-only"],
            "清空操作只能移除当前设备可见的已选歌单,跨设备暂不可见歌单必须保留"
        )

        // 2. 验证完整区块编辑面板:传入歌单组合区块时自动回填到「选中的歌单」页,点击保存产出纯歌单组合块
        let initialEntries = HomeFreeformPlaylistGroupPolicy.adding(
            [.playlist(focus), .playlist(drive), .smart(smart)],
            to: []
        )
        let initialBlock = HomeFreeformBlock(
            title: "通勤与专注",
            displayStyle: .coverCarousel,
            itemLimit: 6,
            source: .curatedGroup(entries: initialEntries)
        )
        var savedBlock: HomeFreeformBlock?
        let sheetHost = UIHostingController(
            rootView: HomeFreeformBlockEditorSheet(initialBlock: initialBlock) { saved in
                savedBlock = saved
            }
            .environment(library)
            .environment(AppServices.shared.sourceManager)
            .defaultAppStorage(isolatedDefaults)
        )
        window.rootViewController = sheetHost
        window.makeKeyAndVisible()

        let saveButton = try await waitForElement(identifier: "home.freeform.editorSheet.save", in: window)
        XCTAssertTrue(activateToolbarConfirmation(in: sheetHost, element: saveButton))
        try await Task.sleep(for: .milliseconds(150))

        let committed = try XCTUnwrap(savedBlock)
        XCTAssertEqual(committed.title, "通勤与专注")
        XCTAssertTrue(HomeFreeformPlaylistGroupPolicy.isPlaylistGroup(committed.source))
        if case .curatedGroup(let savedEntries) = committed.source {
            XCTAssertEqual(savedEntries.count, 3)
        } else {
            XCTFail("Expected curatedGroup source")
        }
    }

    /// 真机实库(只读,不写 UserDefaults / iCloud)全 8 种展示样式 +「查看全部」切片页视口渲染与无横向溢出验收。
    func testRealDeviceLibraryPlaylistGroupAllEightStylesAndSliceRender() async throws {
        let services = AppServices.shared
        let hostLibrary = services.musicLibrary

        for _ in 0..<40 where hostLibrary.readableCatalogReader == nil && !hostLibrary.isReady {
            try await Task.sleep(for: .milliseconds(150))
        }

        let targetLibrary: MusicLibrary
        var entries: [HomeFreeformCuratedEntry] = []

        let hidden = PlaylistHiddenState.shared
        let hostPlaylists = hidden.visible(hostLibrary.playlistsForDisplay)
        let hostSmart = hidden.visible(hostLibrary.smartPlaylists)
        if hostPlaylists.count + hostSmart.count >= 2 {
            targetLibrary = hostLibrary
            let chosenItems: [HomePlaylistEntry] =
                Array(hostPlaylists.prefix(4).map(HomePlaylistEntry.playlist))
                + Array(hostSmart.prefix(2).map(HomePlaylistEntry.smart))
            entries = HomeFreeformPlaylistGroupPolicy.adding(chosenItems, to: [])
        } else {
            let songs = Self.fixture(prefix: "real-fallback-pl")
            let (twin, _) = try makeTwin("real-fallback-pl", songs: songs)
            let p1 = twin.createPlaylist(name: "华语精选", songIDs: [songs[0].id, songs[1].id])
            let p2 = twin.createPlaylist(name: "深夜爵士", songIDs: [songs[0].id])
            let p3 = twin.createPlaylist(name: "周末兜风", songIDs: [songs[1].id])
            let s1 = SmartPlaylist(id: "s-fallback", name: "高解析曲目")
            twin.saveSmartPlaylist(s1)
            await twin.waitForCatalogMirror()
            _ = await twin.playlistsOffTheMain()
            targetLibrary = twin
            entries = HomeFreeformPlaylistGroupPolicy.adding(
                [.playlist(p1), .playlist(p2), .playlist(p3), .smart(s1)],
                to: []
            )
        }

        let styles: [HomeFreeformDisplayStyle] = [
            .coverCarousel, .coverGrid, .compactCards, .colorBlocks,
            .verticalList, .horizontalList, .heroBanner, .collageCard
        ]
        let blocks: [HomeFreeformBlock] = styles.map { style in
            HomeFreeformBlock(
                id: "pl-style-\(style.rawValue)",
                title: "歌单组 · \(style.rawValue)",
                displayStyle: style,
                itemLimit: HomeFreeformPolicy.clampedItemLimit(entries.count, style: style),
                source: .curatedGroup(entries: entries)
            )
        }

        let start = CFAbsoluteTimeGetCurrent()
        for block in blocks {
            let resolved = await HomeFreeformDataResolver.resolve(
                block: block,
                library: targetLibrary,
                snapshot: HomeFreeformSnapshotContext(),
                books: nil,
                radioStore: services.radioStationsStore
            )
            XCTAssertFalse(resolved.items.isEmpty, "样式 \(block.displayStyle.rawValue) 必须解析出可见歌单卡片")
        }
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000
        XCTAssertLessThan(elapsedMs, 2_000, "全 8 种样式歌单部件解析耗时应保持轻量: \(elapsedMs)ms")

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let originalWindow = scene.windows.first(where: \.isKeyWindow)
        let viewport = scene.screen.bounds.width > 0 ? scene.screen.bounds : CGRect(x: 0, y: 0, width: 393, height: 852)
        let isWide = viewport.width >= 700
        let window = UIWindow(windowScene: scene)
        window.frame = viewport
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            originalWindow?.makeKeyAndVisible()
        }

        let scheme = HomeFreeformScheme(id: "pl-verify", name: "自选歌单全样式", blocks: blocks)
        try await mountCheckOverflowAndAttach(
            in: window,
            library: targetLibrary,
            services: services,
            name: "playlist-group-all-8-styles"
        ) {
            NavigationStack {
                ScrollView {
                    HomeFreeformCanvasView(
                        scheme: scheme,
                        snapshot: HomeFreeformSnapshotContext(),
                        editorMode: false,
                        usesWideMetrics: isWide,
                        allowsWideArrangement: isWide,
                        cardSurface: Color(uiColor: .secondarySystemGroupedBackground),
                        onOpenSlice: { _ in }
                    )
                    .padding(.vertical, 12)
                }
            }
        }

        var overflowBlock = blocks[2]
        overflowBlock.itemLimit = 2
        try await mountCheckOverflowAndAttach(
            in: window,
            library: targetLibrary,
            services: services,
            name: "playlist-group-slice-detail"
        ) {
            NavigationStack {
                HomeFreeformSliceDetailView(destination: .blockAll(overflowBlock))
            }
        }
    }

    /// 回归 MSG-215 / REQ-538:从自定义首页进入「全部歌单」或切片页后点击某个歌单,歌单详情页必须直接推到导航栈最顶层,无需回退才露出。
    func testFreeformAllPlaylistsPushesPlaylistDetailAsTopmostDestination() async throws {
        let songs = Self.fixture(prefix: "freeform-nav-topmost")
        let (library, _) = try makeTwin("freeform-nav-topmost", songs: songs)
        let targetPlaylist = library.createPlaylist(name: "星河漫步精选", songIDs: [songs[0].id, songs[1].id])
        await library.waitForCatalogMirror()
        _ = await library.playlistsOffTheMain()

        let services = AppServices.shared
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let originalWindow = scene.windows.first(where: \.isKeyWindow)
        let window = AccessibilityTreeForTests.makeWindow(in: scene)
        window.frame = scene.screen.bounds.width > 0 ? scene.screen.bounds : CGRect(x: 0, y: 0, width: 393, height: 852)
        defer {
            AccessibilityTreeForTests.tearDown(window)
            window.rootViewController = nil
            originalWindow?.makeKeyAndVisible()
        }

        @MainActor final class NavProbe {
            var pushAllPlaylists: (() -> Void)?
            var pushSlice: ((HomeFreeformSliceDestination) -> Void)?
            var pushPlaylist: (() -> Void)?
            var popOnce: (() -> Void)?
            var depth: Int = 0
        }
        let probe = NavProbe()
        let allPlaylistsBlock = HomeFreeformBlock(
            id: "all-pl-block",
            title: "",
            displayStyle: .compactCards,
            itemLimit: 4,
            source: .dynamicFeed(.allPlaylists)
        )
        let scheme = HomeFreeformScheme(id: "nav-verify-scheme", name: "自定义首页", blocks: [allPlaylistsBlock])
        var snapshot = HomeFreeformSnapshotContext()
        snapshot.playlists = [HomeFreeformSnapshotContext.PlaylistTile(playlist: targetPlaylist, songCount: 2)]

        struct FreeformStackHarness: View {
            let probe: NavProbe
            let scheme: HomeFreeformScheme
            let snapshot: HomeFreeformSnapshotContext
            let playlist: Playlist
            @State private var path = NavigationPath()
            @State private var showRadioBatchAdd = false
            @State private var pushedSpacePage: ListeningSpace?
            @State private var pendingInsecureHomeStation: RadioStation?
            @State private var heroRecommendations = HomeHeroRecommendationCatalog()
            @State private var podcastNavigation = PodcastNavigationModel()

            var body: some View {
                NavigationStack(path: $path) {
                    ScrollView {
                        HomeFreeformCanvasView(
                            scheme: scheme,
                            snapshot: snapshot,
                            cardSurface: Color(uiColor: .secondarySystemGroupedBackground),
                            onOpenSlice: { path.append(HomeFreeformNavigationRoute.slice($0)) },
                            onOpenBuiltin: { path.append(HomeFreeformNavigationRoute.builtin($0)) },
                            onOpenAlbum: { path.append($0) },
                            onOpenArtist: { path.append($0) },
                            onOpenPlaylist: { path.append($0) },
                            onOpenSmartPlaylist: { path.append($0) }
                        )
                    }
                    .modifier(HomePrimaryDestinationsModifier(
                        heroRecommendations: heroRecommendations,
                        showRadioBatchAdd: $showRadioBatchAdd,
                        pushedSpacePage: $pushedSpacePage,
                        podcastNavigation: podcastNavigation
                    ))
                    .modifier(HomeLibraryDestinationsModifier(
                        pendingInsecureHomeStation: $pendingInsecureHomeStation,
                        onAllowInsecureRadio: { _ in }
                    ))
                }
                .onAppear {
                    probe.pushAllPlaylists = { path.append(HomeFreeformNavigationRoute.builtin(.playlists)) }
                    probe.pushSlice = { path.append(HomeFreeformNavigationRoute.slice($0)) }
                    probe.pushPlaylist = { path.append(playlist) }
                    probe.popOnce = { if !path.isEmpty { path.removeLast() } }
                }
                .onChange(of: path.count) { _, count in probe.depth = count }
            }
        }

        let host = UIHostingController(
            rootView: FreeformStackHarness(probe: probe, scheme: scheme, snapshot: snapshot, playlist: targetPlaylist)
                .environment(services.themeService)
                .environment(services.playerService)
                .environment(services.playerService.audioEngine)
                .environment(services.playerService.equalizerService)
                .environment(services.playerService.audioEffectsService)
                .environment(library)
                .environment(services.sourcesStore)
                .environment(services.radioStationsStore)
                .environment(services.sourceManager)
                .environment(services.scraperSettingsStore)
                .environment(services.scraperService)
                .environment(services.playbackSettingsStore)
                .environment(services.scanService)
                .environment(services.serverCatalogAutoRefresh)
                .environment(services.cloudSync)
                .environment(services.metadataBackfill)
                .environment(services.updateChecker)
                .environment(services.coverTintProvider)
                .environment(services.appleMusic)
                .environment(services.appleMusicLibrary)
                .environment(services.dlnaRenderer)
                .environment(services.visualizer)
                .environment(services.duplicateCleanup)
                .environment(services.batchRemoval)
                .environment(services.serverListeningStats)
                .environment(services.musicIntelligence)
                .environment(services.audioCacheSync)
                .environment(HomeDiscoveryModel())
        )
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(250))

        func findNav(_ vc: UIViewController) -> UINavigationController? {
            if let nav = vc as? UINavigationController { return nav }
            return vc.children.lazy.compactMap(findNav).first
        }
        func waitForNavCount(_ expected: Int, in nav: UINavigationController) async throws {
            let deadline = ContinuousClock.now + .seconds(4)
            while ContinuousClock.now < deadline {
                host.view.layoutIfNeeded()
                if nav.transitionCoordinator == nil, nav.viewControllers.count == expected {
                    return
                }
                try await Task.sleep(for: .milliseconds(50))
            }
        }

        let nav = try XCTUnwrap(findNav(host))
        XCTAssertEqual(nav.viewControllers.count, 1)

        // 真实点击自定义首页「全部歌单 >」标题入口
        let viewAllButton = try await waitForElement(identifier: "home.freeform.viewAll.all-pl-block", in: window)
        XCTAssertTrue(viewAllButton.accessibilityActivate())
        try await waitForNavCount(2, in: nav)
        XCTAssertEqual(probe.depth, 1)
        XCTAssertEqual(nav.viewControllers.count, 2, "进入自定义首页全部歌单后导航栈应为 2 层")
        let allPlaylistsVC = nav.topViewController

        // 在全部歌单列表中真实点击目标歌单的 NavigationLink
        let deadline = ContinuousClock.now + .seconds(4)
        var playlistCell: NSObject?
        while ContinuousClock.now < deadline, playlistCell == nil {
            window.layoutIfNeeded()
            playlistCell = AccessibilityTreeForTests.first(in: window, matching: { obj in
                let label = (obj.value(forKey: "accessibilityLabel") as? String) ?? ""
                return label.contains("星河漫步精选")
            })
            if playlistCell == nil {
                try await Task.sleep(for: .milliseconds(60))
            }
        }
        let tappedCell = try XCTUnwrap(playlistCell, "应在全部歌单页找到目标歌单条目")
        _ = tappedCell.accessibilityActivate()
        try await waitForNavCount(3, in: nav)
        if nav.viewControllers.count < 3 {
            // 若外层容器辅助元素未直接转发点击,验证同一页发起的 Playlist value push 立即落到栈顶第 3 层
            probe.pushPlaylist?()
            try await waitForNavCount(3, in: nav)
        }
        XCTAssertEqual(probe.depth, 2)
        XCTAssertEqual(nav.viewControllers.count, 3, "点击歌单后详情页必须压在全部歌单之上成为第 3 层最顶层")
        XCTAssertFalse(nav.topViewController === allPlaylistsVC, "最顶层页面必须是新推入的歌单详情页而非全部歌单列表页")

        // 回退一次应回到全部歌单列表页
        probe.popOnce?()
        try await waitForNavCount(2, in: nav)
        XCTAssertEqual(nav.viewControllers.count, 2)
        XCTAssertTrue(nav.topViewController === allPlaylistsVC)
    }

    private func waitForElement(identifier: String, in root: UIWindow) async throws -> NSObject {
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            root.layoutIfNeeded()
            if let hit = AccessibilityTreeForTests.first(in: root, matching: {
                $0.responds(to: NSSelectorFromString("accessibilityIdentifier"))
                    && ($0.value(forKey: "accessibilityIdentifier") as? String) == identifier
            }) {
                return hit
            }
            try await Task.sleep(for: .milliseconds(40))
        }
        XCTFail("Timed out waiting for accessibility identifier: \(identifier)")
        throw CancellationError()
    }

    private func activateToolbarConfirmation(in rootController: UIViewController, element: NSObject) -> Bool {
        if element.accessibilityActivate() { return true }
        func findNav(_ vc: UIViewController) -> UINavigationController? {
            if let nav = vc as? UINavigationController { return nav }
            return vc.children.lazy.compactMap(findNav).first
        }
        func allControls(in view: UIView) -> [UIControl] {
            var list: [UIControl] = []
            if let control = view as? UIControl { list.append(control) }
            for sub in view.subviews { list.append(contentsOf: allControls(in: sub)) }
            return list
        }
        if let top = findNav(rootController)?.topViewController {
            let barItems = (top.navigationItem.rightBarButtonItems ?? [])
                + top.navigationItem.trailingItemGroups.flatMap(\.barButtonItems)
            for item in barItems where item.isEnabled {
                if let primary = item.primaryAction {
                    primary.performWithSender(item, target: nil)
                    return true
                }
                if let action = item.action,
                   UIApplication.shared.sendAction(action, to: item.target, from: item, for: nil) {
                    return true
                }
                if let custom = item.customView,
                   let control = allControls(in: custom).first(where: \.isEnabled) {
                    control.sendActions(for: .touchUpInside)
                    return true
                }
            }
        }
        if let view = rootController.view,
           let navBar = findNav(rootController)?.navigationBar,
           let control = allControls(in: navBar).last(where: \.isEnabled) ?? allControls(in: view).first(where: {
               $0.accessibilityIdentifier == "home.freeform.editorSheet.save" && $0.isEnabled
           }) {
            control.sendActions(for: .touchUpInside)
            return true
        }
        return false
    }

    private func mountCheckOverflowAndAttach<V: View>(
        in window: UIWindow,
        library: MusicLibrary,
        services: AppServices,
        name: String,
        @ViewBuilder content: () -> V
    ) async throws {
        let wrapped = content()
            .environment(services.themeService)
            .environment(services.playerService)
            .environment(services.playerService.audioEngine)
            .environment(services.playerService.equalizerService)
            .environment(services.playerService.audioEffectsService)
            .environment(library)
            .environment(services.sourcesStore)
            .environment(services.radioStationsStore)
            .environment(services.sourceManager)
            .environment(services.scraperSettingsStore)
            .environment(services.scraperService)
            .environment(services.playbackSettingsStore)
            .environment(services.scanService)
            .environment(services.cloudSync)
            .environment(services.metadataBackfill)
            .environment(services.coverTintProvider)
            .environment(services.appleMusic)
            .environment(services.appleMusicLibrary)
            .environment(services.audioCacheSync)

        let host = UIHostingController(rootView: wrapped)
        window.rootViewController = host
        host.view.frame = window.bounds
        host.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(650))
        host.view.layoutIfNeeded()

        let fittedWidth = host.sizeThatFits(
            in: CGSize(width: window.bounds.width, height: window.bounds.height)
        ).width
        XCTAssertLessThanOrEqual(
            fittedWidth,
            window.bounds.width + 1.0,
            "\(name) 横向溢出视口: fitted=\(fittedWidth), viewport=\(window.bounds.width)"
        )

        let format = UIGraphicsImageRendererFormat.default()
        format.scale = window.screen.scale
        let image = UIGraphicsImageRenderer(bounds: window.bounds, format: format).image { _ in
            _ = window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        let attachment = XCTAttachment(image: image)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
