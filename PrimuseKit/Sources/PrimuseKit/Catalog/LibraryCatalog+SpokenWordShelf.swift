import Foundation
import GRDB

extension LibraryCatalog {
    public struct SpokenWordCatalogShelfResult: Sendable {
        public let index: SpokenWordBookProgressIndex
        // crash-pattern: allow library-array-property bounded by LibraryScale.maxMaterializedRows (empty on larger libraries)
        public let songsByID: [String: Song]
        // crash-pattern: allow library-array-property one cover song per book capped by LibraryScale.maxMaterializedRows
        public let coverSongsByBookID: [String: Song]

        public init(
            index: SpokenWordBookProgressIndex,
            songsByID: [String: Song],
            coverSongsByBookID: [String: Song]
        ) {
            self.index = index
            self.songsByID = songsByID
            self.coverSongsByBookID = coverSongsByBookID
        }
    }

    /// Reads precomputed spoken-word books (`book` + `songBook`) directly from SQLite without
    /// decoding full `Song` rows across the entire library or re-running `SpokenWordBookGroupingRules.assign`.
    /// When chapter count exceeds `LibraryScale.maxMaterializedRows`, only one cover `Song` per book is materialized.
    public func spokenWordShelf(
        kind: LibraryCatalogContentKind = .spokenWord,
        progress: [String: SpokenWordBookProgressIndex.Progress] = [:]
    ) throws -> SpokenWordCatalogShelfResult {
        try reader.read { db in
            let fetched = try Self.fetchPreplacedBookEntries(
                in: db,
                kind: kind,
                bookID: nil,
                progress: progress
            )
            let index = SpokenWordBookProgressIndex(
                preplaced: fetched.entries,
                rawDurations: fetched.rawDurations
            )
            guard !fetched.rowids.isEmpty else {
                return SpokenWordCatalogShelfResult(index: index, songsByID: [:], coverSongsByBookID: [:])
            }
            if fetched.rowids.count <= LibraryScale.maxMaterializedRows {
                let songs = try Self.decodeSongsInChunks(rowids: fetched.rowids, in: db)
                let songsByID = Dictionary(songs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                var covers: [String: Song] = [:]
                covers.reserveCapacity(index.books.count)
                for book in index.books {
                    if let firstID = book.items.first?.id, let song = songsByID[firstID] {
                        covers[book.id] = song
                    }
                }
                return SpokenWordCatalogShelfResult(index: index, songsByID: songsByID, coverSongsByBookID: covers)
            }

            var wantedRowids: [Int64] = []
            var bookIDsByFirstSongID: [String: [String]] = [:]
            wantedRowids.reserveCapacity(index.books.count)
            for book in index.books {
                guard wantedRowids.count < LibraryScale.maxMaterializedRows else { break }
                guard let firstID = book.items.first?.id,
                      let rowid = fetched.rowidBySongID[firstID] else { continue }
                if bookIDsByFirstSongID[firstID] == nil {
                    wantedRowids.append(rowid)
                }
                bookIDsByFirstSongID[firstID, default: []].append(book.id)
            }
            wantedRowids.sort()
            let coverSongs = try Self.decodeSongsInChunks(rowids: wantedRowids, in: db)
            var covers: [String: Song] = [:]
            covers.reserveCapacity(index.books.count)
            for song in coverSongs {
                for bookID in bookIDsByFirstSongID[song.id] ?? [] {
                    covers[bookID] = song
                }
            }
            return SpokenWordCatalogShelfResult(index: index, songsByID: [:], coverSongsByBookID: covers)
        }
    }

    /// Reads all visible books of `kind` directly from SQLite `book` + `songBook` without materializing any `Song`.
    public func spokenWordBooks(
        kind: LibraryCatalogContentKind = .spokenWord,
        progress: [String: SpokenWordBookProgressIndex.Progress] = [:]
    ) throws -> [SpokenWordBook] {
        try reader.read { db in
            let fetched = try Self.fetchPreplacedBookEntries(
                in: db,
                kind: kind,
                bookID: nil,
                progress: progress
            )
            return SpokenWordBookGrouping.books(fromPreplaced: fetched.entries)
        }
    }

    /// 书架只需要每本书的摘要。按归书索引逐本交给调用方，章内仍按库内行号读，
    /// 不保留整库的章节、行号或歌曲。返回顺序是书 id，展示顺序由书架决定。
    public func forEachSpokenWordBook(
        kind: LibraryCatalogContentKind,
        progress: [String: SpokenWordBookProgressIndex.Progress] = [:],
        _ visit: (SpokenWordBook) throws -> Void
    ) throws {
        try reader.read { db in
            var entries: [SpokenWordBookGrouping.PreplacedItem] = []
            func flush() throws {
                guard !entries.isEmpty else { return }
                try Task.checkCancellation()
                if let book = SpokenWordBookGrouping.books(fromPreplaced: entries).first {
                    try visit(book)
                }
                entries.removeAll(keepingCapacity: true)
            }
            try Self.forEachPreplacedEntry(in: db, kind: kind, bookID: nil, progress: progress, byBook: true) { _, entry, _ in
                if entries.last?.bookID != entry.bookID { try flush() }
                entries.append(entry)
            }
            try flush()
        }
    }

    /// 只取一本书或一档节目的章节信息和顺序，不解码播放用的 Song。
    public func spokenWordBookDetails(
        id: String, kind: LibraryCatalogContentKind,
        progress: [String: SpokenWordBookProgressIndex.Progress] = [:]
    ) throws -> SpokenWordBook? {
        let entries = try pointReadOfGrouping { db in
            var entries: [SpokenWordBookGrouping.PreplacedItem] = []
            try Self.forEachPreplacedEntry(in: db, kind: kind, bookID: id, progress: progress, byBook: true) { _, entry, _ in
                entries.append(entry)
            }
            return entries
        }
        return SpokenWordBookGrouping.books(fromPreplaced: entries).first
    }

    /// Reads a single book and its ordered chapter `[Song]`s directly via `songBook_book`.
    public func spokenWordBook(
        id bookID: String,
        kind: LibraryCatalogContentKind = .spokenWord,
        progress: [String: SpokenWordBookProgressIndex.Progress] = [:]
    ) throws -> (book: SpokenWordBook, songs: [Song])? {
        try reader.read { db in
            let fetched = try Self.fetchPreplacedBookEntries(
                in: db,
                kind: kind,
                bookID: bookID,
                progress: progress
            )
            guard !fetched.entries.isEmpty else { return nil }
            let books = SpokenWordBookGrouping.books(fromPreplaced: fetched.entries)
            guard let book = books.first(where: { $0.id == bookID }) ?? books.first else { return nil }
            let decoded = try Self.decodeSongsInChunks(rowids: fetched.rowids, in: db)
            let byID = Dictionary(decoded.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            return (book, book.items.compactMap { byID[$0.id] })
        }
    }

    /// Reads the chapter song IDs belonging to a single book directly via `songBook_book`.
    public func spokenWordBookSongIDs(
        id bookID: String,
        kind: LibraryCatalogContentKind = .spokenWord
    ) throws -> [String] {
        try reader.read { db in
            let (scopeSQL, scopeArgs) = try LibrarySongScope(kinds: [kind]).whereClause(in: db)
            var arguments: StatementArguments = [bookID, kind.rawValue]
            arguments += scopeArgs
            return try String.fetchAll(
                db,
                sql: """
                    SELECT s.id FROM songBook b
                    JOIN song s ON s.rowid = b.songRowid
                    WHERE b.bookID = ? AND b.kind = ? AND \(scopeSQL)
                    ORDER BY s.rowid
                    """,
                arguments: arguments
            )
        }
    }

    private struct PreplacedFetchResult {
        var entries: [SpokenWordBookGrouping.PreplacedItem]
        var rowids: [Int64]
        var rowidBySongID: [String: Int64]
        var rawDurations: [String: TimeInterval]
    }

    private static func fetchPreplacedBookEntries(
        in db: Database,
        kind: LibraryCatalogContentKind,
        bookID: String?,
        progress: [String: SpokenWordBookProgressIndex.Progress]
    ) throws -> PreplacedFetchResult {
        var result = PreplacedFetchResult(entries: [], rowids: [], rowidBySongID: [:], rawDurations: [:])
        try forEachPreplacedEntry(in: db, kind: kind, bookID: bookID, progress: progress, byBook: false) { rowid, entry, duration in
            result.entries.append(entry)
            result.rowids.append(rowid)
            let id = entry.item.id
            if result.rowidBySongID[id] == nil { result.rowidBySongID[id] = rowid }
            if result.rawDurations[id] == nil { result.rawDurations[id] = duration }
        }
        return result
    }

    private static func forEachPreplacedEntry(
        in db: Database, kind: LibraryCatalogContentKind, bookID: String?,
        progress: [String: SpokenWordBookProgressIndex.Progress], byBook: Bool,
        _ visit: (Int64, SpokenWordBookGrouping.PreplacedItem, TimeInterval) throws -> Void
    ) throws {
        let scope = LibrarySongScope(kinds: [kind])
        let (scopeSQL, scopeArgs) = try bookID == nil && !byBook
            ? scope.whereClauseForRowidOrder(in: db)
            : scope.whereClause(in: db, filterOnly: true)
        var arguments = StatementArguments()
        let whereSQL: String
        if let bookID {
            arguments += [bookID, kind.rawValue]
            arguments += scopeArgs
            whereSQL = "b.bookID = ? AND b.kind = ? AND \(scopeSQL)"
        } else {
            arguments += scopeArgs
            arguments += [kind.rawValue]
            whereSQL = "\(scopeSQL) AND b.kind = ? AND b.bookID IS NOT NULL"
        }

        let rows = try Row.fetchCursor(
            db,
            sql: """
                SELECT s.rowid, s.id, src.id, s.title, s.artistName, s.albumTitle, s.albumArtistName,
                       s.discNumber, s.trackNumber, s.duration, s.filePath, s.dateAdded, s.lastModified,
                       b.bookID, b.displayTitle, k.title,
                       CASE WHEN instr(s.id, char(65533)) > 0
                              OR instr(s.title, char(65533)) > 0
                              OR instr(coalesce(s.artistName, ''), char(65533)) > 0
                              OR instr(coalesce(s.albumTitle, ''), char(65533)) > 0
                              OR instr(coalesce(s.albumArtistName, ''), char(65533)) > 0
                              OR instr(s.filePath, char(65533)) > 0
                              OR instr(s.filePath, '/catalog/') > 0
                            THEN s.extra ELSE NULL END, s.flags
                FROM song s
                JOIN source src ON src.key = s.sourceKey
                JOIN songBook b ON b.songRowid = s.rowid
                LEFT JOIN book k ON k.id = b.bookID AND k.kind = b.kind
                WHERE \(whereSQL)
                ORDER BY \(byBook ? "b.bookID, b.songRowid" : "s.rowid")
                """,
            arguments: arguments
        )

        var stringOverrides: [Int: String] = [:]
        var doubleOverrides: [Int: UInt64] = [:]

        try rows.forEachReleasingTemporaries { row in
            stringOverrides.removeAll(keepingCapacity: true)
            doubleOverrides.removeAll(keepingCapacity: true)
            if let blob = row.dataNoCopy(atIndex: 16) {
                var extra = ExtraReader(blob)
                try LibraryCatalogSongCodec.decodeOverrides(
                    &extra,
                    strings: &stringOverrides,
                    doubles: &doubleOverrides
                )
            }
            let rowid: Int64 = row[0]
            let id = stringOverrides[LibraryCatalogSongCodec.Column.id] ?? (row[1] as String)
            let sourceID: String = row[2]
            let title = stringOverrides[LibraryCatalogSongCodec.Column.title] ?? (row[3] as String)
            let artistName = stringOverrides[LibraryCatalogSongCodec.Column.artistName] ?? (row[4] as String?)
            let albumTitle = stringOverrides[LibraryCatalogSongCodec.Column.albumTitle] ?? (row[5] as String?)
            let albumArtistName = stringOverrides[LibraryCatalogSongCodec.Column.albumArtistName] ?? (row[6] as String?)
            let discNumber: Int? = row[7]
            let trackNumber: Int? = row[8]
            let rawDuration = doubleOverrides[LibraryCatalogSongCodec.Column.duration].map(Double.init(bitPattern:))
                ?? (row[9] as Double? ?? 0)
            let filePath = stringOverrides[LibraryCatalogSongCodec.Column.filePath] ?? (row[10] as String)
            let dateAddedRef = doubleOverrides[LibraryCatalogSongCodec.Column.dateAdded].map(Double.init(bitPattern:))
                ?? (row[11] as Double? ?? 0)
            let lastModifiedRef = doubleOverrides[LibraryCatalogSongCodec.Column.lastModified].map(Double.init(bitPattern:))
                ?? (row[12] as Double?)
            let placedBookID: String = row[13]
            let displayTitle: String? = row[14]
            let bookTitle: String? = row[15]

            let dateAdded = Date(timeIntervalSinceReferenceDate: dateAddedRef)
            let lastModified = lastModifiedRef.map(Date.init(timeIntervalSinceReferenceDate:))
            let state = progress[id]
            let effectiveDuration = rawDuration > 0 ? rawDuration : (state?.duration ?? 0)
            var item = SpokenWordBookItem(
                id: id,
                title: title,
                albumTitle: albumTitle,
                albumArtist: albumArtistName,
                artist: artistName,
                discNumber: discNumber,
                trackNumber: trackNumber,
                duration: effectiveDuration,
                fileName: SpokenWordBookSourcePaths.groupingPath(sourceID: sourceID, filePath: filePath),
                sourceID: sourceID,
                position: state?.position,
                positionUpdatedAt: state?.updatedAt,
                finishedAt: state?.finishedAt,
                addedAt: SpokenWordBookItem.addedDate(dateAdded: dateAdded, fileModified: lastModified)
            )
            item.hasUserEditedMetadata = (row[17] as Int) & LibraryCatalogSongFlags.userEdited != 0
            if let serverBook = ServerPagedBookReference.fromAnyPath(sourceID: sourceID, filePath: filePath) {
                item.serverBookKey = serverBook.serverBookKey
                if let blob = row.dataNoCopy(atIndex: 16),
                   ServerPagedBookReference.fromCatalogEntry(sourceID: sourceID, filePath: filePath) != nil {
                    var extra = ExtraReader(blob)
                    item.catalogChapterCount = try LibraryCatalogSongCodec.decodeEmbeddedChapterCount(&extra)
                }
            }
            let entry = SpokenWordBookGrouping.PreplacedItem(
                item: item, bookID: placedBookID, displayTitle: displayTitle, bookTitle: bookTitle
            )
            try visit(rowid, entry, rawDuration)
            return true
        }
    }

    private static func decodeSongsInChunks(rowids: [Int64], in db: Database) throws -> [Song] {
        guard !rowids.isEmpty else { return [] }
        var decoded: [(rowid: Int64, song: Song)] = []
        decoded.reserveCapacity(rowids.count)
        for chunk in chunks(of: rowids) {
            let cursor = try Row.fetchCursor(
                db,
                sql: """
                    SELECT \(LibraryCatalogSongCodec.selectColumns) \(LibraryCatalogSongCodec.selectFrom)
                    WHERE song.rowid IN (\(placeholders(chunk.count)))
                    """,
                arguments: StatementArguments(Array(chunk))
            )
            while let row = try cursor.next() {
                decoded.append((row[LibraryCatalogSongCodec.Column.rowid], try LibraryCatalogSongCodec.decode(row)))
            }
        }
        decoded.sort { $0.rowid < $1.rowid }
        return decoded.map(\.song)
    }
}
