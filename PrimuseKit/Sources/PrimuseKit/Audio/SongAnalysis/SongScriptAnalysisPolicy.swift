import Foundation

/// 哪些歌做整首分析、分析文件里的哪一段。
public enum SongScriptAnalysisPolicy {
    public static let minimumDuration: TimeInterval = 20
    /// 超过 20 分钟不分析（逐帧特征太大，这类多是串烧或整场现场）。
    public static let maximumDuration: TimeInterval = 20 * 60

    /// 分析的区间：`fileStart`…`fileEnd` 是媒体文件里的时间（CUE 分轨按分轨窗口，设了播放时间段再收窄到段内），
    /// `songOrigin` 是歌曲时间 0 在文件里的位置（CUE 分轨的起点，否则 0）。剧本时间 = 文件时间 − `songOrigin`。
    public struct Window: Equatable, Sendable {
        public var fileStart: TimeInterval
        public var fileEnd: TimeInterval?
        public var songOrigin: TimeInterval

        public init(fileStart: TimeInterval, fileEnd: TimeInterval?, songOrigin: TimeInterval) {
            self.fileStart = fileStart
            self.fileEnd = fileEnd
            self.songOrigin = songOrigin
        }

        /// 第一个分析样本对应的歌曲时间。
        public var songStart: TimeInterval { fileStart - songOrigin }
    }

    public static func window(for song: Song) -> Window {
        let media = song.playbackMediaWindow
        let origin = max(0, song.cueStartTime.flatMap { $0.isFinite ? $0 : nil } ?? 0)
        let start = max(origin, media.start.flatMap { $0.isFinite ? $0 : nil } ?? origin)
        let end = media.end.flatMap { $0.isFinite && $0 > start ? $0 : nil }
        return Window(fileStart: start, fileEnd: end, songOrigin: origin)
    }

    /// 要分析的长度；不知道时用歌曲时长估。
    public static func length(of song: Song) -> TimeInterval {
        let window = window(for: song)
        if let end = window.fileEnd { return end - window.fileStart }
        let duration = song.duration.isFinite ? song.duration : 0
        return max(0, duration - window.songStart)
    }

    /// 只分析音乐：电台、播客、有声内容、串流描述、MV、光盘镜像分轨都不做；太短太长的也不做。
    public static func isEligible(_ song: Song, contentKind: ListeningContentKind?) -> Bool {
        guard ReplayGainPolicy.supports(song, contentKind: contentKind),
              !song.isStreamDescriptor, !song.isDiscImageTrack, !song.isStandaloneMusicVideo else { return false }
        let length = length(of: song)
        return length >= minimumDuration && length <= maximumDuration
    }
}
