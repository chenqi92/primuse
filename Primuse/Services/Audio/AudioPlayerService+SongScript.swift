import Foundation
import PrimuseKit

/// 手机与 Mac：「水彩小剧场」整首分析要的当前歌、下一首，和它们在本机不用下载就能读的文件。
extension AudioPlayerService {
    /// 正在播的 `songID` 这首（带着播放时间段），并且是能分析的音乐；电台、投放、MV、有声内容不分析。
    func songScriptCurrentSong(songID: String) -> Song? {
        guard let song = currentSong, song.id == songID, !isLiveRadio, !isCastingMode, !isMusicVideoPlaybackActive,
              !currentItemIsSpokenWord,
              SongScriptAnalysisPolicy.isEligible(song, contentKind: SpokenWordStore.shared.kind(for: song)) else {
            return nil
        }
        return song
    }

    /// 队列里接下来真要播的那首（随机时也一样），带着它的播放时间段。
    func songScriptUpcomingSong() -> Song? {
        guard !isLiveRadio, let next = nextSongsInQueue(count: 1).first else { return nil }
        let playing = songApplyingPlaybackRange(next)
        guard SongScriptAnalysisPolicy.isEligible(playing, contentKind: SpokenWordStore.shared.kind(for: playing)) else {
            return nil
        }
        return playing
    }

    /// 本机不用下载就能直接读的文件，照 ReplayGain 分析的那条路：音频缓存与离线下载（只认完整的副本）、
    /// 本机源（iCloud 里还没下到本机的不算），以及系统资料库导入的非 DRM 歌（`ipod-library://`）。
    /// 远端没缓存的、Apple Music 目录歌拿不到，返回 nil，小剧场照旧用实时规则。
    func songScriptSource(for song: Song) async -> SongScriptSource? {
        if song.sourceID == AppleMusicLibraryService.systemSourceID {
            return AppServices.shared.appleMusicLibrary.loadedImportedFilePlaybackURL(for: song)
                .map { SongScriptSource(song: song, url: $0) }
        }
        guard let sourceManager else { return nil }
        if let local = await sourceManager.cachedURLForBackgroundRead(for: song) ?? sourceManager.cachedPlaybackURL(for: song) {
            return SongScriptSource(song: song, url: local)
        }
        if let local = await sourceManager.directLocalFileURL(for: song),
           !(await UbiquitousPlaybackFile.needsDownload(local)) {
            return SongScriptSource(song: song, url: local)
        }
        return nil
    }
}
