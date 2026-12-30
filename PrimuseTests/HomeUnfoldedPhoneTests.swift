import PrimuseKit
import SwiftUI
import UIKit
import XCTest
@testable import Primuse

/// 真实的首页、首页编辑页和资料库总览在 iPhone Duo 两块屏幕上各排几列。
///
/// 展开后「最近添加」单独占一整行,却按手机固定两列排,一张封面有半个屏幕宽(MSG-203)。
/// 首页的快照直接给,场景停在未激活:首页照快照画,不去重新算。
@MainActor
final class HomeUnfoldedPhoneTests: XCTestCase {
    private enum Page {
        case home, editor, library
    }

    private static let titles = [
        "Harbour", "Lantern", "Meadow", "Quarry", "Sundial", "Thicket",
        "Viaduct", "Windmill", "Orchard", "Causeway", "Foundry", "Glasshouse",
    ]
    private static let inner = CGSize(width: 951, height: 669)
    /// 和内屏一样宽、排法也一样,高一些:网格第三行也在画面里,懒加载的格子都建出来,数得到。
    private static let tallInner = CGSize(width: 951, height: 900)
    private static let outer = CGSize(width: 466, height: 678)

    private var directory: URL!
    private var suite = ""
    private var defaults: UserDefaults!
    private var library: MusicLibrary!
    private var sources: SourcesStore!
    private var player: AudioPlayerService!
    private var radio: RadioStationsStore!
    private var snapshotCache: HomeInitialSnapshotCacheStore!
    private var model: HomeView.Model!
    private var window: UIWindow?
    private var host: UIHostingController<AnyView>?

    override func setUp() async throws {
        try await super.setUp()
        suite = "HomeUnfoldedPhoneTests.\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        library = closingAtTeardown(MusicLibrary(storageDirectory: directory.appendingPathComponent("library", isDirectory: true)))
        await library.whenReady()
        sources = SourcesStore(storageDirectoryURL: directory.appendingPathComponent("sources", isDirectory: true))
        player = AudioPlayerService(
            library: library,
            playbackSettings: PlaybackSettingsStore(defaults: defaults),
            playbackSessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json")),
            activateAudioSession: { _ in }
        )
        radio = RadioStationsStore(storeURL: directory.appendingPathComponent("radio.json"))
        snapshotCache = HomeInitialSnapshotCacheStore(directory: directory, defaultsSuite: suite)

        for key in HomeView.defaultSectionVisibility.keys { defaults.set(false, forKey: key) }
        defaults.set(true, forKey: "primuse.home.showRecentlyAdded")
        var layout = HomeSectionLayoutConfiguration()
        layout.setStyle(.grid, for: .recentlyAdded)
        layout.setStyle(.grid, for: .topArtists)
        defaults.set(layout.encoded(), forKey: HomeSectionLayoutConfiguration.storageKey)
        // 所有区块都写上,要看的两块排最前:没写的会补回各自默认的位置,编辑页里隐藏的区块也占一条,会把它们挤到屏幕外。
        let front: [HomeSectionKind] = [.recentlyAdded, .topArtists]
        let order = front + HomeSectionConfiguration.defaultOrder.filter { !front.contains($0) }
        defaults.set(HomeSectionConfiguration.encode(order), forKey: HomeSectionConfiguration.orderKey)

        model = HomeView.Model()
        model.snapshot.hasContent = true
        model.snapshot.recentlyAddedAlbums = Self.titles.enumerated().map { index, title in
            HomeView.HomeAlbumTile(
                album: Album(id: "album-\(index)", title: title, artistName: "Fixture Artist", songCount: 8), artworkSong: nil
            )
        }
        model.snapshot.topArtists = (0..<8).map { Artist(id: "artist-\($0)", name: "Fixture Performer \($0)") }
        model.isPrepared = true
    }

    override func tearDown() async throws {
        defaults?.removePersistentDomain(forName: suite)
        if let directory { try? FileManager.default.removeItem(at: directory) }
        player = nil
        radio = nil
        snapshotCache = nil
        library = nil
        sources = nil
        model = nil
        try await super.tearDown()
    }

    func testCarouselGrowsOnUnfoldAndRestoresBothSizesOnFold() async throws {
        defer { unmount() }
        for (size, outer, inner) in [(HomeCoverSize.large, CGFloat(132), CGFloat(160)), (.small, 104, 128)] {
            var layout = HomeSectionLayoutConfiguration()
            layout.setStyle(.carousel, for: .recentlyAdded)
            layout.setCoverSize(size, for: .recentlyAdded)
            defaults.set(layout.encoded(), forKey: HomeSectionLayoutConfiguration.storageKey)
            for (canvas, expected) in [(Self.outer, outer), (Self.inner, inner), (Self.outer, outer)] {
                try await show(.home, on: canvas)
                try await assertCarouselWidth(expected)
            }
            unmount()
        }
    }

    func testFreeformCarouselGrowsOnUnfoldAndMatchesPreview() async throws {
        let scheme = HomeFreeformScheme(id: "fixture", name: "Fixture", blocks: [
            HomeFreeformBlock(id: "covers", displayStyle: .coverCarousel, itemLimit: 12, rowCount: 1, source: .dynamicFeed(.recentlyAddedAlbums)),
        ])
        let workspace = HomeFreeformWorkspace(activeMode: .freeform(schemeID: scheme.id), schemes: [scheme])
        defaults.set(workspace.encoded(), forKey: HomeFreeformWorkspace.storageKey)
        defer { unmount() }
        try await show(.home, on: Self.outer)
        try await assertCarouselWidth(148)
        try await show(.home, on: Self.inner)
        try await assertCarouselWidth(172)
        try await show(.editor, on: Self.inner)
        try await assertCarouselWidth(172)
    }

    func testEditorialAlbumChangesWidthOnlyWhenItHasAnIntroduction() async throws {
        let scheme = HomeFreeformScheme(id: "fixture", name: "Fixture", blocks: [
            HomeFreeformBlock(id: "albums", displayStyle: .editorial, source: .dynamicFeed(.recentlyAddedAlbums)),
        ])
        let workspace = HomeFreeformWorkspace(activeMode: .freeform(schemeID: scheme.id), schemes: [scheme])
        defaults.set(workspace.encoded(), forKey: HomeFreeformWorkspace.storageKey)
        let subject = LibraryInsightSubject.album(title: Self.titles[1], artist: "Fixture Artist", year: nil,
                                                   genres: [], tracks: [])
        let store = LibraryInsightStore.shared
        defer { unmount() }
        try await show(.home, on: Self.inner)
        try await assertCarouselWidth(172)
        store.saveEdit(subject, summary: "An evening by the river", tags: [], aiDraft: nil, library: library)
        // 相邻两张的中心距扣除间隔，等于一张普通封面与一张图文卡的平均宽度。
        try await assertCarouselWidth((172 + 344) / 2)
        store.remove(subject, library: library)
        try await assertCarouselWidth(172)
    }

    /// 可访问区域只包住图片和文字，量相邻两张卡的中心距，扣掉横排间隔。
    private func assertCarouselWidth(_ expected: CGFloat, file: StaticString = #filePath, line: UInt = #line) async throws {
        var width: CGFloat = 0
        for _ in 0..<15 {
            let cards = try await albumCards(atLeast: 2)
            let first = try XCTUnwrap(cards.first)
            let next = try XCTUnwrap(cards.dropFirst().first)
            width = abs(next.midX - first.midX) - 14
            if abs(width - expected) <= 1 { break }
        }
        XCTAssertEqual(width, expected, accuracy: 1, file: file, line: line)
    }

    func testRecentAlbumsKeepPhoneSizedCoversAfterUnfolding() async throws {
        defer { unmount() }
        try await show(.home, on: Self.outer)
        var cards = try await albumCards(atLeast: 4)
        XCTAssertEqual(firstRow(of: cards).count, 2)
        let folded = try XCTUnwrap(cards.first).width
        let scroll = try XCTUnwrap(verticalScrollView())

        try await show(.home, on: Self.inner)
        cards = try await albumCards(atLeast: 10)
        XCTAssertEqual(firstRow(of: cards).count, 5, "展开后这一整行只排了 \(firstRow(of: cards).count) 张")
        XCTAssertEqual(cards.count, 10, "第二行要补满")
        for card in cards {
            XCTAssertGreaterThan(card.width, 140)
            XCTAssertLessThanOrEqual(card.width, folded, "展开后一张封面占了 \(card.width) 点,比合上时还大")
        }
        XCTAssertTrue(verticalScrollView() === scroll, "展开只重新分列,首页不能重建")

        try await show(.home, on: Self.outer)
        cards = try await albumCards(atLeast: 4)
        XCTAssertEqual(firstRow(of: cards).count, 2)
        XCTAssertEqual(try XCTUnwrap(cards.first).width, folded, accuracy: 1)
        XCTAssertTrue(verticalScrollView() === scroll, "合上只重新分列,首页不能重建")
    }

    func testEditorPreviewShowsTheSameColumnsAsTheHomePage() async throws {
        defer { unmount() }
        // 单独一块占整行。
        try await show(.home, on: Self.inner)
        var home = firstRow(of: try await albumCards(atLeast: 10))
        try await show(.editor, on: Self.inner)
        var preview = firstRow(of: try await albumCards(atLeast: 10))
        XCTAssertEqual(preview.count, home.count)
        XCTAssertEqual(preview.first?.width ?? 0, home.first?.width ?? 1, accuracy: 1)

        // 和旁边一块并排,各占半栏:两边都是手机上那样两列。
        defaults.set(true, forKey: "primuse.home.showTopArtists")
        try await show(.home, on: Self.inner)
        home = firstRow(of: try await albumCards(atLeast: 4))
        XCTAssertEqual(home.count, 2)
        try await show(.editor, on: Self.inner)
        preview = firstRow(of: try await albumCards(atLeast: 4))
        XCTAssertEqual(preview.count, 2)
        XCTAssertEqual(preview.first?.width ?? 0, home.first?.width ?? 1, accuracy: 1)
    }

    /// 编辑条上的条目数就是首页此刻摆的张数。以前写着 6,首页摆着补满的 10 张,点一下「加」存成 7,反而少三张。
    func testEditorCountStartsFromTheAlbumsOnScreen() async throws {
        defer { unmount() }
        try await show(.home, on: Self.tallInner)
        let onHome = try await albumCards(atLeast: 10).count
        XCTAssertEqual(onHome, 10)
        try await show(.editor, on: Self.tallInner)
        XCTAssertEqual(try editorCount(), onHome)

        try await tapEditor("home.edit.count.increment.recentlyAdded")
        XCTAssertEqual(try editorCount(), onHome + 1)
        XCTAssertEqual(storedAlbumCount, onHome + 1)
        try await show(.home, on: Self.tallInner)
        let added = try await albumCards(atLeast: onHome + 1)
        XCTAssertEqual(added.count, onHome + 1, "加一项,首页上就多一张")

        // 减回去又是没调过的样子:各块屏幕各自补满最后一行,不是钉死的数。
        try await show(.editor, on: Self.tallInner)
        try await tapEditor("home.edit.count.decrement.recentlyAdded")
        XCTAssertEqual(try editorCount(), onHome)
        XCTAssertNil(storedAlbumCount)
        try await show(.editor, on: Self.outer)
        XCTAssertEqual(try editorCount(), 6)
    }

    func testFreeformCoverGridAndItsPreviewFollowTheCanvas() async throws {
        let scheme = HomeFreeformScheme(id: "fixture", name: "Fixture", blocks: [
            HomeFreeformBlock(id: "covers", displayStyle: .coverGrid, itemLimit: 12, source: .dynamicFeed(.recentlyAddedAlbums)),
        ])
        let workspace = HomeFreeformWorkspace(activeMode: .freeform(schemeID: scheme.id), schemes: [scheme])
        defaults.set(workspace.encoded(), forKey: HomeFreeformWorkspace.storageKey)
        defer { unmount() }
        try await show(.home, on: Self.outer)
        let folded = firstRow(of: try await albumCards(atLeast: 4))
        XCTAssertEqual(folded.count, 2)

        try await show(.home, on: Self.inner)
        // Duo 的竖栏占 84 点。扣掉两侧留白，网格实际拿到 827 点；普通手机模拟同一扇窗时有 911 点。
        let hasSideBar: Bool
        if #available(iOS 27.1, *) { hasSideBar = PMFoldableDevice.isFoldable } else { hasSideBar = false }
        let columns = hasSideBar ? 4 : 5
        let denseColumns = hasSideBar ? 6 : 7
        let home = firstRow(of: try await albumCards(atLeast: columns))
        XCTAssertEqual(home.count, columns)
        try await show(.editor, on: Self.inner)
        var preview = firstRow(of: try await albumCards(atLeast: columns))
        XCTAssertEqual(preview.count, columns)
        XCTAssertEqual(preview.first?.width ?? 0, home.first?.width ?? 1, accuracy: 1)

        // 列数按钮写的是真正排的几列,不是存下来的「2」;点一下换密一档,字和画面一起变。
        XCTAssertEqual(try freeformColumns(), columns)
        try await tapEditor("home.freeform.columns.covers")
        preview = try await firstRow(settlingAt: denseColumns)
        XCTAssertEqual(preview.count, denseColumns)
        XCTAssertEqual(try freeformColumns(), denseColumns)

        // 合上以后又是手机上选的那个数。
        try await show(.editor, on: Self.outer)
        preview = try await firstRow(settlingAt: 3)
        XCTAssertEqual(preview.count, 3)
        XCTAssertEqual(try freeformColumns(), 3)
    }

    /// 资料库总览的入口卡片:外屏一列,展开后两列;iPad 照旧一列。
    func testLibraryEntriesPairUpAfterUnfolding() async throws {
        library.addSongs((0..<12).map { index in
            Song(id: "entry-\(index)", title: "Track \(index)", albumTitle: Self.titles[index], artistName: "Fixture Artist",
                 duration: 180, fileFormat: .flac, filePath: "/entries/\(index).flac", sourceID: "entries")
        })
        for _ in 0..<200 where library.visibleSongs.count != 12 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(library.visibleSongs.count, 12)
        defer { unmount() }
        try await show(.library, on: Self.outer)
        let folded = try await categoryColumns()
        XCTAssertEqual(folded, 1)
        try await show(.library, on: Self.inner)
        let unfolded = try await categoryColumns()
        XCTAssertEqual(unfolded, 2)
        try await show(.library, on: Self.inner, isPhone: false)
        let pad = try await categoryColumns()
        XCTAssertEqual(pad, 1)
    }

    // MARK: - 挂页面

    private func show(_ page: Page, on canvas: CGSize, isPhone: Bool = true) async throws {
        let root = AnyView(content(page, canvas: canvas, isPhone: isPhone))
        let widthClass: UIUserInterfaceSizeClass = canvas.width > 600 ? .regular : .compact
        if let host, let window {
            window.traitOverrides.horizontalSizeClass = widthClass
            host.rootView = root
            window.frame = CGRect(origin: .zero, size: canvas)
        } else {
            let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
            let window = AccessibilityTreeForTests.makeWindow(in: scene)
            // NavigationStack 会从窗口重新读尺寸等级，内外屏切换时一并更新 UIKit。
            window.traitOverrides.horizontalSizeClass = widthClass
            window.traitOverrides.verticalSizeClass = .regular
            let host = UIHostingController(rootView: root)
            host.safeAreaRegions = []
            window.frame = CGRect(origin: .zero, size: canvas)
            window.rootViewController = host
            window.isHidden = false
            self.window = window
            self.host = host
        }
        host?.view.setNeedsLayout()
        window?.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(500))
    }

    private func unmount() {
        window?.rootViewController = nil
        if let window { AccessibilityTreeForTests.tearDown(window) }
        window = nil
        host = nil
    }

    private func content(_ page: Page, canvas: CGSize, isPhone: Bool) -> some View {
        let services = AppServices.shared
        return Group {
            switch page {
            case .home:
                HomeView(model: model, openLibrarySongs: {}, initialSnapshotCache: snapshotCache)
            case .editor:
                NavigationStack { HomeInterfaceEditor() }
            case .library:
                LibraryView()
            }
        }
        .environment(model)
        .environment(library).environment(sources).environment(player).environment(radio)
        .environment(services.sourceManager).environment(services.scanService)
        .environment(services.metadataBackfill).environment(services.scraperService)
        .environment(services.scraperSettingsStore).environment(services.themeService)
        .environment(services.batchRemoval).environment(services.musicIntelligence)
        .environment(services.playbackSettingsStore).environment(services.coverTintProvider)
        .environment(services.updateChecker)
        .environment(\.appNavigationMode, .standard)
        .environment(\.scenePhase, .inactive)
        .environment(\.pmIsPhoneIdiom, isPhone)
        // 真机上由根视图按窗口写入,和尺寸等级同一次更新。
        .environment(\.pmWindowCanvasSize, isPhone ? canvas : nil)
        .environment(\.horizontalSizeClass, canvas.width > 600 ? .regular : .compact)
        .environment(\.verticalSizeClass, .regular)
        .defaultAppStorage(defaults)
    }

    // MARK: - 量画面

    /// 每张专辑卡片在屏幕上的位置。没摆出来的不算。
    private func albumCards(atLeast count: Int) async throws -> [CGRect] {
        var cards: [CGRect] = []
        let deadline = ContinuousClock.now + .seconds(5)
        repeat {
            try await Task.sleep(for: .milliseconds(100))
            guard let window else { return [] }
            cards = Self.titles.compactMap { title in
                AccessibilityTreeForTests.all(in: window) { $0.accessibilityLabel?.contains(title) == true }
                    .map(\.accessibilityFrame)
                    .max { $0.width < $1.width }
            }
        } while cards.count < count && ContinuousClock.now < deadline
        return cards
    }

    private func firstRow(of cards: [CGRect]) -> [CGRect] {
        guard let top = cards.map(\.minY).min() else { return [] }
        return cards.filter { abs($0.minY - top) < 2 }
    }

    /// 换列数带一小段动画,等第一行排成 `count` 张;等不到就把最后看到的交回去。
    private func firstRow(settlingAt count: Int) async throws -> [CGRect] {
        var row: [CGRect] = []
        for _ in 0..<20 {
            row = firstRow(of: try await albumCards(atLeast: count))
            if row.count == count { break }
        }
        return row
    }

    private func element(_ identifier: String) throws -> NSObject {
        let root = try XCTUnwrap(self.window)
        let found = AccessibilityTreeForTests.first(in: root) { AccessibilityTreeForTests.identifier(of: $0) == identifier }
        return try XCTUnwrap(found, identifier)
    }

    private func tapEditor(_ identifier: String) async throws {
        let button = try element(identifier)
        XCTAssertTrue(button.accessibilityActivate(), identifier)
        try await Task.sleep(for: .milliseconds(500))
    }

    /// 默认首页编辑条上写的条目数。
    private func editorCount() throws -> Int? {
        let text = try element("home.edit.count.recentlyAdded")
        return text.accessibilityValue.flatMap { Int($0) }
    }

    /// 存下来的条目数;没调过是 nil。
    private var storedAlbumCount: Int? {
        HomeSectionLayoutConfiguration.decode(defaults.string(forKey: HomeSectionLayoutConfiguration.storageKey) ?? "")
            .itemCount(for: .recentlyAdded)
    }

    /// 自由排版编辑条上的列数按钮写着几列。
    private func freeformColumns() throws -> Int? {
        let label = try element("home.freeform.columns.covers").accessibilityLabel
        return (1...20).first { String(format: String(localized: "home_columns_format"), $0) == label }
    }

    /// 分类入口排了几列。
    private func categoryColumns() async throws -> Int {
        var entries: [String: CGRect] = [:]
        let deadline = ContinuousClock.now + .seconds(5)
        repeat {
            try await Task.sleep(for: .milliseconds(100))
            guard let window else { return 0 }
            entries = [:]
            for node in AccessibilityTreeForTests.all(in: window, matching: { _ in true }) {
                guard let id = AccessibilityTreeForTests.identifier(of: node), id.hasPrefix("library.category.") else { continue }
                let frame = node.accessibilityFrame
                if frame.width > (entries[id]?.width ?? 0) { entries[id] = frame }
            }
        } while entries.count < 4 && ContinuousClock.now < deadline
        return Set(entries.values.map { $0.minX.rounded() }).count
    }

    private func verticalScrollView() -> UIScrollView? {
        func scrolls(in view: UIView) -> [UIScrollView] {
            ((view as? UIScrollView).map { [$0] } ?? []) + view.subviews.flatMap { scrolls(in: $0) }
        }
        return host.flatMap { scrolls(in: $0.view).max { $0.bounds.height < $1.bounds.height } }
    }
}
