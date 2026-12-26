import Foundation
import GRDB

// MARK: - 标成「不放进资料库」的文件夹里的歌

/// 这些歌的行照旧留在目录里,只是类别记成 `excluded`:标签、封面、喜欢、歌单成员都还在,改回来就是换回类别,不用重新扫描。
/// 给人看的查询都不给它们:带类别条件的本来就取不到,不限类别的由 `LibrarySongScope.whereClause` 加上一条去掉;
/// 含停用源的范围(扫描、同步、备份、按 id 找歌)照旧一首不少。
extension LibraryCatalog {
    /// 不限类别的查询里把它们去掉的那一条(歌曲表别名 `s`)。一元加号不让优化器拿它去挑类别索引(见 `filterOnly`)。
    static let shownSongTerm: String = "+s.kind != \(LibraryCatalogContentKind.excluded.rawValue)"

    /// 同上,去掉标成「其他」的文件夹里的歌(`LibrarySongScope.leavesOutFolderOnly`)。
    static let gatheredSongTerm: String = "+s.kind != \(LibraryCatalogContentKind.folderOnly.rawValue)"

    /// 目录里此刻有没有「其他」文件夹里的歌,同 `hasExcludedSongs(in:)`。
    static func hasFolderOnlySongs(in db: Database) throws -> Bool {
        try Bool.fetchOne(db.cachedStatement(sql: """
            SELECT EXISTS (SELECT 1 FROM song WHERE kind = \(LibraryCatalogContentKind.folderOnly.rawValue))
            """)) ?? false
    }

    /// 按类别记的统计(`albumSourceStat`、`artistSourceStat`)里去掉它们的那一条(别名 `st`)。
    static let shownStatTerm: String = "st.kind != \(LibraryCatalogContentKind.excluded.rawValue)"

    /// 专辑页、艺人页列的歌(`isListedInCollections`):标成「其他」的也去掉,它们只在目录里列出来。
    static let collectedSongTerm: String = "+s.kind NOT IN (\(uncollectedKinds))"
    /// 同上,专辑、艺人的首数与时长。
    static let collectedStatTerm: String = "st.kind NOT IN (\(uncollectedKinds))"
    private static let uncollectedKinds: String = LibraryCatalogContentKind.allCases
        .filter { !$0.isListedInCollections }.map { String($0.rawValue) }.joined(separator: ", ")

    /// 目录里此刻有没有这样的歌:走类别打头的索引,一步就答完。没有时各处的语句与没有这个功能时逐字相同。
    static func hasExcludedSongs(in db: Database) throws -> Bool {
        try Bool.fetchOne(db.cachedStatement(sql: """
            SELECT EXISTS (SELECT 1 FROM song WHERE kind = \(LibraryCatalogContentKind.excluded.rawValue))
            """)) ?? false
    }

    public func hasExcludedSongs() throws -> Bool {
        try reader.read { db in try Self.hasExcludedSongs(in: db) }
    }

    /// 整库或某个源(停用的也算),去掉标成「不放进资料库」的:读标签、查重、整理标签、封面墙这些拿整库的歌来做事的地方
    /// 不碰它们。没有这样的歌时就是 `.everything`、`.source(_:)`,语句不变。
    public func everythingListed(sourceID: String? = nil) throws -> LibrarySongScope {
        var scope = LibrarySongScope(sourceID: sourceID, includesDisabledSources: true)
        if try hasExcludedSongs() { scope.kinds = LibraryCatalogContentKind.libraryKinds }
        return scope
    }

    /// `songCount(everythingListed(sourceID:))`。总数照旧走最小的覆盖索引,再减掉标成「不放进资料库」的那几首:条件里带上类别的话,
    /// 数一个源要把它的歌逐行回表看一遍,补读标签每选一批都要数一次。
    public func listedSongCount(sourceID: String? = nil) throws -> Int {
        try reader.read { db in
            let (sql, arguments) = try LibrarySongScope(sourceID: sourceID, includesDisabledSources: true).whereClause(in: db)
            let total = try Int.fetchOne(db, sql: "SELECT count(*) FROM song s WHERE \(sql)", arguments: arguments) ?? 0
            let hidden = try Self.excludedSongCounts(matching: "1", arguments: [], in: db)
            return hidden.reduce(total) { $0 - (sourceID == nil || $1.sourceID == sourceID ? $1.total : 0) }
        }
    }

    /// 这些 id 里标成「不放进资料库」的那些。走按 id 读的连接,不排在连接池后面:歌单页的成员数、最近播放都要这个答案。
    /// 重建分组、读者正用冻结视图时答冻结那一刻的,与列表一致。
    public func excludedSongIDs(among ids: some Collection<String>) throws -> Set<String> {
        let requested = Array(Set(ids))
        guard !requested.isEmpty else { return [] }
        return try pointReadOfGrouping { db -> Set<String> in
            guard try Self.hasExcludedSongs(in: db) else { return [] }
            var found = Set<String>()
            for chunk in Self.chunks(of: requested, size: Self.kindPointReadChunk) {
                let rows = try Row.fetchCursor(
                    db,
                    sql: """
                        SELECT s.id FROM song s WHERE s.id IN (\(Self.placeholders(chunk.count)))
                        AND +s.kind = \(LibraryCatalogContentKind.excluded.rawValue)
                        """,
                    arguments: StatementArguments(chunk)
                )
                while let row = try rows.next() { found.insert(row[0]) }
            }
            return found
        }
    }

    /// 先只问头这几首:一张歌单里多半有一首不在这种文件夹里,问到这儿就答完了。
    static let excludedMemberProbe = 8

    /// 这些 id 是不是首首都标成了「不放进资料库」(整张歌单都是时歌单跟着藏起来)。先问头几首,都是才把其余的一段段看下去,
    /// 碰到一首不是的就停;空的不算。
    public func areAllExcluded(_ ids: [String]) throws -> Bool {
        let head = Set(ids.prefix(Self.excludedMemberProbe))
        guard !head.isEmpty, try excludedSongIDs(among: head).count == head.count else { return false }
        for chunk in Self.chunks(of: Array(Set(ids.dropFirst(Self.excludedMemberProbe))), size: Self.kindPointReadChunk) {
            guard try excludedSongIDs(among: chunk).count == chunk.count else { return false }
        }
        return true
    }

    /// 各源里标成「不放进资料库」的歌数(停用的源也照数),只读这几行。
    public func excludedSongCountsBySource() throws -> [String: Int] {
        try reader.read { db in
            var counts: [String: Int] = [:]
            for hidden in try Self.excludedSongCounts(matching: "1", arguments: [], in: db) { counts[hidden.sourceID] = hidden.total }
            return counts
        }
    }

    /// 各源里标成「不放进资料库」的歌数,与其中满足 `condition` 的。按源数「看得见几首、能放几首」的语句照旧不看类别(那样
    /// 覆盖索引才够用),再减掉这里的:没有这样的歌时一步就答完,有时只读这几行,不为类别把整张歌曲表逐行看一遍。
    static func excludedSongCounts(
        matching condition: String, arguments: StatementArguments, in db: Database
    ) throws -> [(sourceID: String, total: Int, matching: Int)] {
        guard try hasExcludedSongs(in: db) else { return [] }
        return try Row.fetchAll(
            db,
            sql: """
                SELECT source.id, count(*), sum(CASE WHEN \(condition) THEN 1 ELSE 0 END)
                FROM song s JOIN source ON source.key = s.sourceKey
                WHERE s.kind = \(LibraryCatalogContentKind.excluded.rawValue) GROUP BY s.sourceKey
                """,
            arguments: arguments
        ).map { row in
            let sourceID: String = row[0], total: Int = row[1], matching: Int = row[2]
            return (sourceID: sourceID, total: total, matching: matching)
        }
    }
}
