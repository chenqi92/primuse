import PrimuseKit
import SwiftUI
import XCTest
@testable import Primuse

@MainActor
final class NowPlayingWideLyricsTests: XCTestCase {
    #if os(iOS)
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
        let expanded = NowPlayingView.wideLyricsInsets(width: 1_000, safeInsets: safe, topSafeArea: 24, expanded: true)
        XCTAssertEqual(expanded, EdgeInsets(top: 56, leading: 100, bottom: 88, trailing: 120))
    }
}
