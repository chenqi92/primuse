#if os(tvOS)
import Foundation
import PrimuseKit

/// 歌单记住听到哪了（各端同一套 `PlaylistResumeRecorder`）：电视这边接在 Songloft 进度的几个时机上，
/// 点播时开始或停止记、放上一首时记下这首（「继续播放」那首从记下的秒数开始），放着时每秒报一次位置。
/// Songloft 歌单的进度存在服务端，不归这里记。
extension TVStore {
    var playlistResume: PlaylistResumeRecorder { .shared }

    /// 放上一首时调用：这首在不在正在记的歌单里，在就记下；是「继续播放」的那首就返回要跳到的秒数。
    func playlistResumeSelect(_ songID: String, requested: Double) -> Double {
        guard playlistResume.isRecording else { return requested }
        let member = playlistResume.playlistID.map { playlistResumeContains($0, songID: songID) } ?? false
        playlistResume.songChanged(to: songID, isMember: member, duration: library.song(id: songID)?.duration ?? 0)
        guard requested <= 0, let start = playlistResume.takeStartPosition(for: songID) else { return requested }
        return start
    }

    /// 放着时每秒、暂停和换条前（`force`）、放完（`complete`）调用。
    func playlistResumeSave(force: Bool, complete: Bool) {
        guard playlistResume.isRecording, hasNowPlaying, !isLiveRadio else { return }
        if complete {
            playlistResume.finished()
            return
        }
        guard engine.status != .loading, currentPlaybackRange == nil else { return }
        playlistResume.progress(songID: nowPlaying.songID, position: currentTime, duration: duration, force: force)
    }

    /// 智能歌单的匹配要读整库，不在换歌时算，当它在里面；星级歌单和存下来的歌单按成员查。
    private func playlistResumeContains(_ playlistID: String, songID: String) -> Bool {
        if library.smartPlaylists.contains(where: { $0.id == playlistID }) { return true }
        if let rated = ratingPlaylists.first(where: { $0.id == playlistID }) {
            return playlistTrackIDs(rated).contains(songID)
        }
        return library.playlistMemberIDs(playlistID).contains(songID)
    }
}
#endif
