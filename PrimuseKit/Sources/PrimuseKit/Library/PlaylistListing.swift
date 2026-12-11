import Foundation

/// 歌单列表(`MusicLibrary.playlists`)除了歌单本身以外的筛选条件。
public struct PlaylistListingFilter: Equatable, Sendable {
    /// 停用源藏起的歌单 id。
    public var hiddenBySource: Set<String>
    /// Apple Music 资料库没开同步或没装这个源时,镜像过来的 Apple Music 歌单不列。
    public var hidesAppleMusicMirrors: Bool
    /// 只是记录、不进歌单列表的系统歌单 id(「不喜欢」「随机时连播」)。
    public var excludedIDs: Set<String>

    public init(hiddenBySource: Set<String>, hidesAppleMusicMirrors: Bool, excludedIDs: Set<String>) {
        self.hiddenBySource = hiddenBySource
        self.hidesAppleMusicMirrors = hidesAppleMusicMirrors
        self.excludedIDs = excludedIDs
    }
}

public enum PlaylistListing {
    /// 列进歌单列表的那些,保持原来的先后:去掉删掉的、记录用的、用户藏起的镜像、停用源藏起的,
    /// 以及按 `hidesAppleMusicMirrors` 不列的 Apple Music 镜像。
    public static func listed(
        _ playlists: [Playlist],
        suppressedKeys: Set<MirrorPlaylistSuppressionKey>,
        filter: PlaylistListingFilter
    ) -> [Playlist] {
        playlists.filter { playlist in
            guard !playlist.isDeleted else { return false }
            guard !filter.excludedIDs.contains(playlist.id) else { return false }
            if !suppressedKeys.isEmpty,
               MirrorPlaylistSuppressionPolicy.isSuppressed(playlistID: playlist.id, suppressions: suppressedKeys) {
                return false
            }
            guard !filter.hiddenBySource.contains(playlist.id) else { return false }
            return !filter.hidesAppleMusicMirrors || !AppleMusicLibraryIdentity.isMirrorPlaylist(playlist.id)
        }
    }
}

/// 记住上一次筛出的歌单列表:歌单、藏起的镜像与筛选条件都没变时直接给上一次的结果,变了才重筛。
/// 资料库首页一次重画要问十几遍歌单列表(各分类入口、收藏货架、计数),以前每问一遍都逐张解析镜像歌单的 id。
///
/// 比较用值相等:没改过的数组与字典共用同一块存储,相等判断当场返回;内容相同而存储换了的,比一遍之后记下新的
/// 那份,下一次又是当场返回。结果与 `PlaylistListing.listed` 逐项相同,先后不变。
public struct PlaylistListingMemo: Sendable {
    /// 真的重筛了几次(测试与诊断用)。
    public private(set) var computeCount = 0
    private var playlists: [Playlist] = []
    private var suppressions: [String: MirrorPlaylistSuppression] = [:]
    private var suppressedKeys: Set<MirrorPlaylistSuppressionKey> = []
    private var filter: PlaylistListingFilter?
    private var result: [Playlist] = []

    public init() {}

    public mutating func listed(
        _ playlists: [Playlist],
        suppressions: [String: MirrorPlaylistSuppression],
        filter: PlaylistListingFilter
    ) -> [Playlist] {
        let sameSuppressions = self.filter != nil && self.suppressions == suppressions
        if !sameSuppressions {
            suppressedKeys = Set(suppressions.values.map(\.key))
        }
        self.suppressions = suppressions
        if sameSuppressions, self.filter == filter, self.playlists == playlists {
            self.playlists = playlists
            return result
        }
        self.playlists = playlists
        self.filter = filter
        result = PlaylistListing.listed(playlists, suppressedKeys: suppressedKeys, filter: filter)
        computeCount += 1
        return result
    }
}
