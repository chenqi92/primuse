import Foundation

/// iPhone Duo 桌面半折时，下半屏右边那一栏（副栏）给哪几页、这一刻显示哪一页、开不开，以及下半屏怎么排。
///
/// 上半屏立着、离人远，只放看的（封面、歌词、文字稿、MV 画面）；下半屏平放、手够得着，放控件和副栏。
/// 歌词只在上半屏出现，副栏不给歌词页；只有放 MV 时上半屏被视频占着，歌词才进副栏。副栏可以收起，
/// 桌面半折与横握分栏分别记住开合状态，转动屏幕不会关掉另一种姿态下的内容。
public enum TabletopPanePolicy {
    public static let splitHiddenStorageKey = "playerSecondaryPaneHidden"
    public static let hiddenStorageKey = "playerTabletopPaneHidden"

    public enum Content: Sendable, Equatable {
        case music
        case musicVideo
        /// 有声书与播客：副栏是目录面板，页签由它自己排。
        case spokenWord
        case radio
    }

    public struct Context: Equatable, Sendable {
        public var content: Content
        public var queueCount: Int
        /// 这一首有评论可看。
        public var offersComments: Bool
        /// 播放页收在迷你条里。
        public var isDormant: Bool

        public init(content: Content, queueCount: Int, offersComments: Bool, isDormant: Bool) {
            self.content = content
            self.queueCount = queueCount
            self.offersComments = offersComments
            self.isDormant = isDormant
        }
    }

    /// 音乐、MV 的副栏有哪几页。有声内容用目录面板自己的页签，电台没有副栏，两者都是空的。
    public static func tabs(in context: Context) -> [NowPlayingSidePaneTab] {
        switch context.content {
        case .music: context.offersComments ? [.queue, .comments] : [.queue]
        case .musicVideo: context.offersComments ? [.lyrics, .queue, .comments] : [.lyrics, .queue]
        case .spokenWord, .radio: []
        }
    }

    /// 这一刻显示哪一页：MV 开着歌词时是歌词；选着评论、这一首也有评论时是评论；其余是接下来播放。
    /// 记着的是歌词页（比如从分栏带过来）而这里没有歌词页时显示接下来播放，记着的值不改。
    public static func selectedTab(showsLyrics: Bool, showsComments: Bool, in context: Context) -> NowPlayingSidePaneTab {
        let tabs = tabs(in: context)
        if showsLyrics, tabs.contains(.lyrics) { return .lyrics }
        if showsComments, tabs.contains(.comments) { return .comments }
        return .queue
    }

    /// 是否自动展示副栏。评论入口可用并不代表队列有下一首，主动选队列或评论时仍可展开。
    public static func hasContent(in context: Context) -> Bool {
        guard !context.isDormant else { return false }
        switch context.content {
        case .music: return context.queueCount > 1
        case .musicVideo, .spokenWord: return true
        case .radio: return false
        }
    }

    public struct BottomHalf: Equatable, Sendable {
        /// 控件那一栏的宽度；副栏不在时是整幅宽。
        public let controlsWidth: Double
        /// 副栏的宽度；nil 是不显示。
        public let paneWidth: Double?
        /// 可以在下半屏打开副栏，收起后由队列或目录键重新打开。
        public let showsToggle: Bool
        /// 放不下副栏时控件上方那一排封面：只给音乐、队列不止一首、用户没收起副栏时。
        public let showsQueueStrip: Bool

        public var showsPane: Bool { paneWidth != nil }
    }

    /// 下半屏。`hiddenByUser` 是用户收起了副栏；`opensEmpty` 是没有内容时用户点开合键硬要打开。
    /// 宽度沿用 `TabletopColumnsPolicy.bottomHalf`。
    public static func bottomHalf(width: Double, hiddenByUser: Bool, opensEmpty: Bool, in context: Context) -> BottomHalf {
        let width = width.isFinite ? max(0, width) : 0
        let columns = TabletopColumnsPolicy.bottomHalf(width: width, wantsList: true)
        let offersPane = context.content != .radio && !context.isDormant
        let showsToggle = columns.hasListColumn && offersPane
        let showsPane = showsToggle && !hiddenByUser && (hasContent(in: context) || opensEmpty)
        let showsStrip = !columns.hasListColumn && !hiddenByUser && !context.isDormant
            && context.content == .music && context.queueCount > 1
        return BottomHalf(
            controlsWidth: showsPane ? columns.controlsWidth : width,
            paneWidth: showsPane ? columns.listWidth : nil,
            showsToggle: showsToggle,
            showsQueueStrip: showsStrip
        )
    }

    /// 自定义布局没有队列或目录键时，给收起的副栏补一个入口。
    public static func needsOpenButton(_ bottom: BottomHalf, hasShortcut: Bool) -> Bool {
        bottom.showsToggle && !bottom.showsPane && !hasShortcut
    }

    /// 主动打开时，即使只有当前曲目，也要呈现队列。
    public static func toggled(isShowing: Bool) -> (hiddenByUser: Bool, opensEmpty: Bool) {
        isShowing ? (true, false) : (false, true)
    }
}

/// 只记录 Duo 的音乐页构图。按钮布局、歌词、背景与播放动效仍由各自的偏好管理。
public enum DuoMusicStyle: String, CaseIterable, Sendable {
    case gallery, vinyl, cinema, standard

    public static let storageKey = "primuse.player.duo.musicStyle"
    public static let defaultStyle: Self = .cinema
    public static let cinemaPaneHiddenKey = "playerDuoCinemaPaneHidden"

    public static func resolve(_ value: String, isDuo: Bool, isMusic: Bool) -> Self {
        guard isDuo && isMusic else { return .standard }
        return Self(rawValue: value) ?? defaultStyle
    }

    public func showsGallery(tab: NowPlayingSidePaneTab, hasUpcoming: Bool, showsPane: Bool, height: Double) -> Bool {
        self == .gallery && tab == .queue && hasUpcoming && showsPane && height >= 390
    }

    public func jacketSide(in width: Double) -> Double {
        self == .vinyl ? (width * 0.78).rounded(.down) : width
    }
}
