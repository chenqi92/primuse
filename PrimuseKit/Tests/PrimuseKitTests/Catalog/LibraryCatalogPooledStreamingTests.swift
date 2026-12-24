import Foundation
import GRDB
import os
import Testing
@testable import PrimuseKit

/// 整库流式读边走边放自动释放对象。每行在当前的自动释放池里留一个对象,数同时还活着多少:
/// 只应该有一批那么多。中途不放时它们一直攒到整趟结束,活着的数目就是歌曲总数。
@Suite("Whole-library streams release temporaries as they go", .serialized)
struct LibraryCatalogPooledStreamingTests {
    private final class ProbeLedger {
        private final class Probe: NSObject {
            private let ledger: ProbeLedger

            init(_ ledger: ProbeLedger) {
                self.ledger = ledger
                super.init()
                ledger.alive += 1
                ledger.peak = max(ledger.peak, ledger.alive)
            }

            deinit { ledger.alive -= 1 }
        }

        private var alive = 0
        private(set) var peak = 0
        private(set) var rows = 0

        func leaveOne() {
            rows += 1
            _ = Unmanaged.passRetained(Probe(self)).autorelease()
        }
    }

    /// 比最大的一批多,攒没攒分得出来。
    private static let songCount = 4_500
    private static let sourceID = "nas"

    private static func catalog() throws -> TemporaryCatalog {
        let temporary = try TemporaryCatalog()
        let songs = (0..<songCount).map { index in
            Song(
                id: String(format: "song-%05d", index), title: "Sample Track \(index)",
                albumID: "album-\(index / 12)", artistID: "artist-\(index / 120)",
                albumTitle: "Sample Album \(index / 12)", artistName: "Sample Artist \(index / 120)",
                trackNumber: index % 12 + 1, duration: 180, fileFormat: .flac,
                filePath: "Music/Sample Artist \(index / 120)/Sample Album \(index / 12)/\(index).flac",
                sourceID: sourceID, genre: "Pop", year: 2_001,
                dateAdded: Date(timeIntervalSinceReferenceDate: Double(700_000_000 + index))
            )
        }
        _ = try temporary.catalog.apply(upserts: songs)
        return temporary
    }

    private static func expectDrained(
        _ name: Comment, atMost limit: Int, sourceLocation: SourceLocation = #_sourceLocation,
        _ stream: (ProbeLedger) throws -> Void
    ) rethrows {
        let ledger = ProbeLedger()
        try stream(ledger)
        #expect(ledger.rows == songCount, name, sourceLocation: sourceLocation)
        #expect(ledger.peak <= limit, name, sourceLocation: sourceLocation)
    }

    /// App 退到后台时在这里歇着走:每两批之间恰好问一次,而且那一刻读事务已经放掉(写得进去、日志收得回来)。
    @Test("Whole-song walks pause between batches, outside the read")
    func walksPauseBetweenBatches() throws {
        let temporary = try Self.catalog()
        defer { withExtendedLifetime(temporary) {} }
        let catalog = temporary.catalog
        let walker = ObjectIdentifier(Thread.current)
        let pauses = OSAllocatedUnfairLock(initialState: 0)
        LibraryCatalogWalks.betweenBatches.withLock {
            $0 = LibraryCatalogWalks.Pause {
                // 别的用例同时在走的不算。
                guard ObjectIdentifier(Thread.current) == walker else { return }
                pauses.withLock { $0 += 1 }
                let truncated = try? catalog.pool.writeWithoutTransaction { db -> Int? in
                    try db.execute(sql: "UPDATE song SET title = title WHERE rowid = 1")
                    return try Int.fetchOne(db, sql: "PRAGMA wal_checkpoint(TRUNCATE)")
                }
                #expect(truncated == 0, "no read transaction is held while pausing")
            }
        }
        defer { LibraryCatalogWalks.betweenBatches.withLock { $0 = nil } }

        try catalog.forEachSong(.everything) { _, _ in true }
        #expect(pauses.withLock { $0 } == 2)
        try catalog.forEachSongMaintenance(.everything) { _, _, _ in true }
        #expect(pauses.withLock { $0 } == 4)
        try catalog.forEachSongBatchInSource(Self.sourceID, batchSize: 1_500) { _ in true }
        #expect(pauses.withLock { $0 } == 7)
        var walked: [Int32] = []
        try catalog.forEachSongIdentityInPages(.everything) { rowid, _, _ in walked.append(rowid); return true }
        #expect(walked.count == Self.songCount && walked == walked.sorted() && Set(walked).count == walked.count)
        #expect(pauses.withLock { $0 } == 9)
        // 键还没验证过时按标题筛的那一遍也一样歇着走(键可信时走索引、一个标题都不读:`LibraryCatalogMatchKeyTests`)。
        try catalog.pool.write { try $0.execute(sql: "DELETE FROM catalogMeta WHERE key = 'matchKeys.verified'") }
        #expect(try catalog.songs(matchingCoreTitles: ["sample track 7"], scope: .everything)?.titlesRead == Self.songCount)
        #expect(pauses.withLock { $0 } == 11)
    }

    /// 大曲库上一个进程里要问几千次:问多少次都停在同一层栈上。
    @Test("Asking for a pause thousands of times stays at the same stack depth")
    func pausesDoNotDeepenTheStack() {
        let walker = ObjectIdentifier(Thread.current)
        let depths = OSAllocatedUnfairLock(initialState: [UInt]())
        LibraryCatalogWalks.betweenBatches.withLock {
            $0 = LibraryCatalogWalks.Pause {
                guard ObjectIdentifier(Thread.current) == walker else { return }
                var marker: UInt8 = 0
                let depth = withUnsafeMutablePointer(to: &marker) { UInt(bitPattern: $0) }
                depths.withLock { $0.append(depth) }
            }
        }
        defer { LibraryCatalogWalks.betweenBatches.withLock { $0 = nil } }
        for _ in 0..<2_000 { LibraryCatalogWalks.pauseBetweenBatches() }
        let seen = depths.withLock { $0 }
        #expect(seen.count == 2_000)
        #expect((seen.max() ?? 0) - (seen.min() ?? 0) == 0)
    }

    /// 建索引是一条语句,没有「两批之间」:建的途中也要问要不要歇,问完照样建成。
    @Test("Building an index pauses while it runs")
    func indexBuildsPauseOnTheWay() throws {
        let temporary = try Self.catalog()
        defer { withExtendedLifetime(temporary) {} }
        let index = try #require(LibraryCatalogSchema.localizedIndexes.first)
        let builder = OSAllocatedUnfairLock<ObjectIdentifier?>(initialState: nil)
        let pauses = OSAllocatedUnfairLock(initialState: 0)
        LibraryCatalogWalks.betweenBatches.withLock {
            $0 = LibraryCatalogWalks.Pause {
                // 别的用例同时在走的不算。
                guard builder.withLock({ $0 }) == ObjectIdentifier(Thread.current) else { return }
                pauses.withLock { $0 += 1 }
            }
        }
        defer { LibraryCatalogWalks.betweenBatches.withLock { $0 = nil } }

        try temporary.catalog.pool.write { db in
            try db.execute(sql: "DROP INDEX IF EXISTS \(index.name)")
            builder.withLock { $0 = ObjectIdentifier(Thread.current) }
            defer { builder.withLock { $0 = nil } }
            try LibraryCatalogWalks.createIndex(index.sql, in: db)
            let duringTheBuild = pauses.withLock { $0 }
            #expect(duringTheBuild > 0)
            // 建完就不再问了。
            _ = try Int.fetchOne(db, sql: "SELECT SUM(LENGTH(title)) FROM song")
            #expect(pauses.withLock { $0 } == duringTheBuild)
        }
        #expect(try temporary.catalog.sortIndexIsAvailable(named: index.name))
    }

    @Test("Row streams keep at most one batch of temporaries")
    func streamsDrain() throws {
        let temporary = try Self.catalog()
        defer { withExtendedLifetime(temporary) {} }
        let catalog = temporary.catalog
        let rows = LibraryScale.rowsPerAutoreleasePool
        let batch = LibraryScale.importBatchSize

        try Self.expectDrained("forEachSong", atMost: batch) { ledger in
            try catalog.forEachSong(.everything) { _, _ in ledger.leaveOne(); return true }
        }
        try Self.expectDrained("forEachSongMaintenance", atMost: batch) { ledger in
            try catalog.forEachSongMaintenance(.everything) { _, _, _ in ledger.leaveOne(); return true }
        }
        try Self.expectDrained("forEachSongBatchInSource", atMost: rows) { ledger in
            try catalog.forEachSongBatchInSource(Self.sourceID, batchSize: rows) { songs in
                for _ in songs { ledger.leaveOne() }
                return true
            }
        }
        // 文件夹投影由调用方一批一批取(`LibraryFolderIndexBuild`):每批不超过要的行数,拼起来一首不少。
        var (folderRows, after, isLast) = (0, Int64(0), false)
        while !isLast {
            let batch = try catalog.folderRows(kinds: nil, after: after, limit: rows)
            #expect(batch.rows.count <= rows)
            (folderRows, after, isLast) = (folderRows + batch.rows.count, batch.lastRowid, batch.isLast)
        }
        #expect(folderRows == Self.songCount)
        try Self.expectDrained("forEachSongIdentity", atMost: rows) { ledger in
            try catalog.forEachSongIdentity(.everything) { _, _, _ in ledger.leaveOne(); return true }
        }
        try Self.expectDrained("forEachSongTitle", atMost: rows) { ledger in
            try catalog.forEachSongTitle(.everything) { _, _ in ledger.leaveOne(); return true }
        }
        try Self.expectDrained("forEachSongTitleAndPath", atMost: rows) { ledger in
            try catalog.forEachSongTitleAndPath(.everything) { _, _, _ in ledger.leaveOne(); return true }
        }
        try Self.expectDrained("forEachSongPathCueFlagAndAlbumID", atMost: rows) { ledger in
            try catalog.forEachSongPathCueFlagAndAlbumID(.everything, withAlbumID: true) { _, _, _, _ in
                ledger.leaveOne()
                return true
            }
        }
        try Self.expectDrained("forEachArtworkPreviewSong", atMost: rows) { ledger in
            try catalog.forEachArtworkPreviewSong(.everything) { _ in ledger.leaveOne() }
        }
        try Self.expectDrained("forEachSmartPlaylistCandidate", atMost: rows) { ledger in
            try catalog.forEachSmartPlaylistCandidate { _, _ in ledger.leaveOne(); return true }
        }
    }

    @Test("Streams inside one catalog version keep at most one batch of temporaries")
    func versionStreamsDrain() throws {
        let temporary = try Self.catalog()
        defer { withExtendedLifetime(temporary) {} }
        let rows = LibraryScale.rowsPerAutoreleasePool
        _ = try temporary.catalog.readingOneVersion { read in
            try Self.expectDrained("forEachSong", atMost: rows) { ledger in
                try read.forEachSong(.everything) { _, _ in ledger.leaveOne(); return true }
            }
            try Self.expectDrained("forEachDiscoveryFields", atMost: rows) { ledger in
                try read.forEachDiscoveryFields(.everything) { _ in ledger.leaveOne(); return true }
            }
            try Self.expectDrained("forEachSongTitleAndArtist", atMost: rows) { ledger in
                try read.forEachSongTitleAndArtist(.everything) { _, _, _, _ in ledger.leaveOne(); return true }
            }
            try Self.expectDrained("forEachSongHeaderNewestFirst", atMost: rows) { ledger in
                try read.forEachSongHeaderNewestFirst(.everything) { _ in ledger.leaveOne(); return true }
            }
        }
    }

    @Test("A stream still stops at the row that asks it to, also past the first batch")
    func stopsWhenAsked() throws {
        let temporary = try Self.catalog()
        defer { withExtendedLifetime(temporary) {} }
        let catalog = temporary.catalog
        for wanted in [1, LibraryScale.rowsPerAutoreleasePool, LibraryScale.importBatchSize + 7] {
            var titles: [String] = []
            try catalog.forEachSongTitle(.everything) { _, title in
                titles.append(title)
                return titles.count < wanted
            }
            #expect(titles == (0..<wanted).map { "Sample Track \($0)" })
            var ids: [String] = []
            try catalog.forEachSongMaintenance(.everything) { _, song, _ in
                ids.append(song.id)
                return ids.count < wanted
            }
            #expect(ids == (0..<wanted).map { String(format: "song-%05d", $0) })
        }
    }

    @Test("The catalog's page caches stay inside their memory budget")
    func pageCacheBudget() {
        // 读连接 + 写连接 + 按 id 点查的那一条。页缓存算进 footprint,改大之前先在大曲库上量。
        let pageCacheKiB = (LibraryScale.maximumReaderCount + 1) * LibraryScale.connectionCacheKiB
            + LibraryScale.pointReaderCacheKiB
        #expect(pageCacheKiB <= 66 * 1_024)
        #expect(LibraryScale.rowCacheCapacity <= 6_000)
        #expect(LibraryScale.maxMaterializedRows <= 5_000)
    }
}
