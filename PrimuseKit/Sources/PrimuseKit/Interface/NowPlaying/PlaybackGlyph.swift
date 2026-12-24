import Foundation

/// 播放状态画成什么图标。同一个图标曾经在按钮上是「点了会播放」、在标记上是「正在播放」，两种读法撞在一起，
/// 所以按元素的种类分三条规矩，新写的地方也从这里取：
///
/// 1. 按钮（点了就切换这一项）：画点下去会发生的事。没在放是三角，在放是双竖线，直播电台在放是方块。
/// 2. App 里「正在播的是这一首」的标记（点它不是暂停）：画波形，不画三角、双竖线或喇叭。
///    播放时律动、暂停时停住；不方便动的地方可以一直是静止的波形。
/// 3. 不能动、旁边又没有状态文字的标记（锁屏组件、灵动岛、表盘）：在放画波形或这一类内容的图标，暂停画三角。
///
/// 手表端不链接 PrimuseKit，`NowPlayingComplication` 按第 3 条自己写了一份。
public enum PlaybackGlyph {
    /// 「正在播的是这一首」的波形。
    public static let nowPlaying = "waveform"

    /// 播放按钮点下去会发生的事。图标和按钮的名字都从它取，读屏念的和画的才一致。
    public enum Action: CaseIterable, Equatable, Sendable {
        case play
        case pause
        case stop

        /// - Parameter isConnecting: 直播电台正在连接：这时点下去就是停掉，不能画三角。只对直播算数：
        ///   iPhone 和 Mac 上歌曲还在加载时点下去是继续播放；Apple TV 上是停下，那边把加载也算进 `isPlaying`。
        public init(isPlaying: Bool, isLive: Bool = false, isConnecting: Bool = false) {
            if isLive {
                self = isPlaying || isConnecting ? .stop : .play
            } else {
                self = isPlaying ? .pause : .play
            }
        }

        public var symbol: String {
            switch self {
            case .play: "play.fill"
            case .pause: "pause.fill"
            case .stop: "stop.fill"
            }
        }
    }

    /// 按钮的图标（第 1 条）。
    public static func button(isPlaying: Bool, isLive: Bool = false, isConnecting: Bool = false) -> String {
        Action(isPlaying: isPlaying, isLive: isLive, isConnecting: isConnecting).symbol
    }

    /// 静止标记的图标（第 3 条）。`playing` 是在放时画的图标，默认是波形。
    public static func mark(isPlaying: Bool, playing: String = nowPlaying) -> String {
        isPlaying ? playing : Action.play.symbol
    }
}
