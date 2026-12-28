import Foundation
import PrimuseKit

/// 歌单记住听到哪(`PlaylistResumeRecorder`)在播放器这边的几处钩子:点播开始、队列装上、时钟每一跳、
/// 暂停 / 退后台 / 曲终。都挂在 Songloft 进度的同一组钩子上(`AudioPlayerService+Songloft.swift`)。
/// 这首在不在歌单里只在换歌时查一次,每一跳只做几次比较。
@MainActor
enum PlaylistResumeTracking {
    /// 最后一次报给记录员的那首。
    static var reportedSongID: String? = nil
    /// 那首能不能记:音乐、不是电台、没套播放区间。
    static var reportedSongIsEligible = false
    /// 点播开始了、队列还没装上:这段时间里放着的还是上一个队列的歌,不记。点播没放成(没有能放的歌)时
    /// 一直不记,直到下一次装队列,免得把上一个队列里恰好也在这张歌单里的歌记成这张歌单的位置。
    static var awaitingInstall = false
    /// 这次启动有没有接过上次退出时在记的那张歌单。
    static var restoredActivePlaylist = false
    /// 正在记哪张歌单,存下来:重启后接着放恢复的队列时还能接着记。
    static let activePlaylistKey = "primuse.playlistResume.activePlaylist.v1"
    /// 首页自由排版区块/切片/专辑/艺人等非歌单容器的续播键前缀。
    static let freeformContainerPrefix = "freeform:"
    /// 本次点播关联的自定义续播容器 ID（由自由排版起播前写入，点播开始后即消费）。
    static var pendingCustomContainerID: String? = nil
    /// 和位置放在同一份文件里,不写 standard(见 `PlaybackProgressDefaults`)。
    static let defaults = PlaybackProgressDefaults.migrating([activePlaylistKey])
}

extension AudioPlayerService {
    /// 为即将发起的自由排版区块/集合点播登记续播容器键。
    func beginFreeformResumeContainer(_ containerID: String?) {
        PlaylistResumeTracking.pendingCustomContainerID = containerID
    }

    /// 一次新的点播开始了(`prepareSongloftStart` 最前面)。先把正在记的那张写到此刻,再换成这次点的歌单或自由排版容器。
    func playlistResumeRequestStarted(_ item: RecentPlaybackItem?) {
        flushPlaylistResumeProgress()
        PlaylistResumeTracking.restoredActivePlaylist = true
        let pendingCustom = PlaylistResumeTracking.pendingCustomContainerID
        PlaylistResumeTracking.pendingCustomContainerID = nil
        let targetID: String? = if let pendingCustom, !pendingCustom.isEmpty {
            pendingCustom
        } else if item?.kind == .playlist {
            item?.entityID
        } else {
            nil
        }
        PlaylistResumeRecorder.shared.begin(playlistID: targetID)
        // 新队列装上之前放着的还是上一首:当它已经报过,换到新队列的歌时才算换歌。
        PlaylistResumeTracking.reportedSongID = currentSong?.id
        PlaylistResumeTracking.reportedSongIsEligible = false
        PlaylistResumeTracking.awaitingInstall = true
    }

    /// 这次点播接上了 Songloft 歌单的服务端进度:那边自己记,本地这份不再记。
    func playlistResumeYieldsToSongloft() {
        PlaylistResumeRecorder.shared.begin(playlistID: nil)
    }

    /// 队列装上了(`songloftQueueInstalled` 最前面)。整库播放走目录那条路不经过 `prepareSongloftStart`,
    /// 在这里补上「换了点播」;装上的不是这张歌单的点播就不再记。
    func playlistResumeQueueInstalled(_ song: Song, recentItem: RecentPlaybackItem?) {
        let recorder = PlaylistResumeRecorder.shared
        let wasAwaitingInstall = PlaylistResumeTracking.awaitingInstall
        if !wasAwaitingInstall {
            flushPlaylistResumeProgress()
            PlaylistResumeTracking.reportedSongID = currentSong?.id
            PlaylistResumeTracking.reportedSongIsEligible = false
        }
        PlaylistResumeTracking.awaitingInstall = false
        PlaylistResumeTracking.restoredActivePlaylist = true
        if let pendingCustom = PlaylistResumeTracking.pendingCustomContainerID, !pendingCustom.isEmpty {
            PlaylistResumeTracking.pendingCustomContainerID = nil
            recorder.begin(playlistID: pendingCustom)
        } else {
            let isActiveFreeform = wasAwaitingInstall
                && (recorder.playlistID?.hasPrefix(PlaylistResumeTracking.freeformContainerPrefix) == true)
            let requested = recentItem?.kind == .playlist ? recentItem?.entityID : nil
            if !isActiveFreeform && recorder.playlistID != requested {
                recorder.begin(playlistID: nil)
            }
        }
        // 点的正是放着的这首(接着放、不重新起播):下一跳当作换到它,记下位置、接上「继续播放」的秒数。
        if song.id == currentSong?.id { PlaylistResumeTracking.reportedSongID = nil }
        let defaults = PlaylistResumeTracking.defaults
        if let active = recorder.playlistID {
            defaults.set(active, forKey: PlaylistResumeTracking.activePlaylistKey)
        } else {
            defaults.removeObject(forKey: PlaylistResumeTracking.activePlaylistKey)
        }
    }

    /// 时钟每一跳(`songloftTick` 最前面)。
    func playlistResumeTick(now: Date = Date()) {
        restorePlaylistResumeIfNeeded()
        let recorder = PlaylistResumeRecorder.shared
        guard recorder.isRecording, !PlaylistResumeTracking.awaitingInstall,
              let song = currentSong, isPlaying, !isLoading else { return }
        if song.id != PlaylistResumeTracking.reportedSongID {
            PlaylistResumeTracking.reportedSongID = song.id
            let eligible = playlistResumeCanRecord(song)
            PlaylistResumeTracking.reportedSongIsEligible = eligible
            guard eligible else {
                recorder.songChanged(to: nil, isMember: false)
                return
            }
            recorder.songChanged(to: song.id, isMember: playlistResumeIsMember(song.id), duration: duration, now: now)
            // 从一首的半中间接上(重启后接着放、点的正是放着的这首):位置马上记准,不等下一个间隔。
            if currentTime >= PlaylistResumePolicy.minimumPosition {
                recorder.progress(songID: song.id, position: currentTime, duration: duration, force: true, now: now)
            }
        }
        guard PlaylistResumeTracking.reportedSongIsEligible else { return }
        // 「继续播放」的那一首真正放起来了才跳,同 Songloft 的起播位置。
        if let target = recorder.takeStartPosition(for: song.id),
           currentTime < 2, target > currentTime + 0.25, duration <= 0 || target < duration {
            seek(to: target)
            return
        }
        recorder.progress(
            songID: song.id, position: currentTime, duration: duration, force: false,
            every: AppBackgroundFlag.flag.isSet ? PlaylistResumePolicy.backgroundSaveInterval : PlaylistResumePolicy.saveInterval,
            now: now
        )
    }

    /// 暂停、退后台、曲终(`saveSongloft` 最前面)。
    func playlistResumeSave(force: Bool, ended: Bool) {
        guard PlaylistResumeRecorder.shared.isRecording, !PlaylistResumeTracking.awaitingInstall else { return }
        if ended {
            // 整张放完(最后一首正常结束、没有续接、没开循环):下次打开不再提议接着听。
            guard currentIndex == queueEntries.count - 1, queueContinuation == nil, repeatMode == .off else { return }
            PlaylistResumeRecorder.shared.finished()
            PlaylistResumeTracking.reportedSongID = nil
            PlaylistResumeTracking.reportedSongIsEligible = false
        } else if force {
            flushPlaylistResumeProgress()
        }
    }

    /// 正在记的那首此刻放到哪,立刻写下。
    private func flushPlaylistResumeProgress() {
        guard PlaylistResumeRecorder.shared.isRecording, !PlaylistResumeTracking.awaitingInstall,
              PlaylistResumeTracking.reportedSongIsEligible, !isLoading,
              let song = currentSong, song.id == PlaylistResumeTracking.reportedSongID else { return }
        PlaylistResumeRecorder.shared.progress(songID: song.id, position: currentTime, duration: duration, force: true)
    }

    /// 这次启动第一次走时钟、之前没有新的点播:接着记上次退出时在记的那张歌单(放的是恢复出来的队列)。
    private func restorePlaylistResumeIfNeeded() {
        guard !PlaylistResumeTracking.restoredActivePlaylist else { return }
        PlaylistResumeTracking.restoredActivePlaylist = true
        guard !PlaylistResumeRecorder.shared.isRecording,
              let id = PlaylistResumeTracking.defaults.string(forKey: PlaylistResumeTracking.activePlaylistKey),
              !id.isEmpty else { return }
        PlaylistResumeRecorder.shared.begin(playlistID: id)
        PlaylistResumeTracking.reportedSongID = nil
        PlaylistResumeTracking.reportedSongIsEligible = false
    }

    private func playlistResumeCanRecord(_ song: Song) -> Bool {
        !isLiveRadio && song.appliedPlaybackRange == nil && listeningSpace(of: song) == .music
    }

    /// 「下一首播放」插进来的别处的歌不记。智能歌单没有便宜的成员表,从它点播的这一段都算。
    private func playlistResumeIsMember(_ songID: String) -> Bool {
        guard let playlistID = PlaylistResumeRecorder.shared.playlistID, let library else { return false }
        if playlistID.hasPrefix(PlaylistResumeTracking.freeformContainerPrefix) { return true }
        if library.allSmartPlaylists.contains(where: { $0.id == playlistID && !$0.isDeleted }) { return true }
        return library.contains(songID: songID, inPlaylist: playlistID)
    }
}
