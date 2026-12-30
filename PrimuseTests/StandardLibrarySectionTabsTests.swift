import XCTest
import SwiftUI
import UIKit
import Observation
import PrimuseKit
@testable import Primuse

final class StandardLibrarySectionTabsTests: XCTestCase {
    func testExtraSectionRestoresOnlyInStandardTabsAndPreservesHiddenDestinations() {
        let extra = AppTabConfiguration.extraTabValue
        for mask in 0..<15 {
            let original = AppTabConfiguration(hiddenMask: mask)
            let customized = AppNavigationRootLayout.standardTabs.tabConfiguration(hiddenMask: mask, extraSection: .playlists)
            XCTAssertEqual(customized.selection(for: extra), extra)
            XCTAssertEqual(customized.hiddenMask, mask)
            for tab in AppNavigationTab.allCases {
                XCTAssertEqual(customized.selection(for: tab.rawValue), original.selection(for: tab.rawValue))
            }
            XCTAssertEqual(original.selection(for: extra), original.visibleTabs.first?.rawValue)
        }
        for layout in [AppNavigationRootLayout.standardSidebar, .minimal, .homeOnly] {
            let configuration = layout.tabConfiguration(hiddenMask: 1, extraSection: .playlists)
            XCTAssertNil(configuration.extraSection)
            XCTAssertEqual(configuration.selection(for: extra), AppNavigationTab.home.rawValue)
        }
    }

    @MainActor
    func testExtraSectionAndLibrarySearchStayIndependent() {
        let search = LibrarySearchNavigation()
        let extra = AppTabConfiguration.extraTabValue
        let owner = UUID()
        search.register(owner: UUID(), tab: 1) { LibrarySearchScope(title: "Album", songIDs: ["track-a"]) }
        search.register(owner: owner, tab: extra) { LibrarySearchScope(title: "Playlist", songIDs: ["track-b"]) }
        XCTAssertEqual(search.scope(for: extra)?.songIDs, ["track-b"])
        XCTAssertEqual(search.scope(for: 1)?.songIDs, ["track-a"])
        search.remove(owner: owner)
        XCTAssertNil(search.scope(for: extra))
        XCTAssertEqual(search.scope(for: 1)?.songIDs, ["track-a"])
    }

    func testSubtabsRemainVisibleWithoutTriggersAndCollapseWithEitherTrigger() {
        for pull in [false, true] {
            for doubleTap in [false, true] {
                let presentation = HomeSubtabPresentation(pullDown: pull, doubleTap: doubleTap)
                XCTAssertEqual(presentation.isVisible(enabled: true, expanded: false), !pull && !doubleTap)
                XCTAssertTrue(presentation.isVisible(enabled: true, expanded: true))
                XCTAssertFalse(presentation.isVisible(enabled: false, expanded: true))
            }
        }
    }

    func testSubtabPullIgnoresShortAndHorizontalDrags() {
        XCTAssertFalse(HomeSubtabPresentation.acceptsPull(translationX: 0, translationY: 12))
        XCTAssertFalse(HomeSubtabPresentation.acceptsPull(translationX: 60, translationY: 35))
        XCTAssertTrue(HomeSubtabPresentation.acceptsPull(translationX: 4, translationY: 35))
        XCTAssertTrue(HomeSubtabPresentation.acceptsPull(translationX: 4, translationY: -35))
    }

    @MainActor
    func testShelfSubtabsFilterBooksAndExpandFinishedWithoutChangingSavedPreference() async throws {
        let suite = "HomeShelfSubtabsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let library = MusicLibrary(storageDirectory: directory)
        await library.whenReady()
        let songs = (0..<3).map { index in
            Song(id: "subtab-book-\(index)", title: "Chapter", albumTitle: "Book \(index)",
                 artistName: "Author", duration: 300,
                 fileFormat: .m4a, filePath: "/subtabs/\(index).m4b", sourceID: suite, genre: "Audiobook")
        }
        let model = SpokenWordBooksModel()
        await model.refresh(
            songs: songs,
            positions: [songs[0].id: .init(position: 60, duration: 300, updatedAt: Date())],
            finishedAt: [songs[2].id: Date()]
        )
        let snapshot = model.snapshot
        XCTAssertEqual(snapshot.shelf.count, 1)
        XCTAssertEqual(snapshot.finished.count, 1)
        var built: Set<String> = []
        SpokenWordShelfDiagnostics.didBuildCell = { built.insert($0) }
        defer { SpokenWordShelfDiagnostics.didBuildCell = nil }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        defer { window.isHidden = true; window.rootViewController = nil }
        for section in [SpokenWordShelfSection.shelf, .finished] {
            built = []
            let host = UIHostingController(rootView: ScrollView {
                SpokenWordShelfContent(snapshot: snapshot, showsArchived: false, section: section)
                    .padding(.horizontal, 16)
            }
                .environment(library)
                .environment(AppServices.shared.playerService)
                .environment(AppServices.shared.sourceManager)
                .environment(ThemeService())
                .defaultAppStorage(defaults))
            window.rootViewController = host
            window.isHidden = false
            try await Task.sleep(for: .milliseconds(500))
            // 书架页的「书架」一节里在听的书也留在原位（#418），和视图一样按 InPlace 两份比。
            let expected = section == .shelf ? snapshot.shelfInPlace : snapshot.finishedInPlace
            XCTAssertEqual(built, Set(expected.map(\.id)))
            XCTAssertFalse(defaults.bool(forKey: "spokenWord.shelf.showsFinished"))
            attach(window, name: "home-subtabs-books-\(section.rawValue)")
            window.isHidden = true
            window.rootViewController = nil
        }
    }

    @MainActor
    func testDefaultIsOffAndRestoreDefaultsTurnsItOff() {
        withDefaults { defaults in
            let key = HomeFilterBarConfiguration.showsLibrarySectionsKey
            XCTAssertFalse(defaults.bool(forKey: key))
            defaults.set(true, forKey: key)
            defaults.set(true, forKey: HomeSubtabPresentation.pullDownKey)
            defaults.set(true, forKey: HomeSubtabPresentation.doubleTapKey)
            XCTAssertTrue(defaults.bool(forKey: key))
            HomeView.restoreDefaultSectionVisibility(defaults: defaults)
            XCTAssertFalse(defaults.bool(forKey: key))
            XCTAssertFalse(defaults.bool(forKey: HomeSubtabPresentation.pullDownKey))
            XCTAssertFalse(defaults.bool(forKey: HomeSubtabPresentation.doubleTapKey))
        }
    }

    func testMusicTabsFollowLibraryOrderAndHiddenSections() {
        let first: [LibrarySection] = [.artists, .albums, .songs, .favorites]
        let order = first + LibraryDisplayConfiguration.defaultSectionOrder.filter { !first.contains($0) }
        let visible = LibraryDisplayConfiguration.visibleSections(
            orderRawValue: LibraryDisplayConfiguration.encodeSectionOrder(order),
            hiddenRawValue: LibraryDisplayConfiguration.encodeHiddenSections([.albums, .genres])
        )
        let tabs = StandardLibrarySectionTabsPolicy.sections(
            enabled: true, mode: .standard, selection: .songs, visibleSections: visible
        )
        XCTAssertEqual(Array(tabs.prefix(3)), [.artists, .songs, .favorites])
        XCTAssertFalse(tabs.contains(.albums))
        XCTAssertFalse(tabs.contains(.genres))
        XCTAssertFalse(tabs.contains(.radio))
        XCTAssertFalse(tabs.contains(.spokenWord))
        XCTAssertFalse(tabs.contains(.podcasts))
    }

    func testDisabledMinimalAndNonMusicPagesHaveNoExtraTabs() {
        let visible: [LibrarySection] = [.favorites, .songs, .albums, .radio, .spokenWord, .podcasts]
        XCTAssertTrue(StandardLibrarySectionTabsPolicy.sections(
            enabled: false, mode: .standard, selection: nil, visibleSections: visible
        ).isEmpty)
        XCTAssertTrue(StandardLibrarySectionTabsPolicy.sections(
            enabled: true, mode: .minimal, selection: .songs, visibleSections: visible
        ).isEmpty)
        for selection in [LibrarySection.radio, .spokenWord, .podcasts] {
            XCTAssertTrue(StandardLibrarySectionTabsPolicy.sections(
                enabled: true, mode: .standard, selection: selection, visibleSections: visible
            ).isEmpty)
        }
    }

    func testSettingsSearchFindsCategoryToggleOnHomePage() {
        let id = "home.librarySectionTabs"
        XCTAssertEqual(SettingsCatalog.byID[id]?.page, .home)
        XCTAssertEqual(SettingsCatalog.byID[id]?.anchorID, id)
        for query in ["子标签", "分类", "category tabs"] {
            XCTAssertTrue(SettingsCatalog.search(query).contains { $0.id == id }, query)
        }
    }

    @MainActor
    func testLiveToggleRemovesReservedSpaceAndPreservesSelection() async throws {
        let suite = "StandardLibrarySectionTabsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        // 分类条要看资料库里有没有环境音，得有一份资料库在环境里。
        let library = MusicLibrary(storageDirectory: directory)
        await library.whenReady()
        let probe = SectionTabsProbe()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let host = UIHostingController(rootView: SectionTabsHarness(probe: probe)
            .environment(library)
            .defaultAppStorage(defaults)
            .environment(\.locale, Locale(identifier: "zh-Hans")))
        host.safeAreaRegions = []
        window.rootViewController = host
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil }
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(probe.height, 0, accuracy: 0.5)

        defaults.set(true, forKey: HomeFilterBarConfiguration.showsLibrarySectionsKey)
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(probe.height, 42, accuracy: 0.5)
        attach(window, name: "standard-category-tabs-portrait")
        window.frame = CGRect(x: 0, y: 0, width: 844, height: 390)
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(probe.height, 42, accuracy: 0.5)
        attach(window, name: "standard-category-tabs-landscape")

        defaults.set(false, forKey: HomeFilterBarConfiguration.showsLibrarySectionsKey)
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(probe.height, 0, accuracy: 0.5)
        XCTAssertEqual(probe.selection, .albums)
    }

    @MainActor
    func testLibraryNavigationKeepsTabsAboveScrollingContent() async throws {
        let suite = "LibrarySectionBarTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        defaults.set(true, forKey: HomeFilterBarConfiguration.showsLibrarySectionsKey)
        let library = MusicLibrary(storageDirectory: directory)
        await library.whenReady()
        library.addSongs((0..<24).map { index in
            Song(id: "section-bar-\(index)", title: "歌曲 \(index)",
                 albumTitle: "专辑 \(index)", artistName: "艺术家", duration: 180,
                 fileFormat: .flac, filePath: "/section-bar/\(index).flac", sourceID: "section-bar")
        })
        for _ in 0..<100 where library.visibleSongs.count != 24 {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(library.visibleSongs.count, 24)
        let radio = RadioStationsStore(storeURL: directory.appendingPathComponent("radio.json"))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        let host = UIHostingController(rootView: LibraryView()
            .environment(library)
            .environment(SourcesStore(storageDirectoryURL: directory))
            .environment(AppServices.shared.playerService)
            .environment(radio)
            .environment(AppServices.shared.sourceManager)
            .environment(ThemeService())
            .environment(\.appNavigationMode, .standard)
            .environment(\.locale, Locale(identifier: "zh-Hans"))
            .defaultAppStorage(defaults))
        window.rootViewController = host
        window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil }

        func scrollViews(in view: UIView) -> [UIScrollView] {
            ((view as? UIScrollView).map { [$0] } ?? []) + view.subviews.flatMap { scrollViews(in: $0) }
        }
        for style in [UIUserInterfaceStyle.light, .dark] {
            window.overrideUserInterfaceStyle = style
            try await Task.sleep(for: .milliseconds(400))
            let scrolls = scrollViews(in: window)
            let tabs = try XCTUnwrap(scrolls.first {
                $0.contentSize.width > $0.bounds.width + 1
            })
            let content = try XCTUnwrap(scrolls.max { $0.bounds.height < $1.bounds.height })
            XCTAssertGreaterThan(content.contentSize.height + content.adjustedContentInset.top
                                 + content.adjustedContentInset.bottom, content.bounds.height)
            content.setContentOffset(CGPoint(x: 0, y: -content.adjustedContentInset.top), animated: false)
            try await Task.sleep(for: .milliseconds(250))
            let tabFrame = tabs.convert(tabs.bounds, to: window)
            XCTAssertGreaterThan(tabFrame.maxY, window.safeAreaInsets.top)
            let appearance = style == .dark ? "dark" : "light"
            attach(window, name: "library-category-bar-\(appearance)-top")

            content.setContentOffset(CGPoint(x: 0, y: 180), animated: false)
            try await Task.sleep(for: .milliseconds(300))
            let scrolledTabFrame = tabs.convert(tabs.bounds, to: window)
            XCTAssertEqual(scrolledTabFrame.minY, tabFrame.minY, accuracy: 1)
            attach(window, name: "library-category-bar-\(appearance)-scrolled")
        }
    }

    private func withDefaults(_ operation: (UserDefaults) -> Void) {
        let suite = "StandardLibrarySectionTabsTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        operation(defaults)
    }

    @MainActor
    private func attach(_ window: UIWindow, name: String) {
        window.layoutIfNeeded()
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(size: window.bounds.size, format: format).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        let attachment = XCTAttachment(image: image)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}

@MainActor @Observable
private final class SectionTabsProbe {
    var height: CGFloat = -1
    var selection: LibrarySection? = .albums
}

private struct SectionTabsHarness: View {
    @Bindable var probe: SectionTabsProbe

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 0) {
                StandardLibrarySectionTabs(selection: probe.selection) { probe.selection = $0 }
            }
            .frame(maxWidth: .infinity)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { probe.height = $0 }
            Color.clear
        }
        .background(Color(uiColor: .systemBackground))
        .environment(\.appNavigationMode, .standard)
    }
}

@MainActor
extension StandardLibrarySectionTabsTests {
    func testMinimalNavigationFromStandardMVKeepsIndicatorAndRenderedSectionAligned() async throws {
        LaunchDiagnostics.exitSafeMode()
        let suite = "minimal.mv.sync.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(true, forKey: "primuse.hasSeenOnboarding")
        defaults.set(AppNavigationMode.standard.rawValue, forKey: AppNavigationMode.storageKey)
        defaults.set(1, forKey: "primuse.navigation.selectedTab.v1")
        defaults.set("section:musicVideos", forKey: "primuse.navigation.libraryPage.v1")
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("minimal-mv-sync-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: dir)
        }
        let library = MusicLibrary(storageDirectory: dir)
        await library.whenReady()
        var mvSong = Song(id: "sync-mv", title: "MV", duration: 180, fileFormat: .flac, filePath: "/m/v.flac", sourceID: "s")
        mvSong.mvPath = "/m/v.mp4"
        library.addSongs([
            Song(id: "sync-s", title: "Track", duration: 180, fileFormat: .mp3, filePath: "/m/t.mp3", sourceID: "s"),
            mvSong
        ])

        let s = AppServices.shared
        let rootView = ContentView(homeModel: HomeView.Model())
            .environment(s.themeService)
            .environment(s.playerService)
            .environment(s.playerService.audioEngine)
            .environment(s.playerService.equalizerService)
            .environment(s.playerService.audioEffectsService)
            .environment(library)
            .environment(s.sourcesStore)
            .environment(s.radioStationsStore)
            .environment(s.sourceManager)
            .environment(s.scraperSettingsStore)
            .environment(s.scraperService)
            .environment(s.playbackSettingsStore)
            .environment(s.scanService)
            .environment(s.serverCatalogAutoRefresh)
            .environment(s.cloudSync)
            .environment(s.metadataBackfill)
            .environment(s.updateChecker)
            .environment(s.coverTintProvider)
            .environment(s.appleMusic)
            .environment(s.appleMusicLibrary)
            .environment(s.dlnaRenderer)
            .environment(s.visualizer)
            .environment(s.duplicateCleanup)
            .environment(s.batchRemoval)
            .environment(s.serverListeningStats)
            .environment(s.musicIntelligence)
            .environment(s.audioCacheSync)
            .environment(\.pmIsPhoneIdiom, true)
            .environment(\.locale, Locale(identifier: "zh-Hans"))
            .defaultAppStorage(defaults)

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = AccessibilityTreeForTests.makeWindow(in: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        let host = UIHostingController(rootView: rootView)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { AccessibilityTreeForTests.tearDown(window); window.rootViewController = nil }

        func collectAll(_ root: Any) -> [NSObject] {
            var out: [NSObject] = []
            var seen = Set<ObjectIdentifier>()
            func walk(_ node: Any) {
                guard let obj = node as? NSObject, seen.insert(ObjectIdentifier(obj)).inserted else { return }
                out.append(obj)
                let count = obj.accessibilityElementCount()
                if count > 0, count < 500 {
                    for idx in 0..<count {
                        if let c = obj.accessibilityElement(at: idx) { walk(c) }
                    }
                }
                if let children = obj.accessibilityElements {
                    for c in children { walk(c) }
                }
                if let view = obj as? UIView {
                    for sub in view.subviews where !sub.isHidden && sub.alpha > 0 { walk(sub) }
                }
            }
            walk(root)
            return out
        }

        func assertMinimalShowsSection(_ expected: LibrarySection, label: String) {
            window.layoutIfNeeded()
            let nodes = collectAll(window)
            let labels = nodes.compactMap { $0.accessibilityLabel }.filter { !$0.isEmpty }
            let selected = nodes.filter { $0.accessibilityTraits.contains(.selected) }.compactMap { $0.accessibilityLabel }
            XCTAssertEqual(
                defaults.string(forKey: "primuse.minimal.musicSection.v1"),
                expected.rawValue,
                "\(label): minimalMusicSectionRaw must match \(expected.rawValue)"
            )
            XCTAssertEqual(
                defaults.string(forKey: "primuse.navigation.libraryPage.v1"),
                "section:\(expected.rawValue)",
                "\(label): persisted libraryPage must match \(expected.rawValue)"
            )
            let expectedTitles = [expected.localizedTitle, expected == .musicVideos ? "MV" : "收藏"]
            XCTAssertTrue(
                selected.contains(where: { expectedTitles.contains($0) }),
                "\(label): top indicator must select \(expectedTitles), got \(selected)"
            )
            if expected == .musicVideos {
                XCTAssertTrue(labels.contains("最新 MV") || labels.contains("随机播放"), "\(label): expected MV body, got \(labels)")
                XCTAssertFalse(labels.contains("过滤收藏…"), "\(label): Favorites body must not render while MV is selected")
            } else if expected == .favorites {
                XCTAssertTrue(labels.contains("过滤收藏…") || labels.contains("编辑"), "\(label): expected Favorites body, got \(labels)")
                XCTAssertFalse(labels.contains("最新 MV"), "\(label): MV body must not render while Favorites is selected")
            }
        }

        // 1. Direct switch Standard(MV) -> Minimal
        try await Task.sleep(for: .milliseconds(500))
        defaults.set(AppNavigationMode.minimal.rawValue, forKey: AppNavigationMode.storageKey)
        try await Task.sleep(for: .milliseconds(600))
        assertMinimalShowsSection(.musicVideos, label: "direct-standard-mv-to-minimal")

        // 2. Settings path: switch back to Standard(MV) -> Settings(3) -> Minimal -> Return CTA
        defaults.set(AppNavigationMode.standard.rawValue, forKey: AppNavigationMode.storageKey)
        defaults.set(LibrarySection.favorites.rawValue, forKey: "primuse.minimal.musicSection.v1")
        defaults.set(LibrarySection.favorites.rawValue, forKey: "primuse.minimal.librarySection.v1")
        defaults.set("section:musicVideos", forKey: "primuse.navigation.libraryPage.v1")
        defaults.set(1, forKey: "primuse.navigation.selectedTab.v1")
        try await Task.sleep(for: .milliseconds(350))
        defaults.set(3, forKey: "primuse.navigation.selectedTab.v1")
        try await Task.sleep(for: .milliseconds(300))
        defaults.set(AppNavigationMode.minimal.rawValue, forKey: AppNavigationMode.storageKey)
        try await Task.sleep(for: .milliseconds(400))
        let candidates = collectAll(window).filter { node in
            let id = (node as? UIAccessibilityIdentification)?.accessibilityIdentifier
            let label = node.accessibilityLabel ?? ""
            if id == "minimal.settings.back" {
                return true
            }
            return node.accessibilityTraits.contains(.button)
                && node.accessibilityFrame.minY < 180
                && (label == "返回" || label == "Back" || label == MinimalTopTab.music.title || label == "音乐")
        }
        let sortedCandidates = candidates.sorted { lhs, rhs in
            let lhsIsID = (lhs as? UIAccessibilityIdentification)?.accessibilityIdentifier == "minimal.settings.back"
            let rhsIsID = (rhs as? UIAccessibilityIdentification)?.accessibilityIdentifier == "minimal.settings.back"
            if lhsIsID != rhsIsID { return lhsIsID }
            let lhsIsControl = lhs is UIControl
            let rhsIsControl = rhs is UIControl
            if lhsIsControl != rhsIsControl { return lhsIsControl }
            return lhs.accessibilityFrame.minX < rhs.accessibilityFrame.minX
        }
        if let backButton = sortedCandidates.first {
            if let control = backButton as? UIControl {
                control.sendActions(for: .touchUpInside)
            }
            _ = backButton.accessibilityActivate()
        } else {
            XCTFail("Expected minimal.settings.back button on Settings in Minimal mode")
        }
        try await Task.sleep(for: .milliseconds(550))
        assertMinimalShowsSection(.musicVideos, label: "settings-standard-mv-to-minimal")

        // 3. Switching section in minimal keeps indicator and body aligned.
        let favTitles = [LibrarySection.favorites.localizedTitle, "收藏"]
        if let favBtn = collectAll(window).first(where: { favTitles.contains($0.accessibilityLabel ?? "") }) {
            _ = favBtn.accessibilityActivate()
        }
        try await Task.sleep(for: .milliseconds(450))
        assertMinimalShowsSection(.favorites, label: "tap-favorites-section")
    }
}

/// 摆出整个 `ContentView`（宽窗口是 iPad 的侧栏布局）或者资料库页，里面是一份小资料库；iPhone 模拟器上也按 iPad 的尺寸跑。
@MainActor
class SidebarChoiceTestCase: XCTestCase {
    static let sidebarKey = "primuse.navigation.sidebarItem.v1"
    static let pageKey = "primuse.navigation.libraryPage.v1"
    static let narrow = CGSize(width: 390, height: 844), wide = CGSize(width: 1180, height: 820)

    var hosted: SidebarChoiceWindow!
    var defaults: UserDefaults!
    var library: MusicLibrary!
    var sources: SourcesStore!
    /// 那一个音乐源的 id，也是每首歌 id 的开头。
    var suite = ""

    /// 一个音乐源，里面 Harbour 套着 Pier Nine，另有一个 Orchard；三张专辑、两位歌手、一种流派。
    override func setUp() async throws {
        try await super.setUp()
        let suite = "SidebarChoice-\(UUID().uuidString)"
        self.suite = suite
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        addTeardownBlock {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        library = closingAtTeardown(MusicLibrary(storageDirectory: directory, searchIndexDefaults: defaults))
        // 登记得晚的先做：页面先撤掉，曲库再关。
        let hosted = SidebarChoiceWindow()
        self.hosted = hosted
        addTeardownBlock { @MainActor in hosted.close() }
        await library.whenReady()
        sources = SourcesStore(storageDirectoryURL: directory.appendingPathComponent("sources"))
        sources.add(MusicSource(
            id: suite, name: "Attic Shelf", type: .webdav,
            extraConfig: MusicSource.encodeScannedDirectories(["/music"], into: nil, type: .webdav)
        ))
        let shelves = [
            ("Harbour", "Low Tide", "Mira Holt"), ("Harbour/Pier Nine", "Lantern Walk", "Mira Holt"), ("Orchard", "Windfall", "Owen Reed"),
        ]
        var songs: [Song] = []
        for (shelf, (folder, album, artist)) in shelves.enumerated() {
            for track in 1...2 {
                songs.append(Song(
                    id: "\(suite)-\(shelf)-\(track)", title: "Take \(shelf)\(track)", albumTitle: album, artistName: artist,
                    trackNumber: track, duration: 180, fileFormat: .flac, filePath: "/music/\(folder)/\(track).flac",
                    sourceID: suite, genre: "Folk"
                ))
            }
        }
        await library.addSongsAndWaitForCatalog(songs)
    }

    override func tearDown() async throws {
        hosted = nil
        library = nil
        sources = nil
        try await super.tearDown()
    }

    func showContent(
        item: SidebarItem, tab: Int? = nil, page: String = "", size: CGSize = wide, width: UIUserInterfaceSizeClass = .regular
    ) throws {
        LaunchDiagnostics.exitSafeMode()
        defaults.set(true, forKey: "primuse.hasSeenOnboarding")
        defaults.set(AppNavigationMode.standard.rawValue, forKey: AppNavigationMode.storageKey)
        defaults.set(tab ?? item.rawValueTab, forKey: AppTabSelection.key)
        defaults.set(item.rawValue, forKey: Self.sidebarKey)
        defaults.set(page, forKey: Self.pageKey)
        try hosted.show(
            services(ContentView(homeModel: HomeView.Model())).environment(\.allowsSidebarLayout, true), size: size, width: width
        )
    }

    /// App 注入给根视图的那些服务，资料库和音乐源换成这里自己的。
    func services<Content: View>(_ content: Content) -> some View {
        let s = AppServices.shared
        return content
            .environment(s.themeService).environment(s.playerService).environment(s.playerService.audioEngine)
            .environment(s.playerService.equalizerService).environment(s.playerService.audioEffectsService)
            .environment(library).environment(sources).environment(s.radioStationsStore).environment(s.sourceManager)
            .environment(s.scraperSettingsStore).environment(s.scraperService).environment(s.playbackSettingsStore)
            .environment(s.scanService).environment(s.serverCatalogAutoRefresh).environment(s.cloudSync)
            .environment(s.metadataBackfill).environment(s.updateChecker).environment(s.coverTintProvider)
            .environment(s.appleMusic).environment(s.appleMusicLibrary).environment(s.dlnaRenderer)
            .environment(s.visualizer).environment(s.duplicateCleanup).environment(s.batchRemoval)
            .environment(s.serverListeningStats).environment(s.musicIntelligence).environment(s.audioCacheSync)
            .environment(\.appNavigationMode, .standard)
            .environment(\.scenePhase, .active)
            .defaultAppStorage(defaults)
    }

    /// 第一页上面盖着几页。
    var depth: Int { (hosted.stack?.viewControllers.count ?? 1) - 1 }

    var shownTitle: String? { hosted.stack?.topViewController?.navigationItem.title }

    /// 停在第 `pages` 层，没有哪一页还在进出。
    func rests(at pages: Int) -> Bool {
        guard let stack = hosted.stack, stack.transitionCoordinator == nil else { return false }
        return stack.viewControllers.count == pages + 1
    }

    func waitUntil(
        _ step: String, timeout: Duration = .seconds(10), file: StaticString = #filePath, line: UInt = #line,
        _ condition: () -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(
            condition(), "\(step): timed out, depth=\(depth) title=\(shownTitle ?? "none")", file: file, line: line
        )
    }
}

/// 在侧栏（或者从别处跳进来）选了资料库的一类，看到的总是那一类自己的第一页，之前点进去几层、那几页在不在路径里都一样（#658）。
@MainActor
final class LibrarySidebarChoiceTests: SidebarChoiceTestCase {
    // MARK: 宽窗口：侧栏

    /// 反馈里的步骤：从资料库总览进「文件夹」，点开两层，再选侧栏上的别的分类。
    func testEveryOtherEntryShowsItsOwnPageAfterFoldersWereOpened() async throws {
        try showWideWindow(item: .library, page: "section:folders")
        try await waitUntil("the library opens at Folders") { self.rests(at: 1) }
        try await openFolder("Attic Shelf")
        try await openFolder("Harbour")
        XCTAssertEqual(depth, 3)
        choose(.libraryAlbums)
        try await assertShowsRoot(of: .albums)

        for (item, section) in [(SidebarItem.libraryArtists, LibrarySection.artists), (.librarySongs, .songs), (.libraryGenres, .genres)] {
            choose(.libraryFolders)
            try await openFolder("Attic Shelf")
            try await openFolder("Harbour")
            try await openFolder("Pier Nine")
            XCTAssertEqual(depth, 3)
            choose(item)
            try await assertShowsRoot(of: section)
        }
    }

    /// 走路径推进去的页（专辑、流派）和盖在它们上面的文件夹一样让开。
    func testAlbumAndGenrePagesGiveWayToo() async throws {
        let album = try XCTUnwrap(library.catalogAlbums().first { $0.title == "Low Tide" })
        let genre = try XCTUnwrap(library.catalogGenres().first)
        try showWideWindow(item: .library)
        try await waitUntil("the library overview") { self.showsOverview }
        try await openFromCard { LibraryDebugNavigation.push(album, in: .albums) }
        choose(.libraryArtists)
        try await assertShowsRoot(of: .artists)

        defaults.set("", forKey: Self.pageKey)
        choose(.library)
        try await waitUntil("back at the overview") { self.showsOverview }
        try await openFromCard { LibraryDebugNavigation.push(genre, in: .genres) }
        choose(.libraryAlbums)
        try await assertShowsRoot(of: .albums)
    }

    /// 文件夹还在推进来的时候连着换两项：停在最后选的那一项。
    func testTheLastEntryWinsWhileAFolderIsStillOpening() async throws {
        try showWideWindow(item: .libraryFolders)
        try await openFolder("Attic Shelf")
        try await openFolder("Harbour", waitsForPush: false)
        choose(.libraryAlbums)
        try await Task.sleep(for: .milliseconds(60))
        choose(.librarySongs)
        try await Task.sleep(for: .milliseconds(60))
        choose(.libraryArtists)
        try await assertShowsRoot(of: .artists)
    }

    /// 再点一下当前这一行：回到这一项的第一页，选中的还是它。每一行的旁听都挂在自己的单元格上，只有当前那一行会响应。
    func testChoosingTheCurrentEntryAgainReturnsToItsRoot() async throws {
        try showWideWindow(item: .libraryFolders)
        try await openFolder("Attic Shelf")
        try await openFolder("Harbour")
        hosted.showSidebar()
        try await waitUntil("the sidebar lists its rows") { self.hosted.sidebarRows.count > 5 }
        let rows = hosted.sidebarRows
        XCTAssertTrue(rows.allSatisfy { $0.row != nil }, "the listener sits on the list's own cell")
        XCTAssertEqual(rows.filter(\.isCurrent).count, 1)
        for row in rows where !row.isCurrent { row.rowTapped() }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(depth, 2, "another row's tap is the list's own business")

        try XCTUnwrap(rows.first(where: \.isCurrent)).rowTapped()
        try await waitUntil("back at Folders") { self.rests(at: 0) }
        XCTAssertEqual(defaults.string(forKey: Self.sidebarKey), SidebarItem.libraryFolders.rawValue)
        try await openFolder("Attic Shelf")
        XCTAssertEqual(depth, 1, "folders open as usual afterwards")

        // 资料库一打开就停在上次那一类，它的第一页从没露过面。
        try showWideWindow(item: .library, page: "section:folders")
        try await waitUntil("the library opens at Folders") { self.rests(at: 1) }
        try await openFolder("Attic Shelf")
        XCTAssertEqual(depth, 2)
        hosted.showSidebar()
        try await waitUntil("the sidebar of the new window") { self.hosted.sidebarRows.contains(where: \.isCurrent) }
        try XCTUnwrap(hosted.sidebarRows.first(where: \.isCurrent)).rowTapped()
        try await waitUntil("back at the overview") { self.showsOverview }
        XCTAssertEqual(defaults.string(forKey: Self.pageKey), "", "the overview is where the library opens next time")
    }

    /// 换进来的页面自己接着打开了一页（恢复上次的位置、「在资料库中显示」）：留下来的文件夹退掉，它打开的那一页留着。
    func testAPageTheNewEntryOpensItselfStays() async throws {
        try showWideWindow(item: .libraryFolders)
        try await openFolder("Attic Shelf")
        try await openFolder("Harbour")
        defaults.set("section:artists", forKey: Self.pageKey)
        choose(.library)
        try await waitUntil("the library with Artists on top") {
            self.rests(at: 1) && self.shownTitle == LibrarySection.artists.localizedTitle
        }
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(depth, 1)
        XCTAssertEqual(shownTitle, LibrarySection.artists.localizedTitle)

        // 这一页和点进去的专辑都是资料库自己的；换走以后一页也不留。
        LibraryDebugNavigation.push(try XCTUnwrap(library.catalogAlbums().first), in: .artists)
        try await waitUntil("an album on top of Artists") { self.rests(at: 2) }
        choose(.libraryFolders)
        try await waitUntil("Folders shows its own page") { self.rests(at: 0) }
        try await openFolder("Attic Shelf")
        XCTAssertEqual(depth, 1)
    }

    /// 文件夹那一页上还弹着编辑页：先不动，关掉以后才换成选的那一项。
    func testAnEditorOnTopOfAFolderIsNotTornDown() async throws {
        try showWideWindow(item: .libraryFolders)
        try await openFolder("Attic Shelf")
        let editor = UIViewController()
        try XCTUnwrap(hosted.stack?.topViewController).present(editor, animated: false)
        choose(.libraryAlbums)
        try await Task.sleep(for: .milliseconds(800))
        XCTAssertNotNil(editor.presentingViewController, "what is being written stays on screen")
        XCTAssertEqual(depth, 1)
        editor.dismiss(animated: false)
        try await assertShowsRoot(of: .albums)
    }

    /// 选过的分类记给窄窗口：拖窄换成标签栏以后资料库还开在这一类。
    func testTheChosenSectionIsRememberedForANarrowWindow() async throws {
        try showWideWindow(item: .library)
        try await waitUntil("the library overview") { self.showsOverview }
        choose(.libraryArtists)
        try await assertShowsRoot(of: .artists)
        XCTAssertEqual(defaults.string(forKey: Self.pageKey), "section:artists")
    }

    // MARK: 窄窗口：资料库标签

    /// 手机上、iPad 拖窄以后从首页的分类、小组件、播放页跳进资料库：同一类、别的类、一张专辑，都不被点进去的文件夹盖住。
    func testJumpingIntoTheLibraryFromElsewhereLeavesOpenedFolders() async throws {
        let album = try XCTUnwrap(library.catalogAlbums().first { $0.title == "Windfall" })
        for size in [Self.narrow, CGSize(width: 820, height: 1180)] {
            let probe = SidebarChoiceProbe()
            try hosted.show(services(SidebarChoiceHarness(probe: probe)), size: size, width: .compact)
            for (link, pages, remembered) in [
                (LibraryDeepLink.section(.folders), 1, "section:folders"), (.section(.albums), 1, "section:albums"),
                (.album(album), 1, "album:\(album.id)"), (.root, 0, ""),
            ] as [(LibraryDeepLink, Int, String)] {
                probe.deepLink = .section(.folders)
                try await waitUntil("Folders at \(size.width)") { self.rests(at: 1) && self.shownTitle != album.title }
                try await openFolder("Attic Shelf")
                try await openFolder("Harbour")
                XCTAssertEqual(depth, 3)
                probe.deepLink = link
                try await waitUntil("\(remembered) at \(size.width)") {
                    self.rests(at: pages) && self.defaults.string(forKey: Self.pageKey) == remembered
                }
                try await Task.sleep(for: .milliseconds(300))
                XCTAssertEqual(depth, pages, remembered)
                XCTAssertEqual(defaults.string(forKey: Self.pageKey), remembered)
                XCTAssertNil(probe.deepLink)
            }
        }
    }

    /// 极简模式：要去的那一类和要去的那一页是同一拍变的。停在点进去的文件夹里时也落在那一页上，不是只停在那一类。
    func testMinimalModeJumpsReachTheirPageFromInsideAFolder() async throws {
        let album = try XCTUnwrap(library.catalogAlbums().first { $0.title == "Windfall" })
        // 歌曲页按文件夹列着时，「在资料库中显示」会接着打开那首歌所在的文件夹：看得出这首歌有没有找着。
        let browseKey = LibrarySongBrowseModePreference.storageKey
        let previousBrowse = UserDefaults.standard.object(forKey: browseKey)
        defer { UserDefaults.standard.set(previousBrowse, forKey: browseKey) }
        for store in [UserDefaults.standard, defaults!] { store.set(LibrarySongBrowseMode.folder.rawValue, forKey: browseKey) }

        for (link, section, landmark) in [
            (LibraryDeepLink.album(album), LibrarySection.albums, album.title), (.song("\(suite)-2-1"), .songs, "Take 21"),
        ] {
            let probe = SidebarChoiceProbe()
            probe.minimalSection = .folders
            try hosted.show(services(SidebarChoiceHarness(probe: probe)), size: Self.narrow, width: .compact)
            try await waitUntil("Folders") { self.rests(at: 1) }
            try await openFolder("Attic Shelf")
            try await openFolder("Harbour")
            XCTAssertEqual(depth, 3)
            probe.minimalSection = section
            probe.deepLink = link
            // 分类页垫在底下，要去的那一页在它上面。
            try await waitUntil(landmark) { self.rests(at: 2) && !self.hosted.elements(named: landmark).isEmpty }
            try await Task.sleep(for: .milliseconds(400))
            XCTAssertEqual(depth, 2, landmark)
            XCTAssertFalse(hosted.elements(named: landmark).isEmpty, landmark)
            XCTAssertEqual(probe.minimalSection, section)
            XCTAssertNil(probe.deepLink)
        }
    }

    // MARK: 搭台

    /// 在侧栏换到 `item`：侧栏那一行写的就是这个键。
    private func choose(_ item: SidebarItem) {
        defaults.set(item.rawValue, forKey: Self.sidebarKey)
    }

    private func showWideWindow(item: SidebarItem, page: String = "") throws {
        try showContent(item: item, page: page)
    }

    private var showsOverview: Bool { rests(at: 0) && shownTitle == String(localized: "library_title") }

    /// 像点一下总览上的卡片那样，沿着路径打开专辑、流派。
    private func openFromCard(_ tap: () -> Void) async throws {
        // 换完页马上就点，人没有这么快。
        try await Task.sleep(for: .milliseconds(200))
        tap()
        try await waitUntil("the page of that card opens") { self.rests(at: 1) }
    }

    /// 像点一下那样打开名字里带 `name` 的文件夹。
    private func openFolder(_ name: String, waitsForPush: Bool = true) async throws {
        // 换完页马上就点，人没有这么快。
        try await Task.sleep(for: .milliseconds(200))
        let before = depth
        try await waitUntil("\(name) is listed") { !self.hosted.elements(named: name).isEmpty }
        for element in hosted.elements(named: name) where depth == before {
            if element.accessibilityActivate() { try await waitForPush(above: before) }
        }
        // 列表里的行由列表的选中来打开。
        if depth == before, hosted.selectListRow(named: name) { try await waitForPush(above: before) }
        XCTAssertEqual(depth, before + 1, "\(name) opens")
        guard waitsForPush else { return }
        try await waitUntil("\(name) has opened") { self.rests(at: before + 1) }
    }

    private func waitForPush(above pages: Int) async throws {
        let deadline = ContinuousClock.now + .seconds(1)
        while depth == pages, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
    }

    private func assertShowsRoot(of section: LibrarySection, file: StaticString = #filePath, line: UInt = #line) async throws {
        try await waitUntil("\(section) shows its own page", file: file, line: line) {
            self.rests(at: 0) && self.shownTitle == section.localizedTitle
        }
        // 退掉的页不会自己再回来。
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(depth, 0, "\(section)", file: file, line: line)
        XCTAssertEqual(shownTitle, section.localizedTitle, file: file, line: line)
    }
}

/// 摆着被测页面的那个窗口，和从里面找东西的办法。
@MainActor
final class SidebarChoiceWindow {
    private var window: UIWindow?
    private var previousKeyWindow: UIWindow?

    func show<Content: View>(_ content: Content, size: CGSize, width: UIUserInterfaceSizeClass) throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.session.role == .windowApplication })
        if let window {
            window.isHidden = true
            window.rootViewController = nil
        } else {
            previousKeyWindow = scene.keyWindow
        }
        let window = AccessibilityTreeForTests.makeWindow(in: scene)
        window.frame = CGRect(origin: .zero, size: size)
        window.traitOverrides.horizontalSizeClass = width
        window.traitOverrides.verticalSizeClass = .regular
        window.rootViewController = UIHostingController(rootView: content)
        window.makeKeyAndVisible()
        self.window = window
    }

    /// 像拖动窗口边缘那样换个大小，页面还是那一份。
    func resize(to size: CGSize, width: UIUserInterfaceSizeClass) {
        window?.frame = CGRect(origin: .zero, size: size)
        window?.traitOverrides.horizontalSizeClass = width
        window?.layoutIfNeeded()
    }

    func close() {
        guard let window else { return }
        AccessibilityTreeForTests.tearDown(window)
        window.rootViewController = nil
        self.window = nil
        previousKeyWindow?.makeKey()
        previousKeyWindow = nil
    }

    /// 屏幕上正用着的那条导航栈：宽窗口里是详情栏，窄窗口里是选中那个标签的。直接从视图控制器里找，不靠被测的探针。
    var stack: UINavigationController? {
        let detail = controllers.lazy.compactMap { $0 as? UISplitViewController }.first?.viewController(for: .secondary)
        return Self.controllers(in: detail ?? window?.rootViewController).lazy.compactMap { $0 as? UINavigationController }
            .first { $0.viewIfLoaded?.window != nil && Self.isOnSelectedTab($0) }
    }

    /// 设置那个标签会提前排好版，没选中时也可能在窗口里。
    private static func isOnSelectedTab(_ controller: UIViewController) -> Bool {
        var page = controller
        while let parent = page.parent {
            if let tabs = parent as? UITabBarController, tabs.selectedViewController !== page { return false }
            page = parent
        }
        return true
    }

    var sidebarRows: [SidebarReselectProbe.ProbeView] { window.map { Self.views(in: $0) } ?? [] }

    var hasSidebar: Bool { controllers.contains { $0 is UISplitViewController } }

    func showSidebar() {
        controllers.lazy.compactMap { $0 as? UISplitViewController }.first?.show(.primary)
    }

    /// 最上面那一页上名字里带 `name` 的元素，按钮排在前面。
    func elements(named name: String) -> [NSObject] {
        guard let page = stack?.topViewController?.viewIfLoaded else { return [] }
        page.layoutIfNeeded()
        var buttons: [NSObject] = [], others: [NSObject] = []
        _ = AccessibilityTreeForTests.first(in: page) { node in
            guard node.accessibilityLabel?.contains(name) == true else { return false }
            if node.accessibilityTraits.contains(.button) { buttons.append(node) } else { others.append(node) }
            return false
        }
        return buttons + others
    }

    func selectListRow(named name: String) -> Bool {
        guard let page = stack?.topViewController?.viewIfLoaded else { return false }
        for list in Self.views(in: page) as [UICollectionView] {
            let cell = list.visibleCells.first { cell in
                AccessibilityTreeForTests.first(in: cell) { $0.accessibilityLabel?.contains(name) == true } != nil
            }
            guard let cell, let position = list.indexPath(for: cell) else { continue }
            list.delegate?.collectionView?(list, didSelectItemAt: position)
            return true
        }
        return false
    }

    private var controllers: [UIViewController] { Self.controllers(in: window?.rootViewController) }

    private static func controllers(in root: UIViewController?) -> [UIViewController] {
        var found = [root].compactMap { $0 }
        var next = 0
        while next < found.count {
            found.append(contentsOf: found[next].children)
            next += 1
        }
        return found
    }

    private static func views<Kind: UIView>(in view: UIView) -> [Kind] {
        ((view as? Kind).map { [$0] } ?? []) + view.subviews.flatMap { views(in: $0) as [Kind] }
    }
}

@MainActor @Observable
private final class SidebarChoiceProbe {
    var deepLink: LibraryDeepLink?
    /// 给了就是极简模式，停在这一类。
    var minimalSection: LibrarySection?
}

/// 资料库页外面那一层。极简模式里停在哪一类由外面说了算，页面自己换了类也告诉外面，和 `ContentView` 一样。
private struct SidebarChoiceHarness: View {
    @Bindable var probe: SidebarChoiceProbe

    var body: some View {
        LibraryView(deepLink: $probe.deepLink, targetMinimalSection: probe.minimalSection) { section in
            if probe.minimalSection != nil, let section { probe.minimalSection = section }
        }
        .environment(\.appNavigationMode, probe.minimalSection == nil ? .standard : .minimal)
    }
}
