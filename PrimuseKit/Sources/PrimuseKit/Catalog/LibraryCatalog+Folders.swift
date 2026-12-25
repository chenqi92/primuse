import Foundation
import GRDB

/// 文件夹索引按目录建时一首歌的投影:行号、所在源、目录文件夹键、路径与内容类别。
struct LibraryCatalogFolderRow {
    let rowid: Int32
    let sourceID: String
    let folderKey: Int64?
    let filePath: String
    let kind: Int
}

/// 文件夹里按曲目顺序排一首歌要的字段(不物化整首歌)。
struct LibraryCatalogFolderOrderRecord {
    let rowid: Int32
    let id: String
    let title: String
    let trackNumber: Int?
    let discNumber: Int?
    let filePath: String
}

/// 按 id 找文件夹归属时的那一行。
struct LibraryCatalogFolderLookup: Sendable {
    let rowid: Int32
    let sourceID: String
    let kind: Int
}

extension LibraryCatalog {
    /// 范围(已启用源里的这些类别,nil 为全部)内每首歌的文件夹投影的一批:行号大于 `rowid` 的下 `limit` 首,按库内顺序。
    /// 一批一个短的读事务,不让整库遍历长时间占着一个读快照;批与批之间写进来的新行(行号更大)会出现在后面的批里,
    /// 删掉的行不再出现。`lastRowid` 是下一批的起点,`isLast` 为 true 时走到头了。
    func folderRows(
        kinds: Set<LibraryCatalogContentKind>?, sourceID: String? = nil, after rowid: Int64, limit: Int
    ) throws -> (rows: [LibraryCatalogFolderRow], lastRowid: Int64, isLast: Bool) {
        var batch: [LibraryCatalogFolderRow] = []
        batch.reserveCapacity(limit)
        var lastRowid = rowid
        var fetched = 0
        try autoreleasepool { try reader.read { db in
            var sourceIDs: [Int64: String] = [:]
            let sources = try Row.fetchCursor(db, sql: "SELECT key, id FROM source")
            while let row = try sources.next() {
                let key: Int64 = row[0]
                sourceIDs[key] = row[1]
            }
            let (sql, arguments) = try LibrarySongScope(kinds: kinds, sourceID: sourceID).whereClauseForRowidOrder(in: db)
            var batchArguments = arguments
            batchArguments += [rowid, limit]
            let rows = try Row.fetchCursor(
                db,
                sql: """
                    SELECT s.rowid, s.sourceKey, s.folderKey, s.filePath, s.kind FROM song s
                    WHERE \(sql) AND s.rowid > ? ORDER BY s.rowid LIMIT ?
                    """,
                arguments: batchArguments
            )
            while let row = try rows.next() {
                fetched += 1
                let rowid: Int64 = row[0]
                lastRowid = rowid
                let sourceKey: Int64 = row[1]
                guard let sourceID = sourceIDs[sourceKey] else { continue }
                batch.append(LibraryCatalogFolderRow(
                    rowid: try Self.rowid32(rowid), sourceID: sourceID, folderKey: row[2], filePath: row[3], kind: row[4]
                ))
            }
        } }
        return (batch, lastRowid, fetched < limit)
    }

    /// 一个文件夹里排曲目顺序要的字段,按行号取;已删掉的行不在结果里。调用方按文件夹分批。
    func folderOrderRecords(rowids: some Collection<Int32>) throws -> [Int32: LibraryCatalogFolderOrderRecord] {
        guard !rowids.isEmpty else { return [:] }
        var result: [Int32: LibraryCatalogFolderOrderRecord] = [:]
        result.reserveCapacity(rowids.count)
        try reader.read { db in
            for chunk in Self.chunks(of: Array(rowids)) {
                let rows = try Row.fetchCursor(
                    db,
                    sql: """
                        SELECT rowid, id, title, trackNumber, discNumber, filePath FROM song
                        WHERE rowid IN (\(Self.placeholders(chunk.count)))
                        """,
                    arguments: StatementArguments(chunk.map(Int64.init))
                )
                while let row = try rows.next() {
                    let rowid = try Self.rowid32(row[0])
                    result[rowid] = LibraryCatalogFolderOrderRecord(
                        rowid: rowid, id: row[1], title: row[2],
                        trackNumber: row[3], discNumber: row[4], filePath: row[5]
                    )
                }
            }
        }
        return result
    }

    /// 行号 → 歌曲 id,保持输入顺序;已删掉的行跳过。结果与输入同阶,只给模块内的文件夹索引用。
    func songIDs(rowids: some Collection<Int32>) throws -> [String] {
        guard !rowids.isEmpty else { return [] }
        let ordered = Array(rowids)
        var byRowid: [Int32: String] = [:]
        byRowid.reserveCapacity(ordered.count)
        try reader.read { db in
            for chunk in Self.chunks(of: ordered) {
                let rows = try Row.fetchCursor(
                    db,
                    sql: "SELECT rowid, id FROM song WHERE rowid IN (\(Self.placeholders(chunk.count)))",
                    arguments: StatementArguments(chunk.map(Int64.init))
                )
                while let row = try rows.next() {
                    byRowid[try Self.rowid32(row[0])] = row[1]
                }
            }
        }
        return ordered.compactMap { byRowid[$0] }
    }

    /// 这些行里有封面的歌的 id,保持输入顺序;已删掉的行不在结果里。「有封面」同内存里的 `coverArtFileName != nil`:
    /// 原值含 NUL 时列里存的是替换过的串(原值另记在 `extra`),列照样不是 NULL,所以只看列,不解 `extra`。
    /// 文件夹卡片在歌曲模型不在内存里时挑封面用(`LibraryFolderIndex.firstSongIDsWithCover`),调用方按段传。
    func coverSongIDs(rowids: some Collection<Int32>) throws -> [String] {
        guard !rowids.isEmpty else { return [] }
        let ordered = Array(rowids)
        var byRowid: [Int32: String] = [:]
        try reader.read { db in
            for chunk in Self.chunks(of: ordered) {
                let rows = try Row.fetchCursor(
                    db,
                    sql: """
                        SELECT rowid, id FROM song
                        WHERE rowid IN (\(Self.placeholders(chunk.count))) AND coverArtFileName IS NOT NULL
                        """,
                    arguments: StatementArguments(chunk.map(Int64.init))
                )
                while let row = try rows.next() {
                    byRowid[try Self.rowid32(row[0])] = row[1]
                }
            }
        }
        return ordered.compactMap { byRowid[$0] }
    }

    /// 同上,按 id(文件夹索引里内存版的分区:Apple Music 虚拟集合的歌)。保持输入顺序,不在目录里的跳过。
    func coverSongIDs(ids: some Collection<String>) throws -> [String] {
        guard !ids.isEmpty else { return [] }
        let ordered = Array(ids)
        var covered = Set<String>()
        try reader.read { db in
            for chunk in Self.chunks(of: Array(Set(ordered))) {
                let rows = try Row.fetchCursor(
                    db,
                    sql: """
                        SELECT id FROM song
                        WHERE id IN (\(Self.placeholders(chunk.count))) AND coverArtFileName IS NOT NULL
                        """,
                    arguments: StatementArguments(chunk)
                )
                while let row = try rows.next() {
                    covered.insert(row[0])
                }
            }
        }
        return ordered.filter(covered.contains)
    }

    /// id → (行号, 源 id, 内容类别);不在目录里的 id 不在结果里。结果与输入同阶。
    func folderLookups(ids: some Collection<String>) throws -> [String: LibraryCatalogFolderLookup] {
        guard !ids.isEmpty else { return [:] }
        var result: [String: LibraryCatalogFolderLookup] = [:]
        // 按 id 读专用的连接(只碰 `song` 与 `source`):首页的文件夹发现在主线程上用几千条播放记录问这个,
        // 扫描收尾时池里两条读连接都被后台的整库遍历占着,排队要等好几秒(真机 d10)。
        try pointRead { db in
            for chunk in Self.chunks(of: Array(Set(ids)), size: Self.kindPointReadChunk) {
                let rows = try Row.fetchCursor(
                    db,
                    sql: """
                        SELECT s.id, s.rowid, source.id, s.kind FROM song s JOIN source ON source.key = s.sourceKey
                        WHERE s.id IN (\(Self.placeholders(chunk.count)))
                        """,
                    arguments: StatementArguments(chunk)
                )
                while let row = try rows.next() {
                    result[row[0]] = LibraryCatalogFolderLookup(rowid: try Self.rowid32(row[1]), sourceID: row[2], kind: row[3])
                }
            }
        }
        return result
    }

    /// Returns visible song `(rowid, id)` pairs for a folder in CarPlay play order
    /// (`discNumber`, `trackNumber`, `title.localizedStandardCompare`) reading only
    /// compact sort columns without materializing whole-library `[Song]` arrays.
    public func visibleCarPlayFolderPlayOrder(
        in nodeID: LibraryFolderNodeID,
        scope: LibraryFolderSongScope,
        index: LibraryFolderIndex,
        isCancelled: () -> Bool = { false }
    ) throws -> [(rowid: Int32, id: String)] {
        struct Entry {
            let rowid: Int32
            let id: String
            let discNumber: Int?
            let trackNumber: Int?
            let title: String
        }
        var entries: [Entry] = []
        var seen = Set<String>()
        typealias Column = LibraryCatalogSongCodec.Column

        func collect(from rows: RowCursor, extraIndex: Int, strings: inout [Int: String], doubles: inout [Int: UInt64]) throws {
            while let row = try rows.next() {
                let rowid = try Self.rowid32(row[0])
                var id: String = row[1]
                var title: String = row[2]
                if let blob = row.dataNoCopy(atIndex: extraIndex) {
                    strings.removeAll(keepingCapacity: true)
                    var reader = ExtraReader(blob)
                    try LibraryCatalogSongCodec.decodeOverrides(&reader, strings: &strings, doubles: &doubles)
                    if let overrideID = strings[Column.id] { id = overrideID }
                    if let overrideTitle = strings[Column.title] { title = overrideTitle }
                }
                guard seen.insert(id).inserted else { continue }
                entries.append(Entry(
                    rowid: rowid,
                    id: id,
                    discNumber: row[3],
                    trackNumber: row[4],
                    title: title
                ))
            }
        }

        let extraExpr = """
            CASE WHEN s.extra IS NOT NULL AND (instr(s.id, char(65533)) > 0
                     OR instr(s.title, char(65533)) > 0) THEN s.extra END
            """
        var strings: [Int: String] = [:]
        var doubles: [Int: UInt64] = [:]

        if index.isCatalogBacked(sourceID: nodeID.sourceID), let rowids = index.rowids(in: nodeID, scope: scope) {
            entries.reserveCapacity(rowids.count)
            var start = rowids.startIndex
            while start < rowids.endIndex {
                if isCancelled() { throw CancellationError() }
                let end = min(rowids.endIndex, start + LibraryScale.maxMaterializedRows)
                let slice = Array(rowids[start..<end])
                try autoreleasepool {
                    try reader.read { db in
                        let (scopeSQL, scopeArguments) = try LibrarySongScope.visible.whereClause(in: db, filterOnly: true)
                        for chunk in Self.chunks(of: slice) {
                            if isCancelled() { throw CancellationError() }
                            var arguments = StatementArguments(chunk.map(Int64.init))
                            arguments += scopeArguments
                            let rows = try Row.fetchCursor(
                                db,
                                sql: """
                                    SELECT s.rowid, s.id, s.title, s.discNumber, s.trackNumber, \(extraExpr)
                                    FROM song s JOIN source ON source.key = s.sourceKey
                                    WHERE s.rowid IN (\(Self.placeholders(chunk.count))) AND \(scopeSQL)
                                    """,
                                arguments: arguments
                            )
                            try collect(from: rows, extraIndex: 5, strings: &strings, doubles: &doubles)
                        }
                    }
                }
                start = end
            }
        } else {
            let ids = index.songIDs(in: nodeID, scope: scope)
            entries.reserveCapacity(ids.count)
            var start = 0
            while start < ids.count {
                if isCancelled() { throw CancellationError() }
                let end = min(ids.count, start + LibraryScale.maxMaterializedRows)
                let slice = Array(ids[start..<end])
                try autoreleasepool {
                    try reader.read { db in
                        let (scopeSQL, scopeArguments) = try LibrarySongScope.visible.whereClause(in: db, filterOnly: true)
                        for chunk in Self.chunks(of: slice) {
                            if isCancelled() { throw CancellationError() }
                            var arguments = StatementArguments(chunk)
                            arguments += scopeArguments
                            let rows = try Row.fetchCursor(
                                db,
                                sql: """
                                    SELECT s.rowid, s.id, s.title, s.discNumber, s.trackNumber, \(extraExpr)
                                    FROM song s JOIN source ON source.key = s.sourceKey
                                    WHERE s.id IN (\(Self.placeholders(chunk.count))) AND \(scopeSQL)
                                    """,
                                arguments: arguments
                            )
                            try collect(from: rows, extraIndex: 5, strings: &strings, doubles: &doubles)
                        }
                    }
                }
                start = end
            }
        }
        if isCancelled() { throw CancellationError() }
        entries.sort { lhs, rhs in
            if lhs.discNumber != rhs.discNumber { return (lhs.discNumber ?? 0) < (rhs.discNumber ?? 0) }
            if lhs.trackNumber != rhs.trackNumber { return (lhs.trackNumber ?? 0) < (rhs.trackNumber ?? 0) }
            return lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending
        }
        return entries.map { ($0.rowid, $0.id) }
    }
}
