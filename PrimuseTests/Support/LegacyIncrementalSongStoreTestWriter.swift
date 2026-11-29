import Foundation
import PrimuseKit
import SQLite3

/// 仅供升级与迁移测试构造旧版 `library-songs.sqlite` 夹具的写入辅助类型。
final class IncrementalSongStore: @unchecked Sendable {
    typealias ChangeJournal = LegacySongStoreChangeJournal

    static let decodeBatchSize = IncrementalSongStoreScanner.decodeBatchSize
    static let loadSongsSQL = "SELECT payload FROM librarySongRecords ORDER BY orderKey ASC, id ASC"

    private static let authoritativeKey = "songs-authoritative"
    private static let contentRevisionKey = "songs-content-revision"
    private static let completedMigrationVersionKey = "songs-migration-version"
    private static let transientDestructor = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private let path: String
    private var handle: OpaquePointer?
    private let dbLock = NSLock()
    private let encoder: JSONEncoder
    private let journalLock = NSLock()
    private var mirroredRevisionAwaitingPrune: Int64?

    #if DEBUG
    nonisolated(unsafe) static var applyFailuresForTesting = 0
    #endif

    struct SQLiteTestStoreError: LocalizedError {
        let code: Int32
        let message: String
        var errorDescription: String? { "SQLite(\(code)): \(message)" }
    }

    init(path: String) throws {
        self.path = path
        var raw: OpaquePointer?
        let rc = sqlite3_open_v2(
            path,
            &raw,
            SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX,
            nil
        )
        guard rc == SQLITE_OK, let opened = raw else {
            let msg = raw.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "open failed"
            if let raw { sqlite3_close_v2(raw) }
            throw SQLiteTestStoreError(code: rc, message: msg)
        }
        self.handle = opened
        sqlite3_busy_timeout(opened, 5_000)

        encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = .sortedKeys

        try exec("PRAGMA journal_mode = WAL")
        try exec("PRAGMA synchronous = FULL")
        try migrate()
    }

    deinit {
        dbLock.withLock {
            if let handle {
                sqlite3_close_v2(handle)
                self.handle = nil
            }
        }
    }

    private func migrate() throws {
        try inTransaction { db in
            try Self.exec("""
                CREATE TABLE IF NOT EXISTS librarySongRecords (
                    id TEXT NOT NULL PRIMARY KEY,
                    sourceID TEXT NOT NULL,
                    orderKey INTEGER NOT NULL,
                    payload BLOB NOT NULL
                )
                """, in: db)
            try Self.exec("""
                CREATE INDEX IF NOT EXISTS librarySongRecords_on_sourceID
                ON librarySongRecords(sourceID)
                """, in: db)
            try Self.exec("""
                CREATE INDEX IF NOT EXISTS librarySongRecords_on_orderKey_id
                ON librarySongRecords(orderKey, id)
                """, in: db)
            try Self.exec("""
                CREATE TABLE IF NOT EXISTS libraryStoreMetadata (
                    key TEXT NOT NULL PRIMARY KEY,
                    value TEXT NOT NULL
                )
                """, in: db)
            let journalExisted = try Self.fetchInt64(
                "SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' AND name = ?",
                args: [.text(ChangeJournal.table)],
                in: db
            ) ?? 0
            try Self.exec("""
                CREATE TABLE IF NOT EXISTS \(ChangeJournal.table) (
                    sequence INTEGER PRIMARY KEY,
                    revision INTEGER NOT NULL,
                    kind INTEGER NOT NULL,
                    id TEXT NOT NULL,
                    newID TEXT
                )
                """, in: db)
            if journalExisted == 0 {
                let revision = try Self.metadataValue(forKey: Self.contentRevisionKey, in: db).flatMap(Int64.init) ?? 0
                try Self.setMetadataValue(String(revision), forKey: ChangeJournal.floorKey, in: db)
            }
        }
    }

    func releaseMemory() {
        dbLock.withLock {
            if let handle { _ = sqlite3_db_release_memory(handle) }
        }
    }

    func noteCatalogMirrored(revision: Int64) {
        journalLock.withLock {
            mirroredRevisionAwaitingPrune = max(mirroredRevisionAwaitingPrune ?? revision, revision)
        }
    }

    func changeJournalState() throws -> (entryCount: Int, floor: Int64) {
        try withDB { db in
            let count = Int(try Self.fetchInt64("SELECT COUNT(*) FROM \(ChangeJournal.table)", in: db) ?? 0)
            let floor = try Self.metadataValue(forKey: ChangeJournal.floorKey, in: db).flatMap(Int64.init) ?? 0
            return (count, floor)
        }
    }

    func isAuthoritative() throws -> Bool {
        try startupState().isAuthoritative
    }

    func startupState() throws -> IncrementalSongStoreStartupState {
        try withDB { db in
            let authoritative = try Self.metadataValue(forKey: Self.authoritativeKey, in: db) == "1"
            let revision = try Self.metadataValue(forKey: Self.contentRevisionKey, in: db).flatMap(Int64.init) ?? 0
            let migration = try Self.metadataValue(forKey: Self.completedMigrationVersionKey, in: db).flatMap(Int.init) ?? 0
            return IncrementalSongStoreStartupState(
                isAuthoritative: authoritative,
                contentRevision: revision,
                completedMigrationVersion: migration
            )
        }
    }

    static func decodeSongs(_ payloads: [Data]) throws -> [Song] {
        try IncrementalSongStoreScanner.decodeSongs(payloads)
    }

    func loadSongs() throws -> [Song] {
        try withDB { db in
            let count = Int(try Self.fetchInt64("SELECT COUNT(*) FROM librarySongRecords", in: db) ?? 0)
            var songs: [Song] = []
            songs.reserveCapacity(count)
            var batch: [Data] = []
            batch.reserveCapacity(Self.decodeBatchSize)
            var interner = SongStringInterner()
            func appendDecoded(_ decoded: [Song]) {
                var decoded = decoded
                for index in decoded.indices { interner.intern(&decoded[index]) }
                songs.append(contentsOf: decoded)
            }
            let stmt = try Self.prepare(Self.loadSongsSQL, in: db)
            defer { sqlite3_finalize(stmt) }
            while true {
                let step = sqlite3_step(stmt)
                if step == SQLITE_ROW {
                    batch.append(Self.columnData(stmt, 0))
                    if batch.count == Self.decodeBatchSize {
                        appendDecoded(try Self.decodeSongs(batch))
                        batch.removeAll(keepingCapacity: true)
                    }
                } else if step == SQLITE_DONE {
                    break
                } else {
                    throw Self.lastError(in: db, fallback: step)
                }
            }
            if !batch.isEmpty {
                appendDecoded(try Self.decodeSongs(batch))
            }
            return songs
        }
    }

    func loadSongsQueryPlan() throws -> [String] {
        try withDB { db in
            let stmt = try Self.prepare("EXPLAIN QUERY PLAN " + Self.loadSongsSQL, in: db)
            defer { sqlite3_finalize(stmt) }
            let colCount = sqlite3_column_count(stmt)
            var detailIdx: Int32 = max(0, colCount - 1)
            for idx in 0..<colCount {
                if let name = sqlite3_column_name(stmt, idx), String(cString: name) == "detail" {
                    detailIdx = idx
                    break
                }
            }
            var details: [String] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let cStr = sqlite3_column_text(stmt, detailIdx) {
                    details.append(String(cString: cStr))
                }
            }
            return details
        }
    }

    @discardableResult
    func replaceAll(with songs: [Song], snapshotImportID: String? = nil) throws -> Int64 {
        try inTransaction { db in
            try Self.exec("DELETE FROM librarySongRecords", in: db)
            let insert = try Self.prepare(
                "INSERT INTO librarySongRecords (id, sourceID, orderKey, payload) VALUES (?, ?, ?, ?)",
                in: db
            )
            defer { sqlite3_finalize(insert) }
            for (index, song) in songs.enumerated() {
                let encoded = try encoder.encode(song)
                try Self.run(
                    insert,
                    args: [.text(song.id), .text(song.sourceID), .int(Int64(index)), .blob(encoded)],
                    in: db
                )
            }
            try Self.markAuthoritative(in: db)
            if let snapshotImportID {
                try Self.setMetadataValue(snapshotImportID, forKey: "last-snapshot-import", in: db)
            }
            let revision = try Self.bumpContentRevision(in: db)
            try Self.resetChangeJournal(floor: revision, in: db)
            return revision
        }
    }

    func lastSnapshotImportID() throws -> String? {
        try withDB { db in
            try Self.metadataValue(forKey: "last-snapshot-import", in: db)
        }
    }

    @discardableResult
    func apply(upserts: [Song], deletingIDs: Set<String> = [], renaming: [String: String] = [:]) throws -> Int64 {
        guard !upserts.isEmpty || !deletingIDs.isEmpty || !renaming.isEmpty else {
            return try startupState().contentRevision
        }
        #if DEBUG
        if Self.applyFailuresForTesting > 0 { Self.applyFailuresForTesting -= 1; throw CocoaError(.fileWriteUnknown) }
        #endif
        let mirrored = journalLock.withLock { () -> Int64? in
            defer { mirroredRevisionAwaitingPrune = nil }
            return mirroredRevisionAwaitingPrune
        }
        return try inTransaction { db in
            var changed = false
            var journaledRenames: [(from: String, to: String)] = []
            var journaledUpsertIDs: [String] = []
            if !renaming.isEmpty {
                let renameDecoder = JSONDecoder()
                renameDecoder.dateDecodingStrategy = .iso8601
                for (oldID, newID) in renaming.sorted(by: { $0.key < $1.key }) where oldID != newID {
                    let taken = (try Self.fetchInt64(
                        "SELECT EXISTS (SELECT 1 FROM librarySongRecords WHERE id = ?)",
                        args: [.text(newID)],
                        in: db
                    ) ?? 0) != 0
                    guard !taken,
                          let payload = try Self.fetchData(
                              "SELECT payload FROM librarySongRecords WHERE id = ?",
                              args: [.text(oldID)],
                              in: db
                          ) else { continue }
                    var song = try renameDecoder.decode(Song.self, from: payload)
                    song.id = newID
                    try Self.runSQL(
                        "UPDATE librarySongRecords SET id = ?, payload = ? WHERE id = ?",
                        args: [.text(newID), .blob(try encoder.encode(song)), .text(oldID)],
                        in: db
                    )
                    changed = true
                    journaledRenames.append((oldID, newID))
                }
            }
            if !deletingIDs.isEmpty {
                let ids = Array(deletingIDs)
                for chunkStart in stride(from: 0, to: ids.count, by: 500) {
                    let chunk = Array(ids[chunkStart..<min(chunkStart + 500, ids.count)])
                    let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ",")
                    try Self.runSQL(
                        "DELETE FROM librarySongRecords WHERE id IN (\(placeholders))",
                        args: chunk.map(SQLArg.text),
                        in: db
                    )
                    changed = changed || sqlite3_changes(db) > 0
                }
            }

            var nextOrderKey: Int64?
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let selectExisting = try Self.prepare(
                "SELECT sourceID, orderKey, payload FROM librarySongRecords WHERE id = ?",
                in: db
            )
            defer { sqlite3_finalize(selectExisting) }
            let upsertStmt = try Self.prepare(
                """
                INSERT INTO librarySongRecords (id, sourceID, orderKey, payload)
                VALUES (?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET
                    sourceID = excluded.sourceID,
                    payload = excluded.payload
                """,
                in: db
            )
            defer { sqlite3_finalize(upsertStmt) }

            for song in upserts {
                let encoded = try encoder.encode(song)
                sqlite3_reset(selectExisting)
                sqlite3_clear_bindings(selectExisting)
                try Self.bind([.text(song.id)], to: selectExisting, in: db)
                var existingOrderKey: Int64?
                if sqlite3_step(selectExisting) == SQLITE_ROW {
                    let existingSource = sqlite3_column_text(selectExisting, 0).map { String(cString: $0) } ?? ""
                    existingOrderKey = sqlite3_column_int64(selectExisting, 1)
                    let payload = Self.columnData(selectExisting, 2)
                    if existingSource == song.sourceID {
                        if payload == encoded { continue }
                        if let previous = try? decoder.decode(Song.self, from: payload),
                           try encoder.encode(previous) == encoded { continue }
                    }
                }
                let orderKey: Int64
                if let existingOrderKey {
                    orderKey = existingOrderKey
                } else {
                    if nextOrderKey == nil {
                        nextOrderKey = (try Self.fetchInt64("SELECT MAX(orderKey) FROM librarySongRecords", in: db) ?? -1) + 1
                    }
                    orderKey = nextOrderKey!
                    nextOrderKey = orderKey + 1
                }
                try Self.run(
                    upsertStmt,
                    args: [.text(song.id), .text(song.sourceID), .int(orderKey), .blob(encoded)],
                    in: db
                )
                changed = true
                journaledUpsertIDs.append(song.id)
            }
            if try Self.metadataValue(forKey: Self.authoritativeKey, in: db) != "1" {
                try Self.markAuthoritative(in: db)
                changed = true
            }
            guard changed else {
                if let mirrored { noteCatalogMirrored(revision: mirrored) }
                return try Self.metadataValue(forKey: Self.contentRevisionKey, in: db).flatMap(Int64.init) ?? 0
            }
            let revision = try Self.bumpContentRevision(in: db)
            try Self.appendToChangeJournal(
                revision: revision, renames: journaledRenames, deletingIDs: deletingIDs,
                upsertIDs: journaledUpsertIDs, prunableThrough: mirrored, in: db
            )
            return revision
        }
    }

    func markMigrationCompleted(version: Int) throws {
        try inTransaction { db in
            let current = try Self.metadataValue(forKey: Self.completedMigrationVersionKey, in: db).flatMap(Int.init) ?? 0
            guard version > current else { return }
            try Self.setMetadataValue(String(version), forKey: Self.completedMigrationVersionKey, in: db)
        }
    }

    func songCount() throws -> Int {
        try withDB { db in
            Int(try Self.fetchInt64("SELECT COUNT(*) FROM librarySongRecords", in: db) ?? 0)
        }
    }

    // MARK: - SQLite helpers

    private enum SQLArg {
        case int(Int64)
        case text(String)
        case optText(String?)
        case blob(Data)
    }

    private func withDB<T>(_ body: (OpaquePointer) throws -> T) throws -> T {
        try dbLock.withLock {
            guard let handle else { throw SQLiteTestStoreError(code: SQLITE_MISUSE, message: "closed") }
            return try body(handle)
        }
    }

    private func exec(_ sql: String) throws {
        try withDB { try Self.exec(sql, in: $0) }
    }

    private func inTransaction<T>(_ body: (OpaquePointer) throws -> T) throws -> T {
        try withDB { db in
            try Self.exec("BEGIN IMMEDIATE TRANSACTION", in: db)
            do {
                let value = try body(db)
                try Self.exec("COMMIT", in: db)
                return value
            } catch {
                try? Self.exec("ROLLBACK", in: db)
                throw error
            }
        }
    }

    private static func lastError(in db: OpaquePointer, fallback: Int32) -> SQLiteTestStoreError {
        let code = sqlite3_errcode(db)
        let msg = String(cString: sqlite3_errmsg(db))
        return SQLiteTestStoreError(code: code == SQLITE_OK ? fallback : code, message: msg)
    }

    private static func exec(_ sql: String, in db: OpaquePointer) throws {
        let rc = sqlite3_exec(db, sql, nil, nil, nil)
        guard rc == SQLITE_OK else { throw lastError(in: db, fallback: rc) }
    }

    private static func prepare(_ sql: String, in db: OpaquePointer) throws -> OpaquePointer {
        var stmt: OpaquePointer?
        let rc = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        guard rc == SQLITE_OK, let stmt else {
            if let stmt { sqlite3_finalize(stmt) }
            throw lastError(in: db, fallback: rc)
        }
        return stmt
    }

    private static func bind(_ args: [SQLArg], to stmt: OpaquePointer, in db: OpaquePointer) throws {
        for (offset, arg) in args.enumerated() {
            let idx = Int32(offset + 1)
            let rc: Int32
            switch arg {
            case .int(let v):
                rc = sqlite3_bind_int64(stmt, idx, v)
            case .text(let s):
                rc = sqlite3_bind_text(stmt, idx, s, -1, transientDestructor)
            case .optText(let s):
                if let s {
                    rc = sqlite3_bind_text(stmt, idx, s, -1, transientDestructor)
                } else {
                    rc = sqlite3_bind_null(stmt, idx)
                }
            case .blob(let data):
                rc = data.withUnsafeBytes { buf in
                    sqlite3_bind_blob(stmt, idx, buf.baseAddress, Int32(buf.count), transientDestructor)
                }
            }
            guard rc == SQLITE_OK else { throw lastError(in: db, fallback: rc) }
        }
    }

    private static func run(_ stmt: OpaquePointer, args: [SQLArg], in db: OpaquePointer) throws {
        sqlite3_reset(stmt)
        sqlite3_clear_bindings(stmt)
        try bind(args, to: stmt, in: db)
        let step = sqlite3_step(stmt)
        guard step == SQLITE_DONE || step == SQLITE_ROW else {
            throw lastError(in: db, fallback: step)
        }
    }

    private static func runSQL(_ sql: String, args: [SQLArg], in db: OpaquePointer) throws {
        let stmt = try prepare(sql, in: db)
        defer { sqlite3_finalize(stmt) }
        try run(stmt, args: args, in: db)
    }

    private static func fetchInt64(_ sql: String, args: [SQLArg] = [], in db: OpaquePointer) throws -> Int64? {
        let stmt = try prepare(sql, in: db)
        defer { sqlite3_finalize(stmt) }
        try bind(args, to: stmt, in: db)
        let step = sqlite3_step(stmt)
        if step == SQLITE_ROW {
            guard sqlite3_column_type(stmt, 0) != SQLITE_NULL else { return nil }
            return sqlite3_column_int64(stmt, 0)
        }
        if step == SQLITE_DONE { return nil }
        throw lastError(in: db, fallback: step)
    }

    private static func fetchText(_ sql: String, args: [SQLArg] = [], in db: OpaquePointer) throws -> String? {
        let stmt = try prepare(sql, in: db)
        defer { sqlite3_finalize(stmt) }
        try bind(args, to: stmt, in: db)
        let step = sqlite3_step(stmt)
        if step == SQLITE_ROW {
            guard let ptr = sqlite3_column_text(stmt, 0) else { return nil }
            return String(cString: ptr)
        }
        if step == SQLITE_DONE { return nil }
        throw lastError(in: db, fallback: step)
    }

    private static func fetchData(_ sql: String, args: [SQLArg] = [], in db: OpaquePointer) throws -> Data? {
        let stmt = try prepare(sql, in: db)
        defer { sqlite3_finalize(stmt) }
        try bind(args, to: stmt, in: db)
        let step = sqlite3_step(stmt)
        if step == SQLITE_ROW {
            guard sqlite3_column_type(stmt, 0) != SQLITE_NULL else { return nil }
            return columnData(stmt, 0)
        }
        if step == SQLITE_DONE { return nil }
        throw lastError(in: db, fallback: step)
    }

    private static func columnData(_ stmt: OpaquePointer, _ idx: Int32) -> Data {
        let count = Int(sqlite3_column_bytes(stmt, idx))
        guard count > 0, let ptr = sqlite3_column_blob(stmt, idx) else { return Data() }
        return Data(bytes: ptr, count: count)
    }

    private static func appendToChangeJournal(
        revision: Int64,
        renames: [(from: String, to: String)],
        deletingIDs: Set<String>,
        upsertIDs: [String],
        prunableThrough mirrored: Int64?,
        in db: OpaquePointer
    ) throws {
        if let mirrored {
            try runSQL("DELETE FROM \(ChangeJournal.table) WHERE revision <= ?", args: [.int(mirrored)], in: db)
            let floor = try metadataValue(forKey: ChangeJournal.floorKey, in: db).flatMap(Int64.init) ?? 0
            if mirrored > floor { try setMetadataValue(String(mirrored), forKey: ChangeJournal.floorKey, in: db) }
        }
        let insert = try prepare(
            "INSERT INTO \(ChangeJournal.table) (revision, kind, id, newID) VALUES (?, ?, ?, ?)",
            in: db
        )
        defer { sqlite3_finalize(insert) }
        for rename in renames {
            try run(insert, args: [.int(revision), .int(Int64(ChangeJournal.Kind.rename.rawValue)), .text(rename.from), .optText(rename.to)], in: db)
        }
        for id in deletingIDs.sorted() {
            try run(insert, args: [.int(revision), .int(Int64(ChangeJournal.Kind.delete.rawValue)), .text(id), .optText(nil)], in: db)
        }
        for id in upsertIDs {
            try run(insert, args: [.int(revision), .int(Int64(ChangeJournal.Kind.upsert.rawValue)), .text(id), .optText(nil)], in: db)
        }
        if renames.isEmpty, deletingIDs.isEmpty, upsertIDs.isEmpty {
            try run(insert, args: [.int(revision), .int(Int64(ChangeJournal.Kind.marker.rawValue)), .text(""), .optText(nil)], in: db)
        }
        guard let oldest = try fetchInt64("SELECT min(sequence) FROM \(ChangeJournal.table)", in: db) else { return }
        if sqlite3_last_insert_rowid(db) - oldest + 1 > Int64(ChangeJournal.capacity) {
            try resetChangeJournal(floor: revision, in: db)
        }
    }

    private static func resetChangeJournal(floor: Int64, in db: OpaquePointer) throws {
        try exec("DELETE FROM \(ChangeJournal.table)", in: db)
        try setMetadataValue(String(floor), forKey: ChangeJournal.floorKey, in: db)
    }

    private static func markAuthoritative(in db: OpaquePointer) throws {
        try setMetadataValue("1", forKey: authoritativeKey, in: db)
    }

    private static func bumpContentRevision(in db: OpaquePointer) throws -> Int64 {
        let current = try metadataValue(forKey: contentRevisionKey, in: db).flatMap(Int64.init) ?? 0
        let next = current == .max ? 1 : current + 1
        try setMetadataValue(String(next), forKey: contentRevisionKey, in: db)
        return next
    }

    private static func metadataValue(forKey key: String, in db: OpaquePointer) throws -> String? {
        try fetchText("SELECT value FROM libraryStoreMetadata WHERE key = ?", args: [.text(key)], in: db)
    }

    private static func setMetadataValue(_ value: String, forKey key: String, in db: OpaquePointer) throws {
        try runSQL(
            """
            INSERT INTO libraryStoreMetadata (key, value) VALUES (?, ?)
            ON CONFLICT(key) DO UPDATE SET value = excluded.value
            """,
            args: [.text(key), .text(value)],
            in: db
        )
    }
}
