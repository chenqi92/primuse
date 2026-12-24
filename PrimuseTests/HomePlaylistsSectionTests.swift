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

    // MARK: 只放选中的(MSG-202)

    private static func chosen(_ references: [String]) -> String {
        HomePlaylistSelection(scope: .chosen, references: references).encoded()
    }

    /// 停用源藏起哪些歌单先查好,和首页画出来时拿到的是同一份。
    private func section(
        _ library: MusicLibrary, order: PlaylistListOrder = .custom, selection: String
    ) async throws -> HomeView.PlaylistSection {
        let settled = await library.playlistsOffTheMain()
        _ = try XCTUnwrap(settled)
        return HomeView.PlaylistSection(library.playlistsForDisplay, library: library, order: order, selection: selection)
    }

    /// 照选中的先后放,不看歌单页怎么排,选了几个就放几个;「全部歌单」那份(没挑过时放的、自由排版列的)不变。
    func testChosenPlaylistsShowInTheChosenOrderAndLeaveTheFullListAlone() async throws {
        let songs = Self.fixture(prefix: "home-chosen")
        let (library, _) = try makeTwin("home-chosen", songs: songs)
        let alpha = library.createPlaylist(name: "Alpha", songIDs: [songs[0].id])
        let bravo = library.createPlaylist(name: "Bravo")
        let charlie = library.createPlaylist(name: "Charlie", songIDs: [songs[0].id, songs[1].id])
        library.saveSmartPlaylist(SmartPlaylist(id: "home-chosen-smart", name: "Fresh Picks"))
        await library.waitForCatalogMirror()
        XCTAssertEqual([alpha, bravo, charlie].map { library.songCount(forPlaylist: $0.id) }, [1, 0, 2])

        let everything = try await section(library, order: .name, selection: "")
        XCTAssertNil(everything.chosen)
        XCTAssertNil(everything.guidance)
        XCTAssertEqual(everything.shown.map(\.id), everything.tiles.map(\.id))
        XCTAssertEqual(everything.shown.map(\.playlist.name), ["Alpha", "Bravo", "Charlie"])

        let raw = Self.chosen([
            PlaylistGrouping.reference(id: charlie.id), PlaylistGrouping.reference(id: "home-chosen-smart", smart: true),
            PlaylistGrouping.reference(id: alpha.id),
        ])
        let picked = try await section(library, order: .name, selection: raw)
        XCTAssertEqual(picked.shown.map(\.entry.name), ["Charlie", "Fresh Picks", "Alpha"])
        XCTAssertEqual(picked.shown.map { $0.smart == nil }, [true, false, true])
        XCTAssertEqual([picked.shown[0].songCount, picked.shown[2].songCount], [2, 1])
        XCTAssertEqual(Set(picked.shown.map(\.id)).count, 3)
        XCTAssertEqual(picked.tiles.map(\.playlist.name), ["Alpha", "Bravo", "Charlie"])
        XCTAssertNil(picked.guidance)
        let settled = HomeView.PlaylistSection(library.playlistsForDisplay, library: library, order: .name, selection: raw)
        XCTAssertFalse(settled.needsRefresh(library, order: .name, selection: raw))
        XCTAssertTrue(settled.needsRefresh(library, order: .name, selection: ""))

        // 条目数按选中的个数,不按原来调过的那个数;别的区块不受影响。
        let model = HomeView.Model()
        model.snapshot.playlistSection = picked
        let home = HomeView(model: model, openLibrarySongs: {})
        XCTAssertEqual(home.sectionItemCount(.playlists), 3)
        XCTAssertNil(home.chosenPlaylistCount(in: .radio))
        XCTAssertEqual(HomeFreeformSnapshotContext(iosSnapshot: model.snapshot).playlists.count, 3)
        model.snapshot.playlistSection = everything
        XCTAssertNil(home.chosenPlaylistCount(in: .playlists))
    }

    /// 选中的被删掉、藏起来、所在的源停用时从这一块消失;一张都不剩时说明原因,不悄悄不见;恢复以后照原来的先后回来。
    func testMissingChosenPlaylistsLeaveTheSectionAndComeBackInPlace() async throws {
        let songs = Self.fixture(prefix: "home-missing")
        let (library, _) = try makeTwin("home-missing", songs: songs)
        let onDisabledSource = songs.filter { $0.sourceID == Self.sourceB }.map(\.id)
        let disabled = library.createPlaylist(name: "On Disabled Source", songIDs: onDisabledSource)
        let deleted = library.createPlaylist(name: "Deleted Later", songIDs: [songs[0].id])
        let hidden = library.createPlaylist(name: "Hidden Later", songIDs: [songs[1].id])
        await library.waitForCatalogMirror()
        let references = [disabled, deleted, hidden].map { PlaylistGrouping.reference(id: $0.id) }
        let raw = Self.chosen(references)
        defer { PlaylistHiddenState.shared.setHidden(false, references) }

        var current = try await section(library, selection: raw)
        XCTAssertEqual(current.shown.map(\.entry.name), ["Deleted Later", "Hidden Later"])

        library.deletePlaylist(id: deleted.id)
        PlaylistHiddenState.shared.setHidden(true, [references[2]])
        XCTAssertTrue(current.needsRefresh(library, order: .custom, selection: raw))
        current = try await section(library, selection: raw)
        XCTAssertTrue(current.shown.isEmpty)
        XCTAssertEqual(current.guidance, .nothingToShow)
        XCTAssertTrue(current.isShown)

        library.restorePlaylist(id: deleted.id)
        PlaylistHiddenState.shared.setHidden(false, [references[2]])
        library.updateDisabledSourceIDs([])
        await library.waitForCatalogMirror()
        current = try await section(library, selection: raw)
        XCTAssertEqual(current.shown.map(\.entry.name), ["On Disabled Source", "Deleted Later", "Hidden Later"])
        XCTAssertNil(current.guidance)

        let untouched = try await section(library, selection: Self.chosen([]))
        XCTAssertEqual(untouched.guidance, .nothingChosen)
    }

    /// 曲库还没装好时列不出歌单不算数,不先说一句「都不能显示」。
    func testNothingIsSaidAboutMissingPlaylistsBeforeTheLibraryIsReady() {
        let preparing = MusicLibrary.makePreparing(storageDirectory: directory, disabledSourceIDs: [])
        libraries.append(preparing)
        XCTAssertFalse(preparing.isUsable)
        let section = HomeView.PlaylistSection([], library: preparing, order: .custom, selection: Self.chosen(["playlist:a"]))
        XCTAssertNil(section.guidance)
        XCTAssertFalse(section.isShown)
    }

    /// 首页编辑里能挑内容的是歌单、电台、有声书三块;调整顺序的面板里,歌单那一块写用户起的标题,别的区块照旧。
    func testHomeEditorOffersThePickerAndArrangeSheetUsesTheOwnTitle() {
        XCTAssertEqual(Set(HomeSectionKind.allCases.filter(\.picksHomeContent)), [.playlists, .radio, .audiobooks])
        func ownTitle(_ section: HomeSectionKind, _ stored: String) -> String? {
            if case .verbatim(let title) = section.arrangeTitle(playlists: stored) { return title }
            return nil
        }
        XCTAssertEqual(ownTitle(.playlists, "  Commute "), "Commute")
        XCTAssertNil(ownTitle(.playlists, "   "))
        XCTAssertNil(ownTitle(.radio, "Commute"))
    }

    /// 一张都放不出来时:标题用用户起的那个,写明原因,「选择歌单」点得动;放得出来时就是封面。
    func testEmptyChoiceExplainsItselfUnderTheCustomTitle() async throws {
        let suite = "HomePlaylistsGuidance-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("  Commute ", forKey: HomePlaylistSelection.titleStorageKey)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let originalWindow = scene.windows.first(where: \.isKeyWindow)
        let window = AccessibilityTreeForTests.makeWindow(in: scene)
        defer {
            AccessibilityTreeForTests.tearDown(window)
            window.rootViewController = nil
            originalWindow?.makeKeyAndVisible()
        }
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)

        var opened = 0
        func show(_ guidance: HomeView.PlaylistSection.Guidance?, until label: String) async throws -> (labels: [String], ids: [String]) {
            let host = UIHostingController(rootView: HomePlaylistsSectionFrame(guidance: guidance, choose: { opened += 1 }) {
                EmptyView()
            } content: {
                Text(verbatim: "Covers")
            }.defaultAppStorage(defaults))
            window.rootViewController = host
            window.makeKeyAndVisible()
            var labels: [String] = []
            let deadline = ContinuousClock.now + .seconds(5)
            while ContinuousClock.now < deadline, !labels.contains(label) {
                host.view.layoutIfNeeded()
                labels = Self.allAccessibilityObjects(in: host.view).compactMap(\.accessibilityLabel)
                try await Task.sleep(for: .milliseconds(25))
            }
            return (labels, Self.allAccessibilityIdentifiers(in: host.view))
        }

        let reason = String(localized: "home_playlists_unavailable_title")
        let empty = try await show(.nothingToShow, until: reason)
        XCTAssertTrue(empty.labels.contains(reason), "\(empty.labels)")
        XCTAssertTrue(empty.labels.contains("Commute"), "\(empty.labels)")
        XCTAssertFalse(empty.labels.contains("Covers"))
        XCTAssertTrue(empty.ids.contains("home.playlists.choose"), "\(empty.ids)")
        XCTAssertTrue(try XCTUnwrap(Self.findElement(in: window, identifier: "home.playlists.choose")).accessibilityActivate())
        XCTAssertEqual(opened, 1)

        let filled = try await show(nil, until: "Covers")
        XCTAssertTrue(filled.labels.contains("Covers"), "\(filled.labels)")
        XCTAssertFalse(filled.ids.contains("home.playlists.choose"))

        defaults.removeObject(forKey: HomePlaylistSelection.titleStorageKey)
        let usual = String(localized: "home_section_playlists")
        let untitled = try await show(nil, until: usual)
        XCTAssertTrue(untitled.labels.contains(usual), "\(untitled.labels)")
    }

    /// 「全部歌单 / 选中的歌单」是打勾的两行,点一下就换,中间没有菜单;换过去、换回来都还是原来那一张列表,只多出或收起下面几段。
    /// 从菜单里选又当场换掉整张列表的话,菜单还在收起就没了宿主,歌曲行进多选时这样闪退过。
    func testChangingWhatHomeShowsKeepsTheSameList() async throws {
        let (library, _) = try makeTwin("home-scope", songs: Self.fixture(prefix: "home-scope"))
        for name in ["Morning Jazz", "Night Synth"] { _ = library.createPlaylist(name: name) }
        await library.waitForCatalogMirror()
        try await withPicker(library) { window, defaults in
            let list = try XCTUnwrap(Self.collectionView(in: window))
            XCTAssertNil(Self.element("home.playlists.search", in: window))

            XCTAssertTrue(try XCTUnwrap(Self.element("home.playlists.scope.chosen", in: window)).accessibilityActivate())
            XCTAssertEqual(Self.selection(in: defaults).scope, .chosen, "one tap is enough")
            try await waitUntil("the playlists are listed") {
                Self.shows("Morning Jazz", in: window) && Self.shows("Night Synth", in: window)
            }
            XCTAssertTrue(Self.collectionView(in: window) === list)
            XCTAssertNotNil(list.window)

            // 搜索框是列表里的一行(上面还有一个是标题):打字只换下面列出来的,自己还是那一个。
            let fields = Self.textFields(in: window)
            XCTAssertEqual(fields.count, 2)
            let search = try XCTUnwrap(fields.max { $0.convert(CGPoint.zero, to: nil).y < $1.convert(CGPoint.zero, to: nil).y })
            search.text = "jazz"
            search.sendActions(for: .editingChanged)
            try await waitUntil("only the match is listed") {
                Self.shows("Morning Jazz", in: window) && !Self.shows("Night Synth", in: window)
            }
            XCTAssertNotNil(search.window)
            XCTAssertEqual(search.text, "jazz")
            XCTAssertEqual(Self.selection(in: defaults).references, [])

            XCTAssertTrue(try XCTUnwrap(Self.element("home.playlists.scope.all", in: window)).accessibilityActivate())
            try await waitUntil("only the title and the two rows are left") {
                Self.element("home.playlists.search", in: window) == nil && !Self.shows("Morning Jazz", in: window)
            }
            XCTAssertTrue(Self.collectionView(in: window) === list)
            XCTAssertEqual(Self.selection(in: defaults), HomePlaylistSelection())
        }
    }

    /// 选中了却列不出来的:键上写着做什么,点了先问一句,说明别的设备的首页也会移除,点头才拿掉;问着的时候又回来了的留着。
    /// 「清空」只清看得见的,列不出来的不会跟着悄悄没了。
    func testPlaylistsThatCannotBeListedAreDroppedOnlyAfterAsking() async throws {
        let (library, _) = try makeTwin("home-forget", songs: Self.fixture(prefix: "home-forget"))
        let shown = PlaylistGrouping.reference(id: library.createPlaylist(name: "Morning Jazz").id)
        let returning = PlaylistGrouping.reference(id: library.createPlaylist(name: "Back Again").id)
        let elsewhere = PlaylistGrouping.reference(id: "only-on-another-device")
        await library.waitForCatalogMirror()
        defer { PlaylistHiddenState.shared.setHidden(false, [returning]) }
        PlaylistHiddenState.shared.setHidden(true, [returning])

        try await withPicker(library, selection: Self.chosen([returning, shown, elsewhere])) { window, defaults in
            try await waitUntil("the picker lists what it can") { Self.element("home.playlists.forgetUnlisted", in: window) != nil }
            XCTAssertTrue(try XCTUnwrap(Self.element("home.playlists.clear", in: window)).accessibilityActivate())
            XCTAssertEqual(Self.selection(in: defaults).references, [returning, elsewhere])

            let remove = try XCTUnwrap(Self.element("home.playlists.forgetUnlisted", in: window))
            XCTAssertEqual(remove.accessibilityLabel, String(localized: "home_spotlight_remove"))
            XCTAssertTrue(remove.accessibilityActivate())
            try await waitUntil("the question is asked") {
                let asked = window.rootViewController?.presentedViewController
                return asked is UIAlertController && asked?.transitionCoordinator == nil
            }
            let alert = try XCTUnwrap(window.rootViewController?.presentedViewController as? UIAlertController)
            XCTAssertEqual(alert.message, String(localized: "home_playlists_forget_message"))
            XCTAssertEqual(Self.selection(in: defaults).references, [returning, elsewhere], "nothing is dropped before the answer")

            PlaylistHiddenState.shared.setHidden(false, [returning])
            try Self.confirm(alert, over: window.rootViewController)
            try await waitUntil("the missing one is gone") { Self.selection(in: defaults).references == [returning] }
        }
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

        let home = playlistsOnlyHome(library, directory: frozenDirectory, suite: suite, defaults: defaults)
        let model = home.model
        defaults.set(PlaylistListOrder.name.rawValue, forKey: PlaylistListOrder.storageKey)
        func makeRoot(phase: ScenePhase) -> PlaylistsOnlyHome {
            var root = home
            root.phase = phase
            return root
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

        // 首页编辑里(或别的设备上)换成只放选中的:正显示着的首页跟着换,自由排版列的「全部歌单」不变。
        let jazz = try XCTUnwrap(library.playlists.first { $0.name == "Morning Jazz" })
        defaults.set(Self.chosen([PlaylistGrouping.reference(id: jazz.id)]), forKey: HomePlaylistSelection.storageKey)
        let chosenDeadline = ContinuousClock.now + .seconds(3)
        while ContinuousClock.now < chosenDeadline && model.snapshot.playlistSection.shown.map(\.playlist.name) != ["Morning Jazz"] {
            returned.view.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(model.snapshot.playlistSection.shown.map(\.playlist.name), ["Morning Jazz"])
        XCTAssertEqual(model.snapshot.playlists.map(\.playlist.name), expected)
    }

    /// 挑选页由首页弹出,不挂在「我的歌单」那一块上:从说明卡点开、在里面换回全部歌单,没有普通歌单可放,这一块从首页消失,
    /// 页面还开着,不会在手指底下自己关掉。
    func testThePickerOpenedFromTheHomePageOutlivesItsSection() async throws {
        let suite = "HomePlaylistsPicker-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let (_, frozenDirectory) = try await launchFixture("home-picker", songs: Self.fixture(prefix: "home-picker"))
        let library = await launch(frozenDirectory, unloaded: false)
        try await waitUntilReady(library)
        library.deletePlaylists(ids: Set(library.playlists.map(\.id).filter { !MusicLibrary.isSystemPlaylist($0) }))
        await library.waitForCatalogMirror()

        let home = playlistsOnlyHome(library, directory: frozenDirectory, suite: suite, defaults: defaults)
        defaults.set(Self.chosen([]), forKey: HomePlaylistSelection.storageKey)
        try await withWindow { window in
            let host = UIHostingController(rootView: home)
            host.rootView.phase = .inactive
            window.rootViewController = host
            window.makeKeyAndVisible()
            try await Task.sleep(for: .milliseconds(100))
            host.rootView.phase = .active

            try await waitUntil("the home page explains the empty choice") {
                Self.element("home.playlists.choose", in: host.view) != nil
            }
            XCTAssertTrue(try XCTUnwrap(Self.element("home.playlists.choose", in: host.view)).accessibilityActivate())
            try await waitUntil("the picker is open") {
                host.presentedViewController?.transitionCoordinator == nil
                    && Self.element("home.playlists.scope.all", in: window) != nil
            }
            let page = try XCTUnwrap(host.presentedViewController)

            XCTAssertTrue(try XCTUnwrap(Self.element("home.playlists.scope.all", in: window)).accessibilityActivate())
            XCTAssertEqual(Self.selection(in: defaults), HomePlaylistSelection())
            try await waitUntil("the section has left the home page") {
                !home.model.snapshot.playlistSection.isShown && Self.element("home.playlists.choose", in: host.view) == nil
            }
            // 跟着关掉的话,收起的动画这时已经开始了。
            try await Task.sleep(for: .milliseconds(600))
            XCTAssertTrue(host.presentedViewController === page, "the picker must not close by itself")
            XCTAssertFalse(page.isBeingDismissed)
        }
    }

    /// 只摆「我的歌单」一块的首页,环境和 App 里一样;偏好都在 `defaults` 那一份里。
    private struct PlaylistsOnlyHome: View {
        let model: HomeView.Model
        let library: MusicLibrary
        let sources: SourcesStore
        let player: AudioPlayerService
        let radio: RadioStationsStore
        let cache: HomeInitialSnapshotCacheStore
        let defaults: UserDefaults
        var phase = ScenePhase.active

        var body: some View {
            let services = AppServices.shared
            HomeView(model: model, openLibrarySongs: {}, initialSnapshotCache: cache)
                .environment(library)
                .environment(sources)
                .environment(player)
                .environment(radio)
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
    }

    private func playlistsOnlyHome(
        _ library: MusicLibrary, directory: URL, suite: String, defaults: UserDefaults
    ) -> PlaylistsOnlyHome {
        let sources = SourcesStore(storageDirectoryURL: directory.appendingPathComponent("sources", isDirectory: true))
        sources.add(MusicSource(id: Self.sourceA, name: "Fixture A", type: .local))
        let player = AudioPlayerService(
            library: library,
            playbackSettings: PlaybackSettingsStore(defaults: defaults),
            playbackSessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json")),
            activateAudioSession: { _ in }
        )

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

        return PlaylistsOnlyHome(
            model: HomeView.Model(), library: library, sources: sources, player: player,
            radio: RadioStationsStore(storeURL: directory.appendingPathComponent("radio.json")),
            cache: HomeInitialSnapshotCacheStore(directory: directory, defaultsSuite: suite), defaults: defaults
        )
    }

    /// 测试自己的窗口;用完先收掉弹出来的页面。
    private func withWindow(height: CGFloat = 844, _ body: @MainActor (UIWindow) async throws -> Void) async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let originalWindow = scene.windows.first(where: \.isKeyWindow)
        let window = AccessibilityTreeForTests.makeWindow(in: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: height)
        defer {
            window.rootViewController?.dismiss(animated: false)
            AccessibilityTreeForTests.tearDown(window)
            window.rootViewController = nil
            originalWindow?.makeKeyAndVisible()
        }
        try await body(window)
    }

    /// 单独画出挑选页,偏好写在自己的一份里。窗口留得够高,各段不用滚动就都画得出来。
    private func withPicker(
        _ library: MusicLibrary, selection: String = "", _ body: @MainActor (UIWindow, UserDefaults) async throws -> Void
    ) async throws {
        let suite = "HomePlaylistPicker-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(selection, forKey: HomePlaylistSelection.storageKey)
        // 停用源藏起哪些歌单先查好,和页面画出来时拿到的是同一份。
        _ = await library.playlistsOffTheMain()
        try await withWindow(height: 1_600) { window in
            window.rootViewController = UIHostingController(
                rootView: NavigationStack { HomePlaylistSelectionView() }
                    .environment(library)
                    .environment(SourceManager(sourcesProvider: { [] }))
                    .defaultAppStorage(defaults)
            )
            window.makeKeyAndVisible()
            try await waitUntil("the page is shown") { Self.element("home.playlists.scope.all", in: window) != nil }
            try await body(window, defaults)
        }
    }

    private func waitUntil(
        _ step: String, timeout: Duration = .seconds(10), file: StaticString = #filePath, line: UInt = #line,
        _ condition: () -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(condition(), "\(step): timed out", file: file, line: line)
    }

    /// 系统提示框的按钮没法用 `accessibilityActivate` 点:收掉提示框,执行红色那颗登记的动作。
    private static func confirm(_ alert: UIAlertController, over host: UIViewController?) throws {
        let action = try XCTUnwrap(alert.actions.first { $0.style == .destructive })
        let handler = try XCTUnwrap(action.value(forKey: "handler") as AnyObject?)
        host?.dismiss(animated: false)
        typealias Handler = @convention(block) (UIAlertAction) -> Void
        unsafeBitCast(handler, to: Handler.self)(action)
    }

    private static func selection(in defaults: UserDefaults) -> HomePlaylistSelection {
        .decode(defaults.string(forKey: HomePlaylistSelection.storageKey) ?? "")
    }

    /// 此刻画着的(列表收回去备用的行不算)。
    private static func element(_ identifier: String, in root: UIView) -> NSObject? {
        root.layoutIfNeeded()
        return AccessibilityTreeForTests.first(in: root) {
            $0.responds(to: NSSelectorFromString("accessibilityIdentifier"))
                && $0.value(forKey: "accessibilityIdentifier") as? String == identifier
        }
    }

    private static func shows(_ text: String, in root: UIView) -> Bool {
        root.layoutIfNeeded()
        return AccessibilityTreeForTests.first(in: root) { $0.accessibilityLabel?.contains(text) == true } != nil
    }

    private static func textFields(in view: UIView) -> [UITextField] {
        (view as? UITextField).map { [$0] } ?? view.subviews.flatMap { textFields(in: $0) }
    }

    private static func collectionView(in view: UIView) -> UICollectionView? {
        if let list = view as? UICollectionView { return list }
        return view.subviews.lazy.compactMap { collectionView(in: $0) }.first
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
