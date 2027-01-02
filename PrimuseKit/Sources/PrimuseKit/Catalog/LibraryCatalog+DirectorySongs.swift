import Foundation
import GRDB

extension LibraryCatalog {
    /// 源内一个目录里直接放着的歌,在 `scope` 内,按库内顺序(行号)。目录的口径同
    /// `rowList(sourceID:directory:recursive: false)`:文件夹键相同(`AlbumArtistInferencePolicy.directory(ofPath:)`)。
    /// 多于 `limit` 首时返回 nil:调用方当「答不了」,不截断;目录里没有这个目录时是空的。
    ///
    /// 标签编辑器的翻页队列(同源同目录的歌)在歌曲模型不在内存里时用(6c 单元 4 U9b)。一条按文件夹键的查询
    /// (`song_folder` 索引),至多物化 `limit` 首。
    public func directorySongs(
        sourceID: String,
        directory: String,
        scope: LibrarySongScope = .visible,
        limit: Int = LibraryScale.maxMaterializedRows
    ) throws -> [Song]? {
        let cap = min(max(0, limit), LibraryScale.maxMaterializedRows)
        return try reader.read { db -> [Song]? in
            guard let folder = try Self.folderKey(sourceID: sourceID, path: Self.normalizedDirectory(directory), in: db) else {
                return []
            }
            let (scopeSQL, scopeArguments) = try scope.whereClause(in: db)
            var arguments: StatementArguments = [folder]
            arguments += scopeArguments
            arguments += [cap + 1]
            let rows = try Row.fetchCursor(
                db,
                sql: """
                    SELECT \(LibraryCatalogSongCodec.selectColumns) FROM song s
                    JOIN source ON source.key = s.sourceKey
                    WHERE s.folderKey = ? AND \(scopeSQL) ORDER BY s.rowid LIMIT ?
                    """.replacingOccurrences(of: "song.", with: "s."),
                arguments: arguments
            )
            var songs: [Song] = []
            while let row = try rows.next() {
                if songs.count == cap { return nil }
                songs.append(try LibraryCatalogSongCodec.decode(row))
            }
            return songs
        }
    }

    /// `folders`(源 → 目录)的其他写法里直接放着的歌:各级名字只差大小写或 Unicode 组合形式的文件夹,`folders` 里
    /// 写着的那些不算。不分大小写的卷上它们是同一个文件夹,删歌词、封面之前要知道那边还有没有歌在用。
    /// 只用来决定留不留,不能当成「同一个文件」。
    ///
    /// 沿文件夹表逐级往下找,同一批里每个上级目录的子文件夹只列一遍,不扫歌曲表;平时一首歌也不用读。
    public func songsInRespelledFolders(_ folders: [String: Set<String>]) throws -> [Song] {
        try reader.read { db in
            var keys = Set<Int64>()
            let children = try db.cachedStatement(sql: "SELECT key, name FROM folder WHERE sourceKey = ? AND parentKey = ?")
            for (sourceID, paths) in folders {
                guard let source = try Int64.fetchOne(db, sql: "SELECT key FROM source WHERE id = ?", arguments: [sourceID]) else { continue }
                let paths = paths.map(Self.normalizedDirectory)
                let chains = paths.map { path in
                    GroupingMaintenance.folderChain(of: path).map { SourceFileDeletionPolicy.sidecarComparisonPath($0.name) }[...]
                }
                var pending = [(parents: [Int64(0)], below: chains)]
                while let (parents, below) = pending.popLast() {
                    let wanted = Dictionary(grouping: below.filter { !$0.isEmpty }, by: { $0[$0.startIndex] })
                    if wanted.isEmpty { continue }
                    var matches: [String: [Int64]] = [:]
                    for parent in parents {
                        let rows = try Row.fetchCursor(children, arguments: [source, parent])
                        while let row = try rows.next() {
                            let name = SourceFileDeletionPolicy.sidecarComparisonPath(row[1])
                            if wanted[name] != nil { matches[name, default: []].append(row[0]) }
                        }
                    }
                    for (name, found) in matches {
                        let rest = wanted[name, default: []].map { $0.dropFirst() }
                        if rest.contains(where: \.isEmpty) { keys.formUnion(found) }
                        pending.append((found, rest))
                    }
                }
                for path in paths {
                    if let exact = try Self.folderKey(sourceID: sourceID, path: path, in: db) { keys.remove(exact) }
                }
            }
            var songs: [Song] = []
            for chunk in Self.chunks(of: keys.sorted()) {
                let rows = try Row.fetchCursor(
                    db,
                    sql: """
                        SELECT \(LibraryCatalogSongCodec.selectColumns) FROM song
                        JOIN source ON source.key = song.sourceKey
                        WHERE song.folderKey IN (\(Self.placeholders(chunk.count))) ORDER BY song.rowid
                        """,
                    arguments: StatementArguments(chunk)
                )
                while let row = try rows.next() { songs.append(try LibraryCatalogSongCodec.decode(row)) }
            }
            return songs
        }
    }
}
