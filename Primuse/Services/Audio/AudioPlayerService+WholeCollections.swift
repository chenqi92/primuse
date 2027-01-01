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

    /// 快捷指令点名的歌单、艺人:不随机时照给的先后放并关掉随机;随机时先打开随机开关,从抽到的第一首放起。
    /// 立刻返回(开始放远端的歌可能要几十秒,系统等不了那么久)。
    @discardableResult
    func startIntentQueue(ids: [String], shuffled: Bool, from collection: SpeedPitchCollection? = nil) -> Task<Void, Never> {
        shuffleEnabled = shuffled
        return Task { await play(queueIDs: ids, order: shuffled ? .shuffled : .asGiven, from: collection, caller: "AppIntent") }
    }
}
