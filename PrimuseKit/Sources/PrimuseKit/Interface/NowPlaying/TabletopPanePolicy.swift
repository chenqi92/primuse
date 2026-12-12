import Foundation

/// iPhone Duo 桌面半折时，下半屏右边那一栏（副栏）给哪几页、这一刻显示哪一页、开不开，以及下半屏怎么排。
///
/// 上半屏立着、离人远，只放看的（封面、歌词、文字稿、MV 画面）；下半屏平放、手够得着，放控件和副栏。
/// 歌词只在上半屏出现，副栏不给歌词页；只有放 MV 时上半屏被视频占着，歌词才进副栏。副栏可以收起，
/// 收起状态和内屏横握分栏的右栏是同一份（`hiddenStorageKey`）。开合键固定在下半屏右上角，不属于副栏。
public enum TabletopPanePolicy {
    /// 「副栏（分栏的右栏 / 半折的下半屏右栏）收起了」：存本机，不跟 iCloud 同步。键名不带点号（#344）。
    public static let hiddenStorageKey = "playerSecondaryPaneHidden"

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

    /// 副栏里有没有可看的。音乐只有一首、又没有评论时没有：自动收起，不改用户的收起偏好。
    public static func hasContent(in context: Context) -> Bool {
        guard !context.isDormant else { return false }
        switch context.content {
        case .music: return context.queueCount > 1 || context.offersComments
        case .musicVideo, .spokenWord: return true
        case .radio: return false
        }
    }

    public struct BottomHalf: Equatable, Sendable {
        /// 控件那一栏的宽度；副栏不在时是整幅宽。
        public let controlsWidth: Double
        /// 副栏的宽度；nil 是不显示。
        public let paneWidth: Double?
        /// 右上角的开合键在不在：放得下副栏、这种内容有副栏、播放页没收着。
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

    /// 点了开合键以后两样状态变成什么：开着 → 收起；收着（用户收起的，或者没有内容自动收起的）→ 打开，
    /// 没有内容也打开，看到的是那一页的空状态（「不可用的入口照样能点、点了说明原因」）。
    public static func toggled(isShowing: Bool) -> (hiddenByUser: Bool, opensEmpty: Bool) {
        isShowing ? (true, false) : (false, true)
    }
}
