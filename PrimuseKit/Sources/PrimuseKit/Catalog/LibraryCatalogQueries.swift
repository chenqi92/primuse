import Foundation
import GRDB

/// 查询范围:内容类别、单个音乐源、是否含停用源、只要可播放、只要已下载。
public struct LibrarySongScope: Sendable, Hashable {
    /// nil 表示所有类别(标成「不放进资料库」的除外,见 `includesExcluded`)。
    public var kinds: Set<LibraryCatalogContentKind>?
    public var sourceID: String?
    public var includesDisabledSources: Bool
    public var playableOnly: Bool
    public var downloadedOnly: Bool
    /// 不限类别时,连标成「不放进资料库」的文件夹里的歌一起给:音乐源的文件页、绑在文件夹上的歌单要它们。
    /// 含停用源的范围(扫描、同步、备份、按 id 找歌)本来就一首不少,不看这一项。
    public var includesExcluded: Bool
    /// 不限类别时,去掉标成「其他」的文件夹里的歌:它们只在目录里列出来,智能歌单、系统搜索自己收歌时不拿。
    public var leavesOutFolderOnly: Bool

    public init(
        kinds: Set<LibraryCatalogContentKind>? = nil,
        sourceID: String? = nil,
        includesDisabledSources: Bool = false,
        playableOnly: Bool = false,
        downloadedOnly: Bool = false,
        includesExcluded: Bool = false,
        leavesOutFolderOnly: Bool = false
    ) {
        self.kinds = kinds
        self.sourceID = sourceID
        self.includesDisabledSources = includesDisabledSources
        self.playableOnly = playableOnly
        self.downloadedOnly = downloadedOnly
        self.includesExcluded = includesExcluded
        self.leavesOutFolderOnly = leavesOutFolderOnly
    }

    /// 整库,含停用源与标成「不放进资料库」的(历史记录按 id 找歌用)。
    public static let everything = LibrarySongScope(includesDisabledSources: true)
    /// 资料库里看得见的全部歌曲:已启用源里的,去掉标成「不放进资料库」的。
    public static let visible = LibrarySongScope()
    /// 自动收歌的范围(智能歌单、系统搜索):`visible` 去掉标成「其他」的文件夹里的。
    public static let gathered = LibrarySongScope(leavesOutFolderOnly: true)
    /// 已启用源里的音乐(歌曲列表的默认范围)。
    public static let visibleMusic = LibrarySongScope(kinds: [.music])

    /// 歌曲页切换列表和目录布局时，播放范围不变。独立的目录入口仍可浏览「其他」。
    public static func songList(sourceID: String?, includesSpokenWord: Bool = false) -> LibrarySongScope {
        guard let sourceID else { return .visibleMusic }
        let kinds: Set<LibraryCatalogContentKind> = includesSpokenWord
            ? LibraryCatalogContentKind.libraryKinds.subtracting([.folderOnly])
            : [.music, .collectionOnly]
        return LibrarySongScope(kinds: kinds, sourceID: sourceID)
    }

    public static func source(_ sourceID: String, includesDisabled: Bool = true) -> LibrarySongScope {
        LibrarySongScope(sourceID: sourceID, includesDisabledSources: includesDisabled)
    }

    /// `WHERE` 子句(歌曲表别名 `s`)与参数。音乐源先解析成整数键写进语句,
    /// 查询规划才看得出是常量、用得上 (sourceKey, …) 索引。
    ///
    /// `filterOnly`:这条查询另有按 id 定位的条件(`s.id IN (…)`),范围只是过滤,不该由它来挑索引。类别与音乐源
    /// 两项前面加一元加号,优化器就不会拿它们去走索引。不这样写的话:目录没有统计信息,优化器把 `s.kind = 0`
    /// 当成「一个等值条件大约筛出十行」,只要 id 有三个以上,它就改走以 kind 开头的排序索引 —— 而 kind = 0 实际上是
    /// 几乎整张表,于是「按 id 取十首歌」变成把几十万行逐行看一遍(真机 37 万首:每次 1.5 s,占着连接池里的读连接)。
    func whereClause(
        in db: Database, indexingKind: Bool = true, filterOnly: Bool = false
    ) throws -> (sql: String, arguments: StatementArguments) {
        var terms: [String] = []
        let arguments = StatementArguments()
        let sourceColumn = filterOnly ? "+s.sourceKey" : "s.sourceKey"
        if let kinds {
            let values = kinds.map(\.rawValue).sorted()
            let column = indexingKind && !filterOnly ? "s.kind" : "+s.kind"
            if values.count == 1 {
                terms.append("\(column) = \(values[0])")
            } else {
                terms.append("\(column) IN (\(values.map(String.init).joined(separator: ",")))")
            }
        }
        if let sourceID {
            let term = try LibraryCatalog.sourceKeyTerm(sourceID, in: db)
            terms.append(filterOnly ? term.replacingOccurrences(of: "s.sourceKey", with: sourceColumn) : term)
        }
        if !includesDisabledSources {
            terms.append("\(sourceColumn) NOT IN (SELECT key FROM source WHERE enabled = 0)")
        }
        if kinds == nil, !includesDisabledSources, !includesExcluded, try LibraryCatalog.hasExcludedSongs(in: db) {
            terms.append(LibraryCatalog.shownSongTerm)
        }
        if kinds == nil, leavesOutFolderOnly, try LibraryCatalog.hasFolderOnlySongs(in: db) {
            terms.append(LibraryCatalog.gatheredSongTerm)
        }
        if playableOnly {
            terms.append("(s.flags & \(LibraryCatalogSongFlags.playable)) != 0")
        }
        if downloadedOnly {
            terms.append("s.rowid IN (SELECT songRowid FROM songOffline WHERE state = \(LibraryCatalogOfflineState.downloaded.rawValue))")
        }
        return (terms.isEmpty ? "1" : terms.joined(separator: " AND "), arguments)
    }

    /// 给 `ORDER BY s.rowid`(含 `s.rowid > ? ORDER BY s.rowid LIMIT ?`)用的范围条件:
    /// 没有 `song_kind_rowid` 或扫的是音乐大类时禁止走 `song_sort_dateAdded` 等按别的列排的类别索引,
    /// 免得优化器按类别索引乱序回表再写临时排序 B-tree(80 万首一次写盘数百 MB,按批遍历更会退化成平方级)。
    func whereClauseForRowidOrder(in db: Database) throws -> (sql: String, arguments: StatementArguments) {
        let useKindIndex: Bool
        if sourceID == nil, !downloadedOnly, let kinds, kinds.count == 1, kinds != [.music] {
            useKindIndex = (try Bool.fetchOne(
                db,
                sql: "SELECT EXISTS (SELECT 1 FROM sqlite_master WHERE type = 'index' AND name = ?)",
                arguments: [LibraryCatalogSchema.kindRowidIndexName]
            )) == true
        } else {
            useKindIndex = false
        }
        return try whereClause(in: db, indexingKind: useKindIndex)
    }
}

extension LibrarySongScope {
    /// 逐行读标志位、时长做合计时,类别要不要走索引。音乐占曲库大头且 `flags`、`durationKey` 不在覆盖索引里:
    /// 走 `kind` 索引会按加入时间乱序回表几十万次,顺序扫表快三倍。
    var indexesKindInAggregates: Bool {
        sourceID != nil || downloadedOnly || !(kinds?.contains(.music) ?? true)
    }
}

/// 源内路径查询的「旁挂文件」列。
public enum LibraryCatalogSidecarColumn: String, Sendable {
    case lyricsFileName
    case coverArtFileName
}

extension LibraryCatalog {
    // MARK: - Materialization (bounded)

    /// 按 id 批量取,保持输入顺序;不存在的跳过。一次最多 `LibraryScale.maxMaterializedRows` 个。
    public func songs(
        ids: [String],
        scope: LibrarySongScope = .everything,
        file: StaticString = #fileID,
        line: UInt = #line
    ) throws -> [Song] {
        let admitted = LibraryScaleGuard.admitMaterialization(count: ids.count, file: file, line: line)
        let requested = Array(ids.prefix(admitted))
        guard !requested.isEmpty else { return [] }
        let byID = try reader.read { db in try Self.songsByID(requested, scope: scope, in: db) }
        return requested.compactMap { byID[$0] }
    }

    /// 按行号批量取,保持输入顺序;已删除的行跳过。
    public func songs(
        rowids: some Collection<Int32>,
        file: StaticString = #fileID,
        line: UInt = #line
    ) throws -> [Song] {
        let admitted = LibraryScaleGuard.admitMaterialization(count: rowids.count, file: file, line: line)
        let requested = Array(rowids.prefix(admitted))
        let byRowid = try songsByRowid(requested)
        return requested.compactMap { byRowid[$0] }
    }

    /// 行缓存用:调用方已经过了上限检查。
    func songsByRowid(_ rowids: [Int32]) throws -> [Int32: Song] {
        guard !rowids.isEmpty else { return [:] }
        return try reader.read { db in try Self.songsByRowid(rowids, in: db) }
    }

    static func songsByRowid(_ rowids: [Int32], in db: Database) throws -> [Int32: Song] {
        guard !rowids.isEmpty else { return [:] }
        var result: [Int32: Song] = [:]
        result.reserveCapacity(rowids.count)
        for chunk in chunks(of: Array(Set(rowids))) {
            let rows = try Row.fetchCursor(
                db,
                sql: """
                    SELECT \(LibraryCatalogSongCodec.selectColumns) \(LibraryCatalogSongCodec.selectFrom)
                    WHERE song.rowid IN (\(placeholders(chunk.count)))
                    """,
                arguments: StatementArguments(chunk.map(Int64.init))
            )
            while let row = try rows.next() {
                let rowid: Int64 = row[LibraryCatalogSongCodec.Column.rowid]
                result[try rowid32(rowid)] = try LibraryCatalogSongCodec.decode(row)
            }
        }
        return result
    }

    /// 行缓存按 id 取一首用:这一行连同它的行号;目录里没有时为 nil。走按 id 读专用的连接
    /// (不排在连接池后面),语句只编译一次。
    func songWithRowid(id: String) throws -> (rowid: Int32, song: Song)? {
        try pointRead { db in
            let statement = try db.cachedStatement(sql: """
                SELECT \(LibraryCatalogSongCodec.selectColumns) \(LibraryCatalogSongCodec.selectFrom) WHERE song.id = ?
                """)
            guard let row = try Row.fetchOne(statement, arguments: [id]) else { return nil }
            let rowid: Int64 = row[LibraryCatalogSongCodec.Column.rowid]
            return (try Self.rowid32(rowid), try LibraryCatalogSongCodec.decode(row))
        }
    }

    /// 行缓存按 id 取一批用:id → (行号, 歌),不存在的不在结果里。调用方已经过了上限检查。
    /// 与单首的同一个连接。
    func songsWithRowids(ids: [String]) throws -> [String: (rowid: Int32, song: Song)] {
        guard !ids.isEmpty else { return [:] }
        var result: [String: (rowid: Int32, song: Song)] = [:]
        result.reserveCapacity(ids.count)
        try pointRead { db in
            for chunk in Self.chunks(of: Array(Set(ids))) {
                let rows = try Row.fetchCursor(
                    db,
                    sql: """
                        SELECT \(LibraryCatalogSongCodec.selectColumns) \(LibraryCatalogSongCodec.selectFrom)
                        WHERE song.id IN (\(Self.placeholders(chunk.count)))
                        """,
                    arguments: StatementArguments(chunk)
                )
                while let row = try rows.next() {
                    let rowid: Int64 = row[LibraryCatalogSongCodec.Column.rowid]
                    let song = try LibraryCatalogSongCodec.decode(row)
                    result[song.id] = (try Self.rowid32(rowid), song)
                }
            }
        }
        return result
    }

    /// id → 行号,保持顺序;不存在的是 nil。
    public func rowids(forIDs ids: [String]) throws -> [Int32?] {
        let admitted = LibraryScaleGuard.admitMaterialization(count: ids.count)
        let requested = Array(ids.prefix(admitted))
        var byID: [String: Int32] = [:]
        try reader.read { db in
            for chunk in Self.chunks(of: Array(Set(requested))) {
                let rows = try Row.fetchCursor(
                    db,
                    sql: "SELECT id, rowid FROM song WHERE id IN (\(Self.placeholders(chunk.count)))",
                    arguments: StatementArguments(chunk)
                )
                while let row = try rows.next() {
                    byID[row[0]] = try Self.rowid32(row[1])
                }
            }
        }
        return requested.map { byID[$0] }
    }

    /// id → 它所在的音乐源;不在目录里的 id 不在结果里。只读两列,不物化行。
    public func sourceIDs(forIDs ids: [String]) throws -> [String: String] {
        let admitted = LibraryScaleGuard.admitMaterialization(count: ids.count)
        let requested = Array(Set(ids.prefix(admitted)))
        var result: [String: String] = [:]
        try reader.read { db in
            for chunk in Self.chunks(of: requested) {
                let rows = try Row.fetchCursor(
                    db,
                    sql: """
                        SELECT s.id, source.id FROM song s JOIN source ON source.key = s.sourceKey
                        WHERE s.id IN (\(Self.placeholders(chunk.count)))
                        """,
                    arguments: StatementArguments(chunk)
                )
                while let row = try rows.next() {
                    let id: String = row[0]
                    let source: String = row[1]
                    result[id] = source
                }
            }
        }
        return result
    }

    public func song(id: String) throws -> Song? {
        try songs(ids: [id]).first
    }

    // MARK: - Counts

    public func songCount(_ scope: LibrarySongScope = .visible) throws -> Int {
        try reader.read { db in
            let (sql, arguments) = try scope.whereClause(in: db)
            return try Int.fetchOne(db, sql: "SELECT count(*) FROM song s WHERE \(sql)", arguments: arguments) ?? 0
        }
    }

    /// 范围里的歌曲 id,只读一列、不解码整首歌。给按类别要整份 id 集合的用(不装歌曲模型的启动时补上
    /// 有声与环境音的 id 表);结果与范围同阶,调用方只拿它要小的那几类。
    public func songIDSet(_ scope: LibrarySongScope) throws -> Set<String> {
        try reader.read { db in
            let (sql, arguments) = try scope.whereClause(in: db)
            var ids = Set<String>()
            let cursor = try String.fetchCursor(db, sql: "SELECT s.id FROM song s WHERE \(sql)", arguments: arguments)
            while let id = try cursor.next() { ids.insert(id) }
            return ids
        }
    }

    public func containsSongs(_ scope: LibrarySongScope) throws -> Bool {
        try reader.read { db in
            let (sql, arguments) = try scope.whereClause(in: db)
            return try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM song s WHERE \(sql))", arguments: arguments) ?? false
        }
    }

    /// 按音乐源计数。结果大小与音乐源个数同阶。
    public func songCountsBySource(_ scope: LibrarySongScope = .everything) throws -> [String: Int] {
        try reader.read { db in
            let (sql, arguments) = try scope.whereClause(in: db)
            var result: [String: Int] = [:]
            let rows = try Row.fetchCursor(
                db,
                sql: """
                    SELECT source.id, count(*) FROM song s JOIN source ON source.key = s.sourceKey
                    WHERE \(sql) GROUP BY s.sourceKey
                    """,
                arguments: arguments
            )
            while let row = try rows.next() { result[row[0]] = row[1] }
            return result
        }
    }

    public func aggregates(_ scope: LibrarySongScope) throws -> LibraryRowList.Aggregates {
        try reader.read { db in try Self.fetchAggregates(scope, in: db) }
    }

    static func fetchAggregates(_ scope: LibrarySongScope, in db: Database) throws -> LibraryRowList.Aggregates {
        let (sql, arguments) = try scope.whereClause(in: db, indexingKind: scope.indexesKindInAggregates)
        guard let row = try Row.fetchOne(
            db,
            sql: """
                SELECT count(*), total((s.flags & \(LibraryCatalogSongFlags.playable)) != 0), total(s.durationKey)
                FROM song s WHERE \(sql)
                """,
            arguments: arguments
        ) else { return LibraryRowList.Aggregates(count: 0, playableCount: 0, totalDuration: 0) }
        let count: Int = row[0]
        let playable: Double = row[1]
        let duration: Double = row[2]
        return LibraryRowList.Aggregates(count: count, playableCount: Int(playable), totalDuration: duration)
    }

    // MARK: - Ranges in library order

    /// 范围内的行号,按库内顺序。
    public func rowList(_ scope: LibrarySongScope, includeAggregates: Bool = false) throws -> LibraryRowList {
        try rowList(aggregatesScope: includeAggregates ? scope : nil) { db in try scope.whereClauseForRowidOrder(in: db) }
    }

    /// 源内某目录下的歌:`recursive` 为 false 时只要直接子项,为 true 时连同各级子文件夹(沿文件夹树)。
    public func rowList(sourceID: String, directory: String, recursive: Bool) throws -> LibraryRowList {
        let directory = Self.normalizedDirectory(directory)
        if recursive {
            if directory.isEmpty {
                return try rowList(.source(sourceID))
            }
            return try rowList { db in
                guard let folder = try Self.folderKey(sourceID: sourceID, path: directory, in: db) else { return ("0", []) }
                return ("""
                    s.folderKey IN (
                        WITH RECURSIVE subtree(key) AS (
                            SELECT ? UNION ALL
                            SELECT f.key FROM folder f JOIN subtree ON f.parentKey = subtree.key
                            WHERE f.sourceKey = (SELECT sourceKey FROM folder WHERE key = ?))
                        SELECT key FROM subtree)
                    """, [folder, folder])
            }
        }
        return try rowList { db in
            ("s.folderKey = ?", [try Self.folderKey(sourceID: sourceID, path: directory, in: db) ?? -1])
        }
    }

    /// 同一个文件的所有行(CUE 分轨共用一个文件)。
    public func rowList(sourceID: String, filePath: String) throws -> LibraryRowList {
        try rowList { db in
            ("\(try Self.sourceKeyTerm(sourceID, in: db)) AND s.pathHash = ? AND s.filePath = ?",
             [LibraryCatalogDerivedFields.pathHash(filePath), LibraryCatalogDerivedFields.columnText(filePath)])
        }
    }

    /// 同一目录里共用某个旁挂文件(歌词、封面)的行。
    public func rowList(
        sourceID: String,
        directory: String,
        sharing column: LibraryCatalogSidecarColumn,
        fileName: String
    ) throws -> LibraryRowList {
        try rowList { db in
            ("s.folderKey = ? AND s.\(column.rawValue) = ?",
             [try Self.folderKey(sourceID: sourceID, path: Self.normalizedDirectory(directory), in: db) ?? -1,
              LibraryCatalogDerivedFields.columnText(fileName)])
        }
    }

    /// 某目录下文件名主干(去掉扩展名)的集合,最多 `limit` 个。
    public func fileStems(sourceID: String, directory: String, limit: Int = LibraryScale.maxMaterializedRows) throws -> Set<String> {
        let cap = min(max(0, limit), LibraryScale.maxMaterializedRows)
        return try reader.read { db in
            var stems: Set<String> = []
            let paths = try String.fetchCursor(
                db,
                sql: """
                    SELECT DISTINCT s.filePath FROM song s WHERE s.folderKey = ? LIMIT ?
                    """,
                arguments: [try Self.folderKey(sourceID: sourceID, path: Self.normalizedDirectory(directory), in: db) ?? -1, cap + 1]
            )
            while let path = try paths.next() {
                stems.insert(((path as NSString).lastPathComponent as NSString).deletingPathExtension)
            }
            if stems.count > cap {
                LibraryScaleGuard.admitMaterialization(count: stems.count, limit: cap)
                stems = Set(stems.prefix(cap))
            }
            return stems
        }
    }

    /// 源内某个精确路径的歌曲 id(没有就是 nil;CUE 分轨取库内顺序第一个)。
    public func songID(sourceID: String, filePath: String) throws -> String? {
        try reader.read { db in
            try String.fetchOne(
                db,
                sql: """
                    SELECT s.id FROM song s
                    WHERE s.pathHash = ? AND \(try Self.sourceKeyTerm(sourceID, in: db)) AND s.filePath = ?
                    ORDER BY s.rowid LIMIT 1
                    """,
                arguments: [LibraryCatalogDerivedFields.pathHash(filePath), LibraryCatalogDerivedFields.columnText(filePath)]
            )
        }
    }

    /// 范围内库内顺序的第一首。
    public func firstSong(_ scope: LibrarySongScope) throws -> Song? {
        let list = try rowList(limit: 1) { db in try scope.whereClauseForRowidOrder(in: db) }
        return try songs(rowids: list.rowids).first
    }

    /// 流式遍历一个范围的 (行号, id, 路径),按库内顺序;`body` 返回 false 时提前结束。
    /// 内存只占一批。
    public func forEachSongIdentity(
        _ scope: LibrarySongScope,
        _ body: (_ rowid: Int32, _ id: String, _ filePath: String) throws -> Bool
    ) throws {
        try reader.read { db in
            let (sql, arguments) = try scope.whereClauseForRowidOrder(in: db)
            let rows = try Row.fetchCursor(
                db,
                sql: "SELECT s.rowid, s.id, s.filePath FROM song s WHERE \(sql) ORDER BY s.rowid",
                arguments: arguments
            )
            try rows.forEachReleasingTemporaries { row in try body(try Self.rowid32(row[0]), row[1], row[2]) }
        }
    }

    /// 流式遍历一个范围的 (行号, 标题),按库内顺序;`body` 返回 false 时提前结束。只读这两列,不物化整首歌:
    /// 按标题粗筛候选(找「同一首歌的另一份」)时用,命中的行号再交给 `songs(rowids:)`。
    public func forEachSongTitle(
        _ scope: LibrarySongScope,
        _ body: (_ rowid: Int32, _ title: String) throws -> Bool
    ) throws {
        try reader.read { db in
            let (sql, arguments) = try scope.whereClauseForRowidOrder(in: db)
            let rows = try Row.fetchCursor(
                db,
                sql: "SELECT s.rowid, s.title FROM song s WHERE \(sql) ORDER BY s.rowid",
                arguments: arguments
            )
            try rows.forEachReleasingTemporaries { row in try body(try Self.rowid32(row[0]), row[1]) }
        }
    }

    /// 流式遍历一个范围的 (行号, 标题, 路径),按库内顺序;`body` 返回 false 时提前结束。只读这三列:别的设备的
    /// 歌单成员、播放记录按路径或标题认本机的歌时,一遍筛出候选(与内存模型一遍扫整库数组相同),命中的行号再交给
    /// `songs(rowids:)`。列里存的文本把 NUL 换成了 U+FFFD,要按原文比的调用方对带 U+FFFD 的行物化之后再比。
    public func forEachSongTitleAndPath(
        _ scope: LibrarySongScope,
        _ body: (_ rowid: Int32, _ title: String, _ filePath: String) throws -> Bool
    ) throws {
        try reader.read { db in
            let (sql, arguments) = try scope.whereClauseForRowidOrder(in: db)
            let rows = try Row.fetchCursor(
                db,
                sql: "SELECT s.rowid, s.title, s.filePath FROM song s WHERE \(sql) ORDER BY s.rowid",
                arguments: arguments
            )
            try rows.forEachReleasingTemporaries { row in try body(try Self.rowid32(row[0]), row[1], row[2]) }
        }
    }

    /// 整库导出这类长读:`body` 在一个读事务里做完,从头到尾看到的是目录的同一个版本 —— 其间别处提交的写
    /// (扫描的一批、补读的歌词)看不见,不会前半旧、后半新。返回 `body` 的结果与这个版本的修订号。
    /// `body` 拿到的读法只在这一次调用里用,不要留到外面。
    public func readingOneVersion<T>(
        _ body: (LibraryCatalogVersionRead) throws -> T
    ) throws -> (value: T, revision: Int64) {
        try reader.read { db in
            // 先读一次修订号:读事务的快照在第一条查询时定下,之后各页都在它上面。
            let revision = try Self.revision(in: db)
            return (try body(LibraryCatalogVersionRead(db: db)), revision)
        }
    }

    /// 流式遍历一个范围的整首歌,按库内顺序,每批 `LibraryScale.importBatchSize` 首。
    public func forEachSong(
        _ scope: LibrarySongScope,
        _ body: (_ rowid: Int32, _ song: Song) throws -> Bool
    ) throws {
        var lastRowid: Int32 = 0
        while true {
            let batch = try songBatch(scope, after: lastRowid, limit: LibraryScale.importBatchSize)
            guard let last = batch.last else { return }
            let keepGoing = try autoreleasepool { () throws -> Bool in
                for (rowid, song) in batch {
                    guard try body(rowid, song) else { return false }
                }
                return true
            }
            guard keepGoing else { return }
            lastRowid = last.rowid
            if batch.count < LibraryScale.importBatchSize { return }
            LibraryCatalogWalks.pauseBetweenBatches()
        }
    }

    /// 流式遍历的一批:范围里行号大于 `rowid` 的下 `limit` 首整首歌,按库内顺序。一批一个短的读事务,返回之后
    /// 什么都不占;不足 `limit` 首就是走到头了。能停下、以后接着走的遍历(`LibraryCatalogWalk`)自己记行号,一批批要。
    func songBatch(
        _ scope: LibrarySongScope, after rowid: Int32, limit: Int
    ) throws -> [(rowid: Int32, song: Song)] {
        var batch: [(rowid: Int32, song: Song)] = []
        // 每一批读与回调各放掉一次自动释放对象:整库遍历在后台任务里一走就是几十万首,任务结束前不放就一直攒着
        // (启动时几个这样的遍历同时跑,真机 d12 的内存高峰就在那一段)。
        try autoreleasepool { try reader.read { db in
            let (sql, arguments) = try scope.whereClauseForRowidOrder(in: db)
            var batchArguments = arguments
            batchArguments += [Int64(rowid), limit]
            let rows = try Row.fetchCursor(
                db,
                sql: """
                    SELECT \(LibraryCatalogSongCodec.selectColumns.replacingOccurrences(of: "song.", with: "s."))
                    FROM song s JOIN source ON source.key = s.sourceKey
                    WHERE \(sql) AND s.rowid > ? ORDER BY s.rowid LIMIT ?
                    """,
                arguments: batchArguments
            )
            while let row = try rows.next() {
                let rowid: Int64 = row[LibraryCatalogSongCodec.Column.rowid]
                batch.append((try Self.rowid32(rowid), try LibraryCatalogSongCodec.decode(row)))
            }
        } }
        walkedRowCounts.withLock { [count = batch.count] in $0.songs += count }
        return batch
    }

    // MARK: - Helpers

    /// 库内顺序就是行号顺序(导入按 (orderKey, id) 写入、新行追加到尾)。
    func rowList(
        orderBy: String = "s.rowid",
        aggregatesScope: LibrarySongScope? = nil,
        limit: Int? = nil,
        where makeWhere: (Database) throws -> (String, StatementArguments)
    ) throws -> LibraryRowList {
        try reader.read { db in
            let revision = try Self.revision(in: db)
            let (whereSQL, arguments) = try makeWhere(db)
            var rowids = ContiguousArray<Int32>()
            let limitSQL = limit.map { " LIMIT \($0)" } ?? ""
            let cursor = try Int64.fetchCursor(
                db,
                sql: "SELECT s.rowid FROM song s WHERE \(whereSQL) ORDER BY \(orderBy)\(limitSQL)",
                arguments: arguments
            )
            while let rowid = try cursor.next() { rowids.append(try Self.rowid32(rowid)) }
            let aggregates = try aggregatesScope.map { try Self.fetchAggregates($0, in: db) }
            return LibraryRowList(rowids: rowids, revision: revision, aggregates: aggregates)
        }
    }

    /// 去掉目录参数末尾的斜杠("Music/X/" 与 "Music/X" 是同一个目录;根 "/" 不动)。
    static func normalizedDirectory(_ directory: String) -> String {
        var value = directory
        while value.count > 1, value.hasSuffix("/") { value.removeLast() }
        return value
    }

    /// 源内某个目录(与 `AlbumArtistInferencePolicy.directory(ofPath:)` 同一口径)的文件夹键。
    static func folderKey(sourceID: String, path: String, in db: Database) throws -> Int64? {
        guard let sourceKey = try Int64.fetchOne(db, sql: "SELECT key FROM source WHERE id = ?", arguments: [sourceID]) else {
            return nil
        }
        var parent: Int64 = 0
        for component in GroupingMaintenance.folderChain(of: path) {
            guard let key = try Int64.fetchOne(db, sql: """
                SELECT key FROM folder WHERE sourceKey = ? AND parentKey = ? AND name = ? AND oddPath = ?
                """, arguments: [sourceKey, parent, component.name, component.oddPath]) else { return nil }
            parent = key
        }
        return parent == 0 ? nil : parent
    }

    /// `s.sourceKey = <键>`;目录里没有这个源时是恒假。
    static func sourceKeyTerm(_ sourceID: String, in db: Database) throws -> String {
        guard let key = try Int64.fetchOne(db, sql: "SELECT key FROM source WHERE id = ?", arguments: [sourceID]) else {
            return "0"
        }
        return "s.sourceKey = \(key)"
    }

    static func placeholders(_ count: Int) -> String {
        Array(repeating: "?", count: count).joined(separator: ",")
    }

    static func chunks<T>(of values: [T], size: Int = 900) -> [ArraySlice<T>] {
        stride(from: 0, to: values.count, by: size).map { values[$0..<min($0 + size, values.count)] }
    }
}

/// `LibraryCatalog.readingOneVersion` 交给调用方的读法:同一个读事务(目录的同一个版本)里列范围内的行号、
/// 按行号取整首歌。只在那一次调用里有效。
public struct LibraryCatalogVersionRead {
    let db: Database

    /// 范围内的行号,按库内顺序。
    public func rowids(_ scope: LibrarySongScope) throws -> ContiguousArray<Int32> {
        let (whereSQL, arguments) = try scope.whereClauseForRowidOrder(in: db)
        var rowids = ContiguousArray<Int32>()
        let cursor = try Int64.fetchCursor(
            db, sql: "SELECT s.rowid FROM song s WHERE \(whereSQL) ORDER BY s.rowid", arguments: arguments
        )
        while let rowid = try cursor.next() { rowids.append(try LibraryCatalog.rowid32(rowid)) }
        return rowids
    }

    /// 一个范围的整首歌逐首交给 `body`,按库内顺序,一条语句流式读(内存里只有当前这一首);`body` 返回 false 停下。
    public func forEachSong(_ scope: LibrarySongScope, _ body: (_ rowid: Int32, _ song: Song) throws -> Bool) throws {
        let (whereSQL, arguments) = try scope.whereClauseForRowidOrder(in: db)
        let rows = try Row.fetchCursor(
            db,
            sql: """
                SELECT \(LibraryCatalogSongCodec.selectColumns.replacingOccurrences(of: "song.", with: "s."))
                FROM song s JOIN source ON source.key = s.sourceKey
                WHERE \(whereSQL) ORDER BY s.rowid
                """,
            arguments: arguments
        )
        try rows.forEachReleasingTemporaries { row in
            let rowid: Int64 = row[LibraryCatalogSongCodec.Column.rowid]
            return try body(try LibraryCatalog.rowid32(rowid), try LibraryCatalogSongCodec.decode(row))
        }
    }

    /// 按行号批量取,保持输入顺序;这个版本里没有的行跳过。一次最多 `LibraryScale.maxMaterializedRows` 个。
    public func songs(
        rowids: some Collection<Int32>,
        file: StaticString = #fileID,
        line: UInt = #line
    ) throws -> [Song] {
        let admitted = LibraryScaleGuard.admitMaterialization(count: rowids.count, file: file, line: line)
        let requested = Array(rowids.prefix(admitted))
        let byRowid = try LibraryCatalog.songsByRowid(requested, in: db)
        return requested.compactMap { byRowid[$0] }
    }
}

enum LibraryCatalogPath {
    /// 以 `prefix` 开头的字符串的严格上界:把最后一个码位加一(UTF-8 字节序与码位序一致)。
    static func upperBound(forPrefix prefix: String) -> String {
        var scalars = Array(prefix.unicodeScalars)
        while let last = scalars.popLast() {
            var next = last.value + 1
            if next == 0xD800 { next = 0xE000 }
            if next <= 0x10FFFF, let scalar = Unicode.Scalar(next) {
                scalars.append(scalar)
                var view = String.UnicodeScalarView()
                view.append(contentsOf: scalars)
                return String(view)
            }
        }
        return "\u{10FFFF}\u{10FFFF}"
    }
}

extension LibraryCatalog {
    /// SQLite literal prefilter result bounded by caller limits for responsive catalog search.
    public struct LiteralSearchMatches: Sendable {
        public let artists: [Artist]
        public let albums: [Album]
        // crash-pattern: allow library-array-property 上限由 songLimit / LibraryScaleGuard.admitMaterialization 约束，仅返回当前查询的命中小窗口
        public let songs: [Song]
        public let compilationAlbums: [(albumID: String, songID: String)]
    }

    public func literalSearchMatches(
        query: String,
        scope: LibrarySongScope = .visible,
        artistLimit: Int = 12,
        albumLimit: Int = LibraryScale.maxMaterializedRows,
        songLimit: Int = 480
    ) throws -> LiteralSearchMatches {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return LiteralSearchMatches(artists: [], albums: [], songs: [], compilationAlbums: [])
        }
        let escaped = trimmed
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "%", with: "\\%")
            .replacingOccurrences(of: "_", with: "\\_")
        let prefixPattern = escaped + "%"
        let containsPattern = "%" + escaped + "%"
        let noCase = DatabaseCollation.localizedCaseInsensitiveCompare.name
        let maxArtists = artistLimit > 0
            ? LibraryScaleGuard.admitMaterialization(count: artistLimit) : 0
        let maxAlbums = albumLimit > 0
            ? LibraryScaleGuard.admitMaterialization(count: albumLimit) : 0
        let maxSongs = songLimit > 0
            ? LibraryScaleGuard.admitMaterialization(count: songLimit) : 0

        return try reader.read { db in
            let splits = try Self.visibleSplitsLibrary(in: db)

            var artists: [Artist] = []
            if maxArtists > 0 {
                let compact = escaped.replacingOccurrences(of: " ", with: "")
                let names = Self.searchArtistNamesSQL(splits: splits)
                let ids = try String.fetchCursor(db, sql: """
                    SELECT id FROM (\(names))
                    WHERE replace(name, ' ', '') LIKE ? ESCAPE '\\'
                    ORDER BY CASE
                        WHEN name COLLATE \(noCase) = ? THEN 0
                        WHEN replace(name, ' ', '') COLLATE \(noCase) = ? THEN 1
                        WHEN replace(name, ' ', '') LIKE ? ESCAPE '\\' THEN 2
                        ELSE 3 END, name COLLATE \(noCase), ref
                    LIMIT ?
                    """, arguments: [
                        "%" + compact + "%", trimmed, trimmed.replacingOccurrences(of: " ", with: ""), compact + "%", maxArtists
                    ])
                while let id = try ids.next() {
                    try Task.checkCancellation()
                    if let artist = try Self.visibleTrackArtist(id: id, splits: splits, in: db)
                        ?? albumArtistCredits(id: id, in: db, visit: { _ in }) {
                        artists.append(artist)
                    }
                }
            }

            var albums: [Album] = []
            if maxAlbums > 0 {
                let probe = splits ? " AND \(Self.visibleAlbumProbe("album.key"))" : ""
                let rows = try Int64.fetchAll(
                    db,
                    sql: """
                        SELECT key FROM album
                        WHERE (
                            title LIKE ? ESCAPE '\\'
                            OR artistName LIKE ? ESCAPE '\\'
                            OR COALESCE(sourceArtistNames, '') LIKE ? ESCAPE '\\'
                        )\(probe)
                        ORDER BY
                            CASE
                                WHEN title COLLATE \(noCase) = ? THEN 0
                                WHEN artistName COLLATE \(noCase) = ? THEN 1
                                WHEN title LIKE ? ESCAPE '\\' OR artistName LIKE ? ESCAPE '\\' THEN 2
                                ELSE 3
                            END,
                            \(Self.albumWallOrder(db))
                        LIMIT ?
                        """,
                    arguments: [
                        containsPattern, containsPattern, containsPattern,
                        trimmed, trimmed, prefixPattern, prefixPattern,
                        maxAlbums,
                    ]
                )
                let keys = try rows.map(Self.rowid32)
                albums = keys.isEmpty ? [] : try Self.fetchAlbums(keys: keys, splits: splits, in: db)
            }

            var songs: [Song] = []
            var compilationAlbums: [(albumID: String, songID: String)] = []
            if maxSongs > 0 {
                let (scopeWhere, scopeArgs) = try scope.whereClause(in: db)
                let songMatchSQL = """
                    s.title LIKE ? ESCAPE '\\'
                    OR COALESCE(s.artistName, '') LIKE ? ESCAPE '\\'
                    OR COALESCE(s.albumTitle, '') LIKE ? ESCAPE '\\'
                    OR COALESCE(s.albumArtistName, '') LIKE ? ESCAPE '\\'
                    OR s.rowid IN (
                        SELECT sal.songRowid FROM songArtistLookup AS sal
                        JOIN artist AS a ON a.key = sal.artistRef
                        WHERE a.name LIKE ? ESCAPE '\\'
                    )
                    """
                let extraSongParams: [any DatabaseValueConvertible] = [
                    containsPattern, containsPattern, containsPattern, containsPattern, containsPattern,
                    containsPattern, containsPattern, containsPattern,
                    trimmed, trimmed, trimmed, trimmed,
                    prefixPattern, prefixPattern, prefixPattern, prefixPattern,
                    containsPattern, containsPattern, containsPattern, containsPattern, containsPattern,
                    maxSongs,
                ]
                var songArgs = scopeArgs
                songArgs += StatementArguments(extraSongParams)
                let rowids = try Int64.fetchAll(
                    db,
                    sql: """
                        SELECT s.rowid FROM song AS s
                        WHERE (\(scopeWhere))
                          AND (
                              \(songMatchSQL)
                              OR s.filePath LIKE ? ESCAPE '\\'
                              OR COALESCE(s.serverFilePath, '') LIKE ? ESCAPE '\\'
                              OR COALESCE(s.fileNameOverride, '') LIKE ? ESCAPE '\\'
                          )
                        ORDER BY
                            CASE
                                WHEN s.title COLLATE \(noCase) = ?
                                  OR COALESCE(s.artistName, '') COLLATE \(noCase) = ?
                                  OR COALESCE(s.albumTitle, '') COLLATE \(noCase) = ?
                                  OR COALESCE(s.albumArtistName, '') COLLATE \(noCase) = ? THEN 0
                                WHEN s.title LIKE ? ESCAPE '\\'
                                  OR COALESCE(s.artistName, '') LIKE ? ESCAPE '\\'
                                  OR COALESCE(s.albumTitle, '') LIKE ? ESCAPE '\\'
                                  OR COALESCE(s.albumArtistName, '') LIKE ? ESCAPE '\\' THEN 1
                                WHEN \(songMatchSQL) THEN 2
                                ELSE 3
                            END,
                            s.rowid
                        LIMIT ?
                        """,
                    arguments: songArgs
                ).map(Self.rowid32)
                if !rowids.isEmpty {
                    let byRowid = try Self.songsByRowid(rowids, in: db)
                    songs = rowids.compactMap { byRowid[$0] }
                }

                if maxAlbums > 0 {
                    let extraAlbumParams: [any DatabaseValueConvertible] = [
                        containsPattern, containsPattern, containsPattern, containsPattern, containsPattern,
                        maxAlbums,
                    ]
                    var albumArgs = scopeArgs
                    albumArgs += StatementArguments(extraAlbumParams)
                    let rows = try Row.fetchAll(
                        db,
                        sql: """
                            SELECT DISTINCT alb.id, s.id FROM song AS s
                            JOIN album AS alb ON alb.key = s.effectiveAlbumRef
                            WHERE (\(scopeWhere))
                              AND (\(songMatchSQL))
                            LIMIT ?
                            """,
                        arguments: albumArgs
                    )
                    var seenAlbumIDs = Set<String>()
                    for row in rows {
                        let albumID: String = row[0]
                        guard seenAlbumIDs.insert(albumID).inserted else { continue }
                        compilationAlbums.append((albumID: albumID, songID: row[1]))
                    }
                }
            }

            return LiteralSearchMatches(
                artists: artists,
                albums: albums,
                songs: songs,
                compilationAlbums: compilationAlbums
            )
        }
    }
}
