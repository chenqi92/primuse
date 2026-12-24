import Foundation
import PrimuseKit

/// 一次服务端歌单同步所见到的快照。
///
/// `failedPlaylistIDs` 是已经出现在服务端歌单列表中、但本次无法完整取得曲目
/// 明细的歌单。调用方必须保留这些 ID 对应的现有本地镜像；只有既不在
/// `playlists`、`unchangedPlaylistIDs`、也不在 `failedPlaylistIDs` 中且索引完整时，才可以视为已从服务端删除。
///
/// `unchangedPlaylistIDs` 是清单里还在、清单那一行和上次读全时一模一样，因而这次没有读明细的歌单:
/// 镜像原样留着,不算失败,也不算删除。
struct ServerPlaylistSnapshot: Sendable {
    let playlists: [ServerPlaylist]
    let failedPlaylistIDs: Set<String>
    let unchangedPlaylistIDs: Set<String>
    /// 歌单 id → 它这次在服务端清单里的指纹(`ServerPlaylistReadLedger` 用)。清单一行看不出变没变的不在里面。
    let indexFingerprints: [String: String]
    let isIndexComplete: Bool

    init(
        playlists: [ServerPlaylist], failedPlaylistIDs: Set<String> = [], unchangedPlaylistIDs: Set<String> = [],
        indexFingerprints: [String: String] = [:], isIndexComplete: Bool = true
    ) {
        self.playlists = playlists
        self.failedPlaylistIDs = failedPlaylistIDs
        self.unchangedPlaylistIDs = unchangedPlaylistIDs
        self.indexFingerprints = indexFingerprints
        self.isIndexComplete = isIndexComplete
    }

    /// 群晖 Audio Station 保留未入库条目，自报数量按读取到的成员计，
    /// 不会让镜像被当成「被截断」而一直不更新。
    init(_ audioStation: SynologyAudioStationPlaylistMirrorSnapshot) {
        self.init(
            playlists: audioStation.playlists.map(ServerPlaylist.init),
            failedPlaylistIDs: audioStation.failedPlaylistIDs,
            isIndexComplete: audioStation.isIndexComplete
        )
    }

    /// 道理鱼:iPhone、Mac 的连接器与电视端共用。
    init(_ daoLiYu: DaoLiYuPlaylistSnapshot) {
        self.init(
            playlists: daoLiYu.playlists.map(ServerPlaylist.init),
            failedPlaylistIDs: daoLiYu.failedPlaylistIDs,
            isIndexComplete: daoLiYu.isIndexComplete
        )
    }
}

extension ServerPlaylist {
    init(_ audioStation: SynologyAudioStationPlaylistMirror) {
        self.init(
            id: audioStation.id, name: audioStation.name,
            trackIDs: audioStation.trackIDs, tracks: audioStation.tracks, reportedTrackCount: audioStation.trackIDs.count,
            isReadOnly: audioStation.isSmart, isSmartPlaylist: audioStation.isSmart
        )
    }

    init(_ daoLiYu: DaoLiYuPlaylist) {
        self.init(
            id: daoLiYu.id, name: daoLiYu.name,
            trackIDs: daoLiYu.trackIDs, tracks: daoLiYu.tracks, reportedTrackCount: daoLiYu.trackIDs.count
        )
    }
}

/// 服务端曲库源暴露用户歌单的能力 (Subsonic getPlaylists/getPlaylist,
/// Jellyfin/Emby/Plex 的 playlist item API)。
protocol ServerPlaylistConnector: MusicSourceConnector {
    func fetchServerPlaylists() async throws -> ServerPlaylistSnapshot
    /// 逐个读歌单明细的源在每读全一个时交出它, 让界面先显示; 最终快照照旧返回,
    /// 只有它能决定删掉哪些镜像。一次拿到全部的源用默认实现, 不回调。
    func fetchServerPlaylists(
        progress: @escaping ServerPlaylistProgress
    ) async throws -> ServerPlaylistSnapshot
}

typealias ServerPlaylistProgress = @Sendable (ServerPlaylist) async -> Void

extension ServerPlaylistConnector {
    func fetchServerPlaylists(
        progress: @escaping ServerPlaylistProgress
    ) async throws -> ServerPlaylistSnapshot {
        try await fetchServerPlaylists()
    }
}

/// 歌单 id 和它此刻在服务端清单里的指纹;答 true 就是「和上次读全时一样,不用再读明细」。
typealias ServerPlaylistUnchangedCheck = @Sendable (_ playlistID: String, _ indexFingerprint: String) -> Bool

/// 先用一个请求拿到全部歌单的清单、再逐个翻明细的源:没变过的歌单可以不翻。
protocol UnchangedServerPlaylistSkippingConnector: ServerPlaylistConnector {
    func fetchServerPlaylists(
        isUnchanged: @escaping ServerPlaylistUnchangedCheck,
        progress: @escaping ServerPlaylistProgress
    ) async throws -> ServerPlaylistSnapshot
}
