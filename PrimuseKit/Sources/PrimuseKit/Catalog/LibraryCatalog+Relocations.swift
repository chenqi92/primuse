import Foundation
import GRDB

// MARK: - 文件与目录搬迁在歌曲模型不在内存里时要问曲库目录的两样(S7g)

/// 歌曲行搬去的新位置(同一个源内改名、挪目录)。按它解析推断专辑艺人用的目录表示。
public struct LibraryCatalogFileLocation: Hashable, Sendable {
    public let sourceID: String
    public let filePath: String

    public init(sourceID: String, filePath: String) {
        self.sourceID = sourceID
        self.filePath = filePath
    }
}

extension LibraryCatalogVersionRead {
    /// 文件页给目录改名或挪位置时,找出这个源里路径落在 `oldPath` 下面的全部歌曲(按库内顺序,经 `admits` 筛掉本机移除的行)。
    /// 先只扫 `(rowid, filePath)` 两列,只解码命中的行;命中多过 `limit`(至多 `LibraryScale.maxMaterializedRows`)时返回 nil,
    /// 调用方占回歌曲模型按整库数组搬 —— 从不拿截断的列表去改写目录。
    public func relocatableSongs(
        sourceID: String,
        from oldPath: String,
        to newPath: String,
        admits: (Song) -> Bool = { _ in true },
        limit: Int = LibraryScale.maxMaterializedRows
    ) throws -> [Song]? {
        guard limit >= 0 else { return nil }
        let cap = min(limit, LibraryScale.maxMaterializedRows)
        guard let sourceKey = try Int64.fetchOne(db, sql: "SELECT key FROM source WHERE id = ?", arguments: [sourceID]) else {
            return []
        }
        var candidateRowids: [Int64] = []
        let cursor = try Row.fetchCursor(
            db,
            sql: "SELECT rowid, filePath FROM song WHERE sourceKey = ? ORDER BY rowid",
            arguments: [sourceKey]
        )
        while let row = try cursor.next() {
            let path: String = row[1]
            // 列里的路径把 NUL 换成了 U+FFFD:含替换符的行解码后再拿原文核对一次。
            if SourceFolderRelocationPolicy.relocatedPath(path, from: oldPath, to: newPath) != nil
                || path.contains("\u{FFFD}") {
                candidateRowids.append(row[0])
            }
        }
        guard !candidateRowids.isEmpty else { return [] }
        var matched: [Song] = []
        for chunk in LibraryCatalog.chunks(of: candidateRowids, size: 512) {
            let rows = try Row.fetchCursor(
                db,
                sql: """
                    SELECT \(LibraryCatalogSongCodec.selectColumns)
                    \(LibraryCatalogSongCodec.selectFrom)
                    WHERE song.rowid IN (\(LibraryCatalog.placeholders(chunk.count)))
                    ORDER BY song.rowid
                    """,
                arguments: StatementArguments(Array(chunk))
            )
            while let row = try rows.next() {
                let song = try LibraryCatalogSongCodec.decode(row)
                guard SourceFolderRelocationPolicy.relocatedPath(song.filePath, from: oldPath, to: newPath) != nil,
                      admits(song) else { continue }
                guard matched.count < cap else { return nil }
                matched.append(song)
            }
        }
        return matched
    }

    /// 同一源内搬了文件的行:在同一个目录版本里算出每个新位置的推断目录表示(与 `LibraryCatalogRegroupRow.directory`
    /// 同一空间:路径寻址的源用目录路径,按父文件夹表推断的源查 `fileParent`),
    /// 以及搬完这一批之后 `amongSourceIDs` 里哪些源仍有至少两个不同目录(`hasDirectoryAuthority`)。
    public func relocatedDirectoriesAndAuthority(
        locations: Set<LibraryCatalogFileLocation>,
        finalMovesBySongID: [String: LibraryCatalogFileLocation],
        amongSourceIDs: Set<String>
    ) throws -> (directories: [LibraryCatalogFileLocation: String?], authority: Set<String>) {
        struct SourceTraitsRow {
            let key: Int64
            let usesFolderParents: Bool
            let hasDirectoryAuthority: Bool
        }
        let allSources = amongSourceIDs
            .union(locations.map(\.sourceID))
            .union(finalMovesBySongID.values.map(\.sourceID))
        var sourceRows: [String: SourceTraitsRow] = [:]
        for chunk in LibraryCatalog.chunks(of: Array(allSources).sorted()) {
            let rows = try Row.fetchCursor(
                db,
                sql: """
                    SELECT key, id, usesFolderParents, hasDirectoryAuthority FROM source
                    WHERE id IN (\(LibraryCatalog.placeholders(chunk.count)))
                    """,
                arguments: StatementArguments(Array(chunk))
            )
            while let row = try rows.next() {
                let id: String = row[1]
                sourceRows[id] = SourceTraitsRow(
                    key: row[0],
                    usesFolderParents: (row[2] as Int) != 0,
                    hasDirectoryAuthority: (row[3] as Int) != 0
                )
            }
        }

        var directories: [LibraryCatalogFileLocation: String?] = [:]
        var tokensByLocation: [LibraryCatalogFileLocation: String?] = [:]
        var folderTokensByPath: [LibraryCatalogFileLocation: String] = [:]
        for location in locations {
            if let source = sourceRows[location.sourceID], source.usesFolderParents {
                let parent = try String.fetchOne(
                    db.cachedStatement(sql: "SELECT parent FROM fileParent WHERE sourceKey = ? AND filePath = ?"),
                    arguments: [source.key, LibraryCatalogDerivedFields.columnText(location.filePath)]
                ).map(LibraryCatalogDerivedFields.columnText)
                directories[location] = parent
                tokensByLocation[location] = parent
            } else {
                let dirPath = AlbumArtistInferencePolicy.directory(ofPath: location.filePath)
                directories[location] = dirPath
                let cacheKey = LibraryCatalogFileLocation(sourceID: location.sourceID, filePath: dirPath)
                if let cached = folderTokensByPath[cacheKey] {
                    tokensByLocation[location] = cached
                } else {
                    let token: String
                    if let key = try LibraryCatalog.folderKey(sourceID: location.sourceID, path: dirPath, in: db) {
                        token = "f\(key)"
                    } else {
                        token = "p:\(dirPath)"
                    }
                    folderTokensByPath[cacheKey] = token
                    tokensByLocation[location] = token
                }
            }
        }

        var movedBySource: [String: [(songID: String, location: LibraryCatalogFileLocation)]] = [:]
        for (songID, location) in finalMovesBySongID {
            movedBySource[location.sourceID, default: []].append((songID, location))
        }

        var authority = Set<String>()
        for sourceID in amongSourceIDs {
            guard let moves = movedBySource[sourceID], !moves.isEmpty else {
                if sourceRows[sourceID]?.hasDirectoryAuthority == true { authority.insert(sourceID) }
                continue
            }
            var distinct = Set<String>()
            for (_, location) in moves {
                if let token = tokensByLocation[location] ?? nil { distinct.insert(token) }
            }
            if distinct.count >= 2 {
                authority.insert(sourceID)
                continue
            }
            guard let source = sourceRows[sourceID] else { continue }
            let movedIDs = moves.map(\.songID)
            if !source.usesFolderParents {
                var removedByFolder: [Int64: Int] = [:]
                for chunk in LibraryCatalog.chunks(of: movedIDs) {
                    var arguments = StatementArguments([source.key])
                    arguments += StatementArguments(Array(chunk))
                    let rows = try Row.fetchCursor(
                        db,
                        sql: """
                            SELECT folderKey, count(*) FROM song
                            WHERE sourceKey = ? AND folderKey IS NOT NULL
                            AND id IN (\(LibraryCatalog.placeholders(chunk.count)))
                            GROUP BY folderKey
                            """,
                        arguments: arguments
                    )
                    while let row = try rows.next() {
                        let key: Int64 = row[0]
                        let count: Int = row[1]
                        removedByFolder[key, default: 0] += count
                    }
                }
                let rows = try Row.fetchCursor(
                    db,
                    sql: "SELECT key, songCount FROM folder WHERE sourceKey = ? AND songCount > 0 LIMIT ?",
                    arguments: [source.key, removedByFolder.count + 2]
                )
                while let row = try rows.next() {
                    let key: Int64 = row[0]
                    let count: Int = row[1]
                    if count > (removedByFolder[key] ?? 0) {
                        distinct.insert("f\(key)")
                        if distinct.count >= 2 { break }
                    }
                }
            } else {
                var removedByParent: [String: Int] = [:]
                for chunk in LibraryCatalog.chunks(of: movedIDs) {
                    var arguments = StatementArguments([source.key])
                    arguments += StatementArguments(Array(chunk))
                    let rows = try Row.fetchCursor(
                        db,
                        sql: """
                            SELECT inferenceDirectory, count(*) FROM song
                            WHERE sourceKey = ? AND inferenceDirectory IS NOT NULL
                            AND id IN (\(LibraryCatalog.placeholders(chunk.count)))
                            GROUP BY inferenceDirectory
                            """,
                        arguments: arguments
                    )
                    while let row = try rows.next() {
                        let parent: String = row[0]
                        let count: Int = row[1]
                        removedByParent[parent, default: 0] += count
                    }
                }
                var after: String?
                while distinct.count < 2 {
                    let nextParent: String? = if let after {
                        try String.fetchOne(
                            db,
                            sql: """
                                SELECT min(inferenceDirectory) FROM song
                                WHERE sourceKey = ? AND inferenceDirectory > ?
                                """,
                            arguments: [source.key, after]
                        )
                    } else {
                        try String.fetchOne(
                            db,
                            sql: """
                                SELECT min(inferenceDirectory) FROM song
                                WHERE sourceKey = ? AND inferenceDirectory IS NOT NULL
                                """,
                            arguments: [source.key]
                        )
                    }
                    guard let parent = nextParent else { break }
                    after = parent
                    if let removed = removedByParent[parent] {
                        let surviving = try Int.fetchOne(
                            db,
                            sql: """
                                SELECT count(*) FROM (
                                    SELECT 1 FROM song WHERE sourceKey = ? AND inferenceDirectory = ? LIMIT ?
                                )
                                """,
                            arguments: [source.key, parent, removed + 1]
                        ) ?? 0
                        if surviving > removed { distinct.insert(parent) }
                    } else {
                        distinct.insert(parent)
                    }
                }
            }
            if distinct.count >= 2 { authority.insert(sourceID) }
        }
        return (directories, authority)
    }

    /// 同一个读版本里按音乐源计数,并查指定 id 此刻落在哪个源上(只读 `song.id` 与 `source.id` 两列,不物化整首歌)。
    public func songCountsAndSources(
        _ scope: LibrarySongScope = .everything, forIDs ids: some Collection<String>
    ) throws -> (counts: [String: Int], sourcesByID: [String: String]) {
        let (sql, arguments) = try scope.whereClause(in: db)
        var counts: [String: Int] = [:]
        let countRows = try Row.fetchCursor(
            db,
            sql: """
                SELECT source.id, count(*) FROM song s JOIN source ON source.key = s.sourceKey
                WHERE \(sql) GROUP BY s.sourceKey
                """,
            arguments: arguments
        )
        while let row = try countRows.next() { counts[row[0]] = row[1] }
        return (counts, try sourcesByID(forIDs: ids))
    }

    /// 指定 id 此刻落在哪个源上(只读 `song.id` 与 `source.id` 两列);目录里没有的 id 不在结果里。
    func sourcesByID(forIDs ids: some Collection<String>) throws -> [String: String] {
        var sourcesByID: [String: String] = [:]
        let unique = Array(Set(ids))
        for chunk in LibraryCatalog.chunks(of: unique) {
            let rows = try Row.fetchCursor(
                db,
                sql: """
                    SELECT s.id, source.id FROM song s JOIN source ON source.key = s.sourceKey
                    WHERE s.id IN (\(LibraryCatalog.placeholders(chunk.count)))
                    """,
                arguments: StatementArguments(chunk)
            )
            while let row = try rows.next() {
                let id: String = row[0]
                let source: String = row[1]
                sourcesByID[id] = source
            }
        }
        return sourcesByID
    }
}
