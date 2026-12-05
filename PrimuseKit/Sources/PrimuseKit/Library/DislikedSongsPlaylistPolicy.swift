import Foundation

/// 「不喜欢的歌」这张系统歌单在歌单列表里怎么出现。
///
/// 成员一直存在隐藏的记录歌单里(`MusicLibrary.dislikedSongsPlaylistID`),按标记的先后排,随歌单走
/// iCloud。歌单页、Mac 侧栏、电视、车机把它和「我喜欢」放在一起列出来;只有在里面有歌(连同歌被
/// 移出曲库后留下的置灰占位)时才出现,用户也可以在长按菜单或设置里把它从列表里藏起来。
public enum DislikedSongsPlaylistPolicy {
    /// 「在歌单列表显示」。随设置的 iCloud 键值同步、设置备份与扫码直传一起走(`InterfaceLayoutSync`)。
    public static let showsInPlaylistListKey = "primuse.playlist.showsDislikedSongs.v1"
    public static let showsInPlaylistListByDefault = true
    /// 交给设置同步的键。
    public static let preferenceKeys = [showsInPlaylistListKey]

    /// 没设过时按默认(显示)。
    public static func showsInPlaylistList(in defaults: UserDefaults) -> Bool {
        guard defaults.object(forKey: showsInPlaylistListKey) != nil else { return showsInPlaylistListByDefault }
        return defaults.bool(forKey: showsInPlaylistListKey)
    }

    /// `entryCount` 是看得见的歌加上置灰占位的条数。一首都没有时不列,藏起来时也不列。
    public static func isListed(entryCount: Int, showsInPlaylistList: Bool) -> Bool {
        showsInPlaylistList && entryCount > 0
    }
}
