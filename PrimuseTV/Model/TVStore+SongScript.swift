import Foundation
import PrimuseKit

/// 电视：「水彩小剧场」整首分析要的当前歌、下一首和本机能直接读的文件。电视不留播放过的音频，
/// 经资源加载器从 SMB、NFS 等直接播的歌没有本地文件，不分析（会要下载），小剧场照旧用实时规则。
extension TVStore {
    func songScriptCurrentSong(songID: String) -> Song? {
        guard currentSongID == songID, !isLiveRadio, !currentItemIsSpokenWord, !isMedleyActive,
              !isMusicVideoPlaybackActive, let song = playableSong(id: songID),
              SongScriptAnalysisPolicy.isEligible(song, contentKind: SpokenWordStore.shared.kind(for: song)) else {
            return nil
        }
        return song
    }

    func songScriptUpcomingSong() -> Song? {
        guard !isLiveRadio, !isMedleyActive, let next = upcomingPrefetchSongs(limit: 1).first,
              SongScriptAnalysisPolicy.isEligible(next, contentKind: SpokenWordStore.shared.kind(for: next)) else {
            return nil
        }
        return next
    }

    /// 本机互传的歌任何时候都能读；当前这首另外可以用正在播的那个本地文件（解码出的临时文件或本地文件地址，
    /// ReplayGain 分析也读它），正在用内嵌卡拉OK音轨时不用。
    func songScriptSource(for song: Song) -> SongScriptSource? {
        if let source = sourcesStore.source(id: song.sourceID), TVLocalTransferSource.isOwned(source),
           let url = try? TVLocalTransferSource.url(for: song.filePath) {
            return SongScriptSource(song: song, url: url)
        }
        guard song.id == currentSongID, embeddedKaraokeFile?.songID != song.id,
              let url = engine.replayGainFileURL else { return nil }
        return SongScriptSource(song: song, url: url)
    }
}
