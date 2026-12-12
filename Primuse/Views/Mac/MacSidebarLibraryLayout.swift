#if os(macOS)
import Foundation

/// 侧栏「资料库」分组的行 = 设置里可见的分类按原顺序 (歌单也是其中一行),
/// Mac 设置页的排序列表就是这份完整顺序, 两边必然一致。
enum MacSidebarLibraryLayout {
    /// 侧栏「资料库」组里有没有这一行。歌单是自己的分区; 收藏、智能推荐、听歌统计在标题栏
    /// 右侧 —— 它们在 iPhone 上仍是资料库里的分类, 共用的顺序与显隐只是 Mac 这组不列。
    static func isLibraryGroupRow(_ section: LibrarySection) -> Bool {
        switch section {
        case .playlists, .favorites, .recommendations, .statistics: false
        default: true
        }
    }

    /// 侧栏上这一行叫什么; 设置页的排序列表用同一个名字。
    static func localizedTitle(for section: LibrarySection) -> String {
        switch section {
        case .songs: return String(localized: "sidebar_all_songs")
        case .radio: return String(localized: "listening_space_radio")
        case .spokenWord: return String(localized: "listening_space_spoken_word")
        default: return section.localizedTitle
        }
    }
}
#endif
