import Foundation
import GRDB

extension LibraryCatalog {
    /// 音乐源概览页的「专辑」「艺人」两格(U10):这个源的可见歌曲里不同的 `albumID`、`artistID` 各有几个,
    /// 同内存里 `Set(visibleSongs(forSourceID:).compactMap(\.albumID)).count`(没有的不算;停用的源两个都是 0)。
    /// 按源走 `song`(用得上 (sourceKey, …) 索引),不物化歌曲;先按字节去重,再按 Swift 的字符串相等合一遍 ——
    /// 内存里的 `Set<String>` 把标准等价的两种写法(「é」与「e + ◌́」)算成一个,SQLite 按字节算成两个。
    /// 留着的口子:列里把 NUL 换成了 U+FFFD,原文带 NUL 与本来就是 U+FFFD 的两个 id 在这里算成一个(只在测试的怪数据里有)。
    public func sourceAlbumAndArtistCounts(sourceID: String) throws -> (albums: Int, artists: Int) {
        try reader.read { db in
            let scope = try LibrarySongScope(sourceID: sourceID).whereClause(in: db)
            func distinct(_ column: String) throws -> Int {
                var values = Set<String>()
                let cursor = try String.fetchCursor(db, sql: """
                    SELECT DISTINCT s.\(column) FROM song s WHERE \(scope.sql) AND s.\(column) IS NOT NULL
                    """, arguments: scope.arguments)
                while let value = try cursor.next() { values.insert(value) }
                return values.count
            }
            return (try distinct("albumID"), try distinct("artistID"))
        }
    }
}
