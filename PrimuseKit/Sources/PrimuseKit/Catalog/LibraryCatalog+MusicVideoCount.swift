import Foundation
import GRDB

extension LibraryCatalog {
    /// MV 计数,只在 MV 的部分索引(`song_mv`)已经建好时数(一页就答完);还没建好(旧目录升级后、后台补建之前)为 nil,
    /// 调用方不要在主线程上整表数:没有这条索引时那一句沿 `song_sort_dateAdded` 把整张歌曲表读一遍(真机 37 万首,启动时
    /// 3.5 s)。走按 id 读专用的连接(只碰 `song` 与 `source`):启动时池里的读连接都被整库任务占着。语句与
    /// `musicVideoSongCount()` 相同,答案也相同。
    public func musicVideoSongCountIfIndexed() throws -> Int? {
        try pointRead { db in
            guard try Self.indexExists(LibraryCatalogSchema.musicVideoIndexName, in: db) else { return nil }
            let (sql, arguments) = try LibrarySongScope.visibleMusic.whereClause(in: db, filterOnly: true)
            return try Int.fetchOne(
                db,
                sql: "SELECT count(*) FROM song s WHERE \(sql) AND (s.flags & \(LibraryCatalogSongFlags.hasMusicVideo)) != 0",
                arguments: arguments
            ) ?? 0
        }
    }
}
