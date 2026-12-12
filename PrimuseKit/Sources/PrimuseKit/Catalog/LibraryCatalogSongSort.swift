import Foundation
import GRDB
import SQLite3

/// 歌曲列表 15 种排序 × 升降的 SQL。键的先后与 `SongListSnapshotBuilder.isOrderedBefore`
/// 一致:本地化比较走 GRDB 内置的 `localizedCompare` / `localizedStandardCompare` 排序规则(标题是例外:读音键之后
/// 只比字节,没有本地化比较),
/// 缺值的位置与方向无关。键完全相等的行 SQL 按行号给(索引不必带上 id,倒着扫同一条索引就是降序),
/// 读出来以后按 `ties` 认出这样的组、组内按 id 重排(升序按 id 升序、降序按 id 降序),与比较器的 id 兜底一致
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
            // 读音键之后只比标题的字节(二进制,与索引 `song_k_title` 的列一字不差):没有本地化比较,
            // 键与字节都相同的行才并列(按 id 排,与 `SongListSnapshotBuilder` 一致)。
            return Plan(
                orderBy: "s.titleKey \(direction), s.title \(direction), \(rowid)",
                section: .bucket(shift: 0),
                ties: [.init(sql: "s.titleKey", comparison: .bytes), .init(sql: "s.title", comparison: .bytes)]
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
        case .genre:
            // 流派按名次排(`genreRankFunction`:范围里出现过的流派在 Swift 里按同一个 `localizedCompare` 排好):
            // SQL 只排整数,不再对整表逐行调本地化比较。名次相同 ⇔ 比较器认为相等,并列照旧按 id 排。
            let expr = LibraryCatalogSchema.genreSortExpression
            let rank = "\(genreRankFunctionName)(\(expr))"
            return Plan(orderBy: "(\(expr) IS NULL), \(rank) \(direction), \(rowid)", section: .none, ties: [value(rank)])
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

    static let genreRankFunctionName = "primuseGenreRank"

    /// 按流派排序用的 SQL 函数:这个范围里出现过的(裁过空白的)流派按 `localizedCompare`(GRDB 的 `localizedCompare`
    /// 排序规则就是它)排出的名次,比较器认为相等的同名次;没有流派是 NULL。不同的流派一般只有几十到几千个,
    /// 10 万首按流派排序从整表本地化比较的约 300 ms 降到几十毫秒。在调用方的读事务里取(与排序同一个版本)。
    static func genreRankFunction(whereSQL: String, arguments: StatementArguments, in db: Database) throws -> DatabaseFunction {
        let expr = LibraryCatalogSchema.genreSortExpression
        let genres = try String.fetchAll(
            db, sql: "SELECT DISTINCT \(expr) FROM song AS s WHERE (\(whereSQL)) AND \(expr) IS NOT NULL", arguments: arguments
        )
        var ranks: [String: Int] = [:]
        ranks.reserveCapacity(genres.count)
        var rank = 0
        var previous: String?
        for genre in genres.sorted(by: { $0.localizedCompare($1) == .orderedAscending }) {
            if let previous, previous.localizedCompare(genre) != .orderedSame { rank += 1 }
            ranks[genre] = rank
            previous = genre
        }
        let lookup = ranks
        return DatabaseFunction(genreRankFunctionName, argumentCount: 1, pure: true) { values in
            guard let genre = String.fromDatabaseValue(values[0]), let rank = lookup[genre] else { return nil }
            return rank
        }
    }

    /// 有覆盖索引的排序;其余的结果进 `LibraryCatalog` 的结果缓存。
    static let indexedCriteria: Set<LibrarySongSortCriterion> = [.title, .artist, .album, .dateAdded, .fileName]
    /// 会在迁移后或系统、语言变了之后由后台补建的那几种,以及各自的覆盖索引。标题的是二进制键索引
    /// (`LibraryCatalogSchema.keyedTitleIndexName`,不受系统与语言影响),其余是本地化索引
    /// (`LibraryCatalogSchema.localizedIndexes`)。索引不在时这几种整表排序。
    static let sortIndexNameByCriterion: [LibrarySongSortCriterion: String] = [
        .title: LibraryCatalogSchema.keyedTitleIndexName, .artist: "song_sort_artist", .album: "song_sort_album",
        .fileName: "song_sort_fileName",
    ]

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
        // 有索引的排序直接扫索引,不缓存;迁移后、系统或语言变了之后排序索引还在后台补建时,这几种也要整表排序,先缓存。
        var indexed = LibraryCatalogSongSort.indexedCriteria.contains(order.criterion)
        if indexed, let indexName = LibraryCatalogSongSort.sortIndexNameByCriterion[order.criterion],
           try !sortIndexIsAvailable(named: indexName) {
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
            let genreRanks = order.criterion == .genre
                ? try LibraryCatalogSongSort.genreRankFunction(whereSQL: whereSQL, arguments: arguments, in: db) : nil
            if let genreRanks { db.add(function: genreRanks) }
            defer { if let genreRanks { db.remove(function: genreRanks) } }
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
            // 并列的组按 id 跟着方向排(降序正好是升序倒过来);专辑组内永远按曲号与 id 升序。
            let tieStatistics = try LibrarySongTieOrder.apply(
                rowids: &rowids, codes: &codes, strategy: tieStrategy,
                idsDescending: !order.isAscending && order.criterion != .album, in: db
            )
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

    /// 超过整首物化上限的大文件夹按流派排序：仅分段读取 `(rowid, id, genre)`，空流派排后、同流派按 `id`(跟着方向)。
    public func folderGenreOrdered(
        in nodeID: LibraryFolderNodeID,
        scope: LibraryFolderCatalogSongOrder.Scope,
        index: LibraryFolderIndex,
        ascending: Bool,
        isCancelled: () -> Bool = { false }
    ) throws -> LibraryFolderCatalogSongOrder.Ordered {
        let rowids = try LibraryFolderCatalogSongOrder.rowids(
            in: nodeID, scope: scope, index: index, catalog: self, isCancelled: isCancelled
        )
        struct GenreEntry {
            let rowid: Int32
            let id: String
            let genre: String?
        }
        var entries: [GenreEntry] = []
        entries.reserveCapacity(rowids.count)
        var start = 0
        let chunkSize = LibraryFolderCatalogSongOrder.chunkSize
        while start < rowids.count {
            if isCancelled() { throw CancellationError() }
            let end = min(rowids.count, start + chunkSize)
            let chunk = Array(rowids[start..<end])
            var byRowid: [Int32: (id: String, genre: String?)] = [:]
            byRowid.reserveCapacity(chunk.count)
            try reader.read { db in
                let rows = try Row.fetchCursor(
                    db,
                    sql: "SELECT rowid, id, genre FROM song WHERE rowid IN (\(Self.placeholders(chunk.count)))",
                    arguments: StatementArguments(chunk.map(Int64.init))
                )
                while let row = try rows.next() {
                    let rowid = try Self.rowid32(row[0])
                    byRowid[rowid] = (row[1] as String, LibraryCatalogSchema.sortGenre(row[2] as String?))
                }
            }
            for rowid in chunk {
                if let record = byRowid[rowid] {
                    entries.append(GenreEntry(rowid: rowid, id: record.id, genre: record.genre))
                }
            }
            start = end
        }
        if isCancelled() { throw CancellationError() }
        entries.sort { lhs, rhs in
            switch (lhs.genre, rhs.genre) {
            case let (left?, right?):
                let cmp = left.localizedCompare(right)
                if cmp == .orderedSame { return ascending ? lhs.id < rhs.id : rhs.id < lhs.id }
                return ascending ? cmp == .orderedAscending : cmp == .orderedDescending
            case (_?, nil):
                return true
            case (nil, _?):
                return false
            case (nil, nil):
                return ascending ? lhs.id < rhs.id : rhs.id < lhs.id
            }
        }
        return LibraryFolderCatalogSongOrder.Ordered(
            ids: entries.map(\.id),
            rowids: ContiguousArray(entries.map(\.rowid))
        )
    }
}

/// 智能歌单「文件目录 (`directory`)」过滤规则的路径提取、规范化与目录游标查询。
public enum SmartPlaylistIntegerSQLColumn: String, Sendable {
    case year, discNumber, fileSize, bitRate, sampleRate
}

public enum SmartPlaylistNonEmptySQLColumn: String, Sendable {
    case albumTitle, albumArtistName, genre
}

/// 顶层确定性正交 `AND` 规则可下推到 `song` 表 SQL 预筛的条件（`OR` 分支与否定组绝不下推）。
public enum SmartPlaylistSQLPrefilter: Sendable, Equatable {
    case contradiction
    case integerColumn(SmartPlaylistIntegerSQLColumn, SmartPlaylistOperator, Int, Int)
    case nonEmptyTextColumn(SmartPlaylistNonEmptySQLColumn)
    case idSubset([String])
}

extension SmartPlaylistCompiledFilter {
    /// 仅提取顶层确定性正交 `AND` 链上的 `directory` 规则，绝不从 `OR` 分支或排除组提取。
    public var requiredDirectoryRules: [(op: SmartPlaylistOperator, normalizedTarget: String)] {
        guard groupCombinator == .and else { return [] }
        var required: [(op: SmartPlaylistOperator, normalizedTarget: String)] = []
        for group in activeGroups {
            collectDeterministicRules(in: group) { rule in
                if rule.field == .directory, case .string(let target) = rule.matcher {
                    required.append((rule.op, target))
                }
            }
        }
        return required
    }

    /// 仅提取顶层确定性正交 `AND` 链上可安全下推至 SQLite `song` 表的预筛条件。
    public var sqlPrefilters: [SmartPlaylistSQLPrefilter] {
        guard groupCombinator == .and else { return [] }
        var filters: [SmartPlaylistSQLPrefilter] = []
        for group in activeGroups {
            collectDeterministicRules(in: group) { rule in
                if let prefilter = Self.sqlPrefilter(for: rule) { filters.append(prefilter) }
            }
        }
        return filters
    }

    private func collectDeterministicRules(in group: CompiledGroup, visit: (CompiledRule) -> Void) {
        guard !group.isExcluded, group.combinator == .and else { return }
        for rule in group.rules { visit(rule) }
        for subgroup in group.subgroups { collectDeterministicRules(in: subgroup, visit: visit) }
    }

    private static func sqlPrefilter(for rule: CompiledRule) -> SmartPlaylistSQLPrefilter? {
        if case .never = rule.matcher { return .contradiction }
        let intColumn: SmartPlaylistIntegerSQLColumn? = switch rule.field {
        case .year: .year
        case .discNumber: .discNumber
        case .fileSize: .fileSize
        case .bitRate: .bitRate
        case .sampleRate: .sampleRate
        default: nil
        }
        if let intColumn {
            switch rule.matcher {
            case .intValue(let v): return .integerColumn(intColumn, rule.op, v, v)
            case .intRange(let lo, let hi): return .integerColumn(intColumn, .between, lo, hi)
            default: return nil
            }
        }
        if (rule.op == .equals || rule.op == .contains),
           case .string(let target) = rule.matcher, !target.isEmpty {
            switch rule.field {
            case .albumTitle: return .nonEmptyTextColumn(.albumTitle)
            case .albumArtist: return .nonEmptyTextColumn(.albumArtistName)
            case .genre: return .nonEmptyTextColumn(.genre)
            default: break
            }
        }
        switch rule.matcher {
        case .favoriteMembers(let expected, let members) where expected:
            if members.isEmpty { return .contradiction }
            if members.count <= 500, !members.contains(where: { $0.utf8.contains(0) }) {
                return .idSubset(members.sorted())
            }
        case .playlistMembers(let members) where rule.op == .equals:
            if members.isEmpty { return .contradiction }
            if members.count <= 500, !members.contains(where: { $0.utf8.contains(0) }) {
                return .idSubset(members.sorted())
            }
        default: break
        }
        return nil
    }
}

public enum SmartPlaylistDirectoryPolicy {
    /// 将规则值或提取出的目录路径统一规范化：
    /// - 反斜杠转 `/`、折叠连续 `/`、去首尾空白；
    /// - 根目录保留 `"/"`，其余目录去掉首尾 `/`，并转为小写做大小写不敏感比较。
    public static func normalizedTarget(_ rawValue: String) -> String {
        var value = rawValue
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\\", with: "/")
        while value.contains("//") {
            value = value.replacingOccurrences(of: "//", with: "/")
        }
        guard !value.isEmpty else { return "" }
        if value == "/" { return "/" }
        while value.hasPrefix("/") { value.removeFirst() }
        while value.hasSuffix("/") { value.removeLast() }
        return value.isEmpty ? "/" : value.lowercased()
    }

    public static func candidateDirectories(
        for song: Song,
        inferenceDirectory: String? = nil
    ) -> [String] {
        candidateDirectories(
            filePath: song.filePath,
            serverFilePath: song.serverFilePath,
            inferenceDirectory: inferenceDirectory,
            sourceID: song.sourceID
        )
    }

    public static func candidateDirectories(
        filePath: String,
        serverFilePath: String? = nil,
        inferenceDirectory: String? = nil,
        sourceID: String
    ) -> [String] {
        guard sourceID != AppleMusicLibraryIdentity.sourceID else { return [] }
        var candidates: [String] = []
        func appendNormalized(_ directory: String) {
            let normalized = normalizedTarget(directory)
            guard !normalized.isEmpty, !candidates.contains(normalized) else { return }
            candidates.append(normalized)
        }
        func appendParentDirectories(ofFilePath rawPath: String) {
            let cleaned = cleanedFilePath(rawPath, sourceID: sourceID)
            guard let cleaned, cleaned.contains("/") else { return }
            let parent = AlbumArtistInferencePolicy.directory(ofPath: cleaned)
            guard !parent.isEmpty else { return }
            appendNormalized(parent)
            if let homeRelative = homeRelativeDirectory(parent) {
                appendNormalized(homeRelative)
            }
        }

        if let providerPath = SongPathPresentationPolicy.providerPath(serverFilePath) {
            appendParentDirectories(ofFilePath: providerPath)
        }
        appendParentDirectories(ofFilePath: filePath)
        if let inferenceDirectory, !inferenceDirectory.isEmpty,
           inferenceDirectory.contains("/") || !candidates.isEmpty || looksLikeReadableFolderName(inferenceDirectory) {
            appendNormalized(inferenceDirectory)
        }
        return candidates
    }

    public static func matches(
        song: Song,
        inferenceDirectory: String? = nil,
        op: SmartPlaylistOperator,
        normalizedTarget target: String
    ) -> Bool {
        matches(
            candidates: candidateDirectories(for: song, inferenceDirectory: inferenceDirectory),
            op: op,
            normalizedTarget: target
        )
    }

    public static func matches(
        candidates: [String],
        op: SmartPlaylistOperator,
        normalizedTarget target: String
    ) -> Bool {
        let values = candidates.isEmpty ? [""] : candidates
        switch op {
        case .equals:
            return values.contains { $0 == target }
        case .notEquals:
            return values.allSatisfy { $0 != target }
        case .contains:
            guard !target.isEmpty else { return false }
            return values.contains { $0.contains(target) }
        case .notContains:
            guard !target.isEmpty else { return true }
            return values.allSatisfy { !$0.contains(target) }
        default:
            return false
        }
    }

    private static func cleanedFilePath(_ rawPath: String, sourceID: String) -> String? {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let lowered = trimmed.lowercased()
        guard !lowered.hasPrefix("apple-music:"), !lowered.hasPrefix("data:") else { return nil }

        if trimmed.hasPrefix("nfs::") {
            return SongPathPresentationPolicy.displayPath(filePath: trimmed, sourceID: sourceID)
        }

        let withoutQuery = stripQueryAndFragment(trimmed)
        var path: String
        if looksLikeWindowsDrivePath(withoutQuery) {
            path = withoutQuery.replacingOccurrences(of: "\\", with: "/")
        } else if (trimmed.contains("://") || lowered.hasPrefix("file:")),
                  let components = URLComponents(string: trimmed),
                  components.scheme != nil {
            path = components.percentEncodedPath.removingPercentEncoding ?? components.percentEncodedPath
        } else {
            path = (withoutQuery.removingPercentEncoding ?? withoutQuery)
                .replacingOccurrences(of: "\\", with: "/")
        }

        while path.contains("//") {
            path = path.replacingOccurrences(of: "//", with: "/")
        }
        if (path.contains("/Containers/") || path.hasPrefix("/private/var/mobile/")),
           let range = path.range(of: "/Documents/") {
            path = "Documents/" + path[range.upperBound...]
        }
        return path.isEmpty ? nil : path
    }

    private static func stripQueryAndFragment(_ value: String) -> String {
        let cut = [value.firstIndex(of: "?"), value.firstIndex(of: "#")].compactMap { $0 }.min()
        return cut.map { String(value[..<$0]) } ?? value
    }

    private static func looksLikeWindowsDrivePath(_ value: String) -> Bool {
        guard value.count >= 3 else { return false }
        let prefix = Array(value.prefix(3))
        return prefix[0].isLetter && prefix[1] == ":" && (prefix[2] == "/" || prefix[2] == "\\")
    }

    private static func homeRelativeDirectory(_ directory: String) -> String? {
        let parts = directory.split(separator: "/", omittingEmptySubsequences: true)
        guard parts.count >= 2, parts[0] == "Users" || parts[0] == "home" else { return nil }
        if parts.count == 2 { return "~" }
        return "~/" + parts.dropFirst(2).joined(separator: "/")
    }

    /// 排除云盘纯随机长哈希 ID（无 `/` 且长度 >= 20 的纯十六进制/Base64 串），保留真实文件夹名或相对目录。
    private static func looksLikeReadableFolderName(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if trimmed.count >= 20,
           trimmed.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_" }) {
            return false
        }
        return true
    }
}

extension LibraryCatalog {
    /// 按智能歌单 `directory` 规则直接扫描目录表的轻量路径列并返回匹配行号，不物化 `[Song]`。
    public func matchingDirectorySongRowids(
        op: SmartPlaylistOperator,
        value: String,
        scope: LibrarySongScope = .visible,
        excludedSourceID: String? = nil
    ) throws -> ContiguousArray<Int32> {
        let target = SmartPlaylistDirectoryPolicy.normalizedTarget(value)
        return try reader.read { db in
            let (whereSQL, arguments) = try smartPlaylistWhereClause(
                scope: scope,
                excludedSourceID: excludedSourceID,
                in: db
            )
            var matched = ContiguousArray<Int32>()
            let cursor = try Row.fetchCursor(
                db,
                sql: """
                    SELECT s.rowid, source.id, s.filePath, s.serverFilePath, s.inferenceDirectory
                    FROM song s JOIN source ON source.key = s.sourceKey
                    WHERE \(whereSQL) ORDER BY s.rowid
                    """,
                arguments: arguments
            )
            while let row = try cursor.next() {
                let candidates = SmartPlaylistDirectoryPolicy.candidateDirectories(
                    filePath: row[2] as String,
                    serverFilePath: row[3] as String?,
                    inferenceDirectory: row[4] as String?,
                    sourceID: row[1] as String
                )
                if SmartPlaylistDirectoryPolicy.matches(candidates: candidates, op: op, normalizedTarget: target) {
                    matched.append(try Self.rowid32(row[0]))
                }
            }
            return matched
        }
    }

    /// 流式遍历智能歌单候选歌曲：
    /// - `excludedSourceID` 与顶层确定性 `AND` 列条件在 SQL 层直接预筛（`OR` 分支与排除子组不参与预筛）；
    /// - 顶层确定性 `directory` 规则在解码整行 `Song` 前先用轻量路径列过滤，不物化全库 `[Song]`。
    public func forEachSmartPlaylistCandidate(
        _ scope: LibrarySongScope = .visible,
        excludedSourceID: String? = nil,
        requiredDirectoryRules: [(op: SmartPlaylistOperator, normalizedTarget: String)] = [],
        sqlPrefilters: [SmartPlaylistSQLPrefilter] = [],
        _ body: (_ song: Song, _ inferenceDirectory: String?) throws -> Bool
    ) throws {
        if sqlPrefilters.contains(.contradiction) { return }
        try reader.read { db in
            let (whereSQL, arguments) = try smartPlaylistWhereClause(
                scope: scope,
                excludedSourceID: excludedSourceID,
                sqlPrefilters: sqlPrefilters,
                in: db
            )
            let inferenceColumnIndex = LibraryCatalogSongCodec.Column.extra + 1
            let cursor = try Row.fetchCursor(
                db,
                sql: """
                    SELECT \(LibraryCatalogSongCodec.selectColumns.replacingOccurrences(of: "song.", with: "s.")), s.inferenceDirectory
                    FROM song s JOIN source ON source.key = s.sourceKey
                    WHERE \(whereSQL) ORDER BY s.rowid
                    """,
                arguments: arguments
            )
            while let row = try cursor.next() {
                let inferenceDirectory = row[inferenceColumnIndex] as String?
                if !requiredDirectoryRules.isEmpty {
                    let candidates = SmartPlaylistDirectoryPolicy.candidateDirectories(
                        filePath: row[LibraryCatalogSongCodec.Column.filePath] as String,
                        serverFilePath: row[LibraryCatalogSongCodec.Column.serverFilePath] as String?,
                        inferenceDirectory: inferenceDirectory,
                        sourceID: row[LibraryCatalogSongCodec.Column.sourceID] as String
                    )
                    let passesDirectory = requiredDirectoryRules.allSatisfy {
                        SmartPlaylistDirectoryPolicy.matches(
                            candidates: candidates,
                            op: $0.op,
                            normalizedTarget: $0.normalizedTarget
                        )
                    }
                    guard passesDirectory else { continue }
                }
                guard try body(try LibraryCatalogSongCodec.decode(row), inferenceDirectory) else { return }
            }
        }
    }

    /// 按智能歌单递归规则树在目录游标上流式匹配并返回命中的歌曲 ID（按目录行号顺序，不物化全库 `[Song]`）。
    public func matchingSmartPlaylistSongIDs(
        _ smart: SmartPlaylist,
        context: SmartPlaylistEvaluationContext = .init(),
        scope: LibrarySongScope = .visible,
        excludedSourceID: String? = nil
    ) throws -> [String] {
        let filter = SmartPlaylistCompiledFilter.compile(smart, context: context)
        var matched: [String] = []
        try forEachSmartPlaylistCandidate(
            scope,
            excludedSourceID: excludedSourceID,
            requiredDirectoryRules: filter.requiredDirectoryRules,
            sqlPrefilters: filter.sqlPrefilters
        ) { song, inferenceDirectory in
            if filter.matches(song: song, inferenceDirectory: inferenceDirectory) {
                matched.append(song.id)
            }
            return true
        }
        return matched
    }

    private func smartPlaylistWhereClause(
        scope: LibrarySongScope,
        excludedSourceID: String?,
        sqlPrefilters: [SmartPlaylistSQLPrefilter] = [],
        in db: Database
    ) throws -> (String, StatementArguments) {
        var (whereSQL, arguments) = try scope.whereClause(in: db)
        if let excludedSourceID,
           let excludedKey = try Int64.fetchOne(db, sql: "SELECT key FROM source WHERE id = ?", arguments: [excludedSourceID]) {
            whereSQL += " AND s.sourceKey != ?"
            arguments += [excludedKey]
        }
        appendSmartPlaylistPrefilters(sqlPrefilters, to: &whereSQL, arguments: &arguments)
        return (whereSQL, arguments)
    }

    /// 把智能歌单的 SQL 预筛条件接到歌曲表(别名 `s`)的 `WHERE` 后面。环境音规则的预览(`ambientRulePreview`)也用它。
    func appendSmartPlaylistPrefilters(
        _ sqlPrefilters: [SmartPlaylistSQLPrefilter],
        to whereSQL: inout String,
        arguments: inout StatementArguments
    ) {
        for prefilter in sqlPrefilters {
            switch prefilter {
            case .contradiction:
                whereSQL += " AND 1 = 0"
            case .integerColumn(let column, let op, let lo, let hi):
                let expr = "COALESCE(s.\(column.rawValue), 0)"
                switch op {
                case .equals:
                    whereSQL += " AND \(expr) = ?"
                    arguments += [lo]
                case .notEquals:
                    whereSQL += " AND \(expr) != ?"
                    arguments += [lo]
                case .greaterThan:
                    whereSQL += " AND \(expr) > ?"
                    arguments += [lo]
                case .lessThan:
                    whereSQL += " AND \(expr) < ?"
                    arguments += [lo]
                case .between:
                    whereSQL += " AND \(expr) >= ? AND \(expr) <= ?"
                    arguments += [lo, hi]
                default:
                    break
                }
            case .nonEmptyTextColumn(let column):
                whereSQL += " AND s.\(column.rawValue) IS NOT NULL AND s.\(column.rawValue) != ''"
            case .idSubset(let ids):
                guard !ids.isEmpty else {
                    whereSQL += " AND 1 = 0"
                    continue
                }
                whereSQL += " AND s.id IN (\(Self.placeholders(ids.count)))"
                arguments += StatementArguments(ids)
            }
        }
    }
}
