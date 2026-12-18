import XCTest
import SwiftUI
import UIKit
import Observation
import PrimuseKit
@testable import Primuse

final class StandardLibrarySectionTabsTests: XCTestCase {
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
