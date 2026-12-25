import CoreGraphics
import Foundation

/// macOS 正在播放页在「窗口有底栏 / 窗口无底栏（拖出为桌面歌词或隐藏）/ 系统全屏」三种形态下的控件可见性与尺寸规则。
public enum MacNowPlayingControlsPolicy {
    public struct Visibility: Equatable, Sendable {
        /// 左栏封面与元数据下方是否展示进度条与主传输控制。
        public let showsCoverTransport: Bool
        /// 右上角是否展示曲库搜索按钮（仅全屏无标题栏时需要，窗口态标题栏本身常驻搜索框）。
        public let showsFloatingSearch: Bool
        /// 右上角是否展示与收起键重复的歌词气泡开关。
        public let showsFloatingLyricsToggle: Bool
        /// 右上角最右侧是否展示收起播放页按钮。
        public let showsFloatingClose: Bool
        /// 右上角是否补齐待播队列面板开关。
        public let showsFloatingQueue: Bool
        /// 右上角是否露出当前激活的投屏状态入口。
        public let showsFloatingCast: Bool
        /// 右上角是否补齐进入全屏播放的入口。
        public let showsFloatingFullScreenEntry: Bool
        /// 右上角次行是否展示带音频输出切换的音量滑块胶囊。
        public let showsVolumePill: Bool
        /// 关闭音量条显示偏好且无底栏时，右上角首行保留独立的音频输出切换按钮。
        public let showsStandaloneAudioOutputButton: Bool

        public init(
            showsCoverTransport: Bool,
            showsFloatingSearch: Bool,
            showsFloatingLyricsToggle: Bool,
            showsFloatingClose: Bool,
            showsFloatingQueue: Bool,
            showsFloatingCast: Bool,
            showsFloatingFullScreenEntry: Bool,
            showsVolumePill: Bool,
            showsStandaloneAudioOutputButton: Bool
        ) {
            self.showsCoverTransport = showsCoverTransport
            self.showsFloatingSearch = showsFloatingSearch
            self.showsFloatingLyricsToggle = showsFloatingLyricsToggle
            self.showsFloatingClose = showsFloatingClose
            self.showsFloatingQueue = showsFloatingQueue
            self.showsFloatingCast = showsFloatingCast
            self.showsFloatingFullScreenEntry = showsFloatingFullScreenEntry
            self.showsVolumePill = showsVolumePill
            self.showsStandaloneAudioOutputButton = showsStandaloneAudioOutputButton
        }
    }

    public static func visibility(
        isWindowFullScreen: Bool,
        isPlaybackBarInWindow: Bool,
        isLiveRadio: Bool,
        showsVolumeBarPreference: Bool,
        isCasting: Bool
    ) -> Visibility {
        let lacksWindowBottomBar = isWindowFullScreen || !isPlaybackBarInWindow
        return Visibility(
            showsCoverTransport: !isLiveRadio && lacksWindowBottomBar,
            showsFloatingSearch: !isLiveRadio && isWindowFullScreen,
            showsFloatingLyricsToggle: false,
            showsFloatingClose: !isWindowFullScreen,
            showsFloatingQueue: !isLiveRadio && lacksWindowBottomBar,
            showsFloatingCast: !isLiveRadio && lacksWindowBottomBar && isCasting,
            showsFloatingFullScreenEntry: !isWindowFullScreen && !isPlaybackBarInWindow,
            showsVolumePill: lacksWindowBottomBar && showsVolumeBarPreference,
            showsStandaloneAudioOutputButton: lacksWindowBottomBar && !showsVolumeBarPreference
        )
    }

    /// 左栏封面的正方形边长。默认窗口高度（820pt）下保持 380pt 不变；
    /// 窗口拉矮或 13"/14" 全屏双栏且左栏挂着内联进度与传输控制时按真实垂直开销收缩封面，
    /// 避免将封面顶部或底部传输按钮挤出可视区。
    public static func coverSide(
        surfaceHeight: CGFloat,
        isWindowFullScreen: Bool,
        showsCoverTransport: Bool
    ) -> CGFloat {
        if isWindowFullScreen {
            guard surfaceHeight > 0 else { return 520 }
            let reservedHeight: CGFloat = showsCoverTransport ? 540 : 440
            return min(520, max(240, (surfaceHeight - reservedHeight).rounded(.down)))
        }
        guard surfaceHeight > 0 else { return 380 }
        let reservedHeight: CGFloat = showsCoverTransport ? 372 : 270
        return min(380, max(220, (surfaceHeight - reservedHeight).rounded(.down)))
    }

    /// 封面一栏和右栏(歌词、有声内容目录、环境音面板)怎么分播放页的宽度。
    public struct ColumnLayout: Equatable, Sendable {
        public let surfaceWidth: CGFloat
        /// 放不下两栏:封面和右栏一次只摆一边,右上角多一个切换键。拉宽回来自动恢复两栏。
        public let isSingleColumn: Bool
        /// 两栏时是封面栏的宽;一栏时是封面那一屏居中摆的栏宽。
        public let artworkColumnWidth: CGFloat
        public let columnSpacing: CGFloat
        /// 右边留白;一栏时左右一样。
        public let trailingPadding: CGFloat
        let standardLeadingPadding: CGFloat
        let sidePaneMinimum: CGFloat

        /// 封面栏左边留多少。右上角那排按钮(`floatingControlsReserve` 连外边距)要伸进封面栏时随宽度
        /// 往回收,最多收到一半;也不能把右栏挤到最小宽度以下。一栏时左右对称。
        public func leadingPadding(floatingControlsReserve: CGFloat) -> CGFloat {
            if isSingleColumn { return trailingPadding }
            let keepsSidePane = surfaceWidth - artworkColumnWidth - columnSpacing - trailingPadding - sidePaneMinimum
            let clearsControls = surfaceWidth - floatingControlsReserve - artworkColumnWidth
            return max(standardLeadingPadding / 2, min(standardLeadingPadding, clearsControls, keepsSidePane))
        }

        public func showsArtwork(sidePaneSelected: Bool) -> Bool { !isSingleColumn || !sidePaneSelected }
        public func showsSidePane(sidePaneSelected: Bool) -> Bool { !isSingleColumn || sidePaneSelected }
    }

    /// 封面栏标准宽 380(全屏 520)。变窄时先收封面栏左边的留白,再收封面栏,右栏至少留 280(全屏 360),
    /// 歌词一行还放得下八九个字;封面栏收到 240(全屏 320)还放不下,就收成一栏。
    public static func columnLayout(surfaceWidth: CGFloat, isWindowFullScreen: Bool) -> ColumnLayout {
        let standardArtwork: CGFloat = isWindowFullScreen ? 520 : 380
        let minimumArtwork: CGFloat = isWindowFullScreen ? 320 : 240
        let sidePaneMinimum: CGFloat = isWindowFullScreen ? 360 : 280
        let spacing: CGFloat = isWindowFullScreen ? 80 : 40
        let edge: CGFloat = isWindowFullScreen ? 100 : 56
        // 还没量到宽度时按标准两栏排,不先闪一下单栏。
        let fitted = surfaceWidth > 0
            ? (surfaceWidth - edge / 2 - spacing - edge - sidePaneMinimum).rounded(.down)
            : standardArtwork
        if fitted >= minimumArtwork {
            return ColumnLayout(
                surfaceWidth: surfaceWidth, isSingleColumn: false, artworkColumnWidth: min(standardArtwork, fitted),
                columnSpacing: spacing, trailingPadding: edge, standardLeadingPadding: edge, sidePaneMinimum: sidePaneMinimum
            )
        }
        let singleEdge: CGFloat = isWindowFullScreen ? 48 : 24
        return ColumnLayout(
            surfaceWidth: surfaceWidth, isSingleColumn: true,
            artworkColumnWidth: max(0, min(standardArtwork, surfaceWidth - singleEdge * 2)),
            columnSpacing: 0, trailingPadding: singleEdge, standardLeadingPadding: singleEdge, sidePaneMinimum: 0
        )
    }
}
