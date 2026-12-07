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
    /// 窗口拉矮且左栏挂着内联进度与传输控制时按剩余高度收缩封面，避免将底部传输按钮挤出可视区。
    public static func coverSide(
        surfaceHeight: CGFloat,
        isWindowFullScreen: Bool,
        showsCoverTransport: Bool
    ) -> CGFloat {
        if isWindowFullScreen {
            guard surfaceHeight > 0 else { return 520 }
            return min(520, max(280, (surfaceHeight - 360).rounded(.down)))
        }
        guard surfaceHeight > 0 else { return 380 }
        let reservedHeight: CGFloat = showsCoverTransport ? 372 : 270
        return min(380, max(220, (surfaceHeight - reservedHeight).rounded(.down)))
    }
}
