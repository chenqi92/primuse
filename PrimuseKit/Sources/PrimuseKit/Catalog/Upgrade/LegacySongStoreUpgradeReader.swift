import Foundation
import GRDB

/// 旧歌曲库(`library-songs.sqlite`)变更流水的表名、元数据键与记录类型,供升级追平读取。
public enum LegacySongStoreChangeJournal {
    public static let table = "librarySongChangeJournal"
    public static let floorKey = "songs-change-journal-floor"
    public static let capacity = 50_000

    public enum Kind: Int, Sendable {
        case rename = 0
        case delete = 1
        case upsert = 2
        case marker = 3
    }
}

public struct IncrementalSongStoreStartupState: Equatable, Sendable {
    private static let authoritativeKey = "songs-authoritative"
    private static let contentRevisionKey = "songs-content-revision"
    private static let completedMigrationVersionKey = "songs-migration-version"

    public let isAuthoritative: Bool
    public let contentRevision: Int64
    public let completedMigrationVersion: Int

    public init(
        isAuthoritative: Bool,
        contentRevision: Int64,
        completedMigrationVersion: Int
    ) {
        self.isAuthoritative = isAuthoritative
        self.contentRevision = contentRevision
        self.completedMigrationVersion = completedMigrationVersion
    }

    public static func read(in db: Database) throws -> IncrementalSongStoreStartupState {
        let rows = try Row.fetchAll(
            db,
            sql: "SELECT key, value FROM libraryStoreMetadata WHERE key IN (?, ?, ?)",
            arguments: [
                authoritativeKey,
                contentRevisionKey,
                completedMigrationVersionKey,
            ]
        )
        let values = Dictionary(uniqueKeysWithValues: rows.compactMap { row -> (String, String)? in
            guard let key: String = row["key"], let value: String = row["value"] else {
                return nil
            }
            return (key, value)
        })
        return IncrementalSongStoreStartupState(
            isAuthoritative: values[authoritativeKey] == "1",
            contentRevision: Int64(values[contentRevisionKey] ?? "") ?? 0,
            completedMigrationVersion: Int(values[completedMigrationVersionKey] ?? "") ?? 0
        )
    }
}

public enum IncrementalSongPageError: Error, Equatable, Sendable {
    case unavailable
    case invalidRange
    case snapshotChanged
}

/// 旧歌曲库(`library-songs.sqlite`)的轻量只读探测接口,仅用于升级检测与尚未完成迁移时的按 ID 读取。
public enum IncrementalSongPageReader {
    public static let pageSize = 200

    private static func connection(at path: String) throws -> DatabaseQueue {
        var configuration = Configuration()
        configuration.readonly = true
        configuration.label = "Primuse legacy song store probe"
        return try DatabaseQueue(path: path, configuration: configuration)
    }

    public static func startupState(at path: String) throws -> IncrementalSongStoreStartupState {
        try connection(at: path).read(IncrementalSongStoreStartupState.read(in:))
    }

    public static func savedQueueSongs(at path: String, ids: [String], minimumMigration: Int) throws -> [Song] {
        try connection(at: path).read { db in
            let state = try IncrementalSongStoreStartupState.read(in: db)
            guard state.isAuthoritative, state.completedMigrationVersion >= minimumMigration else {
                throw IncrementalSongPageError.unavailable
            }
            let unique = Array(Set(ids))
            var byID: [String: Song] = [:]
            for start in stride(from: 0, to: unique.count, by: 400) {
                try Task.checkCancellation()
                let batch = unique[start..<min(start + 400, unique.count)]
                let placeholders = batch.map { _ in "?" }.joined(separator: ",")
                let payloads = try Data.fetchAll(
                    db,
                    sql: "SELECT payload FROM librarySongRecords WHERE id IN (\(placeholders))",
                    arguments: StatementArguments(Array(batch))
                )
                for song in try IncrementalSongStoreScanner.decodeSongs(payloads) {
                    byID[song.id] = song
                }
            }
            return ids.compactMap { byID[$0] }
        }
    }
}

/// `library-songs.sqlite` 的一行:库内顺序键与解码后的歌。
public struct IncrementalSongStoreRow: Sendable {
    public let orderKey: Int64
    public let song: Song

    public init(orderKey: Int64, song: Song) {
        self.orderKey = orderKey
        self.song = song
    }
}

/// 只读、按批读旧歌曲库 `library-songs.sqlite`,供一次性升级导入与追平读取使用。
public final class IncrementalSongStoreScanner: @unchecked Sendable {
    public static let decodeBatchSize = 4_096
    private static let minimumSliceSize = 256

    /// 变更流水的重放(`Catalog/LibraryCatalogImporter.swift` 里的 `replayChanges`)也经这个连接读。
    let database: DatabaseQueue

    public init(path: String) throws {
        var configuration = Configuration()
        configuration.readonly = true
        configuration.label = "Primuse song store scanner"
        configuration.busyMode = .timeout(1)
        configuration.prepareDatabase { db in
            try db.execute(sql: "PRAGMA cache_size = -2048")
        }
        database = try DatabaseQueue(path: path, configuration: configuration)
    }

    public func releaseMemory() {
        database.releaseMemory()
    }

    public func contentRevision() throws -> Int64 {
        try database.read { db in
            try Int64.fetchOne(
                db,
                sql: "SELECT CAST(value AS INTEGER) FROM libraryStoreMetadata WHERE key = 'songs-content-revision'"
            ) ?? 0
        }
    }

    public func songCount() throws -> Int {
        try database.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM librarySongRecords") ?? 0
        }
    }

    /// 库内顺序(orderKey, id)上 `cursor` 之后的至多 `limit` 行。
    public func rows(after cursor: (orderKey: Int64, id: String)?, limit: Int) throws -> [IncrementalSongStoreRow] {
        let raw: [(Int64, String, Data)] = try database.read { db in
            let sql: String
            let arguments: StatementArguments
            if let cursor {
                sql = """
                    SELECT orderKey, id, payload FROM librarySongRecords
                    WHERE (orderKey, id) > (?, ?) ORDER BY orderKey, id LIMIT ?
                    """
                arguments = [cursor.orderKey, cursor.id, limit]
            } else {
                sql = "SELECT orderKey, id, payload FROM librarySongRecords ORDER BY orderKey, id LIMIT ?"
                arguments = [limit]
            }
            return try Row.fetchAll(db, sql: sql, arguments: arguments).map { ($0[0], $0[1], $0[2]) }
        }
        let songs = try Self.decodeSongs(raw.map(\.2))
        guard songs.count == raw.count else { throw LibraryCatalogError.corruptRow }
        return zip(raw, songs).map { IncrementalSongStoreRow(orderKey: $0.0, song: $1) }
    }

    /// `ids` 里在库里的那些。
    public func existingIDs(among ids: some Collection<String>) throws -> Set<String> {
        let unique = Array(Set(ids))
        guard !unique.isEmpty else { return [] }
        return try database.read { db in
            var found: Set<String> = []
            for start in stride(from: 0, to: unique.count, by: 500) {
                let chunk = unique[start..<min(start + 500, unique.count)]
                let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ",")
                let cursor = try String.fetchCursor(
                    db,
                    sql: "SELECT id FROM librarySongRecords WHERE id IN (\(placeholders))",
                    arguments: StatementArguments(Array(chunk))
                )
                while let id = try cursor.next() { found.insert(id) }
            }
            return found
        }
    }

    /// 按原顺序返回;出错时抛的是顺序上第一条坏行的错误,与逐条解码一致。
    public static func decodeSongs(_ payloads: [Data]) throws -> [Song] {
        guard !payloads.isEmpty else { return [] }
        let sliceCount = min(
            max(1, ProcessInfo.processInfo.activeProcessorCount),
            max(1, payloads.count / minimumSliceSize)
        )
        let sliceSize = (payloads.count + sliceCount - 1) / sliceCount
        let results = DecodedSlices(count: sliceCount)
        DispatchQueue.concurrentPerform(iterations: sliceCount) { slice in
            let start = slice * sliceSize
            let end = min(payloads.count, start + sliceSize)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            var songs: [Song] = []
            songs.reserveCapacity(max(0, end - start))
            do {
                for index in start..<max(start, end) {
                    songs.append(try decoder.decode(Song.self, from: payloads[index]))
                }
                results.store(.success(songs), at: slice)
            } catch {
                results.store(.failure(error), at: slice)
            }
        }
        var songs: [Song] = []
        songs.reserveCapacity(payloads.count)
        for result in results.take() {
            songs.append(contentsOf: try result.get())
        }
        return songs
    }

    /// 每个下标只由一个解码片写一次,`concurrentPerform` 返回后才读。
    private final class DecodedSlices: @unchecked Sendable {
        private let count: Int
        private let slots: UnsafeMutablePointer<Result<[Song], Error>?>

        init(count: Int) {
            self.count = count
            slots = .allocate(capacity: count)
            slots.initialize(repeating: nil, count: count)
        }

        deinit {
            slots.deinitialize(count: count)
            slots.deallocate()
        }

        func store(_ result: Result<[Song], Error>, at index: Int) {
            slots[index] = result
        }

        func take() -> [Result<[Song], Error>] {
            (0..<count).map { slots[$0] ?? .success([]) }
        }
    }
}

/// 同一张专辑或艺人的歌曲共享重复字段的堆缓冲,降低流式解码与扫描暂存时的瞬时内存。
public struct SongStringInterner {
    private var strings: [String: String] = [:]
    private var stringLists: [[String]: [String]] = [:]
    private var rareFields = SongRareFieldPool()

    public init() {}

    public mutating func intern(_ song: inout Song) {
        share(&song.sourceID)
        share(&song.albumID)
        share(&song.artistID)
        share(&song.albumTitle)
        share(&song.artistName)
        share(&song.albumArtistName)
        share(&song.genre)
        share(&song.coverArtFileName)
        share(&song.artistArtworkFileName)
        share(&song.lyricsFileName)
        share(&song.revision)
        song.shareRareFields(in: &rareFields)
        if let names = song.sourceArtistNames {
            if let shared = stringLists[names] {
                song.sourceArtistNames = shared
            } else {
                stringLists[names] = names
            }
        }
    }

    private mutating func share(_ value: inout String) {
        guard value.utf8.count > 15 else { return }
        if let shared = strings[value] {
            value = shared
        } else {
            strings[value] = value
        }
    }

    private mutating func share(_ value: inout String?) {
        guard var string = value else { return }
        share(&string)
        value = string
    }
}

/// Updates one FTS document only when its indexed values change.
public enum LibrarySearchDocumentWriter {
    // Table and column names come only from the caller's fixed search schema.
    public static func update(
        table: String,
        columns: [String],
        values: [String],
        rowID: Int64,
        isNew: Bool,
        in db: Database
    ) throws {
        if !isNew {
            let row = try Row.fetchOne(
                db, sql: "SELECT \(columns.joined(separator: ", ")) FROM \(table) WHERE rowid = ?",
                arguments: [rowID]
            )
            if let row, values.enumerated().allSatisfy({ (row[$0.offset] as String?) == $0.element }) {
                return
            }
            try db.execute(sql: "DELETE FROM \(table) WHERE rowid = ?", arguments: [rowID])
        }
        let placeholders = Array(repeating: "?", count: values.count + 1).joined(separator: ", ")
        try db.execute(
            sql: "INSERT INTO \(table) (rowid, \(columns.joined(separator: ", "))) VALUES (\(placeholders))",
            arguments: StatementArguments([rowID]) + StatementArguments(values)
        )
    }
}
