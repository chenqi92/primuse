import Foundation

/// iPhone Duo 内屏横握分栏时,右栏顶上那排页签:「歌词」「接下来播放」,有评论可看时再加一页「评论」。
/// 有声内容的右栏是自己的「目录 / 书签 / 文字」,不走这里。
public enum NowPlayingSidePaneTab: String, CaseIterable, Sendable {
    case lyrics
    case queue
    case comments

    /// 这一首有评论可看(`SongCommentsPresentationPolicy.isAvailable`)时多一页「评论」。
    public static func tabs(offersComments: Bool) -> [Self] {
        offersComments ? [.lyrics, .queue, .comments] : [.lyrics, .queue]
    }

    /// 收起期间有可能换歌或关闭评论源。
    public func restored(offersComments: Bool) -> Self {
        self == .comments && !offersComments ? .queue : self
    }

    /// 右栏此刻是哪一页。歌词开着就是歌词(别处直接打开歌词时也一样);选着评论、但换到的这一首
    /// 没有评论可看(电台、有声内容,或评论服务和「评分与评论」都关了)时,照原来的样子退回「接下来播放」。
    public static func selected(showsLyrics: Bool, showsComments: Bool, offersComments: Bool) -> Self {
        if showsLyrics { return .lyrics }
        return showsComments ? Self.comments.restored(offersComments: offersComments) : .queue
    }
}

/// iPhone Duo 展开横握分栏(右栏开着)与收起右栏单栏(大控件 / 精简歌词沉浸页)之间的往返状态记忆。
/// 把「分栏右栏选着哪一页」与「收起右栏前单栏是不是在看精简歌词」拆开,避免打开再收起右栏时被右栏的默认歌词页签带偏。
public struct NowPlayingCollapsedPaneLyricsMemory: Equatable, Sendable {
    public private(set) var lastTab: NowPlayingSidePaneTab
    /// 从单栏收起态展开右栏前,单栏是不是正在显示精简歌词;nil 表示尚未从单栏展开过(如启动时右栏原本就开着)。
    public private(set) var collapsedShowsLyrics: Bool?

    public struct Transition: Equatable, Sendable {
        public let sidePaneHidden: Bool
        public let showsLyrics: Bool
        public let showsComments: Bool
    }

    public init(lastTab: NowPlayingSidePaneTab = .lyrics, collapsedShowsLyrics: Bool? = nil) {
        self.lastTab = lastTab
        self.collapsedShowsLyrics = collapsedShowsLyrics
    }

    /// 打开右栏并切到指定页签(已经在分栏里切页签时不覆盖展开前记下的单栏状态)。
    public mutating func openSidePane(
        tab: NowPlayingSidePaneTab,
        wasSidePaneHidden: Bool,
        prefersMinimalLyrics: Bool,
        currentlyShowingLyrics: Bool,
        canHideSidePane: Bool
    ) -> Transition {
        if wasSidePaneHidden && canHideSidePane {
            collapsedShowsLyrics = prefersMinimalLyrics && currentlyShowingLyrics
        }
        return Transition(
            sidePaneHidden: canHideSidePane ? false : wasSidePaneHidden,
            showsLyrics: tab == .lyrics,
            showsComments: tab == .comments
        )
    }

    /// 点副栏开合键(或收起当前已打开的队列页签):展开时记下单栏原状态,收起时原路恢复展开前的单栏状态。
    public mutating func toggleSidePane(
        isSidePaneVisible: Bool,
        currentTab: NowPlayingSidePaneTab,
        prefersMinimalLyrics: Bool,
        currentlyShowingLyrics: Bool,
        offersComments: Bool,
        isSpokenWord: Bool
    ) -> Transition {
        if isSidePaneVisible {
            return closeSidePane(
                currentTab: currentTab,
                prefersMinimalLyrics: prefersMinimalLyrics,
                currentlyShowingLyrics: currentlyShowingLyrics,
                isSpokenWord: isSpokenWord,
                explicitlyClosingLyrics: false
            )
        }
        let target = isSpokenWord ? .queue : lastTab.restored(offersComments: offersComments)
        return openSidePane(
            tab: target,
            wasSidePaneHidden: true,
            prefersMinimalLyrics: prefersMinimalLyrics,
            currentlyShowingLyrics: currentlyShowingLyrics,
            canHideSidePane: true
        )
    }

    /// 收起右栏。`explicitlyClosingLyrics` 为真(用户在分栏中点高亮歌词键明确关闭歌词)时始终回到单栏播放控件。
    public mutating func closeSidePane(
        currentTab: NowPlayingSidePaneTab,
        prefersMinimalLyrics: Bool,
        currentlyShowingLyrics: Bool,
        isSpokenWord: Bool,
        explicitlyClosingLyrics: Bool
    ) -> Transition {
        if !isSpokenWord { lastTab = currentTab }
        let remembered = collapsedShowsLyrics
        collapsedShowsLyrics = nil
        let keepsLyrics: Bool
        if explicitlyClosingLyrics || !prefersMinimalLyrics || isSpokenWord {
            keepsLyrics = false
        } else if let remembered {
            keepsLyrics = remembered
        } else {
            keepsLyrics = currentlyShowingLyrics
        }
        return Transition(sidePaneHidden: true, showsLyrics: keepsLyrics, showsComments: false)
    }

    /// 在单栏态直接切换精简歌词与播放控件时,清空旧的分栏前快照。
    public mutating func clearCollapsedOrigin() {
        collapsedShowsLyrics = nil
    }
}

/// iPhone Duo 切入内屏分栏或桌面半折副栏时，承载队列 / 目录的内嵌位置。
public enum NowPlayingInlinePaneDestination: Equatable, Sendable {
    /// 内屏横握左右分栏。
    case split
    /// 内屏桌面半折下半屏副栏。
    case tabletop
}

/// 从单栏（如外屏、内屏竖握摊平）切入带内嵌副栏的内屏构图时，收起原本弹出的播放队列或有声目录面板，
/// 并把对应内容交由内屏副栏继续展示，避免弹出层与内嵌副栏叠成两层。
public struct NowPlayingInlinePaneHandoff: Equatable, Sendable {
    public let dismissesQueueSheet: Bool
    public let dismissesChapterSheet: Bool
    public let opensSplitPane: Bool
    public let opensTabletopPane: Bool
    public let opensEmptyTabletopPane: Bool
    public let showsLyrics: Bool?
    public let showsComments: Bool?
    public let resetsLyricsPresentation: Bool

    public static func resolve(
        destination: NowPlayingInlinePaneDestination,
        isQueueSheetPresented: Bool,
        isChapterSheetPresented: Bool,
        isSpokenWord: Bool,
        isMusicVideo: Bool = false,
        isFullscreenPlayerPresented: Bool = false
    ) -> Self? {
        guard !isFullscreenPlayerPresented else { return nil }
        let handsOffChapter = isChapterSheetPresented && isSpokenWord
        guard isQueueSheetPresented || handsOffChapter else { return nil }

        switch destination {
        case .split:
            return Self(
                dismissesQueueSheet: isQueueSheetPresented,
                dismissesChapterSheet: handsOffChapter,
                opensSplitPane: true,
                opensTabletopPane: false,
                opensEmptyTabletopPane: false,
                showsLyrics: false,
                showsComments: false,
                resetsLyricsPresentation: true
            )
        case .tabletop:
            if isQueueSheetPresented {
                return Self(
                    dismissesQueueSheet: true,
                    dismissesChapterSheet: handsOffChapter,
                    opensSplitPane: false,
                    opensTabletopPane: true,
                    opensEmptyTabletopPane: true,
                    showsLyrics: isMusicVideo ? false : nil,
                    showsComments: false,
                    resetsLyricsPresentation: false
                )
            }
            return Self(
                dismissesQueueSheet: false,
                dismissesChapterSheet: true,
                opensSplitPane: false,
                opensTabletopPane: true,
                opensEmptyTabletopPane: false,
                showsLyrics: nil,
                showsComments: nil,
                resetsLyricsPresentation: false
            )
        }
    }
}
