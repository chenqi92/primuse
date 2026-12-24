#if os(iOS)
import Darwin
import PrimuseKit
import SwiftUI
import UIKit
import XCTest
@testable import Primuse

/// 默认首页和各套自由排版之间来回切（REQ-496）：切得再快、存着的版面是空的还是写坏的，都停在最后选的那一页，
/// 切完主线程很快闲下来。
@MainActor
final class HomeLayoutSwitchTests: LibraryReleasedTwinTestCase {
    private struct StoredLayout {
        let name: String
        let raw: String
        let isFreeform: Bool
    }

    /// 一套独立的偏好、曲库和窗口，不碰宿主 App 自己的首页设置。
    @MainActor
    private final class Stage {
        let defaults: UserDefaults
        let library: MusicLibrary
        let sources: SourcesStore
        let player: AudioPlayerService
        let radio: RadioStationsStore
        let cache: HomeInitialSnapshotCacheStore
        let model = HomeView.Model()
        private let suite: String
        private var window: UIWindow?
        private var previousWindow: UIWindow?
        private var previousPage: UIViewController?

        init(library: MusicLibrary, songs: [Song], directory: URL) throws {
            suite = "HomeLayoutSwitch-\(UUID().uuidString)"
            defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            self.library = library
            sources = SourcesStore(storageDirectoryURL: directory.appendingPathComponent("sources", isDirectory: true))
            sources.add(MusicSource(id: LibraryReleasedTwinTestCase.sourceA, name: "Fixture A", type: .local))
            player = AudioPlayerService(
                library: library,
                playbackSettings: PlaybackSettingsStore(defaults: defaults),
                playbackSessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json")),
                activateAudioSession: { _ in }
            )
            radio = RadioStationsStore(storeURL: directory.appendingPathComponent("radio.json"))
            cache = HomeInitialSnapshotCacheStore(directory: directory, defaultsSuite: suite)
            var snapshot = HomeView.HomeSnapshot()
            snapshot.hasContent = true
            snapshot.recentSongs = Array(songs.prefix(8))
            snapshot.recentlyAddedSongs = songs
            snapshot.recentlyAddedAlbums = (1...8).map {
                HomeView.HomeAlbumTile(album: Album(id: "tile-\($0)", title: "Paper Boat \($0)", artistName: "Ada"), artworkSong: nil)
            }
            snapshot.topArtists = (1...8).map { Artist(id: "artist-\($0)", name: "Lantern \($0)", songCount: $0) }
            model.snapshot = snapshot
            model.isPrepared = true
        }

        func show(_ raw: String) {
            defaults.set(raw, forKey: HomeFreeformWorkspace.storageKey)
        }

        var storedWorkspace: HomeFreeformWorkspace {
            .decode(defaults.string(forKey: HomeFreeformWorkspace.storageKey) ?? "")
        }

        var presentsSheet: Bool { window?.rootViewController?.presentedViewController != nil }

        /// 窗口里符合的无障碍元素，弹出来的面板也算；面板还在进出场时给空的。
        func nodes(where matches: (NSObject) -> Bool) -> [NSObject] {
            guard let window, window.rootViewController?.presentedViewController?.transitionCoordinator == nil else { return [] }
            window.layoutIfNeeded()
            var found: [NSObject] = []
            _ = AccessibilityTreeForTests.first(in: window) { node in
                if matches(node) { found.append(node) }
                return false
            }
            return found
        }

        func mount(_ page: some View) throws -> UIView {
            let services = AppServices.shared
            let root = page
                .environment(library)
                .environment(sources)
                .environment(player)
                .environment(player.audioEngine)
                .environment(player.equalizerService)
                .environment(player.audioEffectsService)
                .environment(radio)
                .environment(model)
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
                .environment(services.appleMusicLibrary)
                .environment(services.cloudSync)
                .environment(\.appNavigationMode, .standard)
                .environment(\.pmIsPhoneIdiom, UIDevice.current.userInterfaceIdiom == .phone)
                // 首页的内容由测试给定，不让页面自己去刷新。
                .environment(\.playerCoversContent, true)
                .defaultAppStorage(defaults)
            let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
            // 收藏对上目录的结果全进程只记一份,按曲库认。宿主 App 自己的首页用的是另一个曲库,两页会一直互相顶掉、
            // 不停重读:测试期间先把宿主那一页摘下来。
            previousWindow = scene.windows.first(where: \.isKeyWindow)
            previousPage = previousWindow?.rootViewController
            previousWindow?.rootViewController = UIViewController()
            let window = AccessibilityTreeForTests.makeWindow(in: scene)
            let host = UIHostingController(rootView: root)
            window.rootViewController = host
            window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
            window.makeKeyAndVisible()
            host.view.frame = window.bounds
            host.view.layoutIfNeeded()
            self.window = window
            return host.view
        }

        func close() {
            if let window {
                if presentsSheet { window.rootViewController?.dismiss(animated: false) }
                window.rootViewController = nil
                AccessibilityTreeForTests.tearDown(window)
            }
            window = nil
            if let previousPage { previousWindow?.rootViewController = previousPage }
            previousPage = nil
            previousWindow?.makeKeyAndVisible()
            defaults.removePersistentDomain(forName: suite)
        }
    }

    override func tearDown() async throws {
        for library in libraries {
            await library.stopCatalogMirror()
            library.catalogHost?.mirror.caughtUpCatalog?.close()
        }
        libraries = []
        try await super.tearDown()
    }

    // MARK: 来回切

    func testTheEditorFollowsFastSwitchingBetweenEveryLayout() async throws {
        let stage = try await makeStage("switch-editor")
        defer { stage.close() }
        let root = try stage.mount(NavigationStack { HomeInterfaceEditor() })
        // 默认首页的编辑页一出来，最后一块的操作条也在；自由排版那一页没有这一条。
        try await switchBackAndForth(on: stage, root: root, defaultHomeMarker: "home.edit.visibility.stats")
        try await assertMainThreadGoesQuiet("editor")
    }

    func testTheHomeTabFollowsFastSwitchingBetweenEveryLayout() async throws {
        let stage = try await makeStage("switch-home")
        defer { stage.close() }
        let root = try stage.mount(HomeView(model: stage.model, openLibrarySongs: {}, initialSnapshotCache: stage.cache))
        try await switchBackAndForth(on: stage, root: root, defaultHomeMarker: "home.page.overview")

        // 停在默认首页以后上下滑一遍：区块边滑边补，滑完停得住。
        let scroll = try XCTUnwrap(Self.pageScroll(in: root))
        for fraction in [CGFloat(0.25), 0.6, 1, 0.4, 0] {
            let bottom = max(0, scroll.contentSize.height - scroll.bounds.height)
            scroll.setContentOffset(CGPoint(x: 0, y: bottom * fraction), animated: false)
            try await Task.sleep(for: .milliseconds(120))
        }
        try await assertMainThreadGoesQuiet("home tab")
    }

    /// 在自由排版里滑到底再换回默认首页：从顶上开始，屏幕外的区块等滑到跟前再建。
    /// 沿用原来的滚动位置时，上面的区块要在换页那一下全部建出来。
    func testSwitchingBackShowsTheDefaultHomeFromTheTop() async throws {
        let stage = try await makeStage("switch-top")
        defer { stage.close() }
        let layouts = Self.layouts
        let freeform = try XCTUnwrap(layouts.first { $0.name == "every style" })
        let classic = try XCTUnwrap(layouts.first { $0.name == "default home beside other layouts" })
        // 三块长列表排在最前，艺人排在最后：默认首页有好几屏高，艺人离首屏很远。
        let tall: [HomeSectionKind] = [.recentlyAdded, .recentlyAddedSongs, .continueListening]
        let others = HomeSectionConfiguration.defaultOrder.filter { !tall.contains($0) && $0 != .topArtists }
        stage.defaults.set(HomeSectionConfiguration.encode(tall + others + [.topArtists]), forKey: HomeSectionConfiguration.orderKey)
        var styles = HomeSectionLayoutConfiguration()
        for section in tall { styles.setStyle(.list, for: section) }
        stage.defaults.set(styles.encoded(), forKey: HomeSectionLayoutConfiguration.storageKey)
        stage.show(freeform.raw)
        let root = try stage.mount(HomeView(model: stage.model, openLibrarySongs: {}, initialSnapshotCache: stage.cache))
        try await wait { Self.showsFreeformPage(in: root) }
        XCTAssertTrue(Self.showsFreeformPage(in: root))
        let old = try XCTUnwrap(Self.pageScroll(in: root))
        try await wait { old.contentSize.height > old.bounds.height + 300 }
        old.setContentOffset(CGPoint(x: 0, y: old.contentSize.height - old.bounds.height), animated: false)
        try await Task.sleep(for: .milliseconds(250))

        stage.show(classic.raw)
        try await wait { !Self.showsFreeformPage(in: root) }
        XCTAssertFalse(Self.showsFreeformPage(in: root))
        try await Task.sleep(for: .milliseconds(250))
        let scroll = try XCTUnwrap(Self.pageScroll(in: root))
        XCTAssertEqual(scroll.contentOffset.y, -scroll.adjustedContentInset.top, accuracy: 1)
        if UIDevice.current.userInterfaceIdiom == .phone, !PMFoldableDevice.isFoldable {
            let sections = try XCTUnwrap(stage.model.visibleRefresh?.tabSections)
            XCTAssertTrue(sections.isBuilt(.recentlyAdded))
            XCTAssertFalse(sections.isBuilt(.topArtists), "a section far below the first screen waits until it is near")
        }
    }

    // MARK: 菜单

    /// 一份存档，记下每次写入的时刻。
    @MainActor
    private final class Stored {
        var writes: [ContinuousClock.Instant] = []
        var raw: String { didSet { writes.append(.now) } }
        var workspace: HomeFreeformWorkspace { .decode(raw) }

        init(_ workspace: HomeFreeformWorkspace) { raw = workspace.encoded() }
    }

    /// 菜单收起动画还没做完就换掉挂着它的页面会闪退：选了以后先不动，收好再换。
    func testChoosingALayoutWaitsForTheMenuToClose() async throws {
        var workspace = HomeFreeformWorkspace()
        workspace.createScheme(name: "Evening")
        let stored = Stored(workspace)
        let button = HomeFreeformSchemeMenuButton(
            workspaceRawValue: Binding(get: { stored.raw }, set: { stored.raw = $0 })
        )
        try await assertChangesOnceTheMenuHasClosed(stored) { button.select(.classic) }
        XCTAssertEqual(stored.workspace.activeMode, .classic)
        XCTAssertEqual(stored.workspace.schemes, workspace.schemes)
    }

    /// 区块菜单里的移动、复制、删除、换样式动的正是挂着菜单的那一块，也等菜单收好；连着点两处，两处都改。
    func testChangingABlockFromItsMenuWaitsForTheMenuToClose() async throws {
        var workspace = HomeFreeformWorkspace()
        let evening = workspace.createScheme(name: "Evening", blocks: ["first", "second", "third"].map {
            HomeFreeformBlock(id: $0, source: .dynamicFeed(.recentlyAddedSongs))
        })
        let stored = Stored(workspace)
        let canvas = HomeFreeformCanvasView(
            scheme: evening, snapshot: HomeFreeformSnapshotContext(), editorMode: true, cardSurface: .clear,
            onOpenSlice: { _ in },
            onUpdateScheme: { mutation in
                guard let next = HomeFreeformWorkspace.editing(stored.raw, schemeID: evening.id, mutation) else { return }
                stored.raw = next
            }
        )
        try await assertChangesOnceTheMenuHasClosed(stored) {
            canvas.mutateSchemeFromMenu { $0.removeBlock(id: "second") }
        }
        XCTAssertEqual(stored.workspace.activeFreeformScheme?.blocks.map(\.id), ["first", "third"])

        canvas.mutateSchemeFromMenu { $0.updateBlock(id: "first") { $0.displayStyle = .coverGrid } }
        canvas.mutateSchemeFromMenu { $0.updateBlock(id: "third") { $0.displayStyle = .verticalList } }
        try await wait { stored.writes.count == 3 }
        XCTAssertEqual(stored.workspace.activeFreeformScheme?.blocks.map(\.displayStyle), [.coverGrid, .verticalList])
    }

    // MARK: 区块面板

    /// 「Evening」的区块面板开着时，别的设备经 iCloud 换成了「Morning」：存下来的写回「Evening」，「Morning」不动。
    func testABlockSavedAfterTheLayoutChangedGoesBackToItsOwnLayout() async throws {
        let stage = try await makeStage("switch-sheet")
        defer { stage.close() }
        var workspace = HomeFreeformWorkspace()
        let evening = workspace.createScheme(name: "Evening", blocks: [
            HomeFreeformBlock(id: "songs", displayStyle: .verticalList, wideSpan: .half, source: .dynamicFeed(.recentlyAddedSongs)),
        ])
        let morning = workspace.createScheme(name: "Morning", blocks: [
            HomeFreeformBlock(id: "albums", source: .dynamicFeed(.recentlyAddedAlbums)),
        ])
        workspace.selectScheme(id: evening.id)
        stage.show(workspace.encoded())
        _ = try stage.mount(NavigationStack { HomeInterfaceEditor() })

        let editLabel = HomeFreeformText.string("home_freeform_edit_block")
        try await press("the edit button of the block", on: stage) { $0.accessibilityLabel == editLabel }
        try await press("the cover grid style", on: stage) {
            Self.identifier(of: $0) == "home.freeform.editorSheet.style.coverGrid"
        }
        workspace.selectScheme(id: morning.id)
        stage.show(workspace.encoded())
        try await press("the save button", on: stage) {
            Self.identifier(of: $0) == "home.freeform.editorSheet.save"
                || ($0.accessibilityTraits.contains(.button) && $0.accessibilityLabel == String(localized: "save"))
        }
        try await wait { !stage.presentsSheet }
        XCTAssertFalse(stage.presentsSheet, "saving closes the sheet")

        let result = stage.storedWorkspace
        XCTAssertEqual(result.activeFreeformScheme, morning)
        let saved = result.schemes.first { $0.id == evening.id }?.blocks
        XCTAssertEqual(saved?.map(\.id), ["songs"])
        XCTAssertEqual(saved?.first?.displayStyle, .coverGrid)
        XCTAssertEqual(saved?.first?.wideSpan, .half)
    }

    /// 整行还是半栏在「调整顺序」和 Mac 的行菜单里选，面板里没有：改完标题、条数存回来，它得照原来的留着。
    func testEditingABlockKeepsWhatThePanelDoesNotOffer() {
        for span in HomeWideSpan.allCases {
            let block = HomeFreeformBlock(id: "songs", iconName: "moon", isVisible: false, wideSpan: span,
                                          source: .dynamicFeed(.recentlyAddedSongs))
            let edited = HomeFreeformBlockEditorSheet(initialBlock: block) { _ in }.editedBlock
            XCTAssertEqual(edited.wideSpan, span)
            XCTAssertEqual(edited.id, block.id)
            XCTAssertEqual(edited.iconName, block.iconName)
            XCTAssertFalse(edited.isVisible)
        }
        XCTAssertEqual(HomeFreeformBlockEditorSheet { _ in }.editedBlock.wideSpan, .automatic)
    }

    // MARK: 存档里的内容

    func testAStoredDecadeThatIsNotAYearDoesNotStopTheHomePage() {
        for value in ["9223372036854775807", "9223372036854775800", "-10", "", "later"] {
            let group = HomeFreeformDataResolver.ruleGroup(for: .decade, value: value)
            XCTAssertEqual(group.rules.first?.value, "2000|2009", value)
        }
        XCTAssertEqual(HomeFreeformDataResolver.ruleGroup(for: .decade, value: "1990").rules.first?.value, "1990|1999")
    }

    func testARepeatedSongGetsItsOwnCard() {
        let songs = Self.fixture(prefix: "switch-cards")
        let cards = [songs[0], songs[1], songs[0]].map { HomeFreeformDataResolver.songCard($0, tintHex: nil) }
        let block = HomeFreeformResolvedBlock(
            headerTitle: "Queue", headerSubtitle: "", iconName: "music.note", tintHex: nil,
            items: cards, playableSongIDs: cards.map(\.id), totalCount: cards.count,
            builtinDestination: nil, viewAllSlice: nil
        )
        XCTAssertEqual(block.items.map(\.title), cards.map(\.title))
        XCTAssertEqual(Set(block.items.map(\.id)).count, 3)
        XCTAssertEqual(block.items.first?.id, cards.first?.id)
    }

    // MARK: 工具

    /// 四种各有代表：默认首页（有没有别的方案）、放满八种样式和原生组件的方案、空方案、写坏的存档。
    private static let layouts: [StoredLayout] = {
        var workspace = HomeFreeformWorkspace()
        let styles = workspace.createScheme(
            name: "Every style",
            blocks: HomeFreeformDisplayStyle.allCases.map { style in
                HomeFreeformBlock(id: "style-\(style.rawValue)", title: "Style \(style.rawValue)", displayStyle: style,
                                  source: .dynamicFeed(.recentlyAddedSongs))
            }
        )
        let widgets = workspace.createScheme(
            name: "Widgets",
            blocks: HomeFreeformClassicWidgetKind.allCases.map { HomeFreeformBlock(id: "widget-\($0.rawValue)", source: .classicWidget($0)) },
            showsSpaceFilterBar: true, showsClassicHero: true
        )
        let blank = workspace.createScheme(name: "Blank")
        func raw(_ mode: HomeLayoutModeSelection) -> String {
            var next = workspace
            next.select(mode)
            return next.encoded()
        }
        let damaged = #"""
        {"activeMode":{"kind":"freeform","schemeID":"evening"},"schemes":[4,{"id":"evening","name":"Evening","blocks":[
        null,{"source":{"kind":"tagValue","tagField":"decade","targetName":"9223372036854775807"}},
        {"source":{"kind":"curatedGroup","entries":[{"kind":"decade","targetID":"9223372036854775807"},7]}},
        {"id":"same","source":{"kind":"dynamicFeed","feedKind":"recentlyPlayed"}},
        {"id":"same","source":{"kind":"dynamicFeed","feedKind":"recentlyAddedSongs"},"displayStyle":"ribbon"}]},
        {"id":"evening","name":"Twin"}]}
        """#
        return [
            StoredLayout(name: "nothing stored", raw: "", isFreeform: false),
            StoredLayout(name: "default home beside other layouts", raw: raw(.classic), isFreeform: false),
            StoredLayout(name: "every style", raw: raw(.freeform(schemeID: styles.id)), isFreeform: true),
            StoredLayout(name: "original widgets", raw: raw(.freeform(schemeID: widgets.id)), isFreeform: true),
            StoredLayout(name: "blank", raw: raw(.freeform(schemeID: blank.id)), isFreeform: true),
            StoredLayout(name: "damaged", raw: damaged, isFreeform: true),
            StoredLayout(name: "unreadable", raw: "{\"activeMode\":", isFreeform: false),
        ]
    }()

    private func makeStage(_ name: String) async throws -> Stage {
        let songs = Self.fixture(prefix: name)
        let (library, storage) = try makeTwin(name, songs: songs)
        await library.waitForCatalogMirror()
        XCTAssertTrue(library.isReady)
        return try Stage(library: library, songs: songs, directory: storage)
    }

    private func switchBackAndForth(on stage: Stage, root: UIView, defaultHomeMarker: String) async throws {
        let layouts = Self.layouts
        var step = 5
        for index in 0..<40 {
            step = (step * 31 + 7) % 101
            stage.show(layouts[step % layouts.count].raw)
            // 多数时候上一页还没排完就又换了，隔几次让它真的建出来一会儿。
            try await Task.sleep(for: .milliseconds(index.isMultiple(of: 5) ? 200 : 15))
            root.layoutIfNeeded()
        }
        for layout in layouts + [layouts[1]] {
            stage.show(layout.raw)
            func isShown() -> Bool {
                Self.showsFreeformPage(in: root) == layout.isFreeform
                    && (layout.isFreeform || Self.has(defaultHomeMarker, in: root))
            }
            try await wait { isShown() }
            XCTAssertTrue(isShown(), "the page does not follow the layout: \(layout.name)")
        }
    }

    /// 一直重画的首页退到后台几十秒就会被系统结束，滑动时也停不下来。
    private func assertMainThreadGoesQuiet(_ page: String) async throws {
        let deadline = ContinuousClock.now + .seconds(20)
        var busy = 1_000.0
        while busy >= 500, ContinuousClock.now < deadline {
            let started = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            try await Task.sleep(for: .seconds(1))
            busy = Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - started) / 1_000_000
        }
        XCTAssertLessThan(busy, 500, "\(page): the main thread stays busy after switching layouts")
    }

    /// 菜单收起大约要 0.35 秒：点下去当场不动，过了这段时间才改，只改一次。
    private func assertChangesOnceTheMenuHasClosed(_ stored: Stored, _ pick: () -> Void) async throws {
        let picked = ContinuousClock.now
        pick()
        XCTAssertTrue(stored.writes.isEmpty, "nothing changes while the menu is still closing")
        try await wait { !stored.writes.isEmpty }
        let changed = try XCTUnwrap(stored.writes.first)
        XCTAssertGreaterThanOrEqual(picked.duration(to: changed), .milliseconds(350))
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(stored.writes.count, 1)
    }

    /// 等一颗按钮出现再按下去。页面里的按钮认无障碍的「激活」；导航栏上的可能是系统的控件，另外发一次点按（存两次结果一样）。
    private func press(_ what: String, on stage: Stage, where matches: (NSObject) -> Bool) async throws {
        var found: [NSObject] = []
        try await wait {
            found = stage.nodes(where: matches)
            return !found.isEmpty
        }
        XCTAssertFalse(found.isEmpty, "\(what) is not on screen")
        let controls = found.compactMap { $0 as? UIControl }
        for control in controls { control.sendActions(for: .touchUpInside) }
        let isActivated = found.contains { $0.accessibilityActivate() }
        XCTAssertTrue(isActivated || !controls.isEmpty, "\(what) does not take a press")
    }

    private func wait(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(40))
        }
    }

    private static func identifier(of node: NSObject) -> String {
        guard node.responds(to: NSSelectorFromString("accessibilityIdentifier")) else { return "" }
        return node.value(forKey: "accessibilityIdentifier") as? String ?? ""
    }

    private static func has(_ identifier: String, in root: UIView) -> Bool {
        root.layoutIfNeeded()
        return AccessibilityTreeForTests.first(in: root) { Self.identifier(of: $0) == identifier } != nil
    }

    /// 首页那一整页有自己的标识，里面只有画布一样东西时会把画布的盖掉：认画布里的区块，空方案认它的提示。
    private static func showsFreeformPage(in root: UIView) -> Bool {
        root.layoutIfNeeded()
        let emptyTitle = HomeFreeformText.string("home_freeform_empty_title")
        return AccessibilityTreeForTests.first(in: root) {
            let identifier = Self.identifier(of: $0)
            return identifier == "home.freeform.canvas" || identifier.hasPrefix("home.freeform.section.")
                || identifier.hasPrefix("home.freeform.item.") || $0.accessibilityLabel == emptyTitle
        } != nil
    }

    /// 首页自己那个上下滚动的视图（横排卡片也是滚动视图，都比它矮）。
    private static func pageScroll(in root: UIView) -> UIScrollView? {
        var found: UIScrollView?
        func visit(_ view: UIView) {
            if let scroll = view as? UIScrollView, scroll.bounds.height > (found?.bounds.height ?? 400) { found = scroll }
            view.subviews.forEach(visit)
        }
        visit(root)
        return found
    }
}
#endif
