import Foundation
import GRDB

/// 音乐源的文件页在歌曲模型不在内存里时要问曲库目录的两样(U12):各目录里(含子目录)有几首已入库,这一层列出来的
/// 文件各是曲库里的哪几首。同模型在内存里时按 `visibleSongs(forSourceID:)` 建的 `SourceFileBrowserPolicy.LibraryIndex`
/// 与 `songsByPath`,只是不在内存里摆这个源的整份歌。
///
/// 标成「不放进资料库」的文件夹:目录上的「已入库」不数它们的歌;问这几个文件是哪几首时照给,播放、改名、移动、删除都要用
/// 它们的行,不给的话页面会把扫描过的文件说成「还没入库」。
extension LibraryCatalog {
    /// 这个源的可见歌曲按目录数(同 `LibraryIndex(songPaths:countsFolders: true)` 的 `songCount(inFolder:)`):
    /// 路径流式读一遍,只留每个目录一个数。停用的源一首都没有(同可见的歌)。列里的路径把 NUL 换成了 U+FFFD。
    public func sourceFolderSongCounts(
        sourceID: String, isCancelled: () -> Bool = { false }
    ) throws -> SourceFileBrowserPolicy.LibraryIndex {
        var counter = SourceFileBrowserPolicy.LibraryIndex.FolderCounter()
        try forEachSongIdentity(LibrarySongScope(sourceID: sourceID)) { _, _, filePath in
            counter.add(songPath: filePath)
            return !isCancelled()
        }
        if isCancelled() { throw CancellationError() }
        return counter.index
    }

    /// 这些文件在曲库里的歌(「不放进资料库」的也给):这个源的歌曲里路径就是其中之一的,库内顺序(同一个文件的 CUE 分轨按库内顺序挨着)。
    /// 按路径的哈希走 `song_path` 索引,再按列里的字核对。多于 `limit` 首时 nil(调用方占用模型照内存答)。
    public func songs(
        sourceID: String, filePaths: some Collection<String>, limit: Int = LibraryScale.maxMaterializedRows
    ) throws -> [Song]? {
        // 同一层可能有写法等价但 UTF-8 不同的两首歌，索引和核对必须使用相同的字节。
        var distinct = Set<Data>()
        var keys = Set<Int64>()
        for path in filePaths {
            let stored = LibraryCatalogDerivedFields.columnText(path)
            if distinct.insert(Data(stored.utf8)).inserted {
                keys.insert(LibraryCatalogDerivedFields.stableHash(stored))
            }
        }
        guard !distinct.isEmpty else { return [] }
        let wanted = distinct, hashes = Array(keys)
        let cap = min(max(0, limit), LibraryScale.maxMaterializedRows)
        let rowids: [Int32]? = try reader.read { db in
            let (scopeSQL, scopeArguments) = try LibrarySongScope(sourceID: sourceID, includesExcluded: true).whereClause(in: db)
            var found: [Int32] = []
            for chunk in Self.chunks(of: hashes) {
                var arguments = StatementArguments(chunk)
                arguments += scopeArguments
                let rows = try Row.fetchCursor(
                    db,
                    sql: "SELECT s.rowid, s.filePath FROM song s WHERE s.pathHash IN (\(Self.placeholders(chunk.count))) AND \(scopeSQL)",
                    arguments: arguments
                )
                while let row = try rows.next() {
                    guard wanted.contains(Data((row[1] as String).utf8)) else { continue }
                    found.append(try Self.rowid32(row[0]))
                    if found.count > cap { return nil }
                }
            }
            return found.sorted()
        }
        guard let rowids else { return nil }
        return try songs(rowids: rowids)
    }

    /// 文件页「播放这个文件夹」的队列:这个源的可见歌曲里在这个目录里(含子目录)的,同 `SourceFilesModel.songs(underFolder:)`
    /// —— 目录是根("/" 或空)时全部,否则路径以「目录/」开头的;按路径(`localizedStandardCompare`)排,同一个文件的几首按库内顺序。
    /// 给行号(调用方再物化);多于 `limit` 首时 nil。路径一遍流式读,只留这个目录里的。
    /// `includesExcluded`:这个文件夹自己就标成了「不放进资料库」,在文件页里点了播放,放的就是它里面的;放它上级时不带它。
    public func sourceFolderQueueRowids(
        sourceID: String, folder path: String, includesExcluded: Bool = false, limit: Int = LibraryScale.maxMaterializedRows
    ) throws -> [Int32]? {
        let prefix = path.hasSuffix("/") ? path : path + "/"
        let isRoot = path == "/" || path.isEmpty
        var members: [(path: String, rowid: Int32)] = []
        var overflow = false
        // crash-pattern: allow whole-source-walk-for-one-folder 点一下「播放这个文件夹」走一遍,不在循环里
        try forEachSongIdentity(LibrarySongScope(sourceID: sourceID, includesExcluded: includesExcluded)) { rowid, _, filePath in
            guard isRoot || filePath.hasPrefix(prefix) else { return true }
            members.append((filePath, rowid))
            overflow = members.count > limit
            return !overflow
        }
        guard !overflow else { return nil }
        return members.sorted { lhs, rhs in
            switch lhs.path.localizedStandardCompare(rhs.path) {
            case .orderedAscending: true
            case .orderedDescending: false
            case .orderedSame: lhs.rowid < rhs.rowid
            }
        }.map(\.rowid)
    }

    /// Lightweight per-row projection for computing `album.nfo` folder marks across an entire source
    /// without truncating at `LibraryScale.maxMaterializedRows` or materializing whole-source `[Song]` arrays.
    public struct FolderMarkRow: Sendable, Equatable {
        public let rowid: Int32
        public let id: String
        public let albumID: String?
        public let filePath: String
    }

    /// Streams every row of `sourceID` (visible / enabled) returning compact folder-mark projections.
    public func forEachFolderMarkRow(
        sourceID: String,
        _ body: (FolderMarkRow) throws -> Bool
    ) throws {
        typealias Column = LibraryCatalogSongCodec.Column
        try reader.read { db in
            let (scopeSQL, scopeArguments) = try LibrarySongScope.source(sourceID, includesDisabled: false).whereClause(in: db)
            let rows = try Row.fetchCursor(
                db,
                sql: """
                    SELECT s.rowid, s.id, s.albumID, s.filePath,
                           CASE WHEN s.extra IS NOT NULL AND (instr(s.id, char(65533)) > 0
                                    OR instr(s.albumID, char(65533)) > 0
                                    OR instr(s.filePath, char(65533)) > 0) THEN s.extra END
                    FROM song s WHERE \(scopeSQL) ORDER BY s.rowid
                    """,
                arguments: scopeArguments
            )
            var strings: [Int: String] = [:]
            var doubles: [Int: UInt64] = [:]
            try rows.forEachReleasingTemporaries { row in
                var id: String = row[1]
                var albumID: String? = row[2]
                var filePath: String = row[3]
                if let blob = row.dataNoCopy(atIndex: 4) {
                    strings.removeAll(keepingCapacity: true)
                    var reader = ExtraReader(blob)
                    try LibraryCatalogSongCodec.decodeOverrides(&reader, strings: &strings, doubles: &doubles)
                    if let overrideID = strings[Column.id] { id = overrideID }
                    if let overrideAlbumID = strings[Column.albumID] { albumID = overrideAlbumID }
                    if let overridePath = strings[Column.filePath] { filePath = overridePath }
                }
                return try body(FolderMarkRow(
                    rowid: try Self.rowid32(row[0]),
                    id: id,
                    albumID: albumID,
                    filePath: filePath
                ))
            }
        }
    }
}
