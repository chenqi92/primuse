import Foundation
import GRDB

/// 专辑墙、艺人墙在目录上按读音排好的键与分段。与内存里的 `LibraryAlbumBrowseLayoutBuilder`、
/// `LibraryArtistBrowseLayoutBuilder` 同序、同分段(首字母,或按年份排时的年代);
/// 只给键,专辑、艺人按页用 `albums(keys:)` / `artists(keys:)` 物化。
public struct LibraryCatalogBrowseKeys: Sendable, Equatable {
    public let keys: ContiguousArray<Int32>
    public let sections: [LibraryBrowseSection]
    public let revision: Int64

    public init(keys: ContiguousArray<Int32>, sections: [LibraryBrowseSection], revision: Int64) {
        self.keys = keys
        self.sections = sections
        self.revision = revision
    }
}

extension LibraryCatalog {
    /// 专辑墙的 `.artist`、`.title`、`.year` 三种排法;`.recentlyAdded`、`.liked` 不在这里排,返回 nil。
    /// - Parameters:
    ///   - unknownArtistName: 曲库给没有艺术家的专辑填的占位名;按艺术家排时这一组放最后。
    ///   - currentYear: 按年份排时判断年份像不像样(`ReleaseDateBrowseLayoutBuilder.plausibleYear`)。
    ///   - visibleOnly: 只要有可见音乐歌曲的专辑(对应 `visibleAlbums`)。
    public func albumBrowseKeys(
        order: LibraryAlbumBrowseOrder,
        unknownArtistName: String?,
        currentYear: Int,
        visibleOnly: Bool = true
    ) throws -> LibraryCatalogBrowseKeys? {
        guard let orderSQL = Self.albumBrowseOrderSQL(order) else { return nil }
        return try reader.read { db in
            var keys = ContiguousArray<Int32>()
            var buckets: [Int] = []
            var years: [Int?] = []
            let revision = try Self.forEachAlbumBrowseRow(
                orderSQL: orderSQL, unknownArtistName: unknownArtistName, currentYear: currentYear,
                visibleOnly: visibleOnly, in: db
            ) { key, row in
                keys.append(key)
                switch order {
                case .title: buckets.append(Self.bucketIndex(of: row[1]))
                case .artist: buckets.append(Self.bucketIndex(of: row[2]))
                case .year, .recentlyAdded, .liked:
                    let year: Int? = row[4]
                    years.append(year)
                }
            }
            let sections = order == .year
                ? LibraryAlbumBrowseLayoutBuilder.eraSections(years, currentYear: currentYear)
                : LibraryBrowseLayout<Album>.sections(bucketIndices: buckets)
            return LibraryCatalogBrowseKeys(keys: keys, sections: sections, revision: revision)
        }
    }

    /// 专辑墙三种排法的 `ORDER BY`;`.recentlyAdded`、`.liked` 不在这里排,为 nil。
    static func albumBrowseOrderSQL(_ order: LibraryAlbumBrowseOrder) -> String? {
        // 与内存的比较链一一对应:键比的是首字母桶再比折叠后的文本,BLOB 按字节比正是这个顺序。
        switch order {
        case .title: "a.titleKey, artistSort, a.id"
        case .artist: "artistSort, a.artistName, yearLast, a.titleKey, a.id"
        case .year: "releaseYear DESC, artistSort, a.titleKey, a.id"
        case .recentlyAdded, .liked: nil
        }
    }

    /// 按 `orderSQL` 走一遍专辑墙的专辑(专辑墙与发行日期页共用这一条语句),每行交出键与这几列:
    /// 1 `titleKey`、2 `artistSort`、3 `yearLast`、4 `releaseYear`(像样的发行年份,不像样为 NULL)。返回目录修订号。
    static func forEachAlbumBrowseRow(
        orderSQL: String,
        unknownArtistName: String?,
        currentYear: Int,
        visibleOnly: Bool,
        in db: Database,
        _ body: (Int32, Row) throws -> Void
    ) throws -> Int64 {
        let trailing = LibraryCatalogDerivedFields.keyData(LibraryCollationPolicy.trailingKey)
        let revision = try Self.revision(in: db)
        let splitsLibrary = try Self.visibleSplitsLibrary(in: db)
        let filter = visibleOnly && splitsLibrary
            ? """
              WHERE a.key IN (SELECT albumKey FROM albumSourceStat
                  WHERE kind = 0 AND sourceKey IN (\(Self.enabledSourcesSQL)))
              """
            : ""
        // 没有艺术家名(键里只有首字母桶那一个字节)或是占位名的,按艺术家比时排在最后。
        let cursor = try Row.fetchCursor(db, sql: """
            SELECT a.key, a.titleKey,
                   CASE WHEN length(a.artistKey) <= 1 OR a.artistName = ? THEN ? ELSE a.artistKey END AS artistSort,
                   CASE WHEN a.year > 0 THEN a.year ELSE \(Int64.max) END AS yearLast,
                   CASE WHEN a.year >= ? AND a.year <= ? THEN a.year ELSE NULL END AS releaseYear
            FROM album a \(filter)
            ORDER BY \(orderSQL)
            """, arguments: [
                unknownArtistName, trailing,
                ReleaseDateBrowseLayoutBuilder.earliestPlausibleYear, currentYear + 1,
            ])
        try cursor.forEachReleasingTemporaries { row in
            let key: Int64 = row[0]
            try body(try Self.rowid32(key), row)
            return true
        }
        return revision
    }

    /// 艺人墙:按名字读音排序并分段,`unknownArtistName` 和没有名字的放最后(对应 `visibleArtists`)。
    public func artistBrowseKeys(unknownArtistName: String?, visibleOnly: Bool = true) throws -> LibraryCatalogBrowseKeys {
        let trailing = LibraryCatalogDerivedFields.keyData(LibraryCollationPolicy.trailingKey)
        return try reader.read { db in
            let revision = try Self.revision(in: db)
            let splitsLibrary = try Self.visibleSplitsLibrary(in: db)
            let filter = visibleOnly && splitsLibrary
                ? """
                  WHERE artist.key IN (SELECT artistRef FROM artistSourceStat
                      WHERE kind = 0 AND sourceKey IN (\(Self.enabledSourcesSQL)))
                  """
                : ""
            let cursor = try Row.fetchCursor(db, sql: """
                SELECT artist.key,
                       CASE WHEN length(artist.nameKey) <= 1 OR artist.name = ? THEN ? ELSE artist.nameKey END AS nameSort
                FROM artist \(filter)
                ORDER BY nameSort, artist.name, artist.id
                """, arguments: [unknownArtistName, trailing])
            var keys = ContiguousArray<Int32>()
            var buckets: [Int] = []
            while let row = try cursor.next() {
                let key: Int64 = row[0]
                keys.append(try Self.rowid32(key))
                buckets.append(Self.bucketIndex(of: row[1]))
            }
            return LibraryCatalogBrowseKeys(
                keys: keys,
                sections: LibraryBrowseLayout<Artist>.sections(bucketIndices: buckets),
                revision: revision
            )
        }
    }

    /// 流派卡片的代表歌曲,每个流派最多 `limit` 首。与 `LibraryGenreIndexBuilder` 同一套挑法:
    /// 按排名(有封面在前、年份新的在前、再按 id)先取不同专辑各自最靠前的一首,不够再按排名补。
    /// 只看可见的音乐歌曲(与 `genres()` 同一个范围);`genreIDs` 为 nil 时给全部流派。
    /// 主线程外调用:按流派、排名流式走一遍流派成员。
    public func genreRepresentativeSongIDs(genreIDs: Set<String>? = nil, limit: Int = 3) throws -> [String: [String]] {
        guard limit > 0 else { return [:] }
        var filter = ""
        var arguments = StatementArguments()
        if let genreIDs {
            guard !genreIDs.isEmpty else { return [:] }
            filter = "AND n.genreID IN (\(Array(repeating: "?", count: genreIDs.count).joined(separator: ",")))"
            arguments = StatementArguments(genreIDs.sorted())
        }
        return try reader.read { db in
            let cursor = try Row.fetchCursor(db, sql: """
                SELECT n.genreID, s.id, s.albumID
                FROM songGenre g JOIN genreName n ON n.ref = g.genreRef JOIN song s ON s.rowid = g.songRowid
                WHERE s.kind = 0 AND s.sourceKey IN (\(Self.enabledSourcesSQL)) \(filter)
                ORDER BY n.genreID,
                         (s.coverArtFileName IS NOT NULL AND s.coverArtFileName <> '') DESC,
                         s.year IS NULL, s.year DESC, s.id
                """, arguments: arguments)
            var result: [String: [String]] = [:]
            var genre: String?
            var albumBests: [String] = []
            var seenAlbums: Set<String> = []
            // 补位只会用到排名前 2 × limit 首里的(已选的至多 limit 首)。
            var ranked: [String] = []
            func finish() {
                guard let genre else { return }
                var selected = albumBests
                for id in ranked where selected.count < limit && !selected.contains(id) { selected.append(id) }
                result[genre] = selected
            }
            while let row = try cursor.next() {
                let genreID: String = row[0]
                if genreID != genre {
                    finish()
                    genre = genreID
                    albumBests = []
                    seenAlbums = []
                    ranked = []
                }
                let songID: String = row[1]
                if ranked.count < limit * 2, !ranked.contains(songID) { ranked.append(songID) }
                guard albumBests.count < limit else { continue }
                let albumID = (row[2] as String?)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if !albumID.isEmpty, seenAlbums.insert(albumID).inserted, !albumBests.contains(songID) {
                    albumBests.append(songID)
                }
            }
            finish()
            return result
        }
    }

    /// 专辑 id → 专辑键(电视墙找回记住的那一张)。没有这张专辑时为 nil。
    public func albumKey(id: String) throws -> Int32? {
        try reader.read { db in
            try Int64.fetchOne(db, sql: "SELECT key FROM album WHERE id = ?", arguments: [id]).map(Self.rowid32)
        }
    }

    /// 艺人 id → 艺人键。没有这位艺人时为 nil。
    public func artistKey(id: String) throws -> Int32? {
        try reader.read { db in
            try Int64.fetchOne(db, sql: "SELECT key FROM artist WHERE id = ? LIMIT 1", arguments: [id]).map(Self.rowid32)
        }
    }

    /// 歌曲 id → 行号。没有这首歌时为 nil。
    public func songRowid(id: String) throws -> Int32? {
        try reader.read { db in
            try Int64.fetchOne(db, sql: "SELECT rowid FROM song WHERE id = ?", arguments: [id]).map(Self.rowid32)
        }
    }

    /// 一页行号对应的歌曲 id,与输入一一对应;已删掉的行为 nil(电视「歌曲」页按页取条目)。
    public func songIDs(atRowids rowids: [Int32]) throws -> [String?] {
        guard !rowids.isEmpty else { return [] }
        var byRowid: [Int32: String] = [:]
        byRowid.reserveCapacity(rowids.count)
        try reader.read { db in
            for chunk in Self.chunks(of: rowids) {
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
        return rowids.map { byRowid[$0] }
    }

    /// 一页行号对应的歌曲的专辑 id(歌曲行上记的原样),与输入一一对应;已删掉的行、没有专辑的为 nil。
    /// 只读一列,不解码整首歌(按流派列专辑用)。
    public func albumIDs(atRowids rowids: [Int32]) throws -> [String?] {
        guard !rowids.isEmpty else { return [] }
        var byRowid: [Int32: String] = [:]
        byRowid.reserveCapacity(rowids.count)
        try reader.read { db in
            for chunk in Self.chunks(of: rowids) {
                let rows = try Row.fetchCursor(
                    db,
                    sql: "SELECT rowid, albumID FROM song WHERE rowid IN (\(Self.placeholders(chunk.count))) AND albumID IS NOT NULL",
                    arguments: StatementArguments(chunk.map(Int64.init))
                )
                while let row = try rows.next() {
                    byRowid[try Self.rowid32(row[0])] = row[1]
                }
            }
        }
        return rowids.map { byRowid[$0] }
    }

    // MARK: - CarPlay lists

    /// 车机歌曲列表:按标题(Foundation 的 `localizedCaseInsensitiveCompare`)排的前 `limit` 首,
    /// 同名保持库内顺序 —— 与在内存数组上跑 `CarPlayListSelection.firstSorted` 的结果一样。
    public func firstSongsByTitle(_ scope: LibrarySongScope = .visibleMusic, limit: Int) throws -> [Song] {
        let cap = LibraryScaleGuard.admitMaterialization(count: limit)
        guard cap > 0 else { return [] }
        let rowids = try reader.read { db -> [Int32] in
            let (scopeSQL, arguments) = try scope.whereClause(in: db)
            return try Int64.fetchAll(db, sql: """
                SELECT s.rowid FROM song s WHERE \(scopeSQL)
                ORDER BY s.title COLLATE \(DatabaseCollation.localizedCaseInsensitiveCompare.name), s.rowid
                LIMIT \(cap)
                """, arguments: arguments).map(Self.rowid32)
        }
        return try songs(rowids: rowids)
    }

    /// 车机专辑列表:可见专辑按标题(`localizedCaseInsensitiveCompare`)排的前 `limit` 张,同名保持
    /// 专辑墙的先后(标题本地化排序、同名按首次出现)。
    public func firstAlbumsByTitle(limit: Int) throws -> [Album] {
        let cap = LibraryScaleGuard.admitMaterialization(count: limit)
        guard cap > 0 else { return [] }
        let keys = try reader.read { db -> [Int32] in
            let filter = try Self.visibleSplitsLibrary(in: db)
                ? """
                  WHERE a.key IN (SELECT albumKey FROM albumSourceStat
                      WHERE kind = 0 AND sourceKey IN (\(Self.enabledSourcesSQL)))
                  """
                : ""
            return try Int64.fetchAll(db, sql: """
                SELECT a.key FROM album a \(filter)
                ORDER BY a.title COLLATE \(DatabaseCollation.localizedCaseInsensitiveCompare.name),
                         a.title COLLATE \(LibraryCatalogSchema.localizedCollation), a.firstRowid
                LIMIT \(cap)
                """).map(Self.rowid32)
        }
        return try albums(keys: keys, visibleCounts: true)
    }

    /// 车机艺人列表(「全部艺术家」):可见艺人按名字(`localizedCaseInsensitiveCompare`)排的前 `limit` 位,
    /// 同名保持艺人列表的先后。
    public func firstArtistsByName(limit: Int) throws -> [Artist] {
        let cap = LibraryScaleGuard.admitMaterialization(count: limit)
        guard cap > 0 else { return [] }
        let keys = try reader.read { db -> [Int32] in
            let filter = try Self.visibleSplitsLibrary(in: db)
                ? """
                  WHERE artist.key IN (SELECT artistRef FROM artistSourceStat
                      WHERE kind = 0 AND sourceKey IN (\(Self.enabledSourcesSQL)))
                  """
                : ""
            return try Int64.fetchAll(db, sql: """
                SELECT artist.key FROM artist \(filter)
                ORDER BY artist.name COLLATE \(DatabaseCollation.localizedCaseInsensitiveCompare.name),
                         artist.name COLLATE \(LibraryCatalogSchema.localizedCollation), artist.firstRowid, artist.firstOrdinal
                LIMIT \(cap)
                """).map(Self.rowid32)
        }
        return try artists(keys: keys, visibleCounts: true)
    }

    /// 排序键的第一个字节是首字母桶(0–25 是 A–Z,26 是 "#")。
    static func bucketIndex(of key: Data) -> Int {
        guard let first = key.first else { return LibraryCollationPolicy.letterBuckets.count }
        return min(Int(first), LibraryCollationPolicy.letterBuckets.count)
    }
}

/// 「最近添加」按哪个时间算一首歌的加入时间。
public enum LibraryRecentlyAddedDateRule: Sendable, Equatable {
    /// `RecentlyAddedAlbumPolicy.date(for:)`:服务端的专辑加入时间,其次服务端的加入时间,再其次本机的加入时间
    /// (资料库专辑页、首页「最近添加」的查看全部)。
    case policy
    /// 每首歌自己的 `dateAdded`(Mac 首页的仪表盘,`Index.add(song, addedDate: song.dateAdded)`)。
    case songDateAdded
}

extension LibraryCatalog {
    /// 可见专辑按「最近添加」排好的键(S5c),整份、可分页物化 —— 与 `RecentlyAddedAlbumPolicy` 同序同成员:
    /// 专辑的时间是范围里归到它(按歌曲的 `albumID`)的歌按 `dateRule` 算的加入时间里最新的;从新到旧,
    /// 时间相同按专辑 id;没有这样的歌的专辑排在最后(按 id)。`includingExternalSongs` 为 false 时
    /// 外部条目不算时间,只有外部条目的专辑不列(首页「显示外部专辑」关着时)。
    /// 歌曲只读专辑 id、两个加入时间、标记位与 extra(覆盖值、服务端专辑加入时间),不整首解码。
    public func recentlyAddedAlbumBrowseKeys(
        scope: LibrarySongScope = .gathered,
        includingExternalSongs: Bool = true,
        dateRule: LibraryRecentlyAddedDateRule = .policy,
        visibleOnly: Bool = true
    ) throws -> LibraryCatalogBrowseKeys {
        try reader.read { db in
            let revision = try Self.revision(in: db)
            let (songWhere, arguments) = try scope.whereClause(in: db)
            var latest: [String: Double] = [:]
            var externalAlbumIDs = Set<String>()
            let songs = try Row.fetchCursor(
                db,
                sql: """
                    SELECT s.albumID, s.dateAdded, s.serverDateAdded, s.flags, s.extra FROM song s
                    WHERE \(songWhere)
                    """,
                arguments: arguments
            )
            while let row = try songs.next() {
                let fields = try LibraryCatalogSongCodec.recentlyAddedFields(
                    albumID: row[0], dateAdded: row[1], serverDateAdded: row[2], extra: row.dataNoCopy(atIndex: 4)
                )
                guard let albumID = fields.albumID, !albumID.isEmpty else { continue }
                let flags: Int64 = row[3]
                if !includingExternalSongs, flags & Int64(LibraryCatalogSongFlags.external) != 0 {
                    externalAlbumIDs.insert(albumID)
                    continue
                }
                let date: Double
                switch dateRule {
                case .songDateAdded: date = fields.dateAdded
                case .policy: date = fields.serverAlbumDateAdded ?? fields.serverDateAdded ?? fields.dateAdded
                }
                latest[albumID] = max(latest[albumID] ?? -Double.infinity, date)
            }
            let splitsLibrary = try Self.visibleSplitsLibrary(in: db)
            let filter = visibleOnly && splitsLibrary
                ? """
                  WHERE a.key IN (SELECT albumKey FROM albumSourceStat
                      WHERE kind = 0 AND sourceKey IN (\(Self.enabledSourcesSQL)))
                  """
                : ""
            var entries: [(key: Int32, id: String, date: Double)] = []
            let albums = try Row.fetchCursor(db, sql: "SELECT a.key, a.id FROM album a \(filter)")
            while let row = try albums.next() {
                let id: String = row[1]
                let date = latest[id]
                if date == nil, externalAlbumIDs.contains(id) { continue }
                let key: Int64 = row[0]
                entries.append((try Self.rowid32(key), id, date ?? -Double.infinity))
            }
            // 同 `RecentlyAddedAlbumPolicy.sorted(albums:latestDates:)`:没有时间的按 `distantPast` 算。
            entries.sort { $0.date == $1.date ? $0.id < $1.id : $0.date > $1.date }
            return LibraryCatalogBrowseKeys(keys: ContiguousArray(entries.map(\.key)), sections: [], revision: revision)
        }
    }
}

extension LibraryCatalogSongCodec {
    /// 「最近添加」要的几样,按 `decode(_:)` 的规则读(extra 里的覆盖值优先于列)。
    static func recentlyAddedFields(
        albumID: String?, dateAdded: Double?, serverDateAdded: Double?, extra: Data?
    ) throws -> (albumID: String?, dateAdded: Double, serverDateAdded: Double?, serverAlbumDateAdded: Double?) {
        guard let extra else { return (albumID, dateAdded ?? 0, serverDateAdded, nil) }
        var reader = ExtraReader(extra)
        var strings: [Int: String] = [:]
        var doubles: [Int: UInt64] = [:]
        var rare = RareFields()
        try decodeRareFields(&reader, into: &rare, strings: &strings, doubles: &doubles)
        func real(_ column: Int, _ value: Double?) -> Double? {
            doubles[column].map { Double(bitPattern: $0) } ?? value
        }
        return (
            strings[Column.albumID] ?? albumID,
            real(Column.dateAdded, dateAdded) ?? 0,
            real(Column.serverDateAdded, serverDateAdded),
            rare.serverAlbumDateAdded?.timeIntervalSinceReferenceDate
        )
    }
}
