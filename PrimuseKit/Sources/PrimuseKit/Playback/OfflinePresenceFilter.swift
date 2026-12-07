import Foundation

/// 全局离线模式下,一处界面上逐首列出的歌只留能离线播放的那些,同资料库「歌曲」「专辑」「歌单」页
/// (本机源的歌、远程源里已下载或已完整缓存的歌)。只用于有上限的一小组(首页的一排、一张卡片墙),
/// 判断交给调用方在主线程外按这组歌问一次(`playableIDs`)。
public enum OfflinePresenceFilter {
    /// 这一组歌要问的是什么:离线模式开着时这组 id 与离线状态的版本;关着时不用问。
    public struct Query: Hashable, Sendable {
        public let isOfflineModeActive: Bool
        public let songIDs: [String] // crash-pattern: allow song-id-collection-property one bounded Home section
        public let offlineRevision: Int

        public init(isOfflineModeActive: Bool, songIDs: [String], offlineRevision: Int) {
            self.isOfflineModeActive = isOfflineModeActive
            self.songIDs = isOfflineModeActive ? songIDs : []
            self.offlineRevision = isOfflineModeActive ? offlineRevision : 0
        }
    }

    /// - Parameters:
    ///   - playableIDs: 这组歌里核对过能离线播放的 id;还没核对完是 nil。
    ///     离线模式下没核对过的先不显示(核对完再出现),不先把放不了的露出来再收回。
    ///   - songID: 条目对应的那首歌;不是一首歌的条目(专辑、歌单)给 nil,照常显示。
    public static func visible<Item>(
        _ items: [Item],
        isOfflineModeActive: Bool,
        playableIDs: Set<String>?,
        songID: (Item) -> String?
    ) -> [Item] {
        guard isOfflineModeActive else { return items }
        return items.filter { item in
            guard let id = songID(item) else { return true }
            return playableIDs?.contains(id) == true
        }
    }

    /// 交给只认 id 集合的视图:一首都没滤掉时是 nil(照常全显示),否则是留下的那些 id。
    public static func shownIDs(_ shown: [String], totalCount: Int) -> Set<String>? {
        shown.count == totalCount ? nil : Set(shown)
    }
}
