import Foundation
import GRDB
import SQLite3

// 歌曲列表里键完全相等的行(比较器判「一样」、最后按 id 兜底的那一组)在目录上怎样认出来、怎样按 id 排。
//
// SQL 仍按 (键, 行号) 给行:排序索引不带 id(带上 64 字节的 id 五条索引在 50 万首时要多 160 MB),降序照旧
// 倒着扫同一条索引。读的时候顺手比一比相邻两行的键列(都在覆盖索引里,不回表),连着相等的几行就是一组;
// 读完再把每组按 id 的 Swift 先后重排(升序按 id 升序、降序按 id 降序,与 `SongListSnapshotBuilder.isOrderedBefore` 一致;
// 专辑排序例外,组内永远按 id 升序)。
// 整份行号一次给全,分页就是在这份列表上切片,组跨页也不会重复或漏行。

/// 一列键怎样判「相等」:与 ORDER BY 里那一项的比较口径一致。
enum LibrarySongTieComparison: Sendable, Equatable {
    /// 数值或 NULL,按 SQLite 的数值比较(整数与实数按值比)。
    case value
    /// 文本 / BLOB 按字节。`localizedStandardCompare` 带强制定序(不同的字串从不判等,包括组合字符的两种写法),
    /// 读音键是 BLOB,都走这条。
    case bytes
    /// `localizedCompare`:字节相同,或字节不同而比较器判等(全半角、组合字符、可忽略的控制字符)。
    case localized
    /// Swift 的 `==`(GRDB 的 `unicodeCompare`):字节相同;两边都是 ASCII 时字节不同就不等,否则比规范等价。
    case unicode
}

/// 判并列要读的一列:SQL 表达式(要与覆盖索引里的写法一字不差,才直接读索引)与比较口径。
struct LibrarySongTieColumn: Sendable, Equatable {
    let sql: String
    let comparison: LibrarySongTieComparison
}

/// 上一行一列文本 / BLOB 的拷贝:自管的一块内存,`memcpy` 进出。未优化编译里往 `[UInt8]` 逐字节追加、
/// 数组里套数组的写入每行要一两微秒,比读索引本身还贵。
final class LibrarySongTieBytes {
    private var storage: UnsafeMutableRawPointer?
    private var capacity = 0
    private(set) var count = 0
    var isNull = true

    deinit { free(storage) }

    func equals(_ bytes: UnsafeRawPointer?, _ length: Int) -> Bool {
        guard length == count else { return false }
        guard length > 0, let storage, let bytes else { return true }
        return memcmp(storage, bytes, length) == 0
    }

    func set(_ bytes: UnsafeRawPointer?, _ length: Int) {
        if length > capacity {
            capacity = max(length, capacity * 2, 64)
            storage = realloc(storage, capacity)
        }
        if length > 0, let storage, let bytes { memcpy(storage, bytes, length) }
        count = length
    }

    var string: String { String(decoding: UnsafeRawBufferPointer(start: storage, count: count), as: UTF8.self) }

    var isASCII: Bool { UnsafeRawBufferPointer(start: storage, count: count).allSatisfy { $0 < 0x80 } }

    /// 语句当前行第 `column` 列的文本 / BLOB 字节(指针在下一次 `sqlite3_step` 之前有效)。
    static func column(_ handle: OpaquePointer?, _ column: Int32, type: Int32) -> (UnsafeRawPointer?, Int) {
        let pointer: UnsafeRawPointer? = type == SQLITE_BLOB
            ? sqlite3_column_blob(handle, column)
            : sqlite3_column_text(handle, column).map { UnsafeRawPointer($0) }
        return (pointer, Int(sqlite3_column_bytes(handle, column)))
    }

    static func isASCII(_ bytes: UnsafeRawPointer?, _ length: Int) -> Bool {
        UnsafeRawBufferPointer(start: bytes, count: length).allSatisfy { $0 < 0x80 }
    }
}

/// 逐行比较相邻两行的键列。文本只比字节(不分配),字节不同又要按比较器判的那几列,等别的列都相等了才调比较器。
/// 每列的状态是一个对象,数组本身只读:逐行只改对象的字段,不触发数组的写时复制检查。
final class LibrarySongTieDetector {
    private final class Column {
        let index: Int32
        let comparison: LibrarySongTieComparison
        /// 按值比的列(逐行要问,预先算好,不在热循环里比枚举)。
        let isValue: Bool
        var type: Int32 = SQLITE_NULL
        var integer: Int64 = 0
        var real: Double = 0
        let bytes = LibrarySongTieBytes()
        var pending = false

        init(index: Int32, comparison: LibrarySongTieComparison) {
            self.index = index
            self.comparison = comparison
            isValue = comparison == .value
        }
    }

    private let columns: [Column]
    private var hasPrevious = false

    init(_ columns: [LibrarySongTieColumn], firstColumn: Int32) {
        self.columns = columns.enumerated().map { Column(index: firstColumn + Int32($0.offset), comparison: $0.element.comparison) }
    }

    /// 当前这一行(语句刚走到的那一行)与上一行键完全相等吗。第一行总是 false。
    func tiesWithPrevious(_ handle: OpaquePointer?) -> Bool {
        guard !columns.isEmpty else { return false }
        let first = !hasPrevious
        hasPrevious = true
        var differs = first
        var pending = false
        for column in columns {
            let type = sqlite3_column_type(handle, column.index)
            if column.isValue, type == SQLITE_INTEGER || type == SQLITE_FLOAT || type == SQLITE_NULL {
                if type == SQLITE_INTEGER {
                    let value = sqlite3_column_int64(handle, column.index)
                    if !differs, !(column.type == SQLITE_INTEGER ? column.integer == value
                                    : column.type == SQLITE_FLOAT && column.real == Double(value)) {
                        differs = true
                    }
                    column.integer = value
                } else if type == SQLITE_FLOAT {
                    let value = sqlite3_column_double(handle, column.index)
                    if !differs, !(column.type == SQLITE_FLOAT ? column.real == value
                                    : column.type == SQLITE_INTEGER && Double(column.integer) == value) {
                        differs = true
                    }
                    column.real = value
                } else if column.type != SQLITE_NULL {
                    differs = true
                }
                column.type = type
                continue
            }
            let isNull = type == SQLITE_NULL
            let (bytes, length) = LibrarySongTieBytes.column(handle, column.index, type: type)
            if !first, isNull == column.bytes.isNull, column.bytes.equals(bytes, length) { continue }
            if differs || isNull || column.bytes.isNull {
                differs = true
            } else {
                switch column.comparison {
                case .bytes, .value:
                    differs = true
                case .unicode where column.bytes.isASCII && LibrarySongTieBytes.isASCII(bytes, length):
                    differs = true
                case .localized, .unicode:
                    // 先不覆盖上一行的值:别的列都相等时再拿两边比。
                    column.pending = true
                    pending = true
                    continue
                }
            }
            column.bytes.isNull = isNull
            column.bytes.set(bytes, length)
        }
        if pending {
            for column in columns where column.pending {
                column.pending = false
                let (bytes, length) = LibrarySongTieBytes.column(handle, column.index, type: SQLITE_TEXT)
                if !differs {
                    let current = String(decoding: UnsafeRawBufferPointer(start: bytes, count: length), as: UTF8.self)
                    let same = column.comparison == .localized
                        ? column.bytes.string.localizedCompare(current) == .orderedSame
                        : column.bytes.string == current
                    if !same { differs = true }
                }
                column.bytes.isNull = false
                column.bytes.set(bytes, length)
            }
        }
        return !differs
    }
}

/// 逐行走一句已绑好参数的查询:直接 `sqlite3_step`,不经 GRDB 的游标(未优化编译里那一层每行比读索引还贵)。
enum LibraryCatalogRawRows {
    static func forEach(_ statement: Statement, in db: Database, _ body: (OpaquePointer?) throws -> Void) throws {
        let handle = statement.sqliteStatement
        defer { sqlite3_reset(handle) }
        while true {
            let code = sqlite3_step(handle)
            if code == SQLITE_DONE { return }
            guard code == SQLITE_ROW else {
                throw DatabaseError(
                    resultCode: ResultCode(rawValue: code),
                    message: String(cString: sqlite3_errmsg(db.sqliteConnection)),
                    sql: statement.sql
                )
            }
            try body(handle)
        }
    }
}

/// 每行一个字节:低 5 位是分节字母的下标(0–26,`LibraryCollationPolicy.buckets`;31 = 不分节),第 7 位 = 与上一行并列。
enum LibrarySongRowCode {
    static let noSection: UInt8 = 31
    static let tiesWithPrevious: UInt8 = 0x80
    static let sectionMask: UInt8 = 0x1F
}

/// 把并列的组按 id 排好。
enum LibrarySongTieOrder {
    /// 组里的 id 怎么拿:并列的行少时按行号点查 id(读的行数 = 并列的行数);多时走一遍 id 索引
    /// (整库每行一步,按 id 的字节先后把各组的行号依次填回各组的位置,不用排序)。
    enum Strategy: Sendable {
        case automatic
        case pointReads
        case idIndexScan
    }

    struct Statistics: Sendable, Equatable {
        var groups = 0
        var tiedRows = 0
        var usedIDIndexScan = false
    }

    /// 点查一行(分块 IN、取 id 文本)约是走一步 id 索引的这么多倍(规模夹具上量的,见 P3-design 20ac)。
    static let pointReadCostInScanSteps = 6
    /// 点查时一次在内存里放的 id 至多这么多个(按组凑批,一组超过这个数时那一组单独一批)。
    static let pointReadBatch = 2_048

    /// `codes` 里第 7 位连着为 1 的行与它前一行是一组;每组按 id 的 Swift 先后重排(`idsDescending` 时倒过来),
    /// `codes` 的分节位跟着行走。返回后第 7 位全清掉。在调用方的读事务里执行(组内的行与 id 索引出自同一个版本)。
    static func apply(
        rowids: inout ContiguousArray<Int32>,
        codes: inout ContiguousArray<UInt8>,
        strategy: Strategy,
        idsDescending: Bool = false,
        in db: Database
    ) throws -> Statistics {
        var starts = ContiguousArray<Int32>()
        var ends = ContiguousArray<Int32>()
        var tiedRows = 0
        var maximumRowid: Int32 = 0
        var index = 1
        while index < codes.count {
            guard codes[index] & LibrarySongRowCode.tiesWithPrevious != 0 else {
                index += 1
                continue
            }
            let start = index - 1
            while index < codes.count, codes[index] & LibrarySongRowCode.tiesWithPrevious != 0 { index += 1 }
            starts.append(Int32(start))
            ends.append(Int32(index))
            tiedRows += index - start
            for position in start..<index { maximumRowid = max(maximumRowid, rowids[position]) }
        }
        var statistics = Statistics(groups: starts.count, tiedRows: tiedRows)
        guard !starts.isEmpty else { return statistics }
        for position in codes.indices { codes[position] &= LibrarySongRowCode.sectionMask }

        let scans: Bool
        switch strategy {
        case .pointReads: scans = false
        case .idIndexScan: scans = true
        case .automatic:
            let catalogRows = try Int.fetchOne(db, sql: "SELECT max(rowid) FROM song") ?? 0
            scans = tiedRows * pointReadCostInScanSteps > catalogRows
        }
        statistics.usedIDIndexScan = scans
        if scans {
            try placeByIDIndex(
                rowids: &rowids, codes: &codes, starts: starts, ends: ends, maximumRowid: maximumRowid, in: db
            )
        } else {
            try sortByPointReads(rowids: &rowids, codes: &codes, groups: Array(zip(starts, ends)), in: db)
        }
        if idsDescending {
            // 两种取法都先排成 id 升序;降序列表里每组整体倒过来(组内键都相同,分节位一样)。
            for (start, end) in zip(starts, ends) {
                rowids[Int(start)..<Int(end)].reverse()
                codes[Int(start)..<Int(end)].reverse()
            }
        }
        return statistics
    }

    /// 按行号取各组的 id,用 Swift 的 `<` 排(非 NFC 的 id 也与比较器一致)。按组凑批,批内的 id 才在内存里。
    private static func sortByPointReads(
        rowids: inout ContiguousArray<Int32>,
        codes: inout ContiguousArray<UInt8>,
        groups: [(Int32, Int32)],
        in db: Database
    ) throws {
        var batch: [(Int32, Int32)] = []
        var batchRows = 0
        func flush() throws {
            guard !batch.isEmpty else { return }
            var members: [Int32] = []
            members.reserveCapacity(batchRows)
            for (start, end) in batch { members.append(contentsOf: rowids[Int(start)..<Int(end)]) }
            var idByRowid: [Int32: String] = [:]
            idByRowid.reserveCapacity(members.count)
            for chunk in LibraryCatalog.chunks(of: members) {
                let rows = try Row.fetchCursor(
                    db,
                    sql: "SELECT rowid, id FROM song WHERE rowid IN (\(LibraryCatalog.placeholders(chunk.count)))",
                    arguments: StatementArguments(chunk.map(Int64.init))
                )
                while let row = try rows.next() {
                    idByRowid[try LibraryCatalog.rowid32(row[0])] = row[1]
                }
            }
            for (start, end) in batch {
                let range = Int(start)..<Int(end)
                let sorted = range.map { (rowid: rowids[$0], code: codes[$0]) }.sorted { lhs, rhs in
                    (idByRowid[lhs.rowid] ?? "") < (idByRowid[rhs.rowid] ?? "")
                }
                for (offset, member) in zip(range, sorted) {
                    rowids[offset] = member.rowid
                    codes[offset] = member.code
                }
            }
            batch.removeAll(keepingCapacity: true)
            batchRows = 0
        }
        for group in groups {
            let count = Int(group.1 - group.0)
            if batchRows + count > pointReadBatch { try flush() }
            batch.append(group)
            batchRows += count
        }
        try flush()
    }

    /// 走一遍 `song_id`(覆盖索引,按 id 的字节先后):属于某组的行号依次填进那一组的下一个位置。
    /// 组里有非 ASCII 的 id 时字节先后可能与 Swift 的先后不同(如非 NFC 的写法),那几组再按点查排一遍
    /// (是否 ASCII 由 SQL 判:字符数小于字节数)。
    private static func placeByIDIndex(
        rowids: inout ContiguousArray<Int32>,
        codes: inout ContiguousArray<UInt8>,
        starts: ContiguousArray<Int32>,
        ends: ContiguousArray<Int32>,
        maximumRowid: Int32,
        in db: Database
    ) throws {
        // 行号 → 组号与分节位(只填并列的行;每个行号 5 个字节,用完就丢)。
        var groupOf = ContiguousArray<Int32>(repeating: -1, count: Int(maximumRowid) + 1)
        var codeOf = ContiguousArray<UInt8>(repeating: 0, count: Int(maximumRowid) + 1)
        for group in starts.indices {
            for position in Int(starts[group])..<Int(ends[group]) {
                groupOf[Int(rowids[position])] = Int32(group)
                codeOf[Int(rowids[position])] = codes[position]
            }
        }
        var next = starts
        var nonASCII = Set<Int32>()
        let statement = try db.makeStatement(sql: "SELECT rowid, length(id) < length(CAST(id AS BLOB)) FROM song ORDER BY id")
        try groupOf.withUnsafeBufferPointer { groupOf in
            try codeOf.withUnsafeBufferPointer { codeOf in
                try next.withUnsafeMutableBufferPointer { next in
                    try ends.withUnsafeBufferPointer { ends in
                        try rowids.withUnsafeMutableBufferPointer { rowids in
                            try codes.withUnsafeMutableBufferPointer { codes in
                                try LibraryCatalogRawRows.forEach(statement, in: db) { handle in
                                    let rowid = sqlite3_column_int64(handle, 0)
                                    guard rowid > 0, rowid <= Int64(maximumRowid) else { return }
                                    let group = Int(groupOf[Int(rowid)])
                                    guard group >= 0 else { return }
                                    let position = Int(next[group])
                                    guard position < Int(ends[group]) else { return }
                                    if sqlite3_column_int64(handle, 1) != 0 { nonASCII.insert(Int32(group)) }
                                    rowids[position] = Int32(rowid)
                                    codes[position] = codeOf[Int(rowid)]
                                    next[group] += 1
                                }
                            }
                        }
                    }
                }
            }
        }
        // 每组都应正好填满(同一个读事务里的同一个版本)。万一没有(id 索引缺行),那一组的位置上可能有重复的
        // 行号:按组号表还原出成员,再与含非 ASCII id 的组一起按点查排。
        var resort: [(Int32, Int32)] = []
        var unfilled: Set<Int32> = []
        for group in starts.indices {
            if next[group] != ends[group] { unfilled.insert(Int32(group)) }
            if next[group] != ends[group] || nonASCII.contains(Int32(group)) { resort.append((starts[group], ends[group])) }
        }
        if !unfilled.isEmpty {
            var members: [Int32: [Int32]] = [:]
            for (rowid, group) in groupOf.enumerated() where unfilled.contains(group) {
                members[group, default: []].append(Int32(rowid))
            }
            for (group, rows) in members {
                for (offset, rowid) in zip(Int(starts[Int(group)])..<Int(ends[Int(group)]), rows) {
                    rowids[offset] = rowid
                    codes[offset] = codeOf[Int(rowid)]
                }
            }
        }
        if !resort.isEmpty { try sortByPointReads(rowids: &rowids, codes: &codes, groups: resort, in: db) }
    }
}
