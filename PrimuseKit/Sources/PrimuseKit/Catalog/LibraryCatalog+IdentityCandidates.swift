import Foundation
import GRDB

/// 别的设备的歌单成员、播放记录按标题或路径认本机的歌(CK-b)要的候选行。
public struct LibraryIdentityCandidateRowids: Sendable, Equatable {
    /// 库内顺序,去重。
    public let rowids: [Int32]
    /// 按存下来的标题主体键(`song_match`)与路径哈希(`song_path`)的索引找的;false 是把整库的标题、路径两列读了一遍。
    public let usedIndexes: Bool

    public init(rowids: [Int32], usedIndexes: Bool) {
        self.rowids = rowids
        self.usedIndexes = usedIndexes
    }
}

extension LibraryCatalog {
    /// 候选行:列里的标题在 `titles` 里、或列里的路径在 `paths` 里(按 Swift 的字符串相等,即规范等价)的歌,含停用源,库内顺序。
    /// 列里 NUL 换成了 U+FFFD:标题或路径带 U+FFFD 的行也算进来,调用方解出原文后再比。命中超过 `limit` 行时为 nil:候选不全。
    ///
    /// 存下来的标题主体键可信时(`matchKeysAreCurrent`,同一个读事务里判)不把整库读一遍(真机 40 万首:一遍 6–7 秒,占着连接池
    /// 两条读连接之一,主线程上的读在后面等):
    /// - 标题:按 `song.matchKey` 的索引找键等于某个被问标题的键的行。原标题与被问的标题规范等价 ⇒ 两者的标题主体规范等价 ⇒ NFC
    ///   字节相同 ⇒ 键相同(见 `eachRowid(withMatchKeyOfAny:)`),所以不漏;多找到的(主体相同、标题不同)按上面的条件筛掉。
    /// - 路径:按 `song.pathHash` 的索引找。每个被问的路径按原样、NFC、NFD 三种写法各算一个哈希:列里的路径与被问的规范等价而
    ///   字节不同时,它总是这三种写法之一(混着组合与预组合两种写法的路径除外)。
    /// 找到的行再读出标题与路径两列,按同一个条件筛。键不可信(还没验证、系统或 App 版本变了、导入时索引拆着)时照旧整库读两列。
    public func identityCandidateRowids(
        titles: Set<String>, paths: Set<String>, limit: Int = LibraryScale.maxMaterializedRows
    ) throws -> LibraryIdentityCandidateRowids? {
        try reader.read { db in try Self.identityCandidateRowids(titles: titles, paths: paths, limit: limit, in: db) }
    }

    static func identityCandidateRowids(
        titles: Set<String>, paths: Set<String>, limit: Int, in db: Database
    ) throws -> LibraryIdentityCandidateRowids? {
        func mayHoldReplacedNUL(_ text: String) -> Bool {
            text.utf8.contains(0xEF) && text.unicodeScalars.contains("\u{FFFD}")
        }
        func isCandidate(_ row: Row) -> Bool {
            let title: String = row[1]
            let path: String = row[2]
            return titles.contains(title) || paths.contains(path) || mayHoldReplacedNUL(title) || mayHoldReplacedNUL(path)
        }
        guard try matchKeysAreCurrent(in: db) else {
            var rowids: [Int32] = []
            let cursor = try Row.fetchCursor(db, sql: "SELECT s.rowid, s.title, s.filePath FROM song s WHERE 1 ORDER BY s.rowid")
            while let row = try cursor.next() {
                guard isCandidate(row) else { continue }
                guard rowids.count < limit else { return nil }
                rowids.append(try rowid32(row[0]))
            }
            return LibraryIdentityCandidateRowids(rowids: rowids, usedIndexes: false)
        }
        var found = Set<Int32>()
        func collect(column: String, values: [DatabaseValue]) throws -> Bool {
            for chunk in chunks(of: values) {
                let cursor = try Row.fetchCursor(
                    db, sql: "SELECT s.rowid, s.title, s.filePath FROM song s WHERE s.\(column) IN (\(placeholders(chunk.count)))",
                    arguments: StatementArguments(Array(chunk))
                )
                while let row = try cursor.next() {
                    guard isCandidate(row) else { continue }
                    found.insert(try rowid32(row[0]))
                    guard found.count <= limit else { return false }
                }
            }
            return true
        }
        let keys = Set(titles.map(LibraryCatalogDerivedFields.matchKey(forTitle:))).sorted()
        guard try collect(column: "matchKey", values: keys.map(\.databaseValue)) else { return nil }
        let hashes = Set(paths.flatMap(pathSpellings).map(LibraryCatalogDerivedFields.pathHash)).sorted()
        guard try collect(column: "pathHash", values: hashes.map(\.databaseValue)) else { return nil }
        return LibraryIdentityCandidateRowids(rowids: found.sorted(), usedIndexes: true)
    }

    /// 与 `path` 规范等价的几种常见写法:原样、NFC、NFD(去重)。
    static func pathSpellings(_ path: String) -> [String] {
        guard !path.utf8.allSatisfy({ $0 < 0x80 }) else { return [path] }
        var spellings = [path]
        for spelling in [path.precomposedStringWithCanonicalMapping, path.decomposedStringWithCanonicalMapping]
        where !spellings.contains(where: { $0.utf8.elementsEqual(spelling.utf8) }) {
            spellings.append(spelling)
        }
        return spellings
    }
}
