import Foundation
import GRDB

extension LibraryCatalog {
    /// 服务器次数已经按歌手累计，每首只补本地多出的部分。歌手数也可能很大，用临时数据库聚合。
    public func shuffleLocalArtistExcess(_ local: ShufflePlayCountIndex) throws -> ShufflePlayCountIndex {
        let output = try ShufflePlayCountIndex.Builder()
        guard local.count > 0 else { return try output.finish() }
        let scratch = try DatabaseQueue(path: "")
        try scratch.write { db in
            try db.execute(sql: "CREATE TABLE increments (id TEXT PRIMARY KEY, plays INTEGER NOT NULL) WITHOUT ROWID")
            let add = try db.makeStatement(sql: """
                INSERT INTO increments VALUES (?, ?)
                ON CONFLICT(id) DO UPDATE SET plays = min(9223372036854775807, plays + excluded.plays)
                """)
            try local.forEachPage { page in
                try Task.checkCancellation()
                let metadata = try self.readingOneVersion { try $0.shuffleArtistMetadata(forIDs: Array(page.keys)) }.value
                var resolver = ShuffleArtistKeyResolver()
                for (id, row) in metadata {
                    guard let count = page[id], count > row.serverPlayCount,
                          let key = resolver.artistKey(artistName: row.artistName, artistID: row.artistID) else { continue }
                    try add.execute(arguments: [key, count - row.serverPlayCount])
                }
            }
            let rows = try Row.fetchCursor(db, sql: "SELECT id, plays FROM increments ORDER BY id COLLATE BINARY")
            var page: [String: Int] = [:]
            while let row = try rows.next() {
                page[row[0]] = row[1]
                if page.count >= 512 {
                    try Task.checkCancellation()
                    try output.append(page)
                    page.removeAll(keepingCapacity: true)
                }
            }
            if !page.isEmpty { try output.append(page) }
        }
        return try output.finish()
    }
}
