import Foundation

/// 分页服务器走查(Navidrome、Subsonic、Jellyfin、Emby、Plex)把暂存好的页作为预览交给曲库的节奏。
///
/// 一次交付的代价跟整库走,与这一批几首无关:一次写事务要改歌曲表的十几个索引、搜索索引和专辑艺人分组,
/// 之后还有待匹配歌单、整库派生内容各算一遍。几十万首的库上每页都交一次(一秒两三次),手机就一直在写盘、发烫,
/// 系统也会因为占用高把后台续跑的任务收回。所以大曲库上攒着,按补读同一条间隔规则(`LibraryPublishTimingPolicy`)
/// 和一批的上限再一次交付;小曲库照旧每页立即交付。走查结束、出错、暂停时调用方把攒着的立即交出去。
public enum PagedCatalogPreviewPublishPolicy {
    /// 曲库到这个规模才攒着交付。
    public static let coalescingLibrarySongCount = LibraryPublishTimingPolicy.largeLibrarySongCount
    /// 攒着的行到这么多就交付:与收尾提交每批的行数相同,主线程上一次合并的时长有上限。
    public static let maximumPendingRows = LibraryScale.importBatchSize

    /// 决定预览交付节奏的有效曲库规模:首次导入 20 万首曲库时曲库当前行数为 0,
    /// 若只看起始行数会退化成每页都交付一次。结合当前曲库行数、服务端已知总数与已暂存歌数,
    /// 第一批仍立即交付(`hasPublished == false`),后续小页按大曲库合并成批交付。
    public static func effectiveLibrarySongCount(
        currentLibrarySongs: Int,
        expectedCatalogSongs: Int = 0,
        stagedSongs: Int = 0
    ) -> Int {
        max(0, max(currentLibrarySongs, max(expectedCatalogSongs, stagedSongs)))
    }

    /// 攒着的这些现在该不该交付。
    /// - Parameters:
    ///   - pendingRows: 攒着没交付的行数。
    ///   - hasPublished: 这一轮走查已经交付过。第一批总是立即交付,刚开始的源不至于久久空着。
    ///   - sinceLastPublish: 距上一次交付(还没交付过时为走查开始)多少秒。
    ///   - librarySongCount: 曲库现在一共多少首。
    public static func isPublishDue(
        pendingRows: Int,
        hasPublished: Bool,
        sinceLastPublish: TimeInterval,
        librarySongCount: Int
    ) -> Bool {
        guard pendingRows > 0 else { return false }
        guard hasPublished, librarySongCount >= coalescingLibrarySongCount else { return true }
        if pendingRows >= maximumPendingRows { return true }
        return sinceLastPublish >= LibraryPublishTimingPolicy.minimumBackfillPublishSpacing(
            librarySongCount: librarySongCount
        )
    }
}
