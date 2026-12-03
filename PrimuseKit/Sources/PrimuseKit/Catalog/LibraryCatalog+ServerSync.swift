import Foundation
import GRDB

// MARK: - 服务端同步在歌曲模型不在内存里时要读的(S7e)

extension LibraryCatalog {
    /// 一个范围的歌按库内顺序逐首给出 (id, 路径, 是不是 CUE 分轨),一条语句流式读,只读这几列与标志位,不解整首歌。
    /// 服务端评分认「这个源上还有没有这个服务端条目」时扫的那一遍:与内存里沿整库数组走、跳过 CUE 分轨的那一遍看的是
    /// 同样的行、同样的路径。列里存不下原值的(字符串含 NUL 存成 U+FFFD)从 `extra` 取原值,同 `forEachSongTitleAndArtist`。
    /// 内存只占一行;`body` 返回 false 停下。
    public func forEachSongPathAndCueFlag(
        _ scope: LibrarySongScope,
        _ body: (_ id: String, _ filePath: String, _ isCueTrack: Bool) throws -> Bool
    ) throws {
        try forEachSongPathCueFlagAndAlbumID(scope, withAlbumID: false) { id, filePath, isCueTrack, _ in
            try body(id, filePath, isCueTrack)
        }
    }

    /// 同上,再给出这首歌此刻分在的可见专辑 id(`visibleAlbumIDs(forSongIDs:)` 的同一个连接:专辑按 `effectiveAlbumRef`,
    /// 歌所在的源要启用;对不上或列里存不下原 id 的歌给 nil,与按 id 去问时对不上的一样)。同一条语句里连着读出来,
    /// 调用方不必先把整个源的歌攒成数组、再按 id 分批去问。`withAlbumID` 为 false 时不连专辑,第四个参数恒为 nil。
    public func forEachSongPathCueFlagAndAlbumID(
        _ scope: LibrarySongScope,
        withAlbumID: Bool,
        _ body: (_ id: String, _ filePath: String, _ isCueTrack: Bool, _ albumID: String?) throws -> Bool
    ) throws {
        try reader.read { db in
            let (whereSQL, arguments) = try scope.whereClause(in: db)
            typealias Column = LibraryCatalogSongCodec.Column
            let albumColumn = withAlbumID
                ? "(SELECT alb.id FROM album alb WHERE alb.key = s.effectiveAlbumRef AND +s.sourceKey IN (\(Self.enabledSourcesSQL)))"
                : "NULL"
            let rows = try Row.fetchCursor(
                db,
                sql: """
                    SELECT s.id, s.filePath, s.flags,
                           CASE WHEN s.extra IS NOT NULL AND (instr(s.id, char(65533)) > 0
                                    OR instr(s.filePath, char(65533)) > 0) THEN s.extra END,
                           \(albumColumn)
                    FROM song s JOIN source ON source.key = s.sourceKey WHERE \(whereSQL) ORDER BY s.rowid
                    """,
                arguments: arguments
            )
            var strings: [Int: String] = [:]
            var doubles: [Int: UInt64] = [:]
            while let row = try rows.next() {
                strings.removeAll(keepingCapacity: true)
                if let blob = row.dataNoCopy(atIndex: 3) {
                    var reader = ExtraReader(blob)
                    try LibraryCatalogSongCodec.decodeOverrides(&reader, strings: &strings, doubles: &doubles)
                }
                guard let id = strings[Column.id] ?? (row[0] as String?),
                      let filePath = strings[Column.filePath] ?? (row[1] as String?) else { throw LibraryCatalogError.corruptRow }
                let flags = (row[2] as Int?) ?? 0
                let albumID: String? = strings[Column.id] == nil ? (row[4] as String?) : nil
                guard try body(id, filePath, (flags & LibraryCatalogSongFlags.cueTrack) != 0, albumID) else { return }
            }
        }
    }

    /// `spokenWordBookAssignments(sourceID:)` 的流式读法:同一句查询、同样的行、同样的先后(行号),一行一行交给 `body`,
    /// 不攒成整份 —— 服务端按书收藏的对账只要「每本服务端书在书架上的第一本」,结果与书数同阶。`body` 返回 false 停下。
    public func forEachSpokenWordBookAssignment(
        sourceID: String,
        _ body: (_ filePath: String, _ bookID: String) throws -> Bool
    ) throws {
        try reader.read { db in
            guard let sourceKey = try Int64.fetchOne(db, sql: "SELECT key FROM source WHERE id = ?", arguments: [sourceID]) else {
                return
            }
            let rows = try Row.fetchCursor(db, sql: """
                SELECT s.filePath, b.bookID FROM song s JOIN songBook b ON b.songRowid = s.rowid
                WHERE s.sourceKey = ? AND s.kind = ? AND b.bookID IS NOT NULL AND s.sourceKey IN (\(Self.enabledSourcesSQL))
                ORDER BY s.rowid
                """, arguments: [sourceKey, LibraryCatalogContentKind.spokenWord.rawValue])
            while let row = try rows.next() {
                guard try body(row[0], row[1]) else { return }
            }
        }
    }

    /// 可见音乐(`.visibleMusic`,就是内存里 `musicSongs` 的那一组、那个先后)逐首的 (id, 标题, 艺人, 流派, 年份),在目录的
    /// 一个版本里流式读(「曲库以外的新歌」算口味、列风格、筛掉库里已有的时扫的那一遍)。与特征表读同样的几列
    /// (`forEachDiscoveryFields`,原值规则相同),不解整首歌,内存只占一行。`isCancelled` 每 512 首问一次,返回 true 时
    /// 停下并返回 false;读完返回 true。
    public func forEachVisibleMusicTasteFields(
        isCancelled: () -> Bool = { false },
        _ body: (_ id: String, _ title: String, _ artistName: String?, _ genre: String?, _ year: Int?) -> Void
    ) throws -> Bool {
        try readingOneVersion { read -> Bool in
            var count = 0
            var cancelled = false
            try read.forEachDiscoveryFields(.visibleMusic) { fields in
                count += 1
                if count.isMultiple(of: 512), isCancelled() {
                    cancelled = true
                    return false
                }
                body(fields.id, fields.title, fields.artistName, fields.genre, fields.year)
                return true
            }
            return !cancelled
        }.value
    }
}
