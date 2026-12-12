import Foundation
import PrimuseKit

extension AudioPlayerService {
    /// 这一首发给系统「正在播放」的曲目标识(外部内容标识,iOS 上另有 PersistentID)。歌词放在车机主标题时为 nil,
    /// 两个都不写:CarPlay 按标识限流同一首的标题变化,全屏播放页会停住。原因与代价见
    /// `CarTitleLyricsPresentationPolicy`。也是增量发布那份快照的一部分,模式一变就整份重建。
    var nowPlayingItemIdentity: CarTitleLyricsPresentationPolicy.ItemIdentity? {
        guard let song = currentSong else { return nil }
        #if os(iOS) && DEBUG
        let carTitleLyrics = publishesCarTitleLyrics && !CarTitleDebugLab.keepsItemIdentity
        #elseif os(iOS)
        let carTitleLyrics = publishesCarTitleLyrics
        #else
        let carTitleLyrics = false
        #endif
        return CarTitleLyricsPresentationPolicy.itemIdentity(
            songID: song.id,
            sourceID: song.sourceID,
            carTitleLyrics: carTitleLyrics
        )
    }
}
