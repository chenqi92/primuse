import Foundation
import GRDB

/// 挑歌用的几列,不解码整首歌(`SiriSongCatalog.shortcuts(in:priorityIDs:limit:)`):行号、id、标题、加入时间、路径空不空。
/// id 与标题是列里存的文本(NUL 换成了 U+FFFD);要按原文判断时,带 U+FFFD 的行由调用方按行号取出整首再看。
public struct LibraryCatalogSongHeader: Sendable, Equatable {
    public let rowid: Int32
    public let id: String
    public let title: String
    /// 列里的加入时间(`Song.dateAdded.timeIntervalSinceReferenceDate`;NaN 与 -0 在列里是 0,原值另存)。
    public let dateAdded: Double
    public let hasFilePath: Bool
}

extension LibraryCatalogVersionRead {
    private static let headerColumns = "s.rowid, s.id, s.title, s.dateAdded, s.filePath <> ''"

    private static func header(_ row: Row) throws -> LibraryCatalogSongHeader {
        LibraryCatalogSongHeader(
            rowid: try LibraryCatalog.rowid32(row[0]), id: row[1], title: row[2], dateAdded: row[3], hasFilePath: row[4]
        )
    }

    /// 范围内的歌按加入时间从新到旧逐首交出这几列(加入时间相同的先后不定,调用方自己排);`body` 返回 false 停下。
    /// 范围带类别时按加入时间的排序索引(`song_sort_dateAdded`)倒着读,不排序:找够了就停,不必把整库读一遍。
    public func forEachSongHeaderNewestFirst(
        _ scope: LibrarySongScope, _ body: (LibraryCatalogSongHeader) throws -> Bool
    ) throws {
        let (whereSQL, arguments) = try scope.whereClause(in: db)
        let rows = try Row.fetchCursor(
            db, sql: "SELECT \(Self.headerColumns) FROM song s WHERE \(whereSQL) ORDER BY s.dateAdded DESC", arguments: arguments
        )
        while let row = try rows.next() {
            guard try body(try Self.header(row)) else { return }
        }
    }

    /// 这些 id 里在范围内的歌的这几列,顺序不定。按 id 的唯一索引找,范围只作过滤(`whereClause(filterOnly:)`)。
    public func songHeaders(ids: some Collection<String>, in scope: LibrarySongScope) throws -> [LibraryCatalogSongHeader] {
        let (whereSQL, scopeArguments) = try scope.whereClause(in: db, filterOnly: true)
        var result: [LibraryCatalogSongHeader] = []
        let stored = Set(ids.map(LibraryCatalogDerivedFields.columnText)).sorted()
        for chunk in LibraryCatalog.chunks(of: stored) {
            var arguments = StatementArguments(Array(chunk))
            arguments += scopeArguments
            let rows = try Row.fetchCursor(
                db,
                sql: "SELECT \(Self.headerColumns) FROM song s WHERE s.id IN (\(LibraryCatalog.placeholders(chunk.count))) AND \(whereSQL)",
                arguments: arguments
            )
            while let row = try rows.next() { result.append(try Self.header(row)) }
        }
        return result
    }

    /// 按行号取整首歌,行号 → 歌;这个版本里没有的行不在结果里。
    func songsByRowid(_ rowids: [Int32]) throws -> [Int32: Song] {
        try LibraryCatalog.songsByRowid(rowids, in: db)
    }
}
