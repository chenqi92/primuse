import Foundation
import GRDB
import Testing
@testable import PrimuseKit

/// 目录的预写日志:冻结视图钉着时截不掉,放掉之后截断并回到上限以内。
@Suite("Library catalog write-ahead log")
struct LibraryCatalogDiskReclaimTests {
    private static func growLog(_ catalog: LibraryCatalog, megabytes: Int) throws {
        try catalog.pool.write { db in try db.execute(sql: "CREATE TABLE IF NOT EXISTS scratch (payload BLOB NOT NULL)") }
        for _ in 0..<megabytes {
            try catalog.pool.write { db in try db.execute(sql: "INSERT INTO scratch VALUES (zeroblob(1000000))") }
        }
    }

    @Test("The catalog connections carry the 64 MiB journal size limit")
    func journalSizeLimitIsSet() throws {
        let temporary = try TemporaryCatalog()
        let limit = try temporary.catalog.pool.writeWithoutTransaction { try Int.fetchOne($0, sql: "PRAGMA journal_size_limit") }
        #expect(limit == Int(SQLiteDiskReclaim.walLimitBytes))
    }

    /// App 在日志很大时被结束,下次启动打开目录多半在主线程上:打开途中自己的小改动不能顺手把整个日志写回库文件。
    @Test("Opening a catalog with a large log leaves writing it back to the first write after opening")
    func openingDoesNotWriteTheLogBack() throws {
        let killed = try TemporaryCatalog()
        try killed.catalog.pool.writeWithoutTransaction { try $0.execute(sql: "PRAGMA wal_autocheckpoint = 0") }
        try Self.growLog(killed.catalog, megabytes: 6)
        let copy = killed.directory.appendingPathComponent("relaunched.sqlite").path
        for suffix in ["", "-wal"] {
            try FileManager.default.copyItem(atPath: killed.path + suffix, toPath: copy + suffix)
        }
        let before = try Data(contentsOf: URL(fileURLWithPath: copy))

        // 换了系统版本:打开时要拆本地化索引、改记号,一定会提交。
        let relaunched = try LibraryCatalog(path: copy, locale: .current, systemVersion: "another system")
        #expect(relaunched.localizedIndexDropAtOpen != nil)
        #expect(try Data(contentsOf: URL(fileURLWithPath: copy)) == before, "the log was written back while opening")

        try relaunched.pool.write { try $0.execute(sql: "INSERT INTO scratch VALUES (zeroblob(10))") }
        #expect(SQLiteDiskReclaim.fileSizes(atPath: copy).database > Int64(before.count))
        relaunched.close()
    }

    @Test("A small log is left alone")
    func smallLogIsLeftAlone() throws {
        let temporary = try TemporaryCatalog()
        let outcome = try temporary.catalog.truncateWriteAheadLogIfLarge()
        guard case .belowThreshold = outcome else { Issue.record("expected belowThreshold, got \(outcome)"); return }
    }

    @Test("A log that is exactly as large as the limit is left alone: SQLite cuts the file to that size by itself")
    func logAtTheLimitIsLeftAlone() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        try Self.growLog(catalog, megabytes: 1)
        let size = catalog.writeAheadLogBytes
        #expect(size > 0)
        #expect(try catalog.truncateWriteAheadLogIfLarge(minimumBytes: size) == .belowThreshold(walBytes: size))
        let outcome = try catalog.truncateWriteAheadLogIfLarge(minimumBytes: size - 1)
        guard case .checkpointed(let before, _, _) = outcome else { Issue.record("expected a checkpoint, got \(outcome)"); return }
        #expect(before == size)
    }

    @Test("While the truncation waits for a reader the catalog can still be written, and it gives up as soon as it is asked to")
    func waitingForAReaderLeavesTheWriterFree() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        let threshold: Int64 = 1 << 20
        let view = try catalog.frozenView()
        try Self.growLog(catalog, megabytes: 3)

        var asked = 0
        var written = 0
        let outcome = try catalog.truncateWriteAheadLogIfLarge(minimumBytes: threshold, readerWait: 60, shouldYield: {
            asked += 1
            // 写连接要是还攥在检查点手里,这里写不进去。
            let saved = try? catalog.pool.write { db -> Bool in
                try db.execute(sql: "INSERT INTO scratch VALUES (zeroblob(10))")
                return true
            }
            if saved == true { written += 1 }
            return asked == 2
        })
        guard case .checkpointed(_, _, let checkpoint) = outcome else { Issue.record("expected an attempt, got \(outcome)"); return }
        #expect(checkpoint.blocked)
        #expect(asked == 2)
        #expect(written == 2)
        // 只有那一句不用忙等:写连接自己的五秒还在,别的写入照旧。
        #expect(try catalog.pool.writeWithoutTransaction { try Int.fetchOne($0, sql: "PRAGMA busy_timeout") } == 5_000)
        #expect(view.isFrozenView)
    }

    @Test("A reader that lets go while the truncation waits: the log is truncated in the same call")
    func readerLetsGoWhileWaiting() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        let threshold: Int64 = 1 << 20
        var view: LibraryCatalog? = try catalog.frozenView()
        #expect(view != nil)
        try Self.growLog(catalog, megabytes: 3)

        let outcome = try catalog.truncateWriteAheadLogIfLarge(minimumBytes: threshold, readerWait: 60, shouldYield: {
            view = nil
            return false
        })
        guard case .checkpointed(let before, let after, let checkpoint) = outcome else {
            Issue.record("expected a checkpoint, got \(outcome)"); return
        }
        #expect(before > threshold)
        #expect(!checkpoint.blocked)
        #expect(after == 0)
    }

    @Test("A frozen view pins the log; after it is released the log is truncated under the limit")
    func frozenViewPinsTheLog() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        try catalog.setGroupingConfiguration(LibraryGroupingConfiguration(unknownArtist: "Unknown Artist"))
        var rng = CatalogTestRandom(seed: 77)
        try catalog.apply(upserts: [CatalogSongFactory.randomSong(&rng, index: 1, exotic: false)])
        let threshold: Int64 = 1 << 20
        let expectedCount = try catalog.songCount(.everything)

        var view: LibraryCatalog? = try catalog.frozenView()
        #expect(try view?.truncateWriteAheadLogIfLarge(minimumBytes: 0) == .frozen)
        try Self.growLog(catalog, megabytes: 6)
        let grown = catalog.writeAheadLogBytes
        #expect(grown > threshold)

        // 钉着:检查点被挡住,日志没缩,库照常可读。
        let blocked = try catalog.truncateWriteAheadLogIfLarge(minimumBytes: threshold)
        guard case .checkpointed(_, let afterBlocked, let blockedCheckpoint) = blocked else {
            Issue.record("expected a checkpoint attempt, got \(blocked)"); return
        }
        #expect(blockedCheckpoint.blocked)
        #expect(afterBlocked >= grown)
        #expect(try catalog.songCount(.everything) == expectedCount)

        // 放掉冻结视图,下一次就截得掉。
        view = nil
        let released = try catalog.truncateWriteAheadLogIfLarge(minimumBytes: threshold)
        guard case .checkpointed(_, let afterRelease, let checkpoint) = released else {
            Issue.record("expected a checkpoint, got \(released)"); return
        }
        #expect(!checkpoint.blocked)
        #expect(afterRelease <= SQLiteDiskReclaim.walLimitBytes)
        #expect(catalog.writeAheadLogBytes <= SQLiteDiskReclaim.walLimitBytes)
        #expect(try catalog.songCount(.everything) == expectedCount)
    }
}
