import Foundation
import GRDB
import Testing
@testable import PrimuseKit

/// 曲库相关数据库文件的磁盘整理:压实、日志截断、遗留临时文件。
@Suite("SQLite disk reclaim")
struct SQLiteDiskReclaimTests {
    private struct Failure: Error {}

    private static func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("disk-reclaim-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// 灌 `rows` 行各 100 KB,再删掉大半,留下空闲页。返回留下的行 id 与内容校验。
    private static func bloatedPool(at path: String, rows: Int = 80, keeping: Int = 8) throws -> DatabasePool {
        let pool = try DatabasePool(path: path)
        try pool.write { db in
            try db.execute(sql: "CREATE TABLE blobs (id INTEGER PRIMARY KEY, note TEXT NOT NULL, payload BLOB NOT NULL)")
            for id in 0..<rows {
                try db.execute(sql: "INSERT INTO blobs VALUES (?, ?, zeroblob(100000))", arguments: [id, "note-\(id)"])
            }
        }
        try pool.write { db in try db.execute(sql: "DELETE FROM blobs WHERE id >= ?", arguments: [keeping]) }
        // 内容落进主文件,大小才是文件真正的样子。
        _ = try SQLiteDiskReclaim.truncateWAL(on: pool)
        return pool
    }

    private static func content(_ pool: DatabasePool) throws -> [String] {
        try pool.read { db in try String.fetchAll(db, sql: "SELECT id || ':' || note || ':' || length(payload) FROM blobs ORDER BY id") }
    }

    private static let plentyOfDisk: @Sendable () -> Int64? = { 1 << 40 }

    @Test("A bloated database is compacted: the file shrinks and the rows are unchanged")
    func compactShrinksAndKeepsContent() throws {
        let directory = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("search.sqlite").path
        let pool = try Self.bloatedPool(at: path)
        let expected = try Self.content(pool)
        let before = SQLiteDiskReclaim.fileSizes(atPath: path)

        let outcome = try SQLiteDiskReclaim.compactIfWorthwhile(
            on: pool, path: path, minimumFreeBytes: 1 << 20, availableDiskBytes: Self.plentyOfDisk
        )
        guard case .compacted = outcome else { Issue.record("expected compaction, got \(outcome)"); return }
        let after = SQLiteDiskReclaim.fileSizes(atPath: path)
        #expect(after.database < before.database / 4)
        #expect(after.wal == 0)
        #expect(try Self.content(pool) == expected)
    }

    @Test("Below the thresholds nothing is touched")
    func belowThresholdsNothingChanges() throws {
        let directory = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("search.sqlite").path
        let pool = try Self.bloatedPool(at: path)
        let before = SQLiteDiskReclaim.fileSizes(atPath: path)
        // 默认门槛是 64 MiB:这点空闲页不够。
        let outcome = try SQLiteDiskReclaim.compactIfWorthwhile(on: pool, path: path, availableDiskBytes: Self.plentyOfDisk)
        guard case .notNeeded = outcome else { Issue.record("expected notNeeded, got \(outcome)"); return }
        #expect(SQLiteDiskReclaim.fileSizes(atPath: path) == before)
        // 空闲页占比不到四分之一时即使绝对量够大也不压实。
        let usage = try pool.read { try SQLiteDiskReclaim.pageUsage(in: $0) }
        #expect(!usage.worthCompacting(minimumFreeBytes: 1 << 20, minimumFreeShare: 0.99))
    }

    @Test("Not enough free disk space for the rewrite: skipped, file untouched")
    func lowDiskSkips() throws {
        let directory = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("search.sqlite").path
        let pool = try Self.bloatedPool(at: path)
        let before = SQLiteDiskReclaim.fileSizes(atPath: path)
        let outcome = try SQLiteDiskReclaim.compactIfWorthwhile(
            on: pool, path: path, minimumFreeBytes: 1 << 20, availableDiskBytes: { 1 << 20 }
        )
        guard case .skippedLowDisk = outcome else { Issue.record("expected skippedLowDisk, got \(outcome)"); return }
        #expect(SQLiteDiskReclaim.fileSizes(atPath: path) == before)
        // 读不出剩余空间也算不够。
        let unknown = try SQLiteDiskReclaim.compactIfWorthwhile(
            on: pool, path: path, minimumFreeBytes: 1 << 20, availableDiskBytes: { nil }
        )
        guard case .skippedLowDisk(_, nil) = unknown else { Issue.record("expected skippedLowDisk, got \(unknown)"); return }
    }

    @Test("A failing step leaves the database readable and unchanged, and a later run succeeds")
    func failedStepLeavesDatabaseReadable() throws {
        let directory = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("search.sqlite").path
        let pool = try Self.bloatedPool(at: path)
        let expected = try Self.content(pool)
        let before = SQLiteDiskReclaim.fileSizes(atPath: path)
        #expect(throws: Failure.self) {
            try SQLiteDiskReclaim.compactIfWorthwhile(
                on: pool, path: path, minimumFreeBytes: 1 << 20, availableDiskBytes: Self.plentyOfDisk,
                vacuum: { _ in throw Failure() }
            )
        }
        #expect(SQLiteDiskReclaim.fileSizes(atPath: path) == before)
        #expect(try Self.content(pool) == expected)
        let retry = try SQLiteDiskReclaim.compactIfWorthwhile(
            on: pool, path: path, minimumFreeBytes: 1 << 20, availableDiskBytes: Self.plentyOfDisk
        )
        guard case .compacted = retry else { Issue.record("expected compaction, got \(retry)"); return }
        #expect(try Self.content(pool) == expected)
    }

    @Test("A grown write-ahead log comes back under the limit after a truncating checkpoint")
    func walComesBackUnderTheLimit() throws {
        let directory = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("staging.sqlite").path
        let pool = try DatabasePool(path: path)
        try pool.writeWithoutTransaction { db in
            // 不自动检查点:让日志一直长。
            try db.execute(sql: "PRAGMA wal_autocheckpoint = 0")
            try db.execute(sql: "CREATE TABLE blobs (payload BLOB NOT NULL)")
        }
        for _ in 0..<12 { try pool.write { db in try db.execute(sql: "INSERT INTO blobs VALUES (zeroblob(500000))") } }
        let limit: Int64 = 1 << 20
        #expect(SQLiteDiskReclaim.fileSizes(atPath: path).wal > limit)

        let checkpoint = try SQLiteDiskReclaim.truncateWAL(on: pool, limitBytes: limit)
        #expect(checkpoint.completed)
        #expect(SQLiteDiskReclaim.fileSizes(atPath: path).wal <= limit)
        // 这条连接上的上限就是传进去的数。
        #expect(try pool.writeWithoutTransaction { try Int.fetchOne($0, sql: "PRAGMA journal_size_limit") } == Int(limit))
        #expect(try pool.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM blobs") } == 12)
    }

    @Test("Orphan snapshot files: an old one goes, a fresh or differently named one stays")
    func orphanSnapshotFilesAreSweptByAge() throws {
        let directory = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileManager = FileManager.default
        func make(_ name: String, age: TimeInterval) throws {
            let url = directory.appendingPathComponent(name)
            try Data("x".utf8).write(to: url)
            try fileManager.setAttributes([.modificationDate: Date().addingTimeInterval(-age)], ofItemAtPath: url.path)
        }
        let old = ".library-sync-\(UUID().uuidString).json"
        let fresh = ".library-sync-\(UUID().uuidString).json"
        let almost = ".library-sync-\(UUID().uuidString).json"
        try make(old, age: 2 * 86_400)
        try make(fresh, age: 60)
        try make(almost, age: 86_400 - 600)
        try make("sources-sync.json", age: 5 * 86_400)
        try make(".library-sync-not-a-uuid.json", age: 5 * 86_400)
        try make("library-cache.json", age: 5 * 86_400)

        let removed = try SnapshotStagingFileSweeper.sweep(in: directory)
        #expect(removed == [old])
        let left = Set(try fileManager.contentsOfDirectory(atPath: directory.path))
        #expect(left == [fresh, almost, "sources-sync.json", ".library-sync-not-a-uuid.json", "library-cache.json"])
    }

    @Test("An unreadable directory is an error, not an empty result")
    func unreadableDirectoryThrows() {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent("missing-\(UUID().uuidString)")
        #expect(throws: (any Error).self) { try SnapshotStagingFileSweeper.sweep(in: missing) }
    }
}
