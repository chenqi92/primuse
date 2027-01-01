#if os(iOS)
import Foundation
import PrimuseKit

extension CarPlaySceneDelegate {
    /// 点歌单直接播(不进歌单页):照手机歌单页上选的排序(「我喜欢」默认最近加的在前),与车机歌单页列的先后一样;
    /// 行在主线程外读。目录此刻答不了时提示放不了。
    func playPlaylist(_ playlistID: String, title: String) {
        let library = AppServices.shared.musicLibrary
        performGuardedPlaybackLookup(
            lookup: {
                await library.playlistSongsOffTheMain(playlistID, order: library.playlistDisplayOrder(playlistID))
            },
            onResult: { delegate, songs in
                guard let songs else { return delegate.presentPlayFailureAlert(songTitle: title) }
                delegate.playCollection(songs, title: title, donating: .playlist(id: playlistID))
            }
        )
    }

    /// 车机歌单页的列表只读前 `LibraryScale.maxMaterializedRows` 首;「播放全部」读满一批时说明歌单可能更大,
    /// 改按歌单的成员 id 播放(不把整张歌单取成歌曲数组):随机不看先后,整张都放;按顺序时照歌单页的先后,
    /// 只看成员先后排得出的(歌单顺序、添加日期)整张按 id 排好放;智能歌单按命中的全部 id 放。按歌曲的值排的、
    /// 不是歌单、或没读满时返回 `false`,走原来的路(放列表里排好的这一批)。
    func playsLargePlaylistByIDs(
        _ songs: [Song], title: String, shuffled: Bool, donation: SiriMediaDonationContainer?
    ) -> Bool {
        guard songs.count >= LibraryScale.maxMaterializedRows, case .playlist(let id)? = donation else { return false }
        let library = AppServices.shared.musicLibrary
        if !library.playlists.contains(where: { $0.id == id }) {
            return playsLargeSmartPlaylistByIDs(id, title: title, shuffled: shuffled)
        }
        let members = library.playlistMemberIDs(id)
        let ordered: [String]? = shuffled
            ? members : library.playlistDisplayOrder(id).memberIDs(members, pinned: library.pinnedSongIDs(forPlaylist: id))
        guard let ids = ordered, !ids.isEmpty else { return false }
        SiriMediaInteractionDonor.donate(.playlist(id: id), shuffled: shuffled)
        AppServices.shared.playerService.shuffleEnabled = shuffled
        presentPlayback(failureTitle: title) { player in
            await player.play(queueIDs: ids, order: shuffled ? .shuffled : .asGiven, from: .playlist(id), caller: "CarPlay")
        }
        return true
    }

    /// 开始播放,再等一小会儿看有没有真的放起来:放起来了按设置推「正在播放」,没放起来(远端 401、断网)弹提示。
    func presentPlayback(failureTitle: String, start: @escaping @MainActor (AudioPlayerService) async -> Void) {
        presentPlaybackResult(failureTitle: failureTitle) { player in
            await start(player)
            return true
        }
    }

    func presentPlaybackResult(
        failureTitle: String,
        player: AudioPlayerService = AppServices.shared.playerService,
        pollTimeout: TimeInterval = 5,
        isConnectedCheck: (@MainActor (CarPlaySceneDelegate, Int) -> Bool)? = nil,
        opensNowPlaying: Bool? = nil,
        onPushNowPlaying: (@MainActor (CarPlaySceneDelegate) -> Void)? = nil,
        onFailureAlert: (@MainActor (CarPlaySceneDelegate, String) -> Void)? = nil,
        start: @escaping @MainActor (AudioPlayerService) async -> Bool
    ) {
        CarPlayFolderLibrary.shared.cancelPendingFolderPlayback()
        let generation = connectionGeneration
        let requestID = UUID()
        nowPlayingPresentationTask?.cancel()
        nowPlayingPresentationRequestID = requestID
        nowPlayingPresentationTask = Task { @MainActor [weak self] in
            let started = await start(player)
            if started {
                // play() returns once setup is kicked off, but actual playback
                // (esp. for cloud sources) may take a few seconds. Poll briefly
                // for the loading-or-playing state, then either push Now Playing
                // or surface an alert. Without this, a 401 / network failure
                // leaves the user staring at a blank Now Playing screen.
                let deadline = Date().addingTimeInterval(pollTimeout)
                while Date() < deadline {
                    guard !Task.isCancelled else { return }
                    if player.isPlaying || player.isLoading { break }
                    let step = min(0.15, max(0.01, deadline.timeIntervalSinceNow))
                    try? await Task.sleep(for: .seconds(step))
                }
            }
            guard let self,
                  !Task.isCancelled,
                  (isConnectedCheck?(self, generation) ?? self.isConnected(generation: generation)),
                  self.nowPlayingPresentationRequestID == requestID else { return }
            if started, (player.isPlaying || player.isLoading) {
                let shouldOpen = opensNowPlaying ?? self.layout.opensNowPlayingAfterSelection
                if shouldOpen {
                    if let onPushNowPlaying { onPushNowPlaying(self) }
                    else { self.pushNowPlayingIfNeeded() }
                }
            } else {
                if let onFailureAlert { onFailureAlert(self, failureTitle) }
                else { self.presentPlayFailureAlert(songTitle: failureTitle) }
            }
            if self.nowPlayingPresentationRequestID == requestID {
                self.nowPlayingPresentationTask = nil
                self.nowPlayingPresentationRequestID = nil
            }
        }
    }
}
#endif
