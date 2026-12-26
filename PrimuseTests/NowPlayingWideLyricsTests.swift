import PrimuseKit
import SwiftUI
import XCTest
@testable import Primuse

#if os(iOS)
@MainActor @Observable
private final class RetainedLyricsDriver {
    var line = "Paper boats"
    var collapsesChrome = false
    /// 只在造歌词内容时读到，外面那层没读过。
    var verse = 1
    /// 歌词内容造了几次、画了几次，最后画的是什么。
    @ObservationIgnored var made = 0
    @ObservationIgnored var bodies = 0
    @ObservationIgnored var shown = ""
}

/// 和播放页一样：每造一次都带着新的回调，只靠 `==` 才认得出没变。
private struct RetainedLyricsProbe: View, @MainActor Equatable {
    let driver: RetainedLyricsDriver
    let line: String
    let verse: Int
    let collapsesChrome: Bool
    let onTap: () -> Void

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.line == rhs.line && lhs.verse == rhs.verse && lhs.collapsesChrome == rhs.collapsesChrome
    }

    var body: some View {
        let _ = {
            driver.bodies += 1
            driver.shown = "\(line) \(verse) \(collapsesChrome)"
        }()
        Text(line).onTapGesture(perform: onTap)
    }
}

private struct RetainedLyricsFixture: View {
    let driver: RetainedLyricsDriver
    let presentation: NowPlayingLyricsPresentation

    var body: some View {
        let line = driver.line
        PlayerLyricsViewportSlot(collapsesChromeOnScroll: driver.collapsesChrome)
            .modifier(PlayerLyricsViewportOverlay(isActive: true, presentation: presentation) { collapsesChrome in
                let _ = { driver.made += 1 }()
                RetainedLyricsProbe(driver: driver, line: line, verse: driver.verse, collapsesChrome: collapsesChrome,
                                    onTap: { driver.line = line }).equatable()
            })
    }
}
#endif

@MainActor
final class NowPlayingWideLyricsTests: XCTestCase {
    #if os(iOS)
    /// 收起播放页的每一步只动外层图层，歌词不该重造：SwiftUI 的 `==` 要等布局信息在后台备好才起作用，设备忙时指望不上。
    func testMovingThePlayerCardNeverRemakesRetainedLyricsWhileRealChangesStillArrive() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive && $0.session.role == .windowApplication })
        let previous = scene.keyWindow
        let driver = RetainedLyricsDriver()
        let presentation = NowPlayingLyricsPresentation()
        presentation.isVisible = true
        let host = PlayerRenderHostController(rootView: RetainedLyricsFixture(driver: driver, presentation: presentation))
        let window = UIWindow(windowScene: scene)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            previous?.makeKeyAndVisible()
        }
        func reaches(_ shown: String) async throws -> Bool {
            for _ in 0..<100 where driver.shown != shown { try await Task.sleep(for: .milliseconds(20)) }
            return driver.shown == shown
        }
        host.view.layoutIfNeeded()
        let container = host.stageView.bounds.size
        let bar = CGRect(x: 16, y: container.height - 110, width: container.width - 32, height: 56)
        let mounted = try await reaches("Paper boats 1 false")
        XCTAssertTrue(mounted, driver.shown)
        try await Task.sleep(for: .milliseconds(200))
        let made = driver.made, bodies = driver.bodies
        for progress: CGFloat in [0.84, 0.65, 0.42, 0.56, 0.89, 1] {
            host.stageView.apply(progress: progress, offset: .zero, capsule: bar, container: container,
                                 isIdle: progress == 1)
            try await Task.sleep(for: .milliseconds(32))
        }
        XCTAssertEqual(driver.made, made)
        XCTAssertEqual(driver.bodies, bodies)
        // 歌词真的换了、歌词区让不让出底部控件变了，照样跟着更新，正在收起、展开的途中也一样。
        for (index, progress) in [CGFloat(1), 0.7, 0.35, 0.6, 1].enumerated() {
            host.stageView.apply(progress: progress, offset: .zero, capsule: bar, container: container,
                                 isIdle: progress == 1)
            driver.line = "Lantern street \(index)"
            let changedLine = try await reaches("Lantern street \(index) \(driver.verse) \(driver.collapsesChrome)")
            XCTAssertTrue(changedLine, driver.shown)
            driver.verse += 1
            let changedVerse = try await reaches("Lantern street \(index) \(driver.verse) \(driver.collapsesChrome)")
            XCTAssertTrue(changedVerse, driver.shown)
            driver.collapsesChrome.toggle()
            let changedChrome = try await reaches("Lantern street \(index) \(driver.verse) \(driver.collapsesChrome)")
            XCTAssertTrue(changedChrome, driver.shown)
        }
    }

    func testAnchorNoiseWhileScalingNeverMovesTheLyricsViewport() {
        // 半个像素（3 倍屏上 1/6 点）、整像素和 0，各带上换算误差，结果逐位相同。
        for rect in [CGRect(x: 0, y: 0, width: 402, height: 874),
                     CGRect(x: 196.5, y: 412 + 1.0 / 6, width: 402 - 1.0 / 6, height: 300.5),
                     CGRect(x: -0.5, y: 62, width: 393, height: 640 + 1.0 / 3)] {
            let steady = rect.steadiedToPixels(3)
            XCTAssertEqual(steady.minX, rect.minX, accuracy: 0.17)
            XCTAssertEqual(steady.height, rect.height, accuracy: 0.17)
            for noise in [-1e-10, -1e-13, 1e-13, 1e-10] {
                let noisy = CGRect(x: rect.minX + noise, y: rect.minY - noise,
                                   width: rect.width + noise, height: rect.height - noise).steadiedToPixels(3)
                XCTAssertEqual([noisy.minX, noisy.minY, noisy.width, noisy.height].map(\.bitPattern),
                               [steady.minX, steady.minY, steady.width, steady.height].map(\.bitPattern), "\(rect) \(noise)")
            }
        }
    }

    func testCollapsedLandscapeTakesLyricsBeforeOrAfterCarouselSuspension() {
        let pages: [NowPlayingCarouselPage] = [.panel(.lyrics), .player]
        for suspendedFirst in [false, true] {
            let state = NowPlayingCarouselState()
            let lyrics = NowPlayingLyricsPresentation()
            state.pagesDidChange(pages)
            state.settle(on: .panel(.lyrics), animated: false)
            if suspendedFirst { state.suspend() }
            state.suspend(transferringLyricsTo: lyrics)
            if !suspendedFirst { state.suspend() }
            XCTAssertTrue(lyrics.isVisible)
            XCTAssertEqual(state.settledPage, .player)
            // 横屏已经点了回封面，转回来不能再从旧的转轮页把歌词翻出来。
            lyrics.isVisible = false
            state.resume(in: pages)
            XCTAssertEqual(state.settledPage, .player)
        }
    }

    func testLandscapePreservesOtherFacesAndOrdinaryLyricsUntilDormancy() {
        let pages: [NowPlayingCarouselPage] = [.panel(.lyrics), .player, .panel(.upNext)]
        for page in [NowPlayingCarouselPage.panel(.upNext), .panel(.lyrics)] {
            let state = NowPlayingCarouselState()
            let lyrics = NowPlayingLyricsPresentation()
            state.pagesDidChange(pages)
            state.settle(on: page, animated: false)
            state.suspend(transferringLyricsTo: page == .panel(.lyrics) ? nil : lyrics)
            XCTAssertFalse(lyrics.isVisible)
            state.resume(in: pages)
            XCTAssertEqual(state.settledPage, page)
            state.reset()
            state.resume(in: pages)
            XCTAssertEqual(state.settledPage, .player)
        }
    }
    #endif

    func testOnlyWideMusicSharesTheLyricsPaneWhenExpandingAndCollapsing() {
        for mode in [NowPlayingLandscapeMode.none, .standardLyrics] {
            XCTAssertTrue(NowPlayingView.retainsWideLyricsTree(mode, layout: .wideLandscape, spokenWord: false))
            XCTAssertFalse(NowPlayingView.retainsWideLyricsTree(mode, layout: .wideLandscape, spokenWord: true))
            XCTAssertFalse(NowPlayingView.retainsWideLyricsTree(mode, layout: .compactLandscape, spokenWord: false))
            XCTAssertFalse(NowPlayingView.retainsWideLyricsTree(mode, layout: .portrait, spokenWord: false))
        }
        for mode in [NowPlayingLandscapeMode.immersiveLyrics, .musicVideo] {
            XCTAssertFalse(NowPlayingView.retainsWideLyricsTree(mode, layout: .wideLandscape, spokenWord: false))
        }
    }

    func testExpandingReclaimsTheCoverColumnWhileRespectingAsymmetricSafeAreas() {
        let safe = EdgeInsets(top: 24, leading: 0, bottom: 20, trailing: 102)
        let column = NowPlayingView.wideLyricsInsets(width: 1_000, safeInsets: safe, topSafeArea: 24, expanded: false)
        XCTAssertEqual(column, EdgeInsets(top: 45, leading: 501, bottom: 24, trailing: 102))
        // 胶囊和控制条本来就让开了安全区，歌词要从它们的外沿算起，不然顶上几行会钻到胶囊下面。
        let expanded = NowPlayingView.wideLyricsInsets(width: 1_000, safeInsets: safe, topSafeArea: 24, expanded: true)
        XCTAssertEqual(expanded, EdgeInsets(top: 24 + 56, leading: 100, bottom: 20 + 88, trailing: 120))
    }
}
