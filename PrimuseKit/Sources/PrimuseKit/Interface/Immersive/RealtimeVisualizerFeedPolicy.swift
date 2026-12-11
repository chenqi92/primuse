import Foundation

/// 沉浸播放页、声音卡片的频谱从哪里取声音(REQ-279)。
///
/// 自家音频图(`AVAudioEngine`)出声时挂它的混音器;歌由系统播放器出声时(自己导入系统「音乐」资料库的
/// 非 DRM 歌曲走 `AVPlayer`、Apple Music 曲目走 MusicKit)按播放位置去读本机文件那一段。
/// 后一种情况里自家音频图可能还开着(上一首是自家播的,换歌只停播放节点),挂上去只会拿到一片静音,
/// 频谱就是平的,也不会出「这首没有频谱」的说明。
public enum RealtimeVisualizerFeedPolicy {
    public enum Source: Equatable, Sendable {
        /// 挂自家音频图的混音器。
        case engineTap
        /// 按播放位置读本机文件。
        case assetFeed
        /// 拿不到这首的声音。
        case none
    }

    /// - Parameters:
    ///   - engineOwnsAudio: 这首由自家音频图出声(不是系统播放器、MusicKit)。
    ///   - engineIsRunning: 自家音频图此刻在跑。
    ///   - hasLocalAsset: 这首有能直接读的本机文件(`ipod-library://` 或 `file://`)。
    public static func source(engineOwnsAudio: Bool, engineIsRunning: Bool, hasLocalAsset: Bool) -> Source {
        if engineOwnsAudio, engineIsRunning { return .engineTap }
        if !engineOwnsAudio, hasLocalAsset { return .assetFeed }
        return .none
    }
}
