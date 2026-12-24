import Foundation

extension LibraryCatalog {
    /// 一页歌:库内顺序,行号大于 `after`,至多 `limit` 首(上限 `LibraryScale.maxMaterializedRows`)。
    /// 与 `forEachSong` 同一句查询,但一页一调:页与页之间调用方可以做异步的事(按批探测本机缓存等),
    /// 内存只占一页。翻下一页时把这一页最后一行的行号传进 `after`。
    public func songPage(
        _ scope: LibrarySongScope,
        after rowid: Int32 = 0,
        limit: Int = LibraryScale.importBatchSize
    ) throws -> [(rowid: Int32, song: Song)] {
        let cap = min(max(0, limit), LibraryScale.maxMaterializedRows)
        guard cap > 0 else { return [] }
        return try songBatch(scope, after: rowid, limit: cap)
    }
}
