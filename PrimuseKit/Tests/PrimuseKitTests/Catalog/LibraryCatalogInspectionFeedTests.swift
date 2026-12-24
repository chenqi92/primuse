import Foundation
import GRDB
import Testing
@testable import PrimuseKit

/// 「哪几首又要看一遍」:账改了的流水只记会让没事的歌重新有事的改动,旧版 App 写的照样记;从一份账接着看时,改过的、
/// 点名的、不记流水写进来的一行不落,接不上就明说接不上。
@Suite("Library catalog inspection feed", .serialized)
struct LibraryCatalogInspectionFeedTests {
    typealias Flags = LibraryCatalogMaintenanceFlags
    typealias Delta = LibraryCatalogMaintenanceDelta

    static let closed: Flags = [.titleChecked, .albumArtistChecked, .artistChecked, .artworkGivenUp]

    static func song(_ id: String, title: String = "Harbour", source: String = "drive") -> Song {
        Song(id: id, title: title, duration: 100, fileFormat: .flac, filePath: "Music/\(id).flac", sourceID: source)
    }

    static func feed(_ catalog: LibraryCatalog) throws -> [String] {
        try catalog.pool.read { db in try String.fetchAll(db, sql: "SELECT songID FROM maintenanceChange ORDER BY seq") }
    }

    static func rowid(_ id: String, in catalog: LibraryCatalog) throws -> Int32 {
        try #require(try catalog.rowids(forIDs: [id])[0])
    }

    /// `songs` 都看过、都没事的一份账。
    static func settledLedger(of catalog: LibraryCatalog) throws -> LibraryInspectionLedger {
        let cursor = try #require(try catalog.inspectionCursor())
        let last = try catalog.pool.read { db in try Int32.fetchOne(db, sql: "SELECT max(rowid) FROM song") ?? 0 }
        return LibraryInspectionLedger(program: "test", sources: ["drive": .init(rule: 0)], cursor: cursor, coveredThrough: last)
    }

    @Test("Only changes that can give a settled song something to do are recorded")
    func openingTransitions() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        func recorded(_ write: () throws -> Void) throws -> [String] {
            let before = try Self.feed(catalog).count
            try write()
            return Array(try Self.feed(catalog).dropFirst(before))
        }
        func apply(_ id: String, _ delta: Delta) throws -> [String] {
            try recorded { try catalog.applyMaintenance([(id, delta)]) }
        }

        // 了结的、本次有效的、重试次数、诊断:都不记。
        #expect(try apply("a", Delta(setFlags: Self.closed)) == [])
        #expect(try apply("a", Delta(setFlags: [.albumArtistRechecked, .deferredRetry, .peerLyricsPending])) == [])
        #expect(try apply("a", Delta(setFlags: .session, retryCount: 2)) == [])
        #expect(try apply("a", Delta(note: .set(LibraryCatalogMaintenanceNote(kind: 3, detail: "slow", lastAttemptAt: 5)))) == [])
        #expect(try recorded { try catalog.resetSessionMaintenanceFlags() } == [])
        #expect(try apply("a", Delta(clearFlags: [.albumArtistRechecked, .deferredRetry, .peerLyricsPending], retryCount: 0, note: .clear)) == [])

        for flag in [Flags.titleChecked, .albumArtistChecked, .artistChecked, .artworkGivenUp] {
            #expect(try apply("a", Delta(clearFlags: flag)) == ["a"])
            #expect(try apply("a", Delta(setFlags: flag)) == [])
        }
        for flag in [Flags.failed, .sourceIssue, .albumArtistUnconfirmed] {
            #expect(try apply("a", Delta(setFlags: flag)) == ["a"])
            #expect(try apply("a", Delta(clearFlags: flag)) == [])
        }
        // 「读不全」两头都算:记上要列出来,去掉又要读时长。
        #expect(try apply("a", Delta(setFlags: .incomplete)) == ["a"])
        #expect(try apply("a", Delta(clearFlags: .incomplete)) == ["a"])

        #expect(try apply("b", Delta(setFlags: .failed)) == ["b"], "a new row")
        #expect(try apply("b", Delta(clearFlags: .failed)) == [], "the emptied row had nothing to reopen")
        #expect(try apply("a", Delta(clearFlags: Self.closed)) == ["a"], "the emptied row reopens the song")
        try catalog.applyMaintenance(["c", "d"].map { (songID: $0, delta: Delta(setFlags: [.titleChecked, .artistChecked])) })
        #expect(try recorded { try catalog.clearMaintenanceFlags(.titleChecked) }.sorted() == ["c", "d"], "the whole set cleared")
    }

    @Test("Writes that bypass this code are recorded, and the triggers outlive a reopen")
    func triggersLiveInTheFile() throws {
        let temporary = try TemporaryCatalog()
        try temporary.catalog.apply(upserts: [Self.song("a")])
        try temporary.catalog.applyMaintenance([("a", Delta(setFlags: Self.closed))])
        try LibraryCatalogChangeFeedTests.markImported(temporary.catalog)
        let ledger = try Self.settledLedger(of: temporary.catalog)
        let reopened = try LibraryCatalog(path: temporary.path)
        #expect(try reopened.inspectionCursor() == ledger.cursor, "reopening changes nothing")
        try reopened.pool.write { db in
            try db.execute(sql: "UPDATE songMaintenance SET flags = flags & ~1 WHERE songID = 'a'")
        }
        #expect(try Self.feed(reopened) == ["a"])
        #expect(try reopened.inspectionPlan(from: ledger, ofSources: ["drive"])?.rowids == [try Self.rowid("a", in: reopened)])

        // 别的版本照别的掩码建的触发器:换成自己的,之前记下的位置作废(那段时间记得全不全说不准)。
        try reopened.pool.write { db in
            for trigger in LibraryCatalog.inspectionTriggers { try db.execute(sql: "DROP TRIGGER \(trigger.name)") }
            try db.execute(sql: """
                CREATE TRIGGER maintenanceChange_update_1_256_1 AFTER UPDATE OF flags ON songMaintenance
                BEGIN INSERT INTO maintenanceChange (songID) VALUES (NEW.songID); END
                """)
        }
        let later = try LibraryCatalog(path: temporary.path)
        let names = try later.pool.read { db in
            try Set(String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type = 'trigger' AND name GLOB 'maintenanceChange_*'"))
        }
        #expect(names == Set(LibraryCatalog.inspectionTriggers.map(\.name)))
        #expect(try later.inspectionCursor() != nil)
        #expect(try later.inspectionPlan(from: ledger, ofSources: ["drive"]) == nil)
    }

    @Test("A plan names changed, reopened, renamed and requested rows once each, and nothing else")
    func planRows() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        try catalog.apply(upserts: ["a", "b", "c", "d", "e", "f"].map { Self.song($0) })
        #expect(try catalog.inspectionCursor() == nil, "nothing to go by before the import is complete")
        try LibraryCatalogChangeFeedTests.markImported(catalog)
        var ledger = try Self.settledLedger(of: catalog)
        let kept = try Self.rowid("f", in: catalog)
        ledger.sources["drive"]?.rowids = [kept]
        #expect(try catalog.inspectionPlan(from: ledger, ofSources: ["drive"])?.rowids == [kept])

        let changed = try [Self.rowid("a", in: catalog), Self.rowid("b", in: catalog), Self.rowid("c", in: catalog)]
        try catalog.apply(upserts: [Self.song("a", title: "Paper Lantern")], renaming: ["b": "b2"])
        try catalog.applyMaintenance([("c", Delta(setFlags: .failed)), ("a", Delta(setFlags: .failed)), ("later", Delta(setFlags: .failed))])
        try catalog.apply(upserts: [Self.song("later"), Self.song("e", title: "moved", source: "nas")], deletingIDs: ["d"])
        let asked = try Self.rowid("e", in: catalog)
        let deleted = changed[2] + 1
        let plan = try #require(try catalog.inspectionPlan(from: ledger, ofSources: ["drive"], including: ["a", "f", "unknown", "later"]))
        #expect(plan.rowids == (changed + [deleted, asked, kept]).sorted())
        #expect(plan.coveredThrough == ledger.coveredThrough)
        #expect(plan.cursor == (try catalog.inspectionCursor()))

        // 列出来的读到,删了的跳过,新来的在 `coveredThrough` 之后整段读到。
        var read: [String] = []
        try catalog.forEachSongMaintenance(.everything, plan: plan) { _, song, row in
            read.append(song.id)
            #expect(row.flags.contains(.failed) == ["a", "c", "later"].contains(song.id))
            return true
        }
        #expect(read == ["a", "b2", "c", "e", "f", "later"])
        read = []
        try catalog.forEachSongMaintenance(.source("drive"), afterRowid: changed[1], plan: plan) { _, song, _ in
            read.append(song.id)
            return song.id != "f"
        }
        #expect(read == ["c", "f"], "one source, from a row onwards, until told to stop")

        ledger.cursor = plan.cursor
        #expect(try catalog.inspectionPlan(from: ledger, ofSources: ["drive"])?.rowids == [kept], "nothing changed since")
    }

    @Test("A cursor from another file, another import or before the trimmed part is refused")
    func refusedCursors() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        try catalog.apply(upserts: [Self.song("a"), Self.song("b")])
        try LibraryCatalogChangeFeedTests.markImported(catalog)
        let ledger = try Self.settledLedger(of: catalog)

        let other = try TemporaryCatalog()
        try other.catalog.apply(upserts: [Self.song("a"), Self.song("b")])
        try LibraryCatalogChangeFeedTests.markImported(other.catalog)
        #expect(try other.catalog.inspectionPlan(from: ledger, ofSources: ["drive"]) == nil)

        var ahead = ledger
        ahead.cursor = LibraryCatalogInspectionCursor(epoch: ledger.cursor.epoch, songs: ledger.cursor.songs + 9, reopened: ledger.cursor.reopened)
        #expect(try catalog.inspectionPlan(from: ahead, ofSources: ["drive"]) == nil)

        // 每条流水剪过了头都接不上。
        for table in ["catalogChange", "maintenanceChange"] {
            let current = try Self.settledLedger(of: catalog)
            #expect(try catalog.inspectionPlan(from: current, ofSources: ["drive"]) != nil)
            try catalog.pool.write { db in
                let columns = table == "catalogChange" ? "(kind, songRowid, songID) VALUES (1, 1, 'a')" : "(songID) VALUES ('a')"
                for _ in 0..<3 { try db.execute(sql: "INSERT INTO \(table) \(columns)") }
                try db.execute(sql: "DELETE FROM \(table) WHERE seq <= (SELECT max(seq) FROM \(table)) - 2")
            }
            #expect(try catalog.inspectionPlan(from: current, ofSources: ["drive"]) == nil, "\(table)")
        }
        let fresh = try Self.settledLedger(of: catalog)
        try LibraryCatalogChangeFeedTests.markImported(catalog, revision: "8")
        #expect(try catalog.inspectionPlan(from: fresh, ofSources: ["drive"]) == nil)
        try catalog.pool.write { db in try LibraryCatalog.setMeta(LibraryCatalog.MetaKey.importState, "running", in: db) }
        #expect(try catalog.inspectionCursor() == nil)
    }

    @Test("The maintenance feed keeps only its newest entries")
    func trimming() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        try catalog.pool.write { db in
            let insert = try db.makeStatement(sql: "INSERT INTO maintenanceChange (songID) VALUES (?)")
            for index in 0..<(LibraryCatalog.inspectionFeedLimit + 7) { try insert.execute(arguments: ["filler-\(index)"]) }
        }
        try catalog.applyMaintenance([("a", Delta(setFlags: .failed))])
        #expect(try Self.feed(catalog).count == Int(LibraryCatalog.inspectionFeedLimit))
        #expect(try Self.feed(catalog).last == "a")
    }

    /// 导入先清空流水再写歌,都不记流水;旧版 App 也这么做,还可能导完之后又记了一笔普通改动。
    @Test("After an import empties the feed one change is one row, and unrecorded rows are still read")
    func importsWithoutAFeed() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        try catalog.apply(upserts: [Self.song("old")])
        try LibraryCatalogChangeFeedTests.markImported(catalog)
        let before = try Self.settledLedger(of: catalog)

        func reimport(_ prefix: String) throws {
            try catalog.pool.write { db in try LibraryCatalog.clearSongs(in: db) }
            try catalog.beginBulkLoad()
            try catalog.bulkInsert((0..<5).map { Self.song("\(prefix)-\($0)") })
            try catalog.finishBulkLoad()
        }
        try reimport("unread")
        try catalog.apply(upserts: [Self.song("unread-3", title: "one ordinary change")])
        let plan = try #require(try catalog.inspectionPlan(from: before, ofSources: ["drive"]), "same epoch, and the feed looks unbroken")
        var read = Set<String>()
        try catalog.forEachSongMaintenance(.everything, plan: plan) { _, song, _ in
            read.insert(song.id)
            return true
        }
        #expect(read == Set((0..<5).map { "unread-\($0)" }), "row numbers are never reused, so all of them come after the ledger")

        try reimport("again")
        let after = try Self.settledLedger(of: catalog)
        try catalog.apply(upserts: [Self.song("again-2", title: "first change since")])
        #expect(try catalog.inspectionPlan(from: after, ofSources: ["drive"])?.rowids == [try Self.rowid("again-2", in: catalog)])
    }

    /// 正好取满的时候分不出后面还有没有:多取一行。截掉的那些以后没有人再点名,就再也没人读了。
    @Test("Exactly the limit is accepted, one more is refused, for each feed and both together", arguments: ["songs", "flags", "both"])
    func limits(kind: String) throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        let ids = (0..<12).map { "s\($0)" }
        try catalog.apply(upserts: ids.map { Self.song($0) })
        try LibraryCatalogChangeFeedTests.markImported(catalog)
        let ledger = try Self.settledLedger(of: catalog)
        func change(_ ids: ArraySlice<String>, songs: Bool) throws {
            if songs {
                try catalog.apply(upserts: ids.map { Self.song($0, title: "changed") })
            } else {
                try catalog.applyMaintenance(ids.map { (songID: $0, delta: Delta(setFlags: .failed)) })
            }
        }
        switch kind {
        case "songs": try change(ids[0..<8], songs: true)
        case "flags": try change(ids[0..<8], songs: false)
        default:
            // 两边有两首重的,合起来还是八首。
            try change(ids[0..<5], songs: true)
            try change(ids[3..<8], songs: false)
        }
        #expect(try catalog.inspectionPlan(from: ledger, ofSources: ["drive"], limit: 8)?.rowids.count == 8)
        #expect(try catalog.inspectionPlan(from: ledger, ofSources: ["drive"], limit: 7) == nil)
        try change(ids[8..<9], songs: kind != "flags")
        #expect(try catalog.inspectionPlan(from: ledger, ofSources: ["drive"], limit: 8) == nil)
        #expect(try catalog.inspectionPlan(from: ledger, ofSources: ["drive"], including: ["s10"], limit: 9) == nil, "requested rows count too")
    }

    @Test("Reading named rows gives the same songs and flags, in the same order, as the scope walk")
    func namedRowsMatchTheWalk() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        var rng = CatalogTestRandom(seed: 5_301)
        let songs = (0..<2_300).map { CatalogSongFactory.randomSong(&rng, index: $0, exotic: false).withoutAppliedPlaybackRange }
        try catalog.apply(upserts: songs)
        var changes: [(songID: String, delta: Delta)] = []
        for song in songs where rng.chance(60) {
            changes.append((song.id, Delta(setFlags: rng.chance(50) ? Self.closed : .failed, retryCount: rng.int(0...3))))
        }
        try catalog.applyMaintenance(changes)
        for scope in [LibrarySongScope.everything, .source(songs[0].sourceID)] {
            var walked: [Int32] = []
            var expected: [(Song, LibraryCatalogMaintenanceRow)] = []
            try catalog.forEachSongMaintenance(scope) { rowid, song, row in
                walked.append(rowid)
                expected.append((song, row))
                return true
            }
            let before = catalog.walkedRows
            var index = 0
            let finished = try catalog.forEachSongMaintenance(rowids: walked + [1_000_000], in: scope) { rowid, song, row in
                #expect(rowid == walked[index])
                #expect(song == expected[index].0)
                #expect(row == expected[index].1)
                index += 1
                return true
            }
            #expect(finished)
            #expect(index == walked.count)
            #expect(catalog.walkedRows.maintained == before.maintained, "no range is walked")
            #expect(catalog.walkedRows.inspected == before.inspected + walked.count)
        }
        let stopped = try catalog.forEachSongMaintenance(rowids: [1, 2, 3]) { _, _, _ in false }
        #expect(!stopped)
    }

    @Test("The ledger survives a round trip, and an unreadable one is not used")
    func ledgerStorage() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        try catalog.apply(upserts: [Self.song("a")])
        try LibraryCatalogChangeFeedTests.markImported(catalog)
        #expect(try catalog.inspectionLedger() == nil)
        var ledger = try Self.settledLedger(of: catalog)
        var rng = CatalogTestRandom(seed: 5_302)
        var next: Int32 = 0
        var rowids: [Int32] = []
        for _ in 0..<5_000 {
            next += Int32(rng.chance(90) ? 1 : rng.int(1...90_000))
            rowids.append(next)
        }
        ledger.coveredThrough = next
        ledger.sources = [
            "drive": .init(rule: 0, rowids: rowids), "nas": .init(rule: 3, reached: 7, rowids: [2, 7]), "locker": .init(rule: 1),
        ]
        #expect(ledger.rowCount == 5_002)
        try catalog.saveInspectionLedger(ledger)
        #expect(try LibraryCatalog(path: temporary.path).inspectionLedger() == ledger)
        #expect(LibraryInspectionLedger.packed(Array(1...10_000)).count == 10_000)
        let edges: [Int32] = [1, .max]
        #expect(LibraryInspectionLedger.unpacked(LibraryInspectionLedger.packed(edges)) == edges)
        #expect(LibraryInspectionLedger.unpacked(Data()) == [])

        #expect(LibraryInspectionLedger.unpacked(Data([0x81])) == nil, "cut off")
        #expect(LibraryInspectionLedger.unpacked(Data([1, 0])) == nil, "not ascending")
        #expect(LibraryInspectionLedger.unpacked(Data([0xFF, 0xFF, 0xFF, 0xFF, 0x7F])) == nil, "beyond the row number range")
        try catalog.pool.write { db in try LibraryCatalog.setMeta(LibraryCatalog.inspectionLedgerMetaKey, "{\"program\":1}", in: db) }
        #expect(try catalog.inspectionLedger() == nil)
        var short = ledger
        short.coveredThrough = 8
        try catalog.saveInspectionLedger(short)
        #expect(try catalog.inspectionLedger() == nil, "rows beyond what it covers")
        for source in [LibraryInspectionLedger.Source(rule: 0, reached: next + 1), .init(rule: 0, reached: 5, rowids: [6])] {
            var wrong = ledger
            wrong.sources["nas"] = source
            try catalog.saveInspectionLedger(wrong)
            #expect(try catalog.inspectionLedger() == nil, "a source that claims more than was read")
        }
    }

    /// 停用着的源有几万行没读:它们的行记着,没人问就不列出来;改过的照样列,不然那一笔就没人再看了。
    @Test("Rows are listed only for the sources asked about, changed rows for all of them")
    func rowsOfOtherSourcesStayUnread() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        try catalog.apply(upserts: ["a", "b"].map { Self.song($0) } + ["c", "d", "e"].map { Self.song($0, source: "locker") })
        try LibraryCatalogChangeFeedTests.markImported(catalog)
        var ledger = try Self.settledLedger(of: catalog)
        let rows = try ["a", "b", "c", "d", "e"].map { try Self.rowid($0, in: catalog) }
        ledger.sources = ["drive": .init(rule: 0, rowids: [rows[0]]), "locker": .init(rule: 1, rowids: [rows[2], rows[3]])]
        #expect(try catalog.inspectionPlan(from: ledger, ofSources: ["drive"])?.rowids == [rows[0]])
        #expect(try catalog.inspectionPlan(from: ledger, ofSources: ["drive"], limit: 1) != nil, "the others do not use up the limit")
        #expect(try catalog.inspectionPlan(from: ledger, ofSources: ["locker"])?.rowids == [rows[2], rows[3]])
        #expect(try catalog.inspectionPlan(from: ledger, ofSources: ["drive", "locker"])?.rowids == [rows[0], rows[2], rows[3]])
        #expect(try catalog.inspectionPlan(from: ledger, ofSources: [])?.rowids == [])
        try catalog.applyMaintenance([("e", Delta(setFlags: .failed))])
        #expect(try catalog.inspectionPlan(from: ledger, ofSources: ["drive"])?.rowids == [rows[0], rows[4]])

        #expect(ledger.covers(["drive": 0, "locker": 1]))
        #expect(!ledger.covers(["drive": 1]), "judged by another rule")
        #expect(!ledger.covers(["nas": 0]), "never judged")
        ledger.sources["locker"]?.reached = rows[2]
        #expect(!ledger.covers(["locker": 1]), "only part of it was read")
        #expect(ledger.rule(for: "locker", at: rows[2]) == 1)
        #expect(ledger.rule(for: "locker", at: rows[3]) == nil)
        #expect(ledger.rule(for: "drive", at: rows[1]) == 0)
        #expect(ledger.rule(for: "nas", at: rows[1]) == nil)
    }

    @Test("The program stamp names the binary, not a version number")
    func programStamp() throws {
        let image: UnsafeRawPointer = #dsohandle
        let identifier = try #require(LibraryInspectionLedger.imageIdentifier(of: image))
        let stamp = LibraryInspectionLedger.programStamp(image: image)
        #expect(stamp.contains(identifier.uuidString))
        #expect(stamp == LibraryInspectionLedger.programStamp(image: image))
    }
}
