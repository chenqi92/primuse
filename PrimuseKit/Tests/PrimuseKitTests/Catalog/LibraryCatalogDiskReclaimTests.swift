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

    @Test("A small log is left alone")
    func smallLogIsLeftAlone() throws {
        let temporary = try TemporaryCatalog()
        let outcome = try temporary.catalog.truncateWriteAheadLogIfLarge()
        guard case .belowThreshold = outcome else { Issue.record("expected belowThreshold, got \(outcome)"); return }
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
