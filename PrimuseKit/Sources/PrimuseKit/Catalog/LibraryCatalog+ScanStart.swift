import Foundation
import GRDB

// MARK: - 一轮文件走查在歌曲模型不在内存里时从曲库目录起步、收尾(S7f)

/// 文件走查要先知道「这个源扫描开始时已有哪些歌」:每首的 id、路径,是不是 CUE 分轨、光盘镜像分轨(按原路径认 id、
/// 按路径取分轨要用)。歌曲模型在内存里时这些来自整库数组;不在时在目录的一个读事务里按库内顺序流式读这个源 —— 逐首解码、
/// 只留这几样,不留整首歌 —— 别处中途提交的写看不见,不会前半旧、后半新。
/// 收尾剪枝要的「这个源有、这一轮没遇到的」同样在一个读事务里按 id 一列流式算,只留要删的那些。
extension LibraryCatalogVersionRead {
    /// 走查开始时这个源的一首歌留下的几样。
    public struct ScanStartEntry: Sendable, Equatable {
        public let rowid: Int32
        public let id: String
        public let filePath: String
        public let isCueTrack: Bool
        public let isDiscImageTrack: Bool

        public init(rowid: Int32, id: String, filePath: String, isCueTrack: Bool, isDiscImageTrack: Bool) {
            self.rowid = rowid
            self.id = id
            self.filePath = filePath
            self.isCueTrack = isCueTrack
            self.isDiscImageTrack = isDiscImageTrack
        }
    }

    /// 这个源的歌(含停用源),按库内顺序逐首交给 `body`;`excluding` 里的 id(仅歌单的歌不在走查里)与 `admits` 不认的
    /// (这台设备移除了的)跳过。一条语句流式读,内存里只有当前这一首。`body` 返回 false 停下。
    public func forEachScanStartEntry(
        sourceID: String, excluding: Set<String>, admits: (Song) -> Bool = { _ in true },
        _ body: (ScanStartEntry) throws -> Bool
    ) throws {
        try forEachSong(.source(sourceID)) { rowid, song in
            guard !excluding.contains(song.id), admits(song) else { return true }
            return try body(ScanStartEntry(
                rowid: rowid, id: song.id, filePath: song.filePath,
                isCueTrack: song.isCueTrack, isDiscImageTrack: song.isDiscImageTrack
            ))
        }
    }

    /// 范围里不在 `kept` 中的歌曲 id(这个版本),按库内顺序;只读 id 一列,不解码整首歌,内存里只留要删的。
    /// 多过 `limit` 时为 nil:答不全就不剪。默认不设人工上限(`.max`)。
    public func songIDs(_ scope: LibrarySongScope, notIn kept: Set<String>, limit: Int = .max) throws -> [String]? {
        let (whereSQL, arguments) = try scope.whereClause(in: db)
        var removed: [String] = []
        let cursor = try String.fetchCursor(
            db, sql: "SELECT s.id FROM song s WHERE \(whereSQL) ORDER BY s.rowid", arguments: arguments
        )
        while let id = try cursor.next() {
            guard !kept.contains(id) else { continue }
            guard removed.count < limit else { return nil }
            removed.append(id)
        }
        return removed
    }
}

extension LibraryCatalog {
    /// 范围里不在 `kept` 中的歌曲 id,在一个一致读事务里按库内顺序流式挑出。
    public func songIDs(_ scope: LibrarySongScope, notIn kept: Set<String>, limit: Int = .max) throws -> [String]? {
        try readingOneVersion { try $0.songIDs(scope, notIn: kept, limit: limit) }.value
    }

    /// 源里一个目录的直接子项(整首歌),按库内顺序;没有这个目录时是空的。走查进到一个目录时先把这一目录的行取来,
    /// 之后按 id 问「开始时的那一行」大多不用再查。一次至多物化上限那么多(更多的不取,问到时按 id 点查)。
    public func scanDirectorySongs(sourceID: String, directory: String) throws -> [Song] {
        let rows = try rowList(sourceID: sourceID, directory: directory, recursive: false)
        let rowids = Array(rows.rowids.prefix(LibraryScale.maxMaterializedRows))
        return try songs(rowids: rowids)
    }
}
