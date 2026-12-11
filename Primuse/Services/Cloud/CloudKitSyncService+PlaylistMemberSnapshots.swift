import Foundation
import PrimuseKit

/// 「不喜欢」那张记录歌单的 iCloud 记录额外带的成员元数据快照(`PlaylistCloudSyncEnvelope.memberSnapshots`)。
/// 别的歌单不带,记录里也就没有这个键;旧版本解码时不认识它,照常忽略。
extension CloudKitSyncService {
    /// 发出去的那一份:「不喜欢」此刻的成员里有快照的;别的歌单为 nil。
    func memberSnapshotsForSync(_ playlistID: String, _ songIDs: [String]) -> [String: DislikedSongSnapshot]? {
        guard playlistID == MusicLibrary.dislikedSongsPlaylistID else { return nil }
        return library.dislikedSnapshotsForSync(memberIDs: songIDs)
    }

    /// 收到的那一份并进本机(按发出记录那台设备上的歌曲 id 存)。
    func applyMemberSnapshots(_ snapshots: [String: DislikedSongSnapshot]?, playlistID: String) {
        guard playlistID == MusicLibrary.dislikedSongsPlaylistID else { return }
        library.mergeRemoteDislikedSnapshots(snapshots)
    }
}
