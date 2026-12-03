import Foundation
import PrimuseKit

/// 按一串歌曲 id 取歌:批量刮削、整张歌单离线下载这类「一轮要走很久、要按位置续」的动作,手里只拿 id
/// (id 不受物化上限约束),歌一批一批按 id 读出来,每批至多 `LibraryScale.maxMaterializedRows` 首、用完即放,
/// 从不把整张歌单装进一个数组。读不出来(目录此刻答不了、读的途中出错)返回 nil / `false`,不是「到此为止」。
extension MusicLibrary {
    /// 这一段 id 里可见的歌,按给的顺序;已经删掉、被隐藏的跳过。nil:读不出来。
    /// 调用方保证这一段不超过物化上限。
    func songBatch(ofIDs ids: ArraySlice<String>) -> [Song]? {
        guard !ids.isEmpty else { return [] }
        guard let lookup = authoritativeCatalogLookup ?? rangeLookupOutsideTheModel else { return nil }
        return visibleSongsOutsideTheModel(ids: Array(ids), lookup: lookup)
    }

    /// 从 `start` 起的 id 逐批读成歌曲交给 `body`(返回 `false` 提前停)。读完或调用方叫停为 `true`;读失败为 `false`。
    @discardableResult
    func forEachVisibleSongBatch(
        ofIDs ids: [String],
        from start: Int = 0,
        batchSize: Int = LibraryScale.maxMaterializedRows,
        _ body: ([Song]) -> Bool
    ) -> Bool {
        let size = Self.wholeCollectionBatchSize(batchSize)
        var offset = max(0, start)
        while offset < ids.count {
            let end = min(ids.count, offset + size)
            guard let songs = songBatch(ofIDs: ids[offset..<end]) else { return false }
            if !songs.isEmpty, !body(songs) { return true }
            offset = end
        }
        return true
    }
}

/// 一串 id 的游标:`next()` 读下一批(至多 `batchSize` 首);上一批用完即放,两批之间调用方可以 `await`。
/// `failed`:读的途中出了错,此前交出的批次有效但没读完,不要把它当成「就这些」。
@MainActor
struct VisibleSongIDPager {
    /// 一批读几首,也是「整张歌单要不要按批刮削」的界线(一批装得下就走数组入口)。测试里改小,好跨批。
    nonisolated(unsafe) static var batchSize = LibraryScale.maxMaterializedRows
    /// 测试用:给出下一批的起点,返回 true 就让这一批读失败。
    nonisolated(unsafe) static var failsReadAt: ((Int) -> Bool)?

    private let library: MusicLibrary
    private let ids: [String]
    private let size: Int
    /// 下一批从 id 列表的哪一位读起(含没读到歌的 id:已经删掉的也占位置)。
    private(set) var offset: Int
    private(set) var failed = false

    init(library: MusicLibrary, ids: [String], from start: Int = 0) {
        self.library = library
        self.ids = ids
        size = MusicLibrary.wholeCollectionBatchSize(Self.batchSize)
        offset = min(max(0, start), ids.count)
    }

    /// 下一批歌曲;读完或读失败(见 `failed`)返回 nil;整批都已删掉时跳到下一批。
    mutating func next() -> [Song]? {
        while offset < ids.count, !failed {
            let end = min(ids.count, offset + size)
            guard Self.failsReadAt?(offset) != true, let songs = library.songBatch(ofIDs: ids[offset..<end]) else {
                failed = true
                return nil
            }
            offset = end
            if !songs.isEmpty { return songs }
        }
        return nil
    }
}
