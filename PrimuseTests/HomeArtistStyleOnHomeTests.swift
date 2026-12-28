import PrimuseKit
import SwiftUI
import UIKit
import XCTest
@testable import Primuse

/// 选了哪种艺术家样式，首页上画的就是哪一种。默认首页和自由排版各摆一位有照片的，照片是一整块颜色，
/// 看这块颜色在页面上是圆的、整张方形封面，还是人像卡片下面那三分之二。
@MainActor
final class HomeArtistStyleOnHomeTests: XCTestCase {
    private static let photoColor = LiquidBackdropColor(red: 0.78, green: 0.10, blue: 0.62)

    private enum Look: String {
        case round, card, square, none, other
    }

    private struct Page {
        let view: UIView
        let defaults: UserDefaults
    }

    func testTheStandardHomeDrawsTheStoredStyle() async throws {
        let page = try await openHome()
        func choose(_ style: HomeArtistStyle, _ arrangement: HomeSectionLayoutStyle = .carousel) {
            var layout = HomeSectionLayoutConfiguration()
            layout.artistStyle = style
            layout.setStyle(arrangement, for: .topArtists)
            page.defaults.set(layout.encoded(), forKey: HomeSectionLayoutConfiguration.storageKey)
        }
        try await assertLook(of: page, becomes: .round, "Nobody has chosen anything yet")
        choose(.portraitCard)
        try await assertLook(of: page, becomes: .card, "The cards were chosen")
        choose(.round)
        try await assertLook(of: page, becomes: .round, "Back to the round photos")
        choose(.portraitCard, .grid)
        try await assertLook(of: page, becomes: .card, "The cards as a grid")
        choose(.round, .grid)
        try await assertLook(of: page, becomes: .round, "The round photos as a grid")
    }

    func testAFreeformBlockOfArtistsDrawsTheCards() async throws {
        let page = try await openHome()
        func choose(_ style: HomeFreeformDisplayStyle, source: HomeFreeformBlockSource = .dynamicFeed(.topArtists)) {
            var workspace = HomeFreeformWorkspace()
            workspace.createScheme(name: "Evening", blocks: [
                HomeFreeformBlock(id: "voices", displayStyle: style, itemLimit: 8, source: source),
            ])
            page.defaults.set(workspace.encoded(), forKey: HomeFreeformWorkspace.storageKey)
        }
        choose(.artistCards)
        try await assertLook(of: page, becomes: .card, "A block of cards")
        choose(.coverCarousel)
        try await assertLook(of: page, becomes: .square, "Cover carousel draws the artist artwork")
        choose(.coverGrid)
        try await assertLook(of: page, becomes: .square, "Cover grid draws the artist artwork")
        choose(.compactCards)
        try await assertLook(of: page, becomes: .square, "Compact cards draw the artist artwork")
        choose(.colorBlocks)
        try await assertHasPhoto(on: page, "Color blocks draw the tilted artist artwork")
        choose(.coverCarousel, source: .dynamicFeed(.favorites))
        try await assertLook(of: page, becomes: .square, "Pinned favorite artist draws the artist artwork")
        choose(.artistCards)
        try await assertLook(of: page, becomes: .card, "The cards again")
    }

    // MARK: - 工具

    private func assertLook(of page: Page, becomes expected: Look, _ message: String, line: UInt = #line) async throws {
        var last = try look(of: page)
        for _ in 0..<40 where last.look != expected {
            try await Task.sleep(for: .milliseconds(150))
            last = try look(of: page)
        }
        XCTAssertEqual(last.look, expected, "\(message): \(last.detail)", line: line)
    }

    private func assertHasPhoto(on page: Page, _ message: String, line: UInt = #line) async throws {
        var last = try look(of: page)
        for _ in 0..<40 where last.look == .none {
            try await Task.sleep(for: .milliseconds(150))
            last = try look(of: page)
        }
        XCTAssertNotEqual(last.look, .none, "\(message): \(last.detail)", line: line)
    }

    private func look(of page: Page) throws -> (look: Look, detail: String) {
        guard let photo = try RenderedPixels(of: page.view).patch(of: Self.photoColor) else { return (.none, "no photo on the page") }
        let ratio = photo.frame.width / photo.frame.height
        let detail = "frame=\(photo.frame) share=\(photo.share)"
        // 圆占外框的 π/4；折影人像卡片下方的照片被斜切顶栏（左 43%、右 30%）削去左上三角，外框宽高比约 1:0.70、占比约 0.89；方形封面填满圆角方框。
        let expectedCardRatio = 1 / (1 - HomeArtistCardLayout.bandTrailingShare)
        if photo.share > 0.90, abs(ratio - 1) < 0.08 { return (.square, detail) }
        if photo.share > 0.84, photo.share < 0.94, abs(ratio - expectedCardRatio) < 0.12 { return (.card, detail) }
        if photo.share < 0.86, abs(ratio - 1) < 0.08 { return (.round, detail) }
        return (.other, detail)
    }

    /// 只开着艺术家那一块的首页。内容直接给，场景停在前台之外，页面不去重新算。
    private func openHome() async throws -> Page {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("HomeArtistStyle-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let suite = directory.lastPathComponent
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock {
            UserDefaults.standard.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let library = closingAtTeardown(MusicLibrary(storageDirectory: directory.appendingPathComponent("library")))
        await library.whenReady()

        let artist = Artist(id: "home-style-\(UUID().uuidString)", name: "Paper Lantern", songCount: 12)
        let photo = UIGraphicsImageRenderer(size: CGSize(width: 300, height: 300)).pngData { context in
            let color = Self.photoColor
            UIColor(red: color.red, green: color.green, blue: color.blue, alpha: 1).setFill()
            context.fill(CGRect(x: 0, y: 0, width: 300, height: 300))
        }
        let stored = await MetadataAssetStore.shared.storeArtistImage(photo, forArtistID: artist.id)
        let file = MetadataAssetStore.shared.artworkDirectoryURL.appendingPathComponent("artist")
            .appendingPathComponent(try XCTUnwrap(stored))
        addTeardownBlock { try? FileManager.default.removeItem(at: file) }

        for (key, _) in HomeView.defaultSectionVisibility { defaults.set(false, forKey: key) }
        defaults.set(true, forKey: "primuse.home.showTopArtists")
        defaults.set(HomeSectionConfiguration.encode([.topArtists]), forKey: HomeSectionConfiguration.orderKey)
        let model = HomeView.Model()
        model.snapshot.hasContent = true
        model.snapshot.topArtists = [artist]
        model.snapshot.quickItems = [.artist(artist)]
        model.isPrepared = true

        let services = AppServices.shared
        let player = AudioPlayerService(
            library: library,
            playbackSettings: PlaybackSettingsStore(defaults: defaults),
            playbackSessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json")),
            activateAudioSession: { _ in }
        )
        let home = HomeView(
            model: model, openLibrarySongs: {},
            initialSnapshotCache: HomeInitialSnapshotCacheStore(directory: directory, defaultsSuite: suite)
        )
        .environment(library)
        .environment(SourcesStore(storageDirectoryURL: directory.appendingPathComponent("sources", isDirectory: true)))
        .environment(player)
        .environment(RadioStationsStore(storeURL: directory.appendingPathComponent("radio.json")))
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
        .environment(\.scenePhase, .inactive)
        .defaultAppStorage(defaults)

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let original = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.overrideUserInterfaceStyle = .light
        let host = UIHostingController(rootView: home)
        host.safeAreaRegions = []
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.frame = window.bounds
        // 曲库关掉之前先收起界面。
        addTeardownBlock { @MainActor in
            window.isHidden = true
            window.rootViewController = nil
            original?.makeKeyAndVisible()
        }
        return Page(view: host.view, defaults: defaults)
    }
}
