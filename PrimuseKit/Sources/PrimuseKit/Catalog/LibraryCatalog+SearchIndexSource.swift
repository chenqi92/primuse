import Foundation
import GRDB

// MARK: - 搜索索引从曲库目录准备时的读法(C3)

/// 歌曲模型不在内存里时,搜索索引欠着的准备从曲库目录做。删索引行(「目录里已经没有这首」)的依据必须是同一个版本里
/// 读全的答案:变更流水里改过的 id、按 id 取回的行、整库的行数、索引里每一行在不在,都在 `readingOneVersion` 的一个读事务
/// 里读,别处中途提交的写看不见,不会拿前后两个版本拼出一份残缺的「在库里的 id」去删行。
extension LibraryCatalogVersionRead {
    /// 范围里的歌数(这个版本)。
    public func songCount(_ scope: LibrarySongScope) throws -> Int {
        let (whereSQL, arguments) = try scope.whereClause(in: db)
        return try Int.fetchOne(db, sql: "SELECT count(*) FROM song s WHERE \(whereSQL)", arguments: arguments) ?? 0
    }

    /// 按 id 取整首歌(含停用源),连同行号,按库内顺序(行号)排;这个版本里没有的跳过。一次最多
    /// `LibraryScale.maxMaterializedRows` 个。搜索索引补进新行时按库内顺序写,新行拿到的行号先后与装着模型时相同。
    public func songsInLibraryOrder(
        ids: [String], file: StaticString = #fileID, line: UInt = #line
    ) throws -> [(rowid: Int32, song: Song)] {
        let admitted = LibraryScaleGuard.admitMaterialization(count: ids.count, file: file, line: line)
        var rows: [(rowid: Int32, song: Song)] = []
        for chunk in LibraryCatalog.chunks(of: Array(Set(ids.prefix(admitted)))) {
            let cursor = try Row.fetchCursor(
                db,
                sql: """
                    SELECT \(LibraryCatalogSongCodec.selectColumns) \(LibraryCatalogSongCodec.selectFrom)
                    WHERE song.id IN (\(LibraryCatalog.placeholders(chunk.count)))
                    """,
                arguments: StatementArguments(chunk)
            )
            while let row = try cursor.next() {
                let rowid: Int64 = row[LibraryCatalogSongCodec.Column.rowid]
                rows.append((try LibraryCatalog.rowid32(rowid), try LibraryCatalogSongCodec.decode(row)))
            }
        }
        return rows.sorted { $0.rowid < $1.rowid }
    }

    /// 这些 id 里这个版本有的那些(含停用源)。只读 id 一列,不物化整首歌;结果以输入为界。
    public func presentIDs(among ids: some Collection<String>) throws -> Set<String> {
        var present = Set<String>()
        for chunk in LibraryCatalog.chunks(of: Array(Set(ids))) {
            let cursor = try String.fetchCursor(
                db, sql: "SELECT id FROM song WHERE id IN (\(LibraryCatalog.placeholders(chunk.count)))",
                arguments: StatementArguments(chunk)
            )
            while let id = try cursor.next() { present.insert(id) }
        }
        return present
    }
}

extension LibraryCatalog {
    /// 按 id 取一批(调用方已经过了物化上限),id → 歌;范围外、不存在的不在结果里。
    static func songsByID(_ ids: [String], scope: LibrarySongScope, in db: Database) throws -> [String: Song] {
        guard !ids.isEmpty else { return [:] }
        var byID: [String: Song] = [:]
        byID.reserveCapacity(ids.count)
        let (scopeSQL, scopeArguments) = try scope.whereClause(in: db, filterOnly: true)
        for chunk in chunks(of: Array(Set(ids))) {
            var arguments = StatementArguments(chunk)
            arguments += scopeArguments
            let rows = try Row.fetchCursor(
                db,
                sql: """
                    SELECT \(LibraryCatalogSongCodec.selectColumns) FROM song s
                    JOIN source ON source.key = s.sourceKey
                    WHERE s.id IN (\(placeholders(chunk.count))) AND \(scopeSQL)
                    """.replacingOccurrences(of: "song.", with: "s."),
                arguments: arguments
            )
            while let row = try rows.next() {
                let song = try LibraryCatalogSongCodec.decode(row)
                byID[song.id] = song
            }
        }
        return byID
    }
}
