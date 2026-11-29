import Foundation
import GRDB
import SQLite3

/// 歌曲列表 15 种排序 × 升降的 SQL。键的先后与 `SongListSnapshotBuilder.isOrderedBefore`
/// 一致:本地化比较走 GRDB 内置的 `localizedCompare` / `localizedStandardCompare` 排序规则,
/// 缺值的位置与方向无关。键完全相等的行 SQL 按行号给(索引不必带上 id,倒着扫同一条索引就是降序),
/// 读出来以后按 `ties` 认出这样的组、组内按 id 升序重排,升降序都与比较器的 id 兜底一致
/// (`LibraryCatalogSongSort+Ties.swift`)。专辑排序例外:组内永远按碟号、曲号升序。
enum LibraryCatalogSongSort {
    enum SectionSource {
        case none
        /// `sectionBucket` 里第 `shift` 位起的 5 位是字母下标。
        case bucket(shift: Int)
        case format
        case source
    }

    struct Plan {
        var joins = ""
        var orderBy: String
        var section: SectionSource
        /// 判「键完全相等」要读的列(与 ORDER BY 各项同一口径);都在各自的覆盖索引里。
        var ties: [LibrarySongTieColumn] = []
    }

    static func plan(for order: LibrarySongSortOrder, sourceRank: String) -> Plan {
        let localized = LibraryCatalogSchema.localizedCollation
        let standard = LibraryCatalogSchema.localizedStandardCollation
        let direction = order.isAscending ? "ASC" : "DESC"
        let rowid = "s.rowid \(direction)"
        func optionalValue(_ column: String) -> String {
            "s.\(column) IS NULL, s.\(column) \(direction), \(rowid)"
        }
        func value(_ sql: String) -> LibrarySongTieColumn { LibrarySongTieColumn(sql: sql, comparison: .value) }
        switch order.criterion {
        case .title:
            return Plan(
                orderBy: "s.titleKey \(direction), s.title COLLATE \(localized) \(direction), \(rowid)",
                section: .bucket(shift: 0),
                ties: [.init(sql: "s.titleKey", comparison: .bytes), .init(sql: "s.title", comparison: .localized)]
            )
        case .fileName:
            return Plan(
                orderBy: "s.fileNameKey COLLATE \(standard) \(direction), \(rowid)", section: .none,
                ties: [.init(sql: "s.fileNameKey", comparison: .bytes)]
            )
        case .artist:
            // 读的表达式连 COLLATE 与索引 `song_sort_artist` 一字不差,才直接读索引里存的值(不回表)。
            return Plan(
                orderBy: "coalesce(s.artistName, '') COLLATE \(localized) \(direction), \(rowid)",
                section: .bucket(shift: 5),
                ties: [.init(sql: "coalesce(s.artistName, '') COLLATE \(localized)", comparison: .localized)]
            )
        case .album:
            // 组内顺序不随方向变;降序在 `songRowList` 里按组倒序。表达式与索引 `song_sort_album` 一字不差。
            // 并列先比两个数字列,多半在那里就分开了,不用调比较器。
            return Plan(
                orderBy: """
                    \(LibraryCatalogSchema.albumSortExpression) COLLATE \(localized),
                    \(LibraryCatalogSchema.albumIDSortExpression) COLLATE \(DatabaseCollation.unicodeCompare.name),
                    s.discKey, s.trackKey, s.title COLLATE \(standard), s.rowid
                    """,
                section: .bucket(shift: 10),
                ties: [
                    value("s.discKey"), value("s.trackKey"), .init(sql: "s.title", comparison: .bytes),
                    .init(
                        sql: "\(LibraryCatalogSchema.albumIDSortExpression) COLLATE \(DatabaseCollation.unicodeCompare.name)",
                        comparison: .unicode
                    ),
                    .init(sql: "\(LibraryCatalogSchema.albumSortExpression) COLLATE \(localized)", comparison: .localized),
                ]
            )
        case .dateAdded:
            return Plan(orderBy: "s.dateAdded \(direction), \(rowid)", section: .none, ties: [value("s.dateAdded")])
        case .sourceDate:
            return Plan(orderBy: optionalValue("lastModified"), section: .none, ties: [value("s.lastModified")])
        case .format:
            return Plan(
                orderBy: "\(formatRankExpression) \(direction), \(rowid)", section: .format, ties: [value(formatRankExpression)]
            )
        case .duration:
            return Plan(orderBy: "s.durationKey \(direction), \(rowid)", section: .none, ties: [value("s.durationKey")])
        case .playCount:
            return Plan(
                joins: "LEFT JOIN songStat st ON st.songRowid = s.rowid",
                orderBy: "coalesce(st.localPlayCount, 0) \(direction), \(rowid)",
                section: .none,
                ties: [value("coalesce(st.localPlayCount, 0)")]
            )
        case .serverPlayCount:
            return Plan(orderBy: optionalValue("serverPlayCount"), section: .none, ties: [value("s.serverPlayCount")])
        case .source:
            return Plan(orderBy: "\(sourceRank) \(direction), \(rowid)", section: .source, ties: [value(sourceRank)])
        case .year:
            return Plan(orderBy: optionalValue("year"), section: .none, ties: [value("s.year")])
        case .bitRate:
            return Plan(orderBy: optionalValue("bitRate"), section: .none, ties: [value("s.bitRate")])
        case .bitDepth:
            return Plan(orderBy: optionalValue("bitDepth"), section: .none, ties: [value("s.bitDepth")])
        case .downloaded:
            return Plan(
                joins: """
                    LEFT JOIN songOffline o ON o.songRowid = s.rowid AND o.state = \(LibraryCatalogOfflineState.downloaded.rawValue)
                    """,
                orderBy: "(o.songRowid IS NOT NULL) \(direction), \(rowid)",
                section: .none,
                ties: [value("(o.songRowid IS NOT NULL)")]
            )
        }
    }

    /// 列表的那一句:行号、分节列、(专辑降序时的)组键、判并列的列(`ties`,从第 2 列起;专辑降序从第 4 列起)。
    static func selectSQL(order: LibrarySongSortOrder, plan: Plan, whereSQL: String) -> String {
        let sectionColumn: String
        switch plan.section {
        case .none: sectionColumn = "NULL"
        case .bucket(let shift): sectionColumn = "(s.sectionBucket >> \(shift)) & 31"
        // 名次相同的格式显示名相同,字母也相同:按名次取字母,不必逐行读格式文本。
        case .format: sectionColumn = formatRankExpression
        case .source: sectionColumn = "s.sourceKey"
        }
        // 组键连 COLLATE 也要与索引 `song_sort_album` 的列一字不差:SQLite 只有在表达式完全
        // 相同时才直接读索引里存的值,少了 COLLATE 就逐行回表取 albumTitle、albumID
        // (10 万首多 40–50 ms)。COLLATE 不改变取出的值。
        let groupColumns = order == .albumDescending
            ? """
              , \(LibraryCatalogSchema.albumSortExpression) COLLATE \(LibraryCatalogSchema.localizedCollation), \
              \(LibraryCatalogSchema.albumIDSortExpression) COLLATE \(DatabaseCollation.unicodeCompare.name)
              """
            : ""
        return """
            SELECT s.rowid, \(sectionColumn)\(groupColumns)\(plan.ties.map { ", \($0.sql)" }.joined())
            FROM song AS s \(plan.joins)
            WHERE \(whereSQL) ORDER BY \(plan.orderBy)
            """
    }

    /// 有覆盖索引的排序;其余的结果进 `LibraryCatalog` 的结果缓存。
    static let indexedCriteria: Set<LibrarySongSortCriterion> = [.title, .artist, .album, .dateAdded, .fileName]
    /// 索引在迁移后由后台补建的那几种(`LibraryCatalogSchema.backgroundSortIndexNames`)。
    static let backgroundIndexedCriteria: Set<LibrarySongSortCriterion> = [.artist, .album, .fileName]

    /// 格式按 `displayName.compare` 的先后排名,显示名相同的同名次。
    static let formatRanks: [String: Int] = {
        let sorted = AudioFormat.allCases.sorted { $0.displayName.compare($1.displayName) == .orderedAscending }
        var ranks: [String: Int] = [:]
        var rank = 0
        var previous: AudioFormat?
        for format in sorted {
            if let previous, previous.displayName.compare(format.displayName) != .orderedSame { rank += 1 }
            ranks[format.rawValue] = rank
            previous = format
        }
        return ranks
    }()

    static let formatRankExpression: String = {
        let cases = formatRanks.sorted { $0.key < $1.key }
            .map { "WHEN '\($0.key.replacingOccurrences(of: "'", with: "''"))' THEN \($0.value)" }
            .joined(separator: " ")
        return "(CASE s.fileFormat \(cases) ELSE \(formatRanks.count + 1) END)"
    }()

    static let formatLabels: [String: String] = Dictionary(
        uniqueKeysWithValues: AudioFormat.allCases.map {
            ($0.rawValue, LibraryCollationPolicy.indexLetter(for: $0.displayName))
        }
    )

    /// 格式名次 → 分节字母的下标(`LibrarySongRowCode`):名次相同的格式显示名相同。
    static let formatRankCodes: [Int: UInt8] = Dictionary(
        formatRanks.compactMap { rawValue, rank in formatLabels[rawValue].map { (rank, sectionCode($0)) } },
        uniquingKeysWith: { first, _ in first }
    )

    /// 分节字母("A"–"Z"、"#")在 `LibraryCollationPolicy.buckets` 里的下标。
    static func sectionCode(_ label: String) -> UInt8 {
        LibraryCollationPolicy.buckets.firstIndex(of: label).map { UInt8($0) } ?? LibrarySongRowCode.noSection
    }
}

/// 「来源」排序给各个源排名用的名字(与内存排序的 `SongListSortValues.sourceNamesByID` 对应):
/// `name` 用源名(没有就是 id),Mac 的内存排序带着源名;`id` 直接用源 id,iOS 的内存排序值是空的,
/// 比的就是源 id。分节字母跟着用同一个名字。
public enum LibrarySongSourceRanking: Sendable, Hashable {
    case name
    case id
}

/// 没有索引的排序结果按 (排序, 范围, 修订号) 缓存,总行数有上限,超出按最久未用淘汰。
final class LibrarySongListCache: @unchecked Sendable {
    struct Key: Hashable {
        let order: LibrarySongSortOrder
        let scope: LibrarySongScope
        let revision: Int64
        let includesAggregates: Bool
        var sourceRanking: LibrarySongSourceRanking = .name
    }

    /// 全局行号预算(PLAN §4.3,400 万行)里给歌曲列表缓存的部分。
    static let maximumRows = 1_500_000
    private let lock = NSLock()
    private var entries: [Key: LibraryRowList] = [:]
    private var recency: [Key] = []

    func value(for key: Key) -> LibraryRowList? {
        lock.withLock {
            guard let value = entries[key] else { return nil }
            recency.removeAll { $0 == key }
            recency.append(key)
            return value
        }
    }

    func store(_ value: LibraryRowList, for key: Key) {
        lock.withLock {
            entries = entries.filter { $0.key.revision == key.revision }
            recency.removeAll { entries[$0] == nil || $0 == key }
            entries[key] = value
            recency.append(key)
            var total = entries.values.reduce(0) { $0 + $1.count }
            while total > Self.maximumRows, recency.count > 1 {
                let evicted = recency.removeFirst()
                total -= entries.removeValue(forKey: evicted)?.count ?? 0
            }
        }
    }

    func removeAll() {
        lock.withLock {
            entries.removeAll()
            recency.removeAll()
        }
    }
}

extension LibraryCatalog {
    /// 歌曲列表:范围内按 `order` 排好的行号、分节索引与(可选的)汇总。
    /// 在调用线程上同步执行 SQL,调用方放在主线程外。没有索引的排序结果缓存到下一次修订。
    /// `sourceRanking` 只影响「来源」排序(见 `LibrarySongSourceRanking`)。
    public func songRowList(
        order: LibrarySongSortOrder,
        scope: LibrarySongScope = .visibleMusic,
        includeAggregates: Bool = false,
        sourceRanking: LibrarySongSourceRanking = .name
    ) throws -> LibraryRowList {
        // 别的排序与源名无关:都按 `name` 记缓存键,不为同一份结果存两份。
        let ranking: LibrarySongSourceRanking = order.criterion == .source ? sourceRanking : .name
        // 有索引的排序直接扫索引,不缓存;迁移后排序索引还在后台补建时,这几种也要整表排序,先缓存。
        var indexed = LibraryCatalogSongSort.indexedCriteria.contains(order.criterion)
        if indexed, LibraryCatalogSongSort.backgroundIndexedCriteria.contains(order.criterion), try hasPendingSortIndexes() {
            indexed = false
        }
        guard !indexed else {
            return try buildSongRowList(order: order, scope: scope, includeAggregates: includeAggregates, sourceRanking: ranking).list
        }
        let revision = try self.revision()
        let key = LibrarySongListCache.Key(
            order: order, scope: scope, revision: revision, includesAggregates: includeAggregates, sourceRanking: ranking
        )
        if let cached = songListCache.value(for: key) { return cached }
        let list = try buildSongRowList(order: order, scope: scope, includeAggregates: includeAggregates, sourceRanking: ranking).list
        if list.revision == revision { songListCache.store(list, for: key) }
        return list
    }

    /// 不经缓存排一次;`ties` 是并列组的统计(测试与规模探针看)。`tieStrategy` 只在测试里指定。
    func buildSongRowList(
        order: LibrarySongSortOrder,
        scope: LibrarySongScope,
        includeAggregates: Bool,
        sourceRanking: LibrarySongSourceRanking,
        tieStrategy: LibrarySongTieOrder.Strategy = .automatic
    ) throws -> (list: LibraryRowList, ties: LibrarySongTieOrder.Statistics) {
        try reader.read { db in
            let revision = try Self.revision(in: db)
            let sources = try Row.fetchAll(db, sql: "SELECT key, id, name FROM source").map { row -> (key: Int64, label: String) in
                let id: String = row[1]
                let label = sourceRanking == .name ? (row[2] as String?) ?? id : id
                return (key: row[0] as Int64, label: label)
            }
            let (whereSQL, arguments) = try scope.whereClause(in: db)
            var rowids = ContiguousArray<Int32>()
            // 每行一个字节:分节字母与「与上一行并列」(`LibrarySongRowCode`)。分节在并列的组排好之后再算。
            var codes = ContiguousArray<UInt8>()

            let plan = LibraryCatalogSongSort.plan(
                for: order, sourceRank: Self.sourceRankExpression(sources.map { ($0.key, $0.label) })
            )
            let reversesAlbumGroups = order == .albumDescending
            let statement = try db.makeStatement(
                sql: LibraryCatalogSongSort.selectSQL(order: order, plan: plan, whereSQL: whereSQL)
            )
            try statement.setArguments(arguments)
            let ties = LibrarySongTieDetector(plan.ties, firstColumn: reversesAlbumGroups ? 4 : 2)
            let sourceCodes = Dictionary(
                sources.map { ($0.key, LibraryCatalogSongSort.sectionCode(LibraryCollationPolicy.indexLetter(for: $0.label))) },
                uniquingKeysWith: { first, _ in first }
            )
            let section = plan.section
            // 直接 `sqlite3_step`、按列取值(`LibraryCatalogRawRows`):不经 GRDB 的行对象。
            func code(_ handle: OpaquePointer?) -> UInt8 {
                var code: UInt8
                switch section {
                case .none: code = LibrarySongRowCode.noSection
                case .bucket: code = UInt8(truncatingIfNeeded: min(max(0, sqlite3_column_int64(handle, 1)), 26))
                case .format:
                    code = LibraryCatalogSongSort.formatRankCodes[Int(sqlite3_column_int64(handle, 1))] ?? LibrarySongRowCode.noSection
                case .source: code = sourceCodes[sqlite3_column_int64(handle, 1)] ?? LibrarySongRowCode.noSection
                }
                if ties.tiesWithPrevious(handle) { code |= LibrarySongRowCode.tiesWithPrevious }
                return code
            }
            if !reversesAlbumGroups {
                try LibraryCatalogRawRows.forEach(statement, in: db) { handle in
                    rowids.append(try Self.rowid32(sqlite3_column_int64(handle, 0)))
                    codes.append(code(handle))
                }
            } else {
                // 专辑降序:按升序走索引,把(专辑名, 专辑 id)相同的一组整体倒过来,组内保持升序。
                // 名字与专辑 id 按字节读(不分配);字节不同的相邻两行才按比较器的口径再判一次。
                // 一组的头一行与上一行(别的专辑)不会并列:并列的列里有专辑名与专辑 id。
                var ascending = ContiguousArray<Int32>()
                var ascendingCodes = ContiguousArray<UInt8>()
                var groupStarts = ContiguousArray<Int32>()
                let previousName = LibrarySongTieBytes()
                let previousAlbum = LibrarySongTieBytes()
                var hasPrevious = false
                try LibraryCatalogRawRows.forEach(statement, in: db) { handle in
                    let (name, nameLength) = LibrarySongTieBytes.column(handle, 2, type: SQLITE_TEXT)
                    let (album, albumLength) = LibrarySongTieBytes.column(handle, 3, type: SQLITE_TEXT)
                    let sameName = hasPrevious && previousName.equals(name, nameLength)
                    let sameAlbumBytes = hasPrevious && previousAlbum.equals(album, albumLength)
                    if hasPrevious {
                        var same = sameAlbumBytes
                            || String(decoding: UnsafeRawBufferPointer(start: album, count: albumLength), as: UTF8.self)
                                == previousAlbum.string
                        if same, !sameName {
                            same = previousName.string.localizedCompare(
                                String(decoding: UnsafeRawBufferPointer(start: name, count: nameLength), as: UTF8.self)
                            ) == .orderedSame
                        }
                        if !same { groupStarts.append(Int32(ascending.count)) }
                    } else {
                        groupStarts.append(0)
                        hasPrevious = true
                    }
                    if !sameName { previousName.set(name, nameLength) }
                    if !sameAlbumBytes { previousAlbum.set(album, albumLength) }
                    ascending.append(try Self.rowid32(sqlite3_column_int64(handle, 0)))
                    ascendingCodes.append(code(handle))
                }
                rowids.reserveCapacity(ascending.count)
                codes.reserveCapacity(ascending.count)
                var end = ascending.count
                for start in groupStarts.reversed() {
                    rowids.append(contentsOf: ascending[Int(start)..<end])
                    codes.append(contentsOf: ascendingCodes[Int(start)..<end])
                    end = Int(start)
                }
            }
            let tieStatistics = try LibrarySongTieOrder.apply(rowids: &rowids, codes: &codes, strategy: tieStrategy, in: db)
            var sectionOffsets: [String: Int] = [:]
            var seen: UInt32 = 0
            for (offset, code) in codes.enumerated() {
                let bucket = code & LibrarySongRowCode.sectionMask
                guard bucket < LibraryCollationPolicy.buckets.count, seen & (1 << UInt32(bucket)) == 0 else { continue }
                seen |= 1 << UInt32(bucket)
                sectionOffsets[LibraryCollationPolicy.buckets[Int(bucket)]] = offset
            }
            let sections = SongListSnapshotBuilder.sectionIndexEntries(from: sectionOffsets, order: order)
            let aggregates = includeAggregates ? try Self.fetchAggregates(scope, in: db) : nil
            return (list: LibraryRowList(rowids: rowids, sections: sections, revision: revision, aggregates: aggregates), ties: tieStatistics)
        }
    }

    /// 来源按显示名(没有就是 id)的本地化先后排名,同名同名次。
    static func sourceRankExpression(_ sources: [(key: Int64, label: String)]) -> String {
        guard !sources.isEmpty else { return "0" }
        let sorted = sources.sorted { $0.label.localizedCompare($1.label) == .orderedAscending }
        var cases: [String] = []
        var rank = 0
        var previous: String?
        for source in sorted {
            if let previous, previous.localizedCompare(source.label) != .orderedSame { rank += 1 }
            cases.append("WHEN \(source.key) THEN \(rank)")
            previous = source.label
        }
        return "(CASE s.sourceKey \(cases.joined(separator: " ")) ELSE \(rank + 1) END)"
    }
}
