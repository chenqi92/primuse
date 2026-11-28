import Foundation

extension LibraryCatalog {
    /// 推荐引擎的特征表(`DiscoveryFeatureTable`)的各列,在目录的一个版本里(`readingOneVersion`)按库内顺序把
    /// 可见音乐(`.visibleMusic`,就是内存里 `musicSongs` 的那一组、那个先后)一首首喂进去。与装着歌曲模型时按
    /// `musicSongs` 建的是同一张表:同一个 `append`、同样的歌、同样的先后。内存里只有当前这一首和建出来的各列
    /// (每首几十字节,不留 `Song`)。返回各列与读到的那个版本的修订号;`isCancelled` 返回 true 时 nil。
    public func discoveryFeatureColumns(
        isCancelled: () -> Bool = { false }
    ) throws -> (columns: DiscoveryFeatureColumns, revision: Int64)? {
        let (columns, revision) = try readingOneVersion { read -> DiscoveryFeatureColumns? in
            var columns = DiscoveryFeatureColumns()
            var cancelled = false
            try read.forEachSong(.visibleMusic) { _, song in
                if columns.count.isMultiple(of: 512), isCancelled() {
                    cancelled = true
                    return false
                }
                columns.append(song)
                return true
            }
            guard !cancelled else { return nil }
            columns.finish()
            return columns
        }
        return columns.map { ($0, revision) }
    }
}
