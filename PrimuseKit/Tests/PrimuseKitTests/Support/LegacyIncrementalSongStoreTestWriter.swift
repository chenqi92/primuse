import Foundation
import GRDB
@testable import PrimuseKit

/// 仅供升级与迁移测试构造旧版 `library-songs.sqlite` 夹具的写入辅助类型。
final class IncrementalSongStore: @unchecked Sendable {
    typealias ChangeJournal = LegacySongStoreChangeJournal

    static let decodeBatchSize = IncrementalSongStoreScanner.decodeBatchSize
    static let loadSongsSQL = "SELECT payload FROM librarySongRecords ORDER BY orderKey ASC, id ASC"

    private static let authoritativeKey = "songs-authoritative"
    private static let contentRevisionKey = "songs-content-revision"
    private static let completedMigrationVersionKey = "songs-migration-version"

    private let database: DatabaseQueue
    private let encoder: JSONEncoder
    private let journalLock = NSLock()
    private var mirroredRevisionAwaitingPrune: Int64?

    #if DEBUG
    nonisolated(unsafe) static var applyFailuresForTesting = 0
    #endif

    init(path: String) throws {
        var configuration = Configuration()
        configuration.label = "Primuse legacy incremental song store test writer"
        configuration.journalMode = .wal
        database = try DatabaseQueue(path: path, configuration: configuration)
        try database.writeWithoutTransaction { db in
            try db.execute(sql: "PRAGMA synchronous = FULL")
        }

        encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = .sortedKeys

        try migrate()
        try? database.write { db in
            try db.execute(sql: """
                CREATE INDEX IF NOT EXISTS librarySongRecords_on_orderKey_id
                ON librarySongRecords(orderKey, id)
                """)
        }
    }

    private func migrate() throws {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v1_incremental_songs") { db in
            try db.create(table: "librarySongRecords") { table in
                table.primaryKey("id", .text)
                table.column("sourceID", .text).notNull().indexed()
                table.column("orderKey", .integer).notNull()
                table.column("payload", .blob).notNull()
            }
            try db.create(table: "libraryStoreMetadata") { table in
                table.primaryKey("key", .text)
                table.column("value", .text).notNull()
            }
        }
        migrator.registerMigration("v2_change_journal") { db in
            try db.execute(sql: """
                CREATE TABLE \(ChangeJournal.table) (
                    sequence INTEGER PRIMARY KEY,
                    revision INTEGER NOT NULL,
                    kind INTEGER NOT NULL,
                    id TEXT NOT NULL,
                    newID TEXT
                )
                """)
            let revision = try Self.metadataValue(forKey: Self.contentRevisionKey, in: db).flatMap(Int64.init) ?? 0
            try Self.setMetadataValue(String(revision), forKey: ChangeJournal.floorKey, in: db)
        }
        try migrator.migrate(database)
    }

    func releaseMemory() {
        database.releaseMemory()
    }

    func noteCatalogMirrored(revision: Int64) {
        journalLock.withLock {
            mirroredRevisionAwaitingPrune = max(mirroredRevisionAwaitingPrune ?? revision, revision)
        }
    }

    func changeJournalState() throws -> (entryCount: Int, floor: Int64) {
        try database.read { db in
            (
                try Int.fetchOne(db, sql: "SELECT count(*) FROM \(ChangeJournal.table)") ?? 0,
                try Self.metadataValue(forKey: ChangeJournal.floorKey, in: db).flatMap(Int64.init) ?? 0
            )
        }
    }

    func isAuthoritative() throws -> Bool {
        try startupState().isAuthoritative
    }

    func startupState() throws -> IncrementalSongStoreStartupState {
        try database.read(IncrementalSongStoreStartupState.read(in:))
    }

    static func decodeSongs(_ payloads: [Data]) throws -> [Song] {
        try IncrementalSongStoreScanner.decodeSongs(payloads)
    }

    func loadSongs() throws -> [Song] {
        try database.read { db in
            var songs: [Song] = []
            let count = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM librarySongRecords") ?? 0
            songs.reserveCapacity(count)
            let payloads = try Data.fetchCursor(db, sql: Self.loadSongsSQL)
            var batch: [Data] = []
            batch.reserveCapacity(Self.decodeBatchSize)
            var interner = SongStringInterner()
            func appendDecoded(_ decoded: [Song]) {
                var decoded = decoded
                for index in decoded.indices { interner.intern(&decoded[index]) }
                songs.append(contentsOf: decoded)
            }
            while let payload = try payloads.next() {
                batch.append(payload)
                if batch.count == Self.decodeBatchSize {
                    appendDecoded(try Self.decodeSongs(batch))
                    batch.removeAll(keepingCapacity: true)
                }
            }
            if !batch.isEmpty {
                appendDecoded(try Self.decodeSongs(batch))
            }
            return songs
        }
    }

    func loadSongsQueryPlan() throws -> [String] {
        try database.read { db in
            try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN " + Self.loadSongsSQL).map { $0["detail"] as String }
        }
    }

    @discardableResult
    func replaceAll(with songs: [Song], snapshotImportID: String? = nil) throws -> Int64 {
        try database.write { db in
            let insert = try db.makeStatement(sql: """
                INSERT INTO librarySongRecords (id, sourceID, orderKey, payload) VALUES (?, ?, ?, ?)
                """)
            try db.execute(sql: "DELETE FROM librarySongRecords")
            for (index, song) in songs.enumerated() {
                try insert.execute(arguments: [song.id, song.sourceID, Int64(index), try encoder.encode(song)])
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
        try database.read { db in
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
        return try database.write { db in
            var changed = false
            var journaledRenames: [(from: String, to: String)] = []
            var journaledUpsertIDs: [String] = []
            if !renaming.isEmpty {
                let renameDecoder = JSONDecoder()
                renameDecoder.dateDecodingStrategy = .iso8601
                for (oldID, newID) in renaming.sorted(by: { $0.key < $1.key }) where oldID != newID {
                    let taken = try Bool.fetchOne(
                        db, sql: "SELECT EXISTS (SELECT 1 FROM librarySongRecords WHERE id = ?)", arguments: [newID]
                    ) ?? false
                    guard !taken,
                          let payload = try Data.fetchOne(
                              db, sql: "SELECT payload FROM librarySongRecords WHERE id = ?", arguments: [oldID]
                          ) else { continue }
                    var song = try renameDecoder.decode(Song.self, from: payload)
                    song.id = newID
                    try db.execute(
                        sql: "UPDATE librarySongRecords SET id = ?, payload = ? WHERE id = ?",
                        arguments: [newID, try encoder.encode(song), oldID]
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
                    try db.execute(
                        sql: "DELETE FROM librarySongRecords WHERE id IN (\(placeholders))",
                        arguments: StatementArguments(chunk)
                    )
                    changed = changed || db.changesCount > 0
                }
            }

            var nextOrderKey: Int64?
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601

            for song in upserts {
                let encoded = try encoder.encode(song)
                let existing = try Row.fetchOne(
                    db,
                    sql: "SELECT sourceID, orderKey, payload FROM librarySongRecords WHERE id = ?",
                    arguments: [song.id]
                )
                if let existing, existing["sourceID"] as String == song.sourceID {
                    let payload: Data = existing["payload"]
                    if payload == encoded { continue }
                    if let previous = try? decoder.decode(Song.self, from: payload),
                       try encoder.encode(previous) == encoded { continue }
                }
                let orderKey: Int64
                if let existing {
                    orderKey = existing["orderKey"]
                } else {
                    if nextOrderKey == nil {
                        nextOrderKey = (try Int64.fetchOne(
                            db, sql: "SELECT MAX(orderKey) FROM librarySongRecords"
                        ) ?? -1) + 1
                    }
                    orderKey = nextOrderKey!
                    nextOrderKey = orderKey + 1
                }
                try db.execute(
                    sql: """
                        INSERT INTO librarySongRecords (id, sourceID, orderKey, payload)
                        VALUES (?, ?, ?, ?)
                        ON CONFLICT(id) DO UPDATE SET
                            sourceID = excluded.sourceID,
                            payload = excluded.payload
                    """,
                    arguments: [song.id, song.sourceID, orderKey, encoded]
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
                return try Self.metadataValue(forKey: Self.contentRevisionKey, in: db)
                    .flatMap(Int64.init) ?? 0
            }
            let revision = try Self.bumpContentRevision(in: db)
            try Self.appendToChangeJournal(
                revision: revision, renames: journaledRenames, deletingIDs: deletingIDs,
                upsertIDs: journaledUpsertIDs, prunableThrough: mirrored, in: db
            )
            return revision
        }
    }

    private static func appendToChangeJournal(
        revision: Int64,
        renames: [(from: String, to: String)],
        deletingIDs: Set<String>,
        upsertIDs: [String],
        prunableThrough mirrored: Int64?,
        in db: Database
    ) throws {
        if let mirrored {
            try db.execute(sql: "DELETE FROM \(ChangeJournal.table) WHERE revision <= ?", arguments: [mirrored])
            let floor = try metadataValue(forKey: ChangeJournal.floorKey, in: db).flatMap(Int64.init) ?? 0
            if mirrored > floor { try setMetadataValue(String(mirrored), forKey: ChangeJournal.floorKey, in: db) }
        }
        let insert = try db.cachedStatement(sql: """
            INSERT INTO \(ChangeJournal.table) (revision, kind, id, newID) VALUES (?, ?, ?, ?)
            """)
        for rename in renames {
            try insert.execute(arguments: [revision, ChangeJournal.Kind.rename.rawValue, rename.from, rename.to])
        }
        for id in deletingIDs.sorted() {
            try insert.execute(arguments: [revision, ChangeJournal.Kind.delete.rawValue, id, nil])
        }
        for id in upsertIDs {
            try insert.execute(arguments: [revision, ChangeJournal.Kind.upsert.rawValue, id, nil])
        }
        if renames.isEmpty, deletingIDs.isEmpty, upsertIDs.isEmpty {
            try insert.execute(arguments: [revision, ChangeJournal.Kind.marker.rawValue, "", nil])
        }
        guard let oldest = try Int64.fetchOne(
            db.cachedStatement(sql: "SELECT min(sequence) FROM \(ChangeJournal.table)")
        ) else { return }
        if db.lastInsertedRowID - oldest + 1 > Int64(ChangeJournal.capacity) {
            try resetChangeJournal(floor: revision, in: db)
        }
    }

    private static func resetChangeJournal(floor: Int64, in db: Database) throws {
        try db.execute(sql: "DELETE FROM \(ChangeJournal.table)")
        try setMetadataValue(String(floor), forKey: ChangeJournal.floorKey, in: db)
    }

    func markMigrationCompleted(version: Int) throws {
        try database.write { db in
            let current = try Self.metadataValue(
                forKey: Self.completedMigrationVersionKey,
                in: db
            ).flatMap(Int.init) ?? 0
            guard version > current else { return }
            try Self.setMetadataValue(
                String(version),
                forKey: Self.completedMigrationVersionKey,
                in: db
            )
        }
    }

    func songCount() throws -> Int {
        try database.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM librarySongRecords") ?? 0
        }
    }

    private static func markAuthoritative(in db: Database) throws {
        try setMetadataValue("1", forKey: authoritativeKey, in: db)
    }

    private static func bumpContentRevision(in db: Database) throws -> Int64 {
        let current = try metadataValue(forKey: contentRevisionKey, in: db)
            .flatMap(Int64.init) ?? 0
        let next = current == .max ? 1 : current + 1
        try setMetadataValue(String(next), forKey: contentRevisionKey, in: db)
        return next
    }

    private static func metadataValue(forKey key: String, in db: Database) throws -> String? {
        try String.fetchOne(
            db,
            sql: "SELECT value FROM libraryStoreMetadata WHERE key = ?",
            arguments: [key]
        )
    }

    private static func setMetadataValue(_ value: String, forKey key: String, in db: Database) throws {
        try db.execute(
            sql: """
                INSERT INTO libraryStoreMetadata (key, value) VALUES (?, ?)
                ON CONFLICT(key) DO UPDATE SET value = excluded.value
                """,
            arguments: [key, value]
        )
    }
}
