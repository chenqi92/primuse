import Foundation
import Testing
@testable import PrimuseKit

@Suite("桌面半折下半屏的副栏")
struct TabletopPanePolicyTests {
    private typealias Policy = TabletopPanePolicy

    private func context(
        _ content: Policy.Content, queue: Int = 5, comments: Bool = false, dormant: Bool = false
    ) -> Policy.Context {
        Policy.Context(content: content, queueCount: queue, offersComments: comments, isDormant: dormant)
    }

    @Test("歌词只在上半屏,副栏只有放 MV 时才给歌词页")
    func tabs() {
        #expect(Policy.tabs(in: context(.music)) == [.queue])
        #expect(Policy.tabs(in: context(.music, comments: true)) == [.queue, .comments])
        #expect(Policy.tabs(in: context(.musicVideo)) == [.lyrics, .queue])
        #expect(Policy.tabs(in: context(.musicVideo, comments: true)) == [.lyrics, .queue, .comments])
        #expect(Policy.tabs(in: context(.spokenWord)).isEmpty)
        #expect(Policy.tabs(in: context(.radio)).isEmpty)
    }

    @Test("记着的页这里没有时显示接下来播放,记着的值不改")
    func selectedTab() {
        #expect(Policy.selectedTab(showsLyrics: true, showsComments: false, in: context(.music)) == .queue)
        #expect(Policy.selectedTab(showsLyrics: true, showsComments: false, in: context(.musicVideo)) == .lyrics)
        #expect(Policy.selectedTab(showsLyrics: false, showsComments: true, in: context(.music, comments: true)) == .comments)
        #expect(Policy.selectedTab(showsLyrics: false, showsComments: true, in: context(.music)) == .queue)
        #expect(Policy.selectedTab(showsLyrics: false, showsComments: false, in: context(.musicVideo)) == .queue)
    }

    @Test("单曲、电台、收在迷你条时不自动展开副栏")
    func hasContent() {
        #expect(Policy.hasContent(in: context(.music)))
        #expect(!Policy.hasContent(in: context(.music, queue: 1)))
        #expect(!Policy.hasContent(in: context(.music, queue: 1, comments: true)))
        #expect(Policy.hasContent(in: context(.musicVideo, queue: 1)))
        #expect(Policy.hasContent(in: context(.spokenWord, queue: 0)))
        #expect(!Policy.hasContent(in: context(.radio)))
        #expect(!Policy.hasContent(in: context(.music, dormant: true)))
    }

    @Test("Duo 内屏竖握 669 宽:控件 374、副栏 295;收起后控件占满,开合键还在")
    func bottomHalfOnTheInnerScreen() throws {
        let shown = Policy.bottomHalf(width: 669, hiddenByUser: false, opensEmpty: false, in: context(.music))
        #expect(shown.showsPane && shown.showsToggle && !shown.showsQueueStrip)
        #expect(shown.controlsWidth == 374)
        #expect(try #require(shown.paneWidth) == 295)
        let hidden = Policy.bottomHalf(width: 669, hiddenByUser: true, opensEmpty: false, in: context(.music))
        #expect(!hidden.showsPane && hidden.showsToggle && !hidden.showsQueueStrip)
        #expect(hidden.controlsWidth == 669)
    }

    @Test("只打开评论服务不会挤出空队列，手动选评论后仍能展开")
    func singleWithComments() {
        for count in 0...1 {
            let item = context(.music, queue: count, comments: true)
            #expect(!Policy.bottomHalf(width: 669, hiddenByUser: false, opensEmpty: false, in: item).showsPane)
            #expect(Policy.bottomHalf(width: 669, hiddenByUser: false, opensEmpty: true, in: item).showsPane)
            #expect(Policy.selectedTab(showsLyrics: false, showsComments: true, in: item) == .comments)
        }
    }

    @Test("没有内容时自动收起、开合键照样在;点开以后看到的是空状态")
    func emptyPaneOpensOnRequest() {
        let single = context(.music, queue: 1)
        let auto = Policy.bottomHalf(width: 669, hiddenByUser: false, opensEmpty: false, in: single)
        #expect(!auto.showsPane && auto.showsToggle)
        let toggled = Policy.toggled(isShowing: auto.showsPane)
        #expect(toggled.hiddenByUser == false && toggled.opensEmpty)
        let forced = Policy.bottomHalf(width: 669, hiddenByUser: toggled.hiddenByUser, opensEmpty: toggled.opensEmpty, in: single)
        #expect(forced.showsPane)
        let closed = Policy.toggled(isShowing: forced.showsPane)
        #expect(closed.hiddenByUser && !closed.opensEmpty)
    }

    @Test("电台没有副栏也没有开合键;收在迷你条时都不出")
    func radioAndDormant() {
        let radio = Policy.bottomHalf(width: 669, hiddenByUser: false, opensEmpty: true, in: context(.radio))
        #expect(!radio.showsPane && !radio.showsToggle && !radio.showsQueueStrip)
        #expect(radio.controlsWidth == 669)
        let dormant = Policy.bottomHalf(width: 669, hiddenByUser: false, opensEmpty: true, in: context(.music, dormant: true))
        #expect(!dormant.showsPane && !dormant.showsToggle && !dormant.showsQueueStrip)
    }

    @Test("放不下副栏时不给开合键;音乐队列好几首、用户没收起时控件上方是封面条")
    func narrowCanvas() {
        let narrow = Policy.bottomHalf(width: 500, hiddenByUser: false, opensEmpty: false, in: context(.music))
        #expect(!narrow.showsPane && !narrow.showsToggle && narrow.showsQueueStrip)
        #expect(narrow.controlsWidth == 500)
        let hidden = Policy.bottomHalf(width: 500, hiddenByUser: true, opensEmpty: false, in: context(.music))
        #expect(!hidden.showsQueueStrip)
        let single = Policy.bottomHalf(width: 500, hiddenByUser: false, opensEmpty: false, in: context(.music, queue: 1))
        #expect(!single.showsQueueStrip)
        let video = Policy.bottomHalf(width: 500, hiddenByUser: false, opensEmpty: false, in: context(.musicVideo))
        #expect(!video.showsQueueStrip)
        #expect(Policy.bottomHalf(width: .nan, hiddenByUser: false, opensEmpty: false, in: context(.music)).controlsWidth == 0)
    }

    @Test("收起后只在缺少直接入口时补键，展开、窄屏和电台都不重复")
    func reopeningWhenShortcutsAreCustomized() {
        let hidden = Policy.bottomHalf(width: 669, hiddenByUser: true, opensEmpty: false, in: context(.music))
        let single = Policy.bottomHalf(width: 669, hiddenByUser: false, opensEmpty: false, in: context(.music, queue: 1))
        for bottom in [hidden, single] {
            #expect(Policy.needsOpenButton(bottom, hasShortcut: false))
            #expect(!Policy.needsOpenButton(bottom, hasShortcut: true))
        }
        for bottom in [
            Policy.bottomHalf(width: 669, hiddenByUser: false, opensEmpty: false, in: context(.music)),
            Policy.bottomHalf(width: 500, hiddenByUser: true, opensEmpty: false, in: context(.music)),
            Policy.bottomHalf(width: 669, hiddenByUser: true, opensEmpty: false, in: context(.radio))
        ] {
            #expect(!Policy.needsOpenButton(bottom, hasShortcut: false))
        }
    }

    @Test("桌面半折和横握分栏各自记住开合状态")
    func storageKey() {
        #expect(Policy.splitHiddenStorageKey == "playerSecondaryPaneHidden")
        #expect(Policy.splitHiddenStorageKey != Policy.hiddenStorageKey)
        #expect(!Policy.hiddenStorageKey.contains("."))
    }
}

@Suite("Duo 音乐页构图")
struct DuoMusicStyleTests {
    @Test("未设置与未知值在 Duo 音乐页使用沉浸，其他设备和非音乐内容保持常规布局")
    func availability() {
        for raw in ["", "future"] {
            #expect(DuoMusicStyle.resolve(raw, isDuo: true, isMusic: true) == .cinema)
        }
        for style in DuoMusicStyle.allCases {
            #expect(DuoMusicStyle.resolve(style.rawValue, isDuo: true, isMusic: true) == style)
            #expect(DuoMusicStyle.resolve(style.rawValue, isDuo: false, isMusic: true) == .standard)
            #expect(DuoMusicStyle.resolve(style.rawValue, isDuo: true, isMusic: false) == .standard)
        }
    }

    @Test("横向封面条只替换展开的待播列表，评论与空队列保留完整面板")
    func gallery() {
        for style in DuoMusicStyle.allCases {
            #expect(style.showsGallery(tab: .queue, hasUpcoming: true, showsPane: true, height: 440) == (style == .gallery))
        }
        let gallery = DuoMusicStyle.gallery
        #expect(!gallery.showsGallery(tab: .comments, hasUpcoming: true, showsPane: true, height: 440))
        #expect(!gallery.showsGallery(tab: .queue, hasUpcoming: false, showsPane: true, height: 440))
        #expect(!gallery.showsGallery(tab: .queue, hasUpcoming: true, showsPane: false, height: 440))
        #expect(!gallery.showsGallery(tab: .queue, hasUpcoming: true, showsPane: true, height: 340))
    }
}
