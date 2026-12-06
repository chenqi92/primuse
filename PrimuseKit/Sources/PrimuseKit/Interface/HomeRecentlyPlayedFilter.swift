import Foundation

/// 首页「最近播放」只显示单曲。默认关:照旧把歌、专辑、歌单、艺人按最近放过的先后排在一起。
/// 在首页编辑(iPhone、iPad)和 Mac 设置的首页里切换,随设置的 iCloud 键值同步(`InterfaceLayoutSync`)。
public enum HomeRecentlyPlayedFilter {
    public static let songsOnlyKey = "primuse.home.recentlyPlayed.songsOnly"
    public static let songsOnlyByDefault = false
    public static let preferenceKeys = [songsOnlyKey]
}
