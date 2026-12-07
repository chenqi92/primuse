import Foundation
import Testing
@testable import PrimuseKit

@Suite("NowPlayingSidePaneTab")
struct NowPlayingSidePaneTabTests {
    @Test("the split player's side pane adds a comments tab only when comments are offered")
    func commentsTabFollowsAvailability() {
        #expect(NowPlayingSidePaneTab.tabs(offersComments: false) == [.lyrics, .queue])
        #expect(NowPlayingSidePaneTab.tabs(offersComments: true) == [.lyrics, .queue, .comments])
    }

    @Test("lyrics win, and comments fall back to up next when they stop being offered")
    func selectionFallsBackToQueue() {
        #expect(NowPlayingSidePaneTab.selected(showsLyrics: true, showsComments: false, offersComments: true) == .lyrics)
        #expect(NowPlayingSidePaneTab.selected(showsLyrics: false, showsComments: false, offersComments: true) == .queue)
        #expect(NowPlayingSidePaneTab.selected(showsLyrics: false, showsComments: true, offersComments: true) == .comments)
        #expect(NowPlayingSidePaneTab.selected(showsLyrics: false, showsComments: true, offersComments: false) == .queue)
        // 别处直接打开了歌词(点封面、歌词时间)时歌词优先。
        #expect(NowPlayingSidePaneTab.selected(showsLyrics: true, showsComments: true, offersComments: true) == .lyrics)
    }
}
