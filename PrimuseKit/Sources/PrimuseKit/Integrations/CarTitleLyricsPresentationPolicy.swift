import Foundation

/// 车机把歌词放在主标题时(设置 › CarPlay › 歌词位置 ›「主标题」)发给系统「正在播放」的标题、副标题和曲目标识(#424)。
///
/// CarPlay 按曲目标识认「同一首」:同一首的元数据改得太勤,它就整份拒收(App 进程里记一行
/// `Application exceeded audio metadata throttle limit.`),车机全屏播放页停在这一首开播时的那一份,
/// 隔一分钟以上才放行一次,封面也一起停住;车机首页的小卡片不受影响。标识先认外部内容标识,没有再认
/// PersistentID,只去掉其中一个照样卡住。所以歌词在车机主标题时两个都不写(`itemIdentity` 为 nil),
/// 每一句对系统都是新的一条,全屏页逐句跟上;别的时候照旧写,锁屏、控制中心、蓝牙车机、手表靠它对上曲目。
/// 代价:这段时间里按标识回找曲目的系统功能(例如 Siri 的「再放一次」)找不到原曲。
///
/// 主标题还按「下一句时间 − 提前量」提前发布;下一拍按引擎采样的时间重算时可能还差一点没到,标题会先退回
/// 上一句再跳回来。刚提前发出去的那一句,在提前量之外再差 `regressionTolerance` 以内都不退回;真往回拖了
/// 进度(差得更多)照常退。
public enum CarTitleLyricsPresentationPolicy {
    /// 主标题模式下这一次发布要参考的东西。
    public struct Context: Equatable, Sendable {
        /// 上一次发给系统的标题与副标题。
        public var previous: NowPlayingLyricsMetadataPresentation?

        public init(previous: NowPlayingLyricsMetadataPresentation?) {
            self.previous = previous
        }
    }

    /// 发给系统「正在播放」的曲目标识。
    public struct ItemIdentity: Equatable, Sendable {
        /// 外部内容标识(`MPNowPlayingInfoPropertyExternalContentIdentifier`),就是歌曲 id。
        public let externalContentIdentifier: String
        /// `MPMediaItemPropertyPersistentID`:来源与歌曲 id 的稳定摘要,重启后不变,不为 0。
        public let persistentID: UInt64
    }

    /// 提前发布的那一句,采样时间比它的换句点早这么多以内不退回上一句。
    public static let regressionTolerance: TimeInterval = 0.25

    /// 这一首的曲目标识;歌词放在车机主标题(`carTitleLyrics`)时为 nil,两个标识都不写。
    public static func itemIdentity(songID: String, sourceID: String, carTitleLyrics: Bool) -> ItemIdentity? {
        guard !carTitleLyrics else { return nil }
        return ItemIdentity(
            externalContentIdentifier: songID,
            persistentID: max(1, StableFNV1a64.hash("\(sourceID)\u{0}\(songID)"))
        )
    }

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
        return heldLine(
            base: base,
            previous: carTitle.previous,
            lines: synchronizedLyrics,
            playbackTime: playbackTime,
            lookahead: lookahead
        ) ?? base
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
