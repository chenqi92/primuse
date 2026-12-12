import Foundation
import GRDB

/// 文本键按名次排:范围里出现过的值先在 Swift 里按比较器排好、编出名次,SQL 只排整数,不再对整表逐对调本地化比较。
/// 名次相同 ⇔ 比较器认为相等,先后与 `ORDER BY … COLLATE` 相同;判并列、分节、专辑降序整组倒过来仍读原来那几列。
/// - 流派:没有索引,总按名次排(不同的流派只有几十到几千个)。
/// - 艺人、专辑:覆盖索引在时扫索引(更快);用不上时(迁移后、系统或语言变了之后还在后台补建,或被隔离)按名次排。
///   不同的艺人名、(专辑名, 专辑 id) 比歌少一两个数量级,10 万首整表本地化比较约 0.5 s,按名次只排几千个值。
/// 文件名不这样排:不同的文件名差不多和歌一样多,编名次省不下比较。
extension LibraryCatalogSongSort {
    static let artistRankFunctionName = "primuseArtistRank"
    static let albumRankFunctionName = "primuseAlbumRank"

    /// 覆盖索引用不上时 `order` 改按名次排的计划(只换 `ORDER BY`,分节与并列的列不变);不是艺人、专辑排序给 nil。
    static func rankedPlan(for order: LibrarySongSortOrder) -> Plan? {
        var ranked = plan(for: order, sourceRank: "NULL")
        switch order.criterion {
        case .artist:
            let direction = order.isAscending ? "ASC" : "DESC"
            ranked.orderBy = "\(artistRankFunctionName)(coalesce(s.artistName, '')) \(direction), s.rowid \(direction)"
        case .album:
            // 组内顺序不随方向变(降序整组倒过来),与 `plan(for:)` 一样。
            ranked.orderBy = """
                \(albumRankFunctionName)(\(LibraryCatalogSchema.albumSortExpression), \(LibraryCatalogSchema.albumIDSortExpression)),
                s.discKey, s.trackKey, s.title COLLATE \(LibraryCatalogSchema.localizedStandardCollation), s.rowid
                """
        default:
            return nil
        }
        return ranked
    }

    /// 这一次排序要先登记的名次函数(在调用方的读事务里取值,与排序同一个版本)。
    static func rankFunctions(
        for order: LibrarySongSortOrder, sortIndexAvailable: Bool, whereSQL: String, arguments: StatementArguments,
        in db: Database
    ) throws -> [DatabaseFunction] {
        switch order.criterion {
        case .genre:
            return [try genreRankFunction(whereSQL: whereSQL, arguments: arguments, in: db)]
        case .artist where !sortIndexAvailable:
            return [try artistRankFunction(whereSQL: whereSQL, arguments: arguments, in: db)]
        case .album where !sortIndexAvailable:
            return [try albumRankFunction(whereSQL: whereSQL, arguments: arguments, in: db)]
        default:
            return []
        }
    }

    /// 艺人排序的名次:范围里出现过的 `coalesce(artistName, '')` 按 `localizedCompare`(`song_sort_artist` 的排序规则)。
    static func artistRankFunction(whereSQL: String, arguments: StatementArguments, in db: Database) throws -> DatabaseFunction {
        let names = try String.fetchAll(
            db, sql: "SELECT DISTINCT coalesce(s.artistName, '') FROM song AS s WHERE \(whereSQL)", arguments: arguments
        )
        let ranks = ranked(names) { $0.localizedCompare($1) }
        return DatabaseFunction(artistRankFunctionName, argumentCount: 1, pure: true) { values in
            String.fromDatabaseValue(values[0]).flatMap { ranks[$0] }
        }
    }

    /// 专辑排序的名次:范围里出现过的(专辑名, 专辑 id)先按专辑名 `localizedCompare`,再按专辑 id 的 Swift 先后
    /// (GRDB 的 `unicodeCompare`),与 `song_sort_album` 的前两列同一口径。
    static func albumRankFunction(whereSQL: String, arguments: StatementArguments, in db: Database) throws -> DatabaseFunction {
        let rows = try Row.fetchAll(db, sql: """
            SELECT DISTINCT \(LibraryCatalogSchema.albumSortExpression), \(LibraryCatalogSchema.albumIDSortExpression)
            FROM song AS s WHERE \(whereSQL)
            """, arguments: arguments)
        let albums = rows.map { AlbumRankKey(title: $0[0], id: $0[1]) }
        let ranks = ranked(albums) { lhs, rhs in
            let title = lhs.title.localizedCompare(rhs.title)
            return title == .orderedSame ? unicodeOrder(lhs.id, rhs.id) : title
        }
        return DatabaseFunction(albumRankFunctionName, argumentCount: 2, pure: true) { values in
            guard let title = String.fromDatabaseValue(values[0]), let id = String.fromDatabaseValue(values[1]) else { return nil }
            return ranks[AlbumRankKey(title: title, id: id)]
        }
    }

    struct AlbumRankKey: Hashable {
        let title: String
        let id: String
    }

    /// GRDB `unicodeCompare` 排序规则的口径:Swift 的 `<`,不小于时看 `==`。
    static func unicodeOrder(_ lhs: String, _ rhs: String) -> ComparisonResult {
        lhs < rhs ? .orderedAscending : (lhs == rhs ? .orderedSame : .orderedDescending)
    }

    /// 按 `compare` 排好再编名次:与前一个比较器认为相等的同名次。字典按 Swift 的相等(规范等价)去重,
    /// 规范等价的两种写法比较器也认为相等,名次相同。
    static func ranked<Value: Hashable>(_ values: [Value], by compare: (Value, Value) -> ComparisonResult) -> [Value: Int] {
        var ranks: [Value: Int] = [:]
        ranks.reserveCapacity(values.count)
        var rank = 0
        var previous: Value?
        for value in values.sorted(by: { compare($0, $1) == .orderedAscending }) {
            if let previous, compare(previous, value) != .orderedSame { rank += 1 }
            ranks[value] = rank
            previous = value
        }
        return ranks
    }
}
