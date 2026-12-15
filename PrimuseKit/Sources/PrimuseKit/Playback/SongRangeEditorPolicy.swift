import Foundation

/// 「播放时间段」「铃声与导出」两页的试听键点下去做什么,以及两页用哪个时长。
///
/// 编辑的正是在放的那首:跳到选段处接着放。这首此刻跳不动(边下边放的还没缓存完整、整首下载起播还没完,
/// 播放器会把跳转丢掉)时先等着,能跳了再跳。开着播放时间段的歌只在时间段里放,选段落在外面时跳过去也只会
/// 被拉回时间段里,改成说明一句。编辑的不是在放的那首:音乐先放起来再跳;有声书、播客不替它开播,
/// 免得挪了收听位置。
public enum SongRangeEditorPolicy {
    /// 「试听结尾」从终点前这么多秒放起。
    public static let endPreviewLeadIn: TimeInterval = 5

    public enum PreviewAction: Equatable, Sendable {
        /// 跳过去接着放。
        case seek(TimeInterval)
        /// 这首此刻跳不动:等能跳了再跳。
        case waitThenSeek(TimeInterval)
        /// 先放这首,放起来再看怎么跳。
        case playThenSeek(TimeInterval)
        /// 开着的播放时间段够不到这里。
        case outsidePlayRange
        /// 不试听。
        case unavailable
    }

    /// 试听从哪里放起:开头是选段起点,结尾是终点前 `endPreviewLeadIn` 秒(选段更短时从起点)。
    public static func previewTarget(_ edge: SongPlaybackRangePolicy.Edge, of range: SongPlaybackRange) -> TimeInterval {
        switch edge {
        case .start: range.start
        case .end: max(range.start, range.end - endPreviewLeadIn)
        }
    }

    /// 试听键出不出现:编辑的正在放,或者能替它开播。
    public static func offersPreview(isCurrentSong: Bool, canStartPlayback: Bool) -> Bool {
        isCurrentSong || canStartPlayback
    }

    /// - Parameters:
    ///   - canStartPlayback: 编辑的不在放时能不能替它开播(只有音乐)。
    ///   - seekIsDeferred: 在放的这首此刻跳不动。
    ///   - playRange: 在放的这首开着的播放时间段;预览的就是播放时间段本身时传 nil。
    public static func previewAction(
        target: TimeInterval,
        isCurrentSong: Bool,
        canStartPlayback: Bool,
        seekIsDeferred: Bool,
        playRange: AppliedSongPlaybackRange?
    ) -> PreviewAction {
        guard target.isFinite, target >= 0 else { return .unavailable }
        guard isCurrentSong else { return canStartPlayback ? .playThenSeek(target) : .unavailable }
        if let playRange, !reaches(playRange, target) { return .outsidePlayRange }
        return seekIsDeferred ? .waitThenSeek(target) : .seek(target)
    }

    /// 开着的播放时间段放得到 `target`:起点前差一点也算;到了终点就是放完了,不算。
    static func reaches(_ range: AppliedSongPlaybackRange, _ target: TimeInterval) -> Bool {
        target >= range.start - SongPlaybackRangePolicy.edgeTolerance && target < range.end
    }

    /// 两页用的时长:曲库记下的,其次这次补读标签量出来的,再次正在放这首时播放器量到的;都没有时为 0。
    public static func editorDuration(stored: TimeInterval, measured: TimeInterval, playing: TimeInterval?) -> TimeInterval {
        for value in [stored, measured, playing ?? 0] where value.isFinite && value > 0 {
            return value
        }
        return 0
    }
}
