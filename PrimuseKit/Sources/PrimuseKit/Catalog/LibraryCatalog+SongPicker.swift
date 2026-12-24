import Foundation
import GRDB

/// 往歌单里加歌时点开的一组:一张专辑、一位艺人,或已经换成行号的歌单成员。
public enum LibrarySongPickerGroup: Sendable, Hashable {
    case album(String)
    case artist(String)
    /// 智能歌单可以命中整个曲库,只留行号(4 字节一首),不留 id 文本。
    case rows(ContiguousArray<Int32>)
}

/// 选中一首只要这两样,不必取整首歌。
public struct LibrarySongPick: Sendable, Hashable {
    public let id: String
    public let sourceID: String

    public init(id: String, sourceID: String) {
        self.id = id
        self.sourceID = sourceID
    }
}

extension LibraryCatalog {
    // MARK: - 一组里的歌

    /// 一组里落在 `scope` 内的歌:专辑按碟号、曲号,艺人按库内顺序,歌单成员按给的先后。
    /// 范围只作过滤(`filterOnly`),不让它去挑索引:组本身已经按专辑、艺人或行号圈定了几行。
    public func songPickerRowList(_ group: LibrarySongPickerGroup, scope: LibrarySongScope) throws -> LibraryRowList {
        switch group {
        case .album(let id):
            // 先后与 `albumSongRowList` 相同。
            let order = "s.discKey, s.trackKey, s.title COLLATE \(LibraryCatalogSchema.localizedStandardCollation), s.id"
            return try rowList(orderBy: order) { db in
                let (scopeSQL, scopeArguments) = try scope.whereClause(in: db, filterOnly: true)
                var arguments: StatementArguments = [id]
                arguments += scopeArguments
                return ("s.effectiveAlbumRef = (SELECT key FROM album WHERE id = ?) AND \(scopeSQL)", arguments)
            }
        case .artist(let id):
            return try rowList { db in
                let (scopeSQL, scopeArguments) = try scope.whereClause(in: db, filterOnly: true)
                var arguments: StatementArguments = [id]
                arguments += scopeArguments
                return ("""
                    s.rowid IN (SELECT songRowid FROM songArtistLookup
                        WHERE artistRef = (SELECT ref FROM artistRef WHERE id = ?)) AND \(scopeSQL)
                    """, arguments)
            }
        case .rows(let rowids):
            return try liveRowList(rowids, scope: scope)
        }
    }

    /// 歌单成员的行号重查时去掉已经删掉、源已停用的。比一批上限还大的照原样给:每次目录变化都逐段核对一遍不值得,
    /// 加进歌单之前反正按 id 再核对。
    private func liveRowList(_ rowids: ContiguousArray<Int32>, scope: LibrarySongScope) throws -> LibraryRowList {
        try reader.read { db in
            let revision = try Self.revision(in: db)
            guard !rowids.isEmpty, rowids.count <= LibraryScale.maxMaterializedRows else {
                return LibraryRowList(rowids: rowids, revision: revision)
            }
            let (scopeSQL, scopeArguments) = try scope.whereClause(in: db, filterOnly: true)
            var live = Set<Int32>()
            for chunk in Self.chunks(of: Array(rowids)) {
                var arguments = StatementArguments(chunk.map(Int64.init))
                arguments += scopeArguments
                let found = try Int64.fetchCursor(
                    db,
                    sql: "SELECT s.rowid FROM song s WHERE s.rowid IN (\(Self.placeholders(chunk.count))) AND \(scopeSQL)",
                    arguments: arguments
                )
                while let rowid = try found.next() { live.insert(try Self.rowid32(rowid)) }
            }
            return LibraryRowList(rowids: rowids.filter { live.contains($0) }, revision: revision)
        }
    }

    /// 组内查找,匹配与 `songRowList(_:matching:)` 同一套。一组多半几十首,只读这几行;那一个按行号从头扫到组里最大的
    /// 行号,几十万首的曲库里每敲一个字都要走一遍。比一批上限还大的组才用它。
    public func songPickerRowList(_ list: LibraryRowList, matching query: LibraryFindPolicy.Query) throws -> LibraryRowList {
        guard !list.isEmpty, list.count <= LibraryScale.maxMaterializedRows else {
            return try songRowList(list, matching: query)
        }
        return try reader.read { db in
            let revision = try Self.revision(in: db)
            var matched = Set<Int32>()
            for chunk in Self.chunks(of: Array(list.rowids)) {
                let rows = try Row.fetchCursor(
                    db,
                    sql: """
                        SELECT s.rowid, s.title, s.artistName, s.albumArtistName, s.albumTitle, s.extra
                        FROM song s WHERE s.rowid IN (\(Self.placeholders(chunk.count)))
                        """,
                    arguments: StatementArguments(chunk.map(Int64.init))
                )
                while let row = try rows.next() {
                    guard LibraryFindPolicy.matches(query, fields: try LibraryCatalogSongCodec.findFields(row)) else { continue }
                    matched.insert(try Self.rowid32(row[0]))
                }
            }
            return LibraryRowList(rowids: list.rowids.filter { matched.contains($0) }, revision: revision)
        }
    }

    /// 歌单成员换成行号:先后不变,范围外的、目录里没有的、重复的去掉。`check` 在段与段之间问要不要停。
    public func songPickerRows(
        forIDs ids: [String], inScope scope: LibrarySongScope, check: () throws -> Void = {}
    ) throws -> ContiguousArray<Int32> {
        var found = ContiguousArray<Int32>()
        for start in stride(from: 0, to: ids.count, by: LibraryScale.maxMaterializedRows) {
            try check()
            let end = min(ids.count, start + LibraryScale.maxMaterializedRows)
            for case let rowid? in try rowids(forIDs: Array(ids[start..<end]), inScope: scope) { found.append(rowid) }
        }
        var seen = RowidBits(maximum: Int(found.max() ?? 0))
        var unique = ContiguousArray<Int32>()
        unique.reserveCapacity(found.count)
        for rowid in found where !seen.contains(rowid) {
            seen.insert(rowid)
            unique.append(rowid)
        }
        return unique
    }

    /// 这几行各是哪首、在哪个源上,先后不变;已经删掉的行跳过。「全选」用,行数由调用方封顶。
    public func songPicks(rowids: some Collection<Int32>, check: () throws -> Void = {}) throws -> [LibrarySongPick] {
        let ordered = Array(rowids)
        guard !ordered.isEmpty else { return [] }
        return try reader.read { db in
            var picks: [LibrarySongPick] = []
            picks.reserveCapacity(ordered.count)
            for chunk in Self.chunks(of: ordered) {
                try check()
                var byRowid: [Int32: LibrarySongPick] = [:]
                let rows = try Row.fetchCursor(
                    db,
                    sql: """
                        SELECT s.rowid, s.id, source.id FROM song s JOIN source ON source.key = s.sourceKey
                        WHERE s.rowid IN (\(Self.placeholders(chunk.count)))
                        """,
                    arguments: StatementArguments(chunk.map(Int64.init))
                )
                while let row = try rows.next() {
                    byRowid[try Self.rowid32(row[0])] = LibrarySongPick(id: row[1], sourceID: row[2])
                }
                picks.append(contentsOf: chunk.compactMap { byRowid[$0] })
            }
            return picks
        }
    }

    // MARK: - 一个源上的专辑与艺人

    /// 在这个源(启用着)上有音乐的专辑,先后同专辑墙(`albumKeys(visibleOnly:)`)。
    public func albumKeys(withMusicFrom sourceID: String) throws -> LibraryCatalogKeyList {
        try pickerKeys(sourceID: sourceID) { db in
            """
            SELECT key FROM album
            WHERE +album.key IN (SELECT albumKey FROM albumSourceStat WHERE kind = 0 AND \(Self.enabledPickerSource))
            ORDER BY \(Self.albumWallOrder(db))
            """
        }
    }

    /// 在这个源(启用着)上有音乐的曲目艺人,先后同艺人列表(`artistKeys(visibleOnly:)`)。
    /// 与那一份一样只列曲目艺人:只在专辑艺术家里署名的(「群星」)不在里面,他们的歌从专辑里选。
    public func artistKeys(withMusicFrom sourceID: String) throws -> LibraryCatalogKeyList {
        try pickerKeys(sourceID: sourceID) { db in
            """
            SELECT key FROM artist
            WHERE +artist.key IN (SELECT artistRef FROM artistSourceStat WHERE kind = 0 AND \(Self.enabledPickerSource))
            ORDER BY \(Self.artistWallOrder(db))
            """
        }
    }

    private static let enabledPickerSource = "sourceKey = (SELECT key FROM source WHERE id = ? AND enabled = 1)"

    private func pickerKeys(sourceID: String, sql: (Database) -> String) throws -> LibraryCatalogKeyList {
        try reader.read { db in
            let revision = try Self.revision(in: db)
            var keys = ContiguousArray<Int32>()
            let cursor = try Int64.fetchCursor(db, sql: sql(db), arguments: [sourceID])
            while let key = try cursor.next() { keys.append(try Self.rowid32(key)) }
            return LibraryCatalogKeyList(keys: keys, revision: revision)
        }
    }
}
