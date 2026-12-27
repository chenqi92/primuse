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

    @Test("收起后恢复之前的页签，评论下线只影响评论页")
    func restoresLastSelection() {
        for tab in NowPlayingSidePaneTab.allCases {
            #expect(tab.restored(offersComments: true) == tab)
            #expect(tab.restored(offersComments: false) == (tab == .comments ? .queue : tab))
        }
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

    @Test("外屏弹出播放队列时切换到内屏分栏：收起队列弹窗并展开右栏接下来播放，避免两层队列叠加")
    func splitHandoffDismissesQueueSheetAndRevealsInlineQueue() {
        let handoff = NowPlayingInlinePaneHandoff.resolve(
            destination: .split,
            isQueueSheetPresented: true,
            isChapterSheetPresented: false,
            isSpokenWord: false
        )
        #expect(handoff?.dismissesQueueSheet == true)
        #expect(handoff?.dismissesChapterSheet == false)
        #expect(handoff?.opensSplitPane == true)
        #expect(handoff?.opensTabletopPane == false)
        #expect(handoff?.showsLyrics == false)
        #expect(handoff?.showsComments == false)
        #expect(handoff?.resetsLyricsPresentation == true)
    }

    @Test("外屏弹出播放队列时半折进入桌面副栏：收起队列弹窗并打开下半屏接下来播放，音乐不改动上半屏歌词，MV 切回队列页")
    func tabletopHandoffDismissesQueueSheetAndPreservesTopHalfMusicLyrics() {
        let musicHandoff = NowPlayingInlinePaneHandoff.resolve(
            destination: .tabletop,
            isQueueSheetPresented: true,
            isChapterSheetPresented: false,
            isSpokenWord: false,
            isMusicVideo: false
        )
        #expect(musicHandoff?.dismissesQueueSheet == true)
        #expect(musicHandoff?.opensTabletopPane == true)
        #expect(musicHandoff?.opensEmptyTabletopPane == true)
        #expect(musicHandoff?.showsLyrics == nil)
        #expect(musicHandoff?.showsComments == false)

        let videoHandoff = NowPlayingInlinePaneHandoff.resolve(
            destination: .tabletop,
            isQueueSheetPresented: true,
            isChapterSheetPresented: false,
            isSpokenWord: false,
            isMusicVideo: true
        )
        #expect(videoHandoff?.showsLyrics == false)
    }

    @Test("有声内容目录弹窗切入内屏时转交内嵌目录面板；带章节的音乐曲目与全屏效果页保持原有弹窗")
    func chapterAndFullscreenHandoffBoundaries() {
        let spokenSplit = NowPlayingInlinePaneHandoff.resolve(
            destination: .split,
            isQueueSheetPresented: false,
            isChapterSheetPresented: true,
            isSpokenWord: true
        )
        #expect(spokenSplit?.dismissesChapterSheet == true)
        #expect(spokenSplit?.opensSplitPane == true)

        let spokenTabletop = NowPlayingInlinePaneHandoff.resolve(
            destination: .tabletop,
            isQueueSheetPresented: false,
            isChapterSheetPresented: true,
            isSpokenWord: true
        )
        #expect(spokenTabletop?.dismissesChapterSheet == true)
        #expect(spokenTabletop?.opensTabletopPane == true)
        #expect(spokenTabletop?.opensEmptyTabletopPane == false)

        // 带内嵌章节的音乐曲目右栏仍是播放队列，不关闭章节弹窗。
        #expect(NowPlayingInlinePaneHandoff.resolve(
            destination: .split,
            isQueueSheetPresented: false,
            isChapterSheetPresented: true,
            isSpokenWord: false
        ) == nil)

        // 全屏效果页覆盖整屏且无右栏，队列本来就以弹窗呈现。
        #expect(NowPlayingInlinePaneHandoff.resolve(
            destination: .split,
            isQueueSheetPresented: true,
            isChapterSheetPresented: false,
            isSpokenWord: false,
            isFullscreenPlayerPresented: true
        ) == nil)

        // 无弹窗时不改动现有的右栏开合或页签状态。
        #expect(NowPlayingInlinePaneHandoff.resolve(
            destination: .split,
            isQueueSheetPresented: false,
            isChapterSheetPresented: false,
            isSpokenWord: false
        ) == nil)
    }

    @Test("展开横屏单栏大控件打开右栏再收起：即使右栏默认停在歌词页签，也原路退回单栏大控件而非误进精简歌词")
    func collapsedControlsRoundTripsThroughSplitLyricsPane() {
        var memory = NowPlayingCollapsedPaneLyricsMemory()
        // 从单栏大控件(sidePaneHidden=true, currentlyShowingLyrics=false)点副栏键展开右栏。
        let opened = memory.toggleSidePane(
            isSidePaneVisible: false,
            currentTab: .queue,
            prefersMinimalLyrics: true,
            currentlyShowingLyrics: false,
            offersComments: true,
            isSpokenWord: false
        )
        #expect(!opened.sidePaneHidden)
        #expect(opened.showsLyrics)
        #expect(memory.collapsedShowsLyrics == false)

        // 再点同一颗副栏键收起右栏:原路回到单栏大控件(showsLyrics=false),同时记住右栏仍是歌词页签。
        let closed = memory.toggleSidePane(
            isSidePaneVisible: true,
            currentTab: .lyrics,
            prefersMinimalLyrics: true,
            currentlyShowingLyrics: opened.showsLyrics,
            offersComments: true,
            isSpokenWord: false
        )
        #expect(closed.sidePaneHidden)
        #expect(!closed.showsLyrics)
        #expect(memory.lastTab == .lyrics)
    }

    @Test("展开横屏精简歌词沉浸页打开右栏查看队列或评论后再收起：原路退回精简歌词沉浸页")
    func collapsedMinimalLyricsRoundTripsThroughQueueAndCommentsTabs() {
        var memory = NowPlayingCollapsedPaneLyricsMemory()
        // 从精简歌词沉浸页(sidePaneHidden=true, currentlyShowingLyrics=true)打开右栏接下来播放。
        let openedQueue = memory.openSidePane(
            tab: .queue,
            wasSidePaneHidden: true,
            prefersMinimalLyrics: true,
            currentlyShowingLyrics: true,
            canHideSidePane: true
        )
        #expect(!openedQueue.sidePaneHidden)
        #expect(!openedQueue.showsLyrics)
        #expect(memory.collapsedShowsLyrics == true)

        // 在分栏内继续切去评论页签,不覆盖展开前记下的精简歌词状态。
        let switchedComments = memory.openSidePane(
            tab: .comments,
            wasSidePaneHidden: false,
            prefersMinimalLyrics: true,
            currentlyShowingLyrics: false,
            canHideSidePane: true
        )
        #expect(switchedComments.showsComments)
        #expect(memory.collapsedShowsLyrics == true)

        // 收起右栏:原路恢复到精简歌词沉浸页(showsLyrics=true),下次再开右栏恢复评论页签。
        let closed = memory.toggleSidePane(
            isSidePaneVisible: true,
            currentTab: .comments,
            prefersMinimalLyrics: true,
            currentlyShowingLyrics: false,
            offersComments: true,
            isSpokenWord: false
        )
        #expect(closed.sidePaneHidden)
        #expect(closed.showsLyrics)
        #expect(memory.lastTab == .comments)
    }

    @Test("初始就在双栏分屏看歌词时收起右栏进入精简歌词，在分栏中明确点关闭歌词则回到单栏大控件")
    func initialSplitCollapseAndExplicitCloseLyricsBehavePredictably() {
        var memory = NowPlayingCollapsedPaneLyricsMemory()
        // 启动时就在分栏看歌词(collapsedShowsLyrics == nil),点收起右栏进入精简歌词。
        let collapsedToMinimal = memory.toggleSidePane(
            isSidePaneVisible: true,
            currentTab: .lyrics,
            prefersMinimalLyrics: true,
            currentlyShowingLyrics: true,
            offersComments: false,
            isSpokenWord: false
        )
        #expect(collapsedToMinimal.sidePaneHidden)
        #expect(collapsedToMinimal.showsLyrics)

        // 从精简歌词展开回分栏,再点高亮歌词键明确「关闭歌词」:始终回到单栏大控件(showsLyrics=false)。
        _ = memory.toggleSidePane(
            isSidePaneVisible: false,
            currentTab: .lyrics,
            prefersMinimalLyrics: true,
            currentlyShowingLyrics: true,
            offersComments: false,
            isSpokenWord: false
        )
        let explicitClose = memory.closeSidePane(
            currentTab: .lyrics,
            prefersMinimalLyrics: true,
            currentlyShowingLyrics: true,
            isSpokenWord: false,
            explicitlyClosingLyrics: true
        )
        #expect(explicitClose.sidePaneHidden)
        #expect(!explicitClose.showsLyrics)
    }
}
