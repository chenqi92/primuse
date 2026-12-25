import Foundation
import GRDB

/// 「重新读取文件标签」要读哪一片。
public enum LibraryTagRereadScope: Sendable {
    /// 整个音乐源。
    case source
    /// 一个文件夹,连同里面的子文件夹。
    case folder(LibraryFolderNodeID, LibraryFolderIndex)
    /// 点名的几首(一张专辑、多选)。
    case songs([String])
}

/// 挑出来的各有几首。
public struct LibraryTagRereadTally: Sendable, Equatable {
    /// 要读的。
    public var readable = 0
    /// 没有自己的标签可读的:CUE 分轨、流地址文件。
    public var withoutOwnTags = 0
    /// 正在读的那一批里已经有、还没读到的。
    public var alreadyListed = 0

    public init(readable: Int = 0, withoutOwnTags: Int = 0, alreadyListed: Int = 0) {
        self.readable = readable
        self.withoutOwnTags = withoutOwnTags
        self.alreadyListed = alreadyListed
    }
}

extension LibraryCatalog {
    /// 把 `scope` 里能重新读标签的歌一首一首交给 `take`(调用方写进名单),返回各有几首。只读 id、路径和标志位三列,
    /// 不解整首歌;整个源按页走,一页一个短的读事务,八十万首时内存里也只有一页。
    ///
    /// 只看 `sourceID` 这个源里、没停用的;`admits` 再把这台设备移除了的歌按路径挡掉。
    /// 读失败、取消时抛出:答不了,不是「没有能读的」。
    public func tagRereads(
        in scope: LibraryTagRereadScope,
        sourceID: String,
        isCancelled: () -> Bool = { false },
        admits: (_ filePath: String) -> Bool = { _ in true },
        isListed: (_ id: String) -> Bool = { _ in false },
        take: (_ id: String) throws -> Void
    ) throws -> LibraryTagRereadTally {
        var tally = LibraryTagRereadTally()
        func consider(_ row: TagRereadRow) throws {
            guard admits(row.filePath) else { return }
            guard TagRereadPolicy.hasOwnTags(filePath: row.filePath, isCUETrack: row.isCUETrack) else {
                tally.withoutOwnTags += 1
                return
            }
            guard !isListed(row.id) else {
                tally.alreadyListed += 1
                return
            }
            try take(row.id)
            tally.readable += 1
        }
        let songs = LibrarySongScope(sourceID: sourceID)
        switch scope {
        case .source:
            var visited = 0
            try forEachRowInPages("s.id, s.filePath, s.flags", songs) { _, row in
                visited += 1
                if visited % 512 == 0, isCancelled() { throw CancellationError() }
                try consider(TagRereadRow(id: row[1], filePath: row[2], flags: row[3]))
                return true
            }
        case .folder(let nodeID, let index):
            let rowids = try LibraryFolderCatalogSongOrder.rowids(
                in: nodeID, scope: .descendants, index: index, catalog: self, isCancelled: isCancelled
            )
            for chunk in Self.chunks(of: rowids) {
                if isCancelled() { throw CancellationError() }
                let found: [Int32: TagRereadRow] = try tagRereadRows(
                    column: "rowid", keys: chunk.map { Int64($0) }, scope: songs
                ) { try Self.rowid32($0[0]) }
                for rowid in chunk { if let row = found[rowid] { try consider(row) } }
            }
        case .songs(let ids):
            var seen = Set<String>()
            for chunk in Self.chunks(of: ids.filter { seen.insert($0).inserted }) {
                if isCancelled() { throw CancellationError() }
                let found: [String: TagRereadRow] = try tagRereadRows(
                    column: "id", keys: Array(chunk), scope: songs
                ) { $0[1] }
                for id in chunk { if let row = found[id] { try consider(row) } }
            }
        }
        return tally
    }

    private struct TagRereadRow {
        let id: String
        let filePath: String
        let isCUETrack: Bool

        init(id: String, filePath: String, flags: Int) {
            self.id = id
            self.filePath = filePath
            isCUETrack = flags & LibraryCatalogSongFlags.cueTrack != 0
        }
    }

    /// 点名的几行(至多 900 个一段),按 `key` 摆好,调用方照自己的先后取。
    private func tagRereadRows<Key: Hashable>(
        column: String, keys: [some DatabaseValueConvertible], scope: LibrarySongScope, key: (Row) throws -> Key
    ) throws -> [Key: TagRereadRow] {
        try reader.read { db in
            let (sql, filter) = try scope.whereClause(in: db, filterOnly: true)
            let rows = try Row.fetchCursor(
                db,
                sql: """
                    SELECT s.rowid, s.id, s.filePath, s.flags FROM song s
                    WHERE s.\(column) IN (\(Self.placeholders(keys.count))) AND \(sql)
                    """,
                arguments: StatementArguments(keys) + filter
            )
            var found: [Key: TagRereadRow] = [:]
            found.reserveCapacity(keys.count)
            while let row = try rows.next() {
                found[try key(row)] = TagRereadRow(id: row[1], filePath: row[2], flags: row[3])
            }
            return found
        }
    }
}
