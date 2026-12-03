import Foundation
import GRDB

extension LibraryCatalog {
    /// 一次按 id 查询里放多少个 id。主线程上的读要短:段小,语句编译与占着连接的时间都小。
    static let kindPointReadChunk = 500

    /// 这些 id 里是目录里的行、类别在 `kinds` 里、所在的源已启用的那些,不物化歌。范围与
    /// `songs(ids:scope: LibrarySongScope(kinds:))` 同一口径,只是不取整行。
    ///
    /// 走按 id 读专用的连接(`pointRead`),不排在连接池后面:首页「最近播放」在主线程上要这个答案,
    /// 池里的两条读连接被整库遍历占着时,排队要等上好几秒。只碰 `song` 与 `source` 两张表,符合 `pointRead` 的约定。
    /// 语句用「只过滤」的范围写法(`whereClause(filterOnly:)`):由 id 的唯一索引定位,类别不去挑索引。
    public func songIDsAtPoint(
        _ ids: some Collection<String>, kinds: Set<LibraryCatalogContentKind>
    ) throws -> Set<String> {
        let requested = Array(Set(ids))
        guard !requested.isEmpty else { return [] }
        let scope = LibrarySongScope(kinds: kinds)
        return try pointRead { db in
            var found = Set<String>()
            let (scopeSQL, scopeArguments) = try scope.whereClause(in: db, filterOnly: true)
            for chunk in Self.chunks(of: requested, size: Self.kindPointReadChunk) {
                var arguments = StatementArguments(chunk)
                arguments += scopeArguments
                let rows = try Row.fetchCursor(
                    db,
                    sql: "SELECT s.id FROM song s WHERE s.id IN (\(Self.placeholders(chunk.count))) AND \(scopeSQL)",
                    arguments: arguments
                )
                while let row = try rows.next() {
                    found.insert(row[0])
                }
            }
            return found
        }
    }
}
