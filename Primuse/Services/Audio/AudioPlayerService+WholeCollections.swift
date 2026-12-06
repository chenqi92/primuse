import Foundation
import PrimuseKit

/// 整个集合(歌单、艺人)的播放与排队:按成员 id 交给队列,不经过「前 5,000 首」的歌曲数组。
/// 筛可播、打乱、取第一窗都在后台(`play(queueIDs:)`),集合再大也整个放。
extension AudioPlayerService {
    /// 按成员 id 播放整张歌单。歌单里一个成员都没有时返回 `false`(什么也没做)。
    @discardableResult
    func playPlaylistMembers(_ playlistID: String, in library: MusicLibrary, shuffled: Bool = false) -> Bool {
        // 整个歌单播放跳过「不喜欢」的歌;「不喜欢的歌」这张歌单本身不跳(`WholeCollectionDislikePolicy`)。
        let disliked = playlistID == MusicLibrary.dislikedSongsPlaylistID ? [] : library.dislikedSongIDs
        return playQueueIDs(
            library.playlistMemberIDs(playlistID).skippingDisliked(disliked), shuffled: shuffled,
            recentItem: .init(kind: .playlist, entityID: playlistID)
        )
    }

    func appendPlaylistMembers(_ playlistID: String, in library: MusicLibrary) {
        let ids = library.playlistMemberIDs(playlistID)
        Task { await appendToQueue(queueIDs: ids) }
    }

    func insertNextPlaylistMembers(_ playlistID: String, in library: MusicLibrary) {
        let ids = library.playlistMemberIDs(playlistID)
        Task { _ = await insertNextInQueue(queueIDs: ids) }
    }

    /// 按 id 从头播放(随机时先打开随机开关)。`ids` 为空时返回 `false`。
    @discardableResult
    func playQueueIDs(_ ids: [String], shuffled: Bool, recentItem: RecentPlaybackItem?) -> Bool {
        guard !ids.isEmpty else { return false }
        if shuffled { shuffleEnabled = true }
        Task { await play(queueIDs: ids, order: shuffled ? .shuffled : .asGiven, recentItem: recentItem) }
        return true
    }
}
