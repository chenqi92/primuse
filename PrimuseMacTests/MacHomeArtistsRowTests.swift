#if os(macOS)
import AppKit
import PrimuseKit
import SwiftUI
import XCTest
@testable import Primuse

/// Mac 首页艺术家那一排的两种画法，首页认不认选好的那一种，和设置里选它的地方。
@MainActor
final class MacHomeArtistsRowTests: XCTestCase {
    func testNeitherStyleIsTallerThanItsPlaceholder() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = MusicLibrary(storageDirectory: directory)
        let names = ["Io", "The Exceptionally Long-Winded Orchestra of the Northern Lighthouse Keepers"]
        let artists = names.map { Artist(id: "mac-row-\($0)", name: $0, songCount: 12) }
        func height(_ style: HomeArtistStyle, _ artists: [Artist]) -> CGFloat {
            rowHeight(style, artists, library: library)
        }
        for artist in artists {
            // 占位给卡片留了 186 点，真的比它高，首页装好时下面的区块会往下跳。
            XCTAssertLessThanOrEqual(height(.portraitCard, [artist]), 186, artist.name)
            XCTAssertGreaterThan(height(.portraitCard, [artist]), MacHomeShelfCardMetrics.side, artist.name)
            XCTAssertEqual(height(.portraitCard, [artist]), height(.portraitCard, artists), accuracy: 0.5, "A long name stays on one line")
            XCTAssertEqual(height(.round, [artist]), height(.round, artists), accuracy: 0.5, artist.name)
        }
    }

    /// 首页上只留艺术家那一块，在存着的选项里换样式，那一排要跟着换。两种样式高矮差得多，量那一排的高度就分得出。
    func testTheHomePageDrawsTheStoredStyle() async throws {
        let suite = "mac-home-artist-style-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        for key in [
            MacHomeSectionLayout.showsOverviewKey, MacHomeSectionLayout.showsPipelineKey, MacHomeSectionLayout.showsBooksKey,
            AlbumRecommendationService.homeVisibilityKey, ListeningIntentService.homeVisibilityKey,
            "primuse.home.showContinueSpaces", "primuse.home.showForYou", "primuse.home.showRecentlyAdded",
            "primuse.home.showContinueListening", "primuse.home.showRadio", "primuse.home.showPodcasts",
        ] { defaults.set(false, forKey: key) }

        let artist = Artist(id: "mac-home-style-\(UUID().uuidString)", name: "Paper Lantern", songCount: 12)
        let model = MacHomeView.Model()
        model.snapshot.songCount = 12
        model.snapshot.artists = [artist]
        model.snapshot.artistCount = 1
        model.isPrepared = true
        // 内容直接给，场景停在前台之外，页面不去重新算。
        let host = NSHostingView(rootView: NavigationStack { MacHomeView(model: model, openLibrarySongs: {}) }
            .applyPrimuseEnvironments()
            .environment(\.scenePhase, .inactive)
            .defaultAppStorage(defaults))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1_000, height: 900),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        host.sizingOptions = []
        host.frame = window.contentLayoutRect
        window.contentView = host
        window.orderFront(nil)
        defer { window.contentView = nil; window.close() }

        /// 页面自己竖着滚，里面只剩艺术家这一排横着滚。
        func shownHeight() -> CGFloat {
            host.layoutSubtreeIfNeeded()
            return everyScrollView(in: host).first { $0.enclosingScrollView != nil }?.frame.height ?? 0
        }
        func height(_ style: HomeArtistStyle) -> CGFloat {
            rowHeight(style, [artist], library: AppServices.shared.musicLibrary)
        }
        func expectShown(_ style: HomeArtistStyle, _ message: String) async throws {
            let expected = height(style)
            for _ in 0..<60 where abs(shownHeight() - expected) > 4 { try await Task.sleep(for: .milliseconds(50)) }
            XCTAssertEqual(shownHeight(), expected, accuracy: 4, message)
        }
        func choose(_ style: HomeArtistStyle) {
            var layout = HomeSectionLayoutConfiguration()
            layout.artistStyle = style
            defaults.set(layout.encoded(), forKey: HomeSectionLayoutConfiguration.storageKey)
        }
        XCTAssertGreaterThan(height(.portraitCard), height(.round) + 20)
        try await expectShown(.round, "Nobody has chosen anything yet")
        choose(.portraitCard)
        try await expectShown(.portraitCard, "The cards were chosen")
        choose(.round)
        try await expectShown(.round, "Back to the round photos")
    }

    func testSettingsSearchScrollsToTheStyle() async throws {
        let item = try XCTUnwrap(SettingsCatalog.byID["home.artistStyle"])
        XCTAssertEqual(item.macPage, .appearance)
        XCTAssertTrue(SettingsCatalog.search("portrait").contains { $0.id == item.id })
        let navigation = MacSettingsNavigationModel()
        navigation.select(item: item)
        let host = NSHostingView(rootView: MacSettingsView(navigation: navigation).applyPrimuseEnvironments())
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 940, height: 680),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        func scrollViews(in view: NSView) -> [NSScrollView] {
            if let scroll = view as? NSScrollView { return [scroll] }
            return view.subviews.flatMap { scrollViews(in: $0) }
        }
        host.layoutSubtreeIfNeeded()
        let deadline = ContinuousClock.now + .seconds(3)
        var offset: CGFloat = 0
        repeat {
            try await Task.sleep(for: .milliseconds(50))
            offset = scrollViews(in: host).max { $0.bounds.width < $1.bounds.width }?.documentVisibleRect.minY ?? 0
        } while offset <= 0 && ContinuousClock.now < deadline
        XCTAssertGreaterThan(offset, 0)
    }

    /// 单独一排画出来有多高。
    private func rowHeight(_ style: HomeArtistStyle, _ artists: [Artist], library: MusicLibrary) -> CGFloat {
        NSHostingView(rootView: MacHomeArtistsRow(artists: artists[...], style: style)
            .frame(width: 640)
            .fixedSize(horizontal: false, vertical: true)
            .environment(library)
            .environment(SourceManager(sourcesProvider: { [] }))
        ).fittingSize.height
    }

    /// 一层层找到底，滚动区里面的滚动区也算。
    private func everyScrollView(in view: NSView) -> [NSScrollView] {
        let own = (view as? NSScrollView).map { [$0] } ?? []
        return own + view.subviews.flatMap { everyScrollView(in: $0) }
    }
}
#endif
