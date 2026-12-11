import Foundation

/// 车机把歌词放在主标题时(设置 › CarPlay › 歌词位置 ›「主标题」)发给系统「正在播放」的标题与副标题(#424)。
///
/// 车机全屏播放页认副标题的变化:歌词放副标题时每句都跟上,放主标题时同一首歌里只有主标题在变,
/// 全屏页就停在某一句上,隔一分钟左右才刷新一次,拖一下进度偶尔跟上(车机首页的小卡片不受影响)。
/// 所以 CarPlay 连着时,主标题每换一句,副标题末尾交替多一个看不见的字符(U+2060),副标题也跟着变一次。
///
/// 主标题还按「下一句时间 − 提前量」提前发布;下一拍按引擎采样的时间重算时可能还差一点没到,标题会先退回
/// 上一句再跳回来。刚提前发出去的那一句,在提前量之外再差 `regressionTolerance` 以内都不退回;真往回拖了
/// 进度(差得更多)照常退。
public enum CarTitleLyricsPresentationPolicy {
    /// 主标题模式下这一次发布要参考的东西。
    public struct Context: Equatable, Sendable {
        /// 上一次发给系统的标题与副标题。
        public var previous: NowPlayingLyricsMetadataPresentation?
        /// 每换一句让副标题也变一次。只在 CarPlay 连着时打开:蓝牙车机的屏幕不一定认识这个字符。
        public var marksLineChanges: Bool

        public init(previous: NowPlayingLyricsMetadataPresentation?, marksLineChanges: Bool) {
            self.previous = previous
            self.marksLineChanges = marksLineChanges
        }
    }

    /// 看不见、不断行的字符(WORD JOINER)。
    public static let lineChangeMarker = "\u{2060}"
    /// 提前发布的那一句,采样时间比它的换句点早这么多以内不退回上一句。
    public static let regressionTolerance: TimeInterval = 0.25

    /// `carTitle` 为 nil(歌词不在主标题,或者不在车上)时和 `NowPlayingLyricsMetadataPolicy` 一样。
    public static func presentation(
        canonicalTitle: String,
        artistName: String?,
        synchronizedLyrics: [LyricLine],
        playbackTime: TimeInterval,
        isEnabled: Bool,
        isLiveStream: Bool,
        prefersStableTitle: Bool,
        lookahead: TimeInterval,
        carTitle: Context?
    ) -> NowPlayingLyricsMetadataPresentation {
        let base = NowPlayingLyricsMetadataPolicy.presentation(
            canonicalTitle: canonicalTitle,
            artistName: artistName,
            synchronizedLyrics: synchronizedLyrics,
            playbackTime: playbackTime,
            isEnabled: isEnabled,
            isLiveStream: isLiveStream,
            prefersStableTitle: prefersStableTitle,
            lookahead: lookahead
        )
        guard let carTitle, isEnabled, !isLiveStream, !prefersStableTitle else { return base }
        if let held = heldLine(
            base: base,
            previous: carTitle.previous,
            lines: synchronizedLyrics,
            playbackTime: playbackTime,
            lookahead: lookahead
        ) {
            return held
        }
        guard carTitle.marksLineChanges, base.lyricLineID != nil else { return base }
        let previousIsMarked = carTitle.previous?.artist.hasSuffix(lineChangeMarker) ?? false
        let isMarked = carTitle.previous?.lyricLineID == base.lyricLineID ? previousIsMarked : !previousIsMarked
        guard isMarked else { return base }
        return NowPlayingLyricsMetadataPresentation(
            title: base.title,
            artist: base.artist + lineChangeMarker,
            lyricLineID: base.lyricLineID
        )
    }

    /// 刚提前发出去的那一句:这次算出来的是它前面的句子、而时间离它的换句点只差一点点时,照旧给它。
    static func heldLine(
        base: NowPlayingLyricsMetadataPresentation,
        previous: NowPlayingLyricsMetadataPresentation?,
        lines: [LyricLine],
        playbackTime: TimeInterval,
        lookahead: TimeInterval
    ) -> NowPlayingLyricsMetadataPresentation? {
        guard let previous,
              let publishedID = previous.lyricLineID,
              publishedID != base.lyricLineID,
              playbackTime.isFinite,
              let publishedIndex = lines.firstIndex(where: { $0.id == publishedID }) else { return nil }
        let baseIndex = base.lyricLineID.flatMap { id in lines.firstIndex { $0.id == id } } ?? -1
        guard baseIndex < publishedIndex else { return nil }
        let lead = lookahead.isFinite ? max(0, lookahead) : 0
        let switchPoint = lines[publishedIndex].timestamp - lead
        guard playbackTime >= switchPoint - regressionTolerance else { return nil }
        return previous
    }
}
