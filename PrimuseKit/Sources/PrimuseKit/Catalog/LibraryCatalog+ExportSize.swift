import Foundation
import GRDB

/// 整库导出之前先数一数:不读歌的内容,只靠计数和两条覆盖索引,就知道导出至少有多大(`MusicLibrary` 的整库快照导出用)。
public struct LibraryCatalogExportSizeInputs: Sendable, Equatable {
    /// 歌的首数(含停用源),与 `rowids(.everything)` 的个数相同。
    public let songCount: Int
    /// 每首歌所在音乐源的 id 的 UTF-8 字节数之和(源表里没有那一行的歌算 0)。
    public let sourceIDBytes: Int

    public init(songCount: Int, sourceIDBytes: Int) {
        self.songCount = songCount
        self.sourceIDBytes = sourceIDBytes
    }
}

extension LibraryCatalogVersionRead {
    /// 按源分组数歌(走 `song_source` / `song_source_flags` 覆盖索引,不碰歌曲表)再对上源表里的 id。
    public func exportSizeInputs() throws -> LibraryCatalogExportSizeInputs {
        var idBytesByKey: [Int64: Int] = [:]
        let sources = try Row.fetchCursor(db, sql: "SELECT key, id FROM source")
        while let row = try sources.next() {
            let key: Int64 = row[0]
            let id: String = row[1]
            idBytesByKey[key] = id.utf8.count
        }
        var songs = 0
        var sourceIDBytes = 0
        let counts = try Row.fetchCursor(db, sql: "SELECT s.sourceKey, count(*) FROM song s GROUP BY s.sourceKey")
        while let row = try counts.next() {
            let key: Int64 = row[0]
            let count: Int = row[1]
            songs += count
            sourceIDBytes += count * (idBytesByKey[key] ?? 0)
        }
        return LibraryCatalogExportSizeInputs(songCount: songs, sourceIDBytes: sourceIDBytes)
    }

    /// 每首歌 id 列的字节数之和(走 `song_id` 覆盖索引)。列里的 NUL 换成了 U+FFFD(3 字节),编进 JSON 是 `\u0000`(6 字节);
    /// 别的字符在列里与在 JSON 里字节相同或更少,所以这个数不超过导出里所有 id 的字节数。
    public func songIDBytes() throws -> Int {
        try Int.fetchOne(db, sql: "SELECT sum(length(CAST(s.id AS BLOB))) FROM song s") ?? 0
    }
}
