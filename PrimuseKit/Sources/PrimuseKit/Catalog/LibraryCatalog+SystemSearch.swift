import Foundation
import GRDB

// MARK: - 系统搜索收录什么

/// 收进系统搜索的一首歌里，定「收哪些歌、它的专辑要不要另列」用得着的几项。
public struct LibraryCatalogSearchSong: Sendable, Equatable {
    public let id: String
    public let title: String
    public let albumID: String?
    public let isPlayable: Bool
    let dateAdded: Double
}

/// 收录的歌：前 `priorityCount` 首是优先的，其余按加入时间从新到旧。
public struct LibraryCatalogSearchSelection: Sendable {
    // crash-pattern: allow library-array-property 至多调用方给的收录上限(2 万首)，每首只有四项，这一趟用完就放
    public let songs: [LibraryCatalogSearchSong]
    public let priorityCount: Int
    /// 可见歌曲总数（「超出上限」提示用）。
    public let visibleCount: Int
}

/// 流式过一遍可见专辑时给的一张。
public struct LibraryCatalogSearchAlbum: Sendable {
    public let id: String
    public let title: String
    public let artistName: String
    public let representativeSongID: String?
    public let representativeCoverRef: String?
    let key: Int64
    let songCount: Int
    /// 有停用的源：`songCount` 里可能含着看不见的歌。
    let countsHiddenSongs: Bool
}

extension LibraryCatalog {
    /// 收录的歌：先是 `prioritySongIDs` 里可见的（按给的先后，去重），再按加入时间从新到旧（同一时刻按 id 升序）补到 `limit`。
    public func searchSelection(
        prioritySongIDs: [String], limit cap: Int, check: () throws -> Void = {}
    ) throws -> LibraryCatalogSearchSelection {
        try searchSelection(prioritySongIDs: prioritySongIDs, limit: cap, spareTies: LibraryScale.importBatchSize * 10, check: check)
    }

    /// `spareTies`：加入时间与最后一首相同的歌，至多多拿着这么多首就排一次、丢掉用不着的（整库同一时刻加入时有几十万首）。
    func searchSelection(
        prioritySongIDs: [String], limit cap: Int, spareTies: Int, check: () throws -> Void = {}
    ) throws -> LibraryCatalogSearchSelection {
        let visibleCount = try songCount(.visible)
        let limit = min(visibleCount, cap)
        var chosen: [LibraryCatalogSearchSong] = []
        chosen.reserveCapacity(limit)
        var chosenIDs = Set<String>()
        for chunk in Self.chunks(of: prioritySongIDs) where chosen.count < limit {
            try check()
            let found = try searchSongs(ids: chunk)
            for id in chunk where chosen.count < limit {
                if let song = found[id], chosenIDs.insert(id).inserted { chosen.append(song) }
            }
        }
        let priorityCount = chosen.count
        let needed = limit - chosen.count
        guard needed > 0 else {
            return LibraryCatalogSearchSelection(songs: chosen, priorityCount: priorityCount, visibleCount: visibleCount)
        }
        // 够数后把同一时刻的都收进来，再按 id 定先后。
        let rowids = try songRowList(order: .dateAdded, scope: .visible).rowids
        var newest: [LibraryCatalogSearchSong] = []
        newest.reserveCapacity(needed)
        func settleTies() {
            newest.sort { $0.dateAdded != $1.dateAdded ? $0.dateAdded > $1.dateAdded : $0.id < $1.id }
            newest.removeLast(max(0, newest.count - needed))
        }
        scan: for start in stride(from: 0, to: rowids.count, by: LibraryScale.importBatchSize) {
            try check()
            for song in try searchSongs(rowids: rowids[start..<min(rowids.count, start + LibraryScale.importBatchSize)])
            where !chosenIDs.contains(song.id) {
                if newest.count >= needed, let last = newest.last, song.dateAdded != last.dateAdded { break scan }
                newest.append(song)
            }
            if newest.count > needed + spareTies { settleTies() }
        }
        settleTies()
        chosen.append(contentsOf: newest)
        return LibraryCatalogSearchSelection(songs: chosen, priorityCount: priorityCount, visibleCount: visibleCount)
    }

    private static let searchSongColumns = "s.rowid, s.id, s.title, s.albumID, s.flags, s.dateAdded"

    private static func searchSong(_ row: Row) -> LibraryCatalogSearchSong {
        let flags: Int = row[4]
        return LibraryCatalogSearchSong(
            id: row[1], title: row[2], albumID: row[3], isPlayable: flags & LibraryCatalogSongFlags.playable != 0, dateAdded: row[5]
        )
    }

    private func searchSongs(ids: some Collection<String>) throws -> [String: LibraryCatalogSearchSong] {
        try reader.read { db in
            let (scope, arguments) = try LibrarySongScope.visible.whereClause(in: db, filterOnly: true)
            var found: [String: LibraryCatalogSearchSong] = [:]
            let rows = try Row.fetchCursor(db, sql: """
                SELECT \(Self.searchSongColumns) FROM song s
                WHERE s.id IN (\(Self.placeholders(ids.count))) AND \(scope)
                """, arguments: StatementArguments(Array(ids)) + arguments)
            while let row = try rows.next() {
                let song = Self.searchSong(row)
                found[song.id] = song
            }
            return found
        }
    }

    private func searchSongs(rowids: some Collection<Int32>) throws -> [LibraryCatalogSearchSong] {
        try reader.read { db in
            var songs: [LibraryCatalogSearchSong] = []
            songs.reserveCapacity(rowids.count)
            for chunk in Self.chunks(of: Array(rowids)) {
                var found: [Int64: LibraryCatalogSearchSong] = [:]
                let rows = try Row.fetchCursor(db, sql: """
                    SELECT \(Self.searchSongColumns) FROM song s WHERE s.rowid IN (\(Self.placeholders(chunk.count)))
                    """, arguments: StatementArguments(chunk.map(Int64.init)))
                while let row = try rows.next() { found[row[0]] = Self.searchSong(row) }
                songs += chunk.compactMap { found[Int64($0)] }
            }
            return songs
        }
    }
}

extension LibraryCatalogVersionRead {
    /// 导入没做完，或者专辑、艺人的分组整库重建做到一半：此刻的专辑、艺人不全，不能拿来判断「哪些没有了」。
    public func isRegrouping() throws -> Bool {
        if try LibraryCatalog.metaValue(LibraryCatalog.MetaKey.groupingRebuildPhase, in: db) != nil { return true }
        let state = try LibraryCatalog.metaValue(LibraryCatalog.MetaKey.importState, in: db)
        return state != nil && state != "complete"
    }

    /// 可见专辑（与 `albumKeys(visibleOnly: true)` 同一批）一张张过一遍，不排序，内存里只有当前这一张。
    public func forEachVisibleAlbum(_ body: (LibraryCatalogSearchAlbum) throws -> Void) throws {
        let hidesSources = try LibraryCatalog.visibleSplitsLibrary(in: db)
        let filter = hidesSources
            ? "WHERE +a.key IN (SELECT albumKey FROM albumSourceStat WHERE kind = 0 AND sourceKey IN (\(LibraryCatalog.enabledSourcesSQL)))"
            : ""
        let songJoinFilter = hidesSources
            ? "AND s.sourceKey IN (\(LibraryCatalog.enabledSourcesSQL))"
            : ""
        let rows = try Row.fetchCursor(db, sql: """
            SELECT a.key, a.id, a.title, a.artistName, a.songCount, s.id, s.coverArtFileName
            FROM album a
            LEFT JOIN song s ON s.rowid = a.firstRowid \(songJoinFilter)
            \(filter)
            """)
        try rows.forEachReleasingTemporaries { row in
            try body(LibraryCatalogSearchAlbum(
                id: row[1],
                title: row[2],
                artistName: row[3],
                representativeSongID: row[5],
                representativeCoverRef: row[6],
                key: row[0],
                songCount: row[4],
                countsHiddenSongs: hidesSources
            ))
            return true
        }
    }

    /// 这张专辑的可见歌曲数，与 `albums(keys:)` 给的 `songCount` 相同。
    public func visibleSongCount(of album: LibraryCatalogSearchAlbum) throws -> Int {
        // 只有一首的，不论在哪个源里，能列出来就是那一首看得见。
        guard album.countsHiddenSongs, album.songCount != 1 else { return album.songCount }
        let count = try Double.fetchOne(db.cachedStatement(sql: """
            SELECT total(songCount) FROM albumSourceStat
            WHERE albumKey = ? AND sourceKey IN (\(LibraryCatalog.enabledSourcesSQL))
            """), arguments: [album.key])
        return Int(count ?? 0)
    }

    /// 可见艺人（与 `artistKeys(visibleOnly: true)` 同一批）一位位过一遍，不排序。
    public func forEachVisibleArtist(_ body: (_ id: String, _ name: String) throws -> Void) throws {
        let filter = try LibraryCatalog.visibleSplitsLibrary(in: db)
            ? "WHERE +a.key IN (SELECT artistRef FROM artistSourceStat WHERE kind = 0 AND sourceKey IN (\(LibraryCatalog.enabledSourcesSQL)))"
            : ""
        let rows = try Row.fetchCursor(db, sql: "SELECT a.id, a.name FROM artist a \(filter)")
        try rows.forEachReleasingTemporaries { row in
            try body(row[0], row[1])
            return true
        }
    }
}

/// Representative visible song identity & cover reference for an album (from `album.firstRowid`).
public struct LibraryCatalogAlbumRepresentativeCover: Sendable, Equatable {
    public let songID: String
    public let coverRef: String?
}

extension LibraryCatalog {
    /// Batch lookup of representative song cover references for albums (matching `forEachVisibleAlbum`).
    public func albumRepresentativeCovers(
        albumIDs: some Collection<String>
    ) throws -> [String: LibraryCatalogAlbumRepresentativeCover] {
        let unique = Array(Set(albumIDs))
        guard !unique.isEmpty else { return [:] }
        return try reader.read { db in
            let hidesSources = try Self.visibleSplitsLibrary(in: db)
            let songJoinFilter = hidesSources
                ? "AND s.sourceKey IN (\(Self.enabledSourcesSQL))"
                : ""
            var result: [String: LibraryCatalogAlbumRepresentativeCover] = [:]
            result.reserveCapacity(unique.count)
            for chunk in Self.chunks(of: unique) {
                let rows = try Row.fetchCursor(
                    db,
                    sql: """
                        SELECT a.id, s.id, s.coverArtFileName
                        FROM album a
                        JOIN song s ON s.rowid = a.firstRowid \(songJoinFilter)
                        WHERE a.id IN (\(Self.placeholders(chunk.count)))
                        """,
                    arguments: StatementArguments(chunk)
                )
                while let row = try rows.next() {
                    let albumID: String = row[0]
                    let songID: String = row[1]
                    let coverRef: String? = row[2]
                    result[albumID] = LibraryCatalogAlbumRepresentativeCover(
                        songID: songID,
                        coverRef: coverRef
                    )
                }
            }
            return result
        }
    }

    /// Batch lookup of visible artists by ID (bounded by `LibraryScale.maxMaterializedRows`).
    public func artists(visibleIDs ids: some Collection<String>) throws -> [Artist] {
        let requested = Array(ids.prefix(LibraryScaleGuard.admitMaterialization(count: ids.count)))
        guard !requested.isEmpty else { return [] }
        return try reader.read { db in
            let splits = try Self.visibleSplitsLibrary(in: db)
            let filter = splits ? " AND \(Self.visibleArtistProbe("artist.key"))" : ""
            var keyByID: [String: Int32] = [:]
            for chunk in Self.chunks(of: Array(Set(requested))) {
                let rows = try Row.fetchAll(db, sql: """
                    SELECT artist.id, artist.key FROM artist
                    WHERE artist.id IN (\(Self.placeholders(chunk.count)))\(filter)
                    """, arguments: StatementArguments(Array(chunk)))
                for row in rows { keyByID[row[0]] = try Self.rowid32(row[1]) }
            }
            var seen = Set<String>()
            let keys = requested.compactMap { id in seen.insert(id).inserted ? keyByID[id] : nil }
            return try Self.fetchArtists(keys: keys, splits: splits, in: db)
        }
    }
}
