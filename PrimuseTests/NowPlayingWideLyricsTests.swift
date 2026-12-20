import PrimuseKit
import SwiftUI
import XCTest
@testable import Primuse

@MainActor
final class NowPlayingWideLyricsTests: XCTestCase {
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
