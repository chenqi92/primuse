import Foundation
import GRDB
import Testing
@testable import PrimuseKit

/// 系统的本地化比较对个别真实字符串不是一致的全序,按它建的索引内部可能不一致,改行时 SQLite 报
/// 「database disk image is malformed」。真实标题不能进仓库、系统比较也没法按需出错,所以这里用「建索引与读索引
/// 用两套比较」造同一个故障:先用 GRDB 自带的本地化比较建好索引(夹具照常写入),再重新打开同一个文件,
/// 在连接准备阶段(`extraPrepare`)用同名的反向比较替换它。索引里的先后是按正向排的,按反向去找一个键,
/// 二分找不到,与真机上「row N missing from index」同一个症状(`integrity_check` 报缺行;改一行、删一行时
/// 删旧条目找不到而 `SQLITE_CORRUPT`)。
@Suite("Library catalog localized index quarantine", .serialized)
struct LibraryCatalogIndexQuarantineTests {
    static let newSystem = "Version 99 (Build ZZZ)"
    static let minorUpdate = "Version 99.0.1 (Build ZZZ1)"
    static let allLocalized = LibraryCatalogSchema.localizedIndexes.map(\.name)

    /// 与 GRDB 自带的 `localizedCompare` 同名、先后相反的比较。
    static let reversedLocalized = DatabaseCollation(LibraryCatalogSchema.localizedCollation) { lhs, rhs in
        lhs == rhs ? .orderedSame : (lhs < rhs ? .orderedDescending : .orderedAscending)
    }

    /// 索引定义里用了 `localizedCompare` 的那几条:换了它之后只有这几条可能不一致。
    static var usesLocalizedCompare: Set<String> {
        Set(LibraryCatalogSchema.localizedIndexes.filter { $0.sql.contains(LibraryCatalogSchema.localizedCollation) }.map(\.name))
    }

    /// 与 GRDB 自带的 `localizedStandardCompare` 同名、先后相反的比较:只有文件名索引(普通列,`localizedStandardCompare`)用它,
    /// 它不一致时改行、删行会真的报索引损坏。表达式索引(艺人、专辑)不一致时写入不报错,只有验证查得出。
    static let reversedStandard = DatabaseCollation(LibraryCatalogSchema.localizedStandardCollation) { lhs, rhs in
        lhs == rhs ? .orderedSame : (lhs < rhs ? .orderedDescending : .orderedAscending)
    }

    /// `reversingStandard`:连文件名索引也换成反向的比较。专辑、艺人名字的索引换成了键的索引之后,本地化比较这一路上
    /// 没有普通列的索引了,要让写入真的失败只剩文件名索引这一条路。
    static func openInconsistent(
        _ path: String, systemVersion: String? = nil, reversingStandard: Bool = false
    ) throws -> LibraryCatalog {
        try LibraryCatalog(
            path: path, locale: .current,
            systemVersion: systemVersion ?? ProcessInfo.processInfo.operatingSystemVersionString,
            extraPrepare: { db in
                db.add(collation: reversedLocalized)
                if reversingStandard { db.add(collation: reversedStandard) }
            }
        )
    }

    static func present(_ catalog: LibraryCatalog) throws -> Set<String> {
        try catalog.pool.read { db in
            try Set(String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type = 'index'"))
        }.intersection(LibraryCatalogSchema.localizedIndexNames)
    }

    /// 像加这项验证之前建的目录一样:本地化索引从没验证过。新建的空目录现在直接记成已验证(没有可验证的),
    /// 之后逐首写入也不会把记号清掉,所以要「还欠一次验证」的测试先把记号拿掉。
    static func forgetVerification(_ catalog: LibraryCatalog) throws {
        try catalog.pool.write { db in
            try LibraryCatalog.removeMeta(LibraryCatalog.MetaKey.indexVerifiedIdentity, in: db)
        }
    }

    static func albumCount(_ catalog: LibraryCatalog) throws -> Int {
        try catalog.pool.read { db in try Int.fetchOne(db, sql: "SELECT count(*) FROM album") ?? 0 }
    }

    @Test("An index that fails verification is dropped and quarantined; the others stay and everything keeps working")
    func verificationQuarantinesTheInconsistentIndexes() throws {
        let fixture = try LibraryCatalogSortParityTests.makeFixture(seed: 81, count: 200)
        let path = fixture.temporary.path
        let albums = try Self.albumCount(fixture.temporary.catalog)
        try Self.forgetVerification(fixture.temporary.catalog)
        fixture.temporary.catalog.close()

        let catalog = try Self.openInconsistent(path)
        #expect(try catalog.needsLocalizedIndexVerification())
        var events: [LibraryCatalog.LocalizedIndexQuarantine] = []
        let outcome = try catalog.verifyLocalizedIndexesIfNeeded(onQuarantined: { events.append($0) })
        let verification = try #require(outcome)

        #expect(verification.indexCount == Self.allLocalized.count)
        #expect(!verification.quarantined.isEmpty)
        #expect(Set(verification.quarantined).isSubset(of: Self.usesLocalizedCompare))
        #expect(events.map(\.name) == verification.quarantined)
        #expect(events.allSatisfy { $0.reason == .verification && !$0.detail.isEmpty })
        #expect(try catalog.quarantinedLocalizedIndexNames() == Set(verification.quarantined))
        // 隔离的拆掉了,其余的留着;只用 `localizedStandardCompare` 的文件名那条不受影响。
        let expectedPresent = LibraryCatalogSchema.localizedIndexNames.subtracting(verification.quarantined)
        #expect(try Self.present(catalog) == expectedPresent)
        #expect(expectedPresent.contains("song_sort_fileName"))
        #expect(try catalog.sortIndexIsAvailable(named: "song_sort_fileName"))
        for name in verification.quarantined {
            #expect(try !catalog.sortIndexIsAvailable(named: name))
        }
        // 记号不空转:没有待建、不再要验证;后台补建什么也不建。
        #expect(try !catalog.hasPendingSortIndexes())
        #expect(try !catalog.needsLocalizedIndexVerification())
        #expect(try !catalog.hasPendingIndexMaintenance())
        var built: [String] = []
        #expect(try catalog.buildPendingSortIndexes(onIndexBuilt: { built.append($0.name) }))
        #expect(built.isEmpty)
        #expect(try Self.present(catalog) == expectedPresent)
        #expect(try catalog.verifyLocalizedIndexesIfNeeded() == nil)

        // 没有索引也照样读得到每一行。
        #expect(try catalog.albumKeys(visibleOnly: false).keys.count == albums)
        #expect(try catalog.songCount(.everything) == fixture.songs.count)

        // 写入:改隔离那几条索引里的列、删、新增都成功。
        var changed = fixture.songs[10]
        changed.title = "Probe Title"
        changed.albumTitle = "Probe Album"
        changed.artistName = "Probe Artist"
        var added = fixture.songs[11]
        added.id = "probe-added"
        added.title = "Probe Added"
        added.albumTitle = "Probe Album Added"
        try catalog.apply(upserts: [changed, added], deletingIDs: fixture.songs.prefix(40).dropFirst(20).map(\.id))
        #expect(try catalog.song(id: changed.id)?.albumTitle == "Probe Album")
        #expect(try catalog.song(id: "probe-added") != nil)
        #expect(try catalog.song(id: fixture.songs[25].id) == nil)
        try catalog.pool.write { db in
            try db.execute(sql: "UPDATE album SET title = title || '!'")
            try db.execute(sql: "UPDATE artist SET name = name || '!'")
        }
    }

    @Test("A catalog whose indexes are consistent is verified once; building an index asks for another verification")
    func cleanCatalogIsVerifiedOnce() throws {
        let fixture = try LibraryCatalogSortParityTests.makeFixture(seed: 82, count: 120)
        let path = fixture.temporary.path
        try Self.forgetVerification(fixture.temporary.catalog)
        fixture.temporary.catalog.close()

        let catalog = try LibraryCatalog(path: path)
        #expect(try catalog.needsLocalizedIndexVerification())
        let first = try #require(try catalog.verifyLocalizedIndexesIfNeeded())
        #expect(first.quarantined.isEmpty)
        #expect(first.indexCount == Self.allLocalized.count)
        #expect(try Self.present(catalog) == LibraryCatalogSchema.localizedIndexNames)
        #expect(try !catalog.needsLocalizedIndexVerification())
        #expect(try catalog.verifyLocalizedIndexesIfNeeded() == nil)
        catalog.close()

        // 下次启动不再验证。
        let reopened = try LibraryCatalog(path: path)
        #expect(try !reopened.needsLocalizedIndexVerification())
        #expect(try reopened.verifyLocalizedIndexesIfNeeded() == nil)

        // 补建了一条索引:它没验证过,「已验证」记号随建索引一起清掉。
        try reopened.pool.write { db in
            try db.execute(sql: "DROP INDEX song_sort_artist")
            try LibraryCatalog.notePendingSortIndexes(in: db)
        }
        #expect(try reopened.hasPendingSortIndexes())
        #expect(try reopened.buildPendingSortIndexes())
        #expect(try reopened.needsLocalizedIndexVerification())
        let second = try #require(try reopened.verifyLocalizedIndexesIfNeeded())
        #expect(second.quarantined.isEmpty)
        #expect(try !reopened.needsLocalizedIndexVerification())
    }

    @Test("A minor system update keeps the indexes this library cannot use out: they are neither rebuilt nor checked again")
    func minorUpdateDoesNotRebuildUnfitIndexes() throws {
        let fixture = try LibraryCatalogSortParityTests.makeFixture(seed: 87, count: 150)
        let path = fixture.temporary.path
        fixture.temporary.catalog.close()
        // 在这个系统上补建出来的文件名索引按平常的比较;再用反向的比较打开,艺人、专辑两条验证不过。
        do {
            let catalog = try LibraryCatalog(path: path, systemVersion: Self.newSystem)
            #expect(try catalog.buildPendingSortIndexes())
            catalog.close()
        }
        let unfit: Set<String>
        do {
            let catalog = try Self.openInconsistent(path, systemVersion: Self.newSystem)
            unfit = Set(try #require(try catalog.verifyLocalizedIndexesIfNeeded()).quarantined)
            #expect(unfit == Self.usesLocalizedCompare)
            catalog.close()
        }

        do {
            let updated = try Self.openInconsistent(path, systemVersion: Self.minorUpdate)
            let drop = try #require(updated.localizedIndexDropAtOpen)
            #expect(drop.droppedCount == Self.allLocalized.count - unfit.count, "only the healthy index was there")
            #expect(Set(drop.keptOut) == unfit)
            #expect(try updated.quarantinedLocalizedIndexNames() == unfit)
            var built: [String] = []
            #expect(try updated.buildPendingSortIndexes(onIndexBuilt: { built.append($0.name) }))
            #expect(Set(built) == Set(Self.allLocalized).subtracting(unfit), "the unusable indexes are not built again")
            let verification = try #require(try updated.verifyLocalizedIndexesIfNeeded())
            #expect(verification.indexCount == built.count)
            #expect(verification.quarantined.isEmpty)
            #expect(try !updated.hasPendingIndexMaintenance())
            for name in unfit { #expect(try !updated.sortIndexIsAvailable(named: name)) }
            #expect(try updated.songCount(.everything) == fixture.songs.count)
            updated.close()
        }

        // 换了语言:比较器真的变了,全部重新有一次机会。
        let relocated = try LibraryCatalog(path: path, locale: Locale(identifier: "sv_SE"), systemVersion: Self.minorUpdate)
        #expect(relocated.localizedIndexDropAtOpen?.keptOut.isEmpty == true)
        #expect(try relocated.quarantinedLocalizedIndexNames().isEmpty)
        #expect(try relocated.hasPendingSortIndexes())
    }

    @Test("The major version is read from the system version string", arguments: [
        ("Version 27.3.1 (Build 24C101)", "27"), ("版本27.3（版号24C69）", "27"), ("Version 99 (Build ZZZ)", "99"), ("unknown", nil),
    ] as [(String, String?)])
    func majorVersion(string: String, expected: String?) {
        #expect(LibraryCatalog.majorVersion(string) == expected)
    }

    @Test("The quarantine survives a reopen with the same identity and is cleared by a new major system version")
    func quarantineIsScopedToTheIdentity() throws {
        let fixture = try LibraryCatalogSortParityTests.makeFixture(seed: 83, count: 150)
        let path = fixture.temporary.path
        try Self.forgetVerification(fixture.temporary.catalog)
        fixture.temporary.catalog.close()

        let quarantined: Set<String>
        do {
            let catalog = try Self.openInconsistent(path)
            quarantined = Set(try #require(try catalog.verifyLocalizedIndexesIfNeeded()).quarantined)
            #expect(!quarantined.isEmpty)
            catalog.close()
        }

        // 同一个身份重新打开:名单还在,索引不重建,不再验证,也不算待建。
        do {
            let same = try Self.openInconsistent(path)
            #expect(same.localizedIndexDropAtOpen == nil)
            #expect(try same.quarantinedLocalizedIndexNames() == quarantined)
            #expect(try Self.present(same).isDisjoint(with: quarantined))
            #expect(try !same.hasPendingIndexMaintenance())
            #expect(try same.buildPendingSortIndexes())
            #expect(try Self.present(same).isDisjoint(with: quarantined))
            same.close()
        }

        // 系统大版本变了:名单作废,全部拆掉重来,补建之后验证一遍(这次用正常的比较,全部通过)。
        let changed = try LibraryCatalog(path: path, systemVersion: Self.newSystem)
        #expect(changed.localizedIndexDropAtOpen != nil)
        #expect(try changed.quarantinedLocalizedIndexNames().isEmpty)
        #expect(try changed.hasPendingSortIndexes())
        var built: [String] = []
        #expect(try changed.buildPendingSortIndexes(onIndexBuilt: { built.append($0.name) }))
        #expect(built == Self.allLocalized)
        let verification = try #require(try changed.verifyLocalizedIndexesIfNeeded())
        #expect(verification.quarantined.isEmpty)
        #expect(try Self.present(changed) == LibraryCatalogSchema.localizedIndexNames)
        #expect(try !changed.hasPendingIndexMaintenance())
    }

    @Test("A newly created empty catalog owes no verification; its first index build does")
    func aNewEmptyCatalogOwesNoVerification() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        // 新建:空表上的索引没有可验证的,后台没有欠着的事(不然等不到维护时机的时候镜像会一直回来问)。
        #expect(try !catalog.needsLocalizedIndexVerification())
        #expect(try !catalog.hasPendingIndexMaintenance())
        #expect(try catalog.verifyLocalizedIndexesIfNeeded() == nil)
        // 逐首写入不欠验证(索引是一行一行维护的,与验证过的现有目录之后再写入一样)。
        let fixture = try LibraryCatalogSortParityTests.makeFixture(seed: 85, count: 60)
        try catalog.apply(upserts: fixture.songs)
        #expect(try !catalog.needsLocalizedIndexVerification())
        catalog.close()
        fixture.temporary.catalog.close()

        // 已经有行、却没有记号的目录(这一步之前建的):打开时不会被当成新建的,照常欠一次验证。
        let existing = try LibraryCatalog(path: temporary.path)
        try Self.forgetVerification(existing)
        existing.close()
        let reopened = try LibraryCatalog(path: temporary.path)
        #expect(try reopened.needsLocalizedIndexVerification())
        // 系统变了:索引拆掉重建,重建之后要验证(真有数据的索引照常验证)。
        reopened.close()
        let changed = try LibraryCatalog(path: temporary.path, systemVersion: Self.newSystem)
        #expect(try changed.buildPendingSortIndexes())
        #expect(try changed.needsLocalizedIndexVerification())
        let verification = try #require(try changed.verifyLocalizedIndexesIfNeeded())
        #expect(verification.quarantined.isEmpty)
        #expect(try !changed.hasPendingIndexMaintenance())
    }

    @Test("A check that is stopped again and again continues where it left off, also after a relaunch")
    func aStoppedCheckContinues() throws {
        let fixture = try LibraryCatalogSortParityTests.makeFixture(seed: 88, count: 205)
        let path = fixture.temporary.path
        try Self.forgetVerification(fixture.temporary.catalog)
        fixture.temporary.catalog.close()

        // 每批 10 首、每次只做 3 批就让路,每次都像重新启动一样另开目录。最后不满的一批之后不再让出。
        let expectedBatches = fixture.songs.count / 10
        var batches = 0
        var attempts = 0
        var verification: LibraryCatalog.LocalizedIndexVerification?
        while verification == nil, attempts < 30 {
            attempts += 1
            let catalog = try LibraryCatalog(path: path)
            #expect(try catalog.needsLocalizedIndexVerification())
            var done = 0
            verification = try catalog.verifyLocalizedIndexesIfNeeded(
                batchRows: 10, isCancelled: { done >= 3 }, pace: { _ in done += 1 }
            )
            batches += done
            catalog.close()
        }
        // 从头来的话每次都停在第三批,永远做不完。
        #expect(verification?.quarantined.isEmpty == true)
        #expect(batches == expectedBatches)
        #expect(attempts == expectedBatches / 3 + 1)
        let catalog = try LibraryCatalog(path: path)
        #expect(try !catalog.needsLocalizedIndexVerification())

        // 补建过一条索引:以前走到哪都不作数,从头核对。
        try Self.forgetVerification(catalog)
        var paced = 0
        #expect(try catalog.verifyLocalizedIndexesIfNeeded(
            batchRows: 10, isCancelled: { paced >= 12 }, pace: { _ in paced += 1 }
        ) == nil)
        try catalog.pool.write { db in
            try db.execute(sql: "DROP INDEX song_sort_artist")
            try LibraryCatalog.notePendingSortIndexes(in: db)
        }
        #expect(try catalog.buildPendingSortIndexes())
        paced = 0
        #expect(try catalog.verifyLocalizedIndexesIfNeeded(batchRows: 10, pace: { _ in paced += 1 }) != nil)
        #expect(paced == expectedBatches)
    }

    /// 205 首时重建之后还要存一次位置,175 首时直接走到头:两处都要看得出来。
    @Test("An index rebuilt while the check runs is not marked as verified from the middle", arguments: [175, 205])
    func aRebuildDuringTheCheckStartsOver(count: Int) throws {
        let fixture = try LibraryCatalogSortParityTests.makeFixture(seed: 93, count: count)
        let catalog = fixture.temporary.catalog
        try Self.forgetVerification(catalog)
        var paced = 0
        let interrupted = try catalog.verifyLocalizedIndexesIfNeeded(batchRows: 10, pace: { _ in
            paced += 1
            guard paced == 15 else { return }
            do {
                try catalog.pool.write { db in
                    try db.execute(sql: "DROP INDEX song_sort_artist")
                    try LibraryCatalog.notePendingSortIndexes(in: db)
                }
                let rebuilt = try catalog.buildPendingSortIndexes()
                #expect(rebuilt)
            } catch {
                Issue.record(error)
            }
        })
        #expect(interrupted == nil)
        #expect(try catalog.needsLocalizedIndexVerification(), "the first rows were never looked up in the new index")
        paced = 0
        #expect(try catalog.verifyLocalizedIndexesIfNeeded(batchRows: 10, pace: { _ in paced += 1 }) != nil)
        #expect(paced == count / 10, "checked again from the first row")
        #expect(try !catalog.hasPendingIndexMaintenance())
    }

    @Test("An index found inconsistent is quarantined at once, even when the check is stopped right after")
    func findingsSurviveAStop() throws {
        let fixture = try LibraryCatalogSortParityTests.makeFixture(seed: 89, count: 120)
        let path = fixture.temporary.path
        try Self.forgetVerification(fixture.temporary.catalog)
        fixture.temporary.catalog.close()

        let catalog = try Self.openInconsistent(path)
        var paced = 0
        var events: [String] = []
        #expect(try catalog.verifyLocalizedIndexesIfNeeded(
            batchRows: 40, isCancelled: { paced >= 1 }, pace: { _ in paced += 1 }, onQuarantined: { events.append($0.name) }
        ) == nil)
        #expect(Set(events) == Self.usesLocalizedCompare)
        #expect(try catalog.quarantinedLocalizedIndexNames() == Self.usesLocalizedCompare)
        // 剩下的那条接着核对,不为已经拆掉的再走一遍。
        let rest = try #require(try catalog.verifyLocalizedIndexesIfNeeded(batchRows: 40, pace: { _ in paced += 1 }))
        #expect(rest.indexCount == Self.allLocalized.count - events.count)
        #expect(rest.quarantined.isEmpty)
        #expect(paced == 3)
        #expect(try !catalog.hasPendingIndexMaintenance())
    }

    @Test("The row by row check agrees with SQLite's integrity check and looks each row up by the whole key")
    func rowByRowCheckMatchesIntegrityCheck() throws {
        let fixture = try LibraryCatalogSortParityTests.makeFixture(seed: 90, count: 90)
        let path = fixture.temporary.path
        fixture.temporary.catalog.close()
        for reversingStandard in [false, true] {
            let catalog = try Self.openInconsistent(path, reversingStandard: reversingStandard)
            let messages = try catalog.integrityCheckMessages(table: "song")
            let reported = Self.allLocalized.filter { name in messages.contains { $0.hasSuffix("index \(name)") } }
            #expect(!reported.isEmpty)
            let batch = try catalog.pool.read { db in
                try LibraryCatalog.checkIndexEntries(of: Self.allLocalized, after: 0, limit: 1_000, in: db)
            }
            #expect(batch.lastRowid == nil)
            #expect(Set(batch.inconsistent.map(\.name)) == Set(reported), "\(messages.prefix(6))")
            catalog.close()
        }

        let catalog = try LibraryCatalog(path: path)
        #expect(LibraryCatalog.keyColumns(ofLocalizedIndex: "song_sort_fileName").count == 2)
        let plan = try catalog.pool.read { db in
            try Row.fetchAll(
                db, sql: "EXPLAIN QUERY PLAN " + LibraryCatalog.indexEntryCheckSQL(Self.allLocalized), arguments: [0, 50]
            ).map { row -> String in row["detail"] }
        }
        // 每条索引都按整个键加行号去找,不是扫索引。
        for name in Self.allLocalized {
            let line = plan.first { $0.contains("INDEX \(name) ") }
            let equalities = (line ?? "").components(separatedBy: "=?").count - 1
            #expect(line?.hasPrefix("SEARCH") == true && line?.contains("rowid=?") == true, "\(plan)")
            #expect(equalities == LibraryCatalog.keyColumns(ofLocalizedIndex: name).count + 1, "\(plan)")
        }
        #expect(!plan.contains { $0.hasPrefix("SCAN song") }, "\(plan)")
    }

    @Test("Leftover entries of deleted rows are found by comparing the totals")
    func leftoverEntriesAreFound() throws {
        let fixture = try LibraryCatalogSortParityTests.makeFixture(seed: 91, count: 40)
        let path = fixture.temporary.path
        fixture.temporary.catalog.close()
        let catalog = try Self.openInconsistent(path)
        // 表达式索引找不到旧条目时系统的 SQLite 不报错,旧条目留在索引里(有的版本报错、整个回滚,那就没有多出来的)。
        try? catalog.pool.write { db in
            try db.execute(sql: "UPDATE song SET artistName = 'Probe ' || rowid, albumTitle = 'Probe ' || rowid")
        }
        let end = try catalog.pool.read { db in try Int64.fetchOne(db, sql: "SELECT max(rowid) FROM song") ?? 0 }
        let messages = try catalog.integrityCheckMessages(table: "song")
        let batch = try catalog.pool.read { db in
            try LibraryCatalog.checkIndexEntries(of: Self.allLocalized, after: end, limit: 10, in: db)
        }
        let miscounted = Set(Self.allLocalized.filter { messages.contains("wrong # of entries in index \($0)") })
        #expect(batch.lastRowid == nil)
        #expect(Set(batch.inconsistent.map(\.name)) == miscounted, "\(messages.suffix(6))")
    }

    @Test("Holding the localized indexes builds everything else and leaves them pending")
    func holdingTheLocalizedIndexes() throws {
        let fixture = try LibraryCatalogSortParityTests.makeFixture(seed: 92, count: 60)
        let path = fixture.temporary.path
        fixture.temporary.catalog.close()
        let catalog = try LibraryCatalog(path: path, systemVersion: Self.newSystem)
        try catalog.pool.write { db in try db.execute(sql: "DROP INDEX \(LibraryCatalogSchema.keyedTitleIndexName)") }
        var built: [String] = []
        #expect(try catalog.hasPendingUnheldSortIndexes())
        #expect(try !catalog.buildPendingSortIndexes(holdsLocalizedIndexes: { true }, onIndexBuilt: { built.append($0.name) }))
        #expect(built == [LibraryCatalogSchema.keyedTitleIndexName])
        #expect(try !catalog.hasPendingUnheldSortIndexes(), "only the held indexes are left")
        #expect(try catalog.hasPendingSortIndexes())
        #expect(try Self.present(catalog).isEmpty)
        #expect(try catalog.buildPendingSortIndexes())
        #expect(try Self.present(catalog) == LibraryCatalogSchema.localizedIndexNames)
    }

    /// 后台线程把结果交回测试线程用的盒子(先写、再发信号、之后才读,不会同时碰)。
    private final class CheckResult: @unchecked Sendable {
        var worked: TimeInterval?
    }

    @Test("The index check runs on its own connection and does not wait for the pooled readers")
    func theIndexCheckDoesNotUseThePooledReaders() throws {
        let fixture = try LibraryCatalogSortParityTests.makeFixture(seed: 86, count: 80)
        let catalog = fixture.temporary.catalog

        // 把连接池里的读连接全占住(再大的库也只有这几条):整库排序、遍历占着它们时就是这个样子。
        let readers = LibraryScale.maximumReaderCount
        let occupied = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let holders = DispatchGroup()
        for _ in 0..<readers {
            holders.enter()
            DispatchQueue.global().async {
                try? catalog.pool.read { _ in
                    occupied.signal()
                    release.wait()
                }
                holders.leave()
            }
        }
        for _ in 0..<readers { #expect(occupied.wait(timeout: .now() + 10) == .success) }

        // 验证用的检查照样做得完:它不排在连接池后面(排的话,真机上主线程的读就得陪它等几十秒)。
        let result = CheckResult()
        let finished = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            result.worked = try? catalog.checkLocalizedIndexes(
                LibraryCatalogSchema.localizedIndexNames, cursorKey: LibraryCatalog.MetaKey.indexVerifyCursor, batchRows: 1_000,
                isCancelled: { false }, pace: { _ in }, onInconsistent: { _, _ in }
            )
            finished.signal()
        }
        let outcome = finished.wait(timeout: .now() + 20)
        for _ in 0..<readers { release.signal() }
        holders.wait()
        #expect(outcome == .success, "the check waited for a pooled reader")
        #expect(result.worked != nil)
    }

    @Test("A write that hits SQLITE_CORRUPT heals the catalog and succeeds on the retry; the catalog stays readable")
    func corruptWriteHealsAndTheRetrySucceeds() throws {
        let fixture = try LibraryCatalogSortParityTests.makeFixture(seed: 84, count: 200)
        let path = fixture.temporary.path
        let albums = try Self.albumCount(fixture.temporary.catalog)
        fixture.temporary.catalog.close()

        let catalog = try Self.openInconsistent(path, reversingStandard: true)
        // 还没验证过:写入先撞上不一致的索引(文件名索引是普通列上的,删行时找不到旧条目)。
        var failure: Error?
        do {
            try catalog.apply(upserts: [], deletingIDs: fixture.songs.map(\.id))
        } catch {
            failure = error
        }
        let corruption = try #require(failure)
        #expect(LibraryCatalogWriteFailure.isIndexCorruption(corruption))
        // 失败的写入整个回滚,什么也没少,读不受影响。
        #expect(try catalog.songCount(.everything) == fixture.songs.count)
        #expect(try catalog.albumKeys(visibleOnly: false).keys.count == albums)

        // 不是这类错误:不自愈。
        #expect(try !catalog.healLocalizedIndexesAfterCorruptWrite(LibraryCatalogWriteFailure.makePermanentErrorForTesting()))
        #expect(try Self.present(catalog) == LibraryCatalogSchema.localizedIndexNames)

        var events: [LibraryCatalog.LocalizedIndexQuarantine] = []
        #expect(try catalog.healLocalizedIndexesAfterCorruptWrite(corruption, onQuarantined: { events.append($0) }))
        #expect(Set(events.map(\.name)) == LibraryCatalogSchema.localizedIndexNames)
        #expect(events.allSatisfy { $0.reason == .writeFailure && !$0.detail.isEmpty })
        #expect(try Self.present(catalog).isEmpty)
        #expect(try catalog.quarantinedLocalizedIndexNames() == LibraryCatalogSchema.localizedIndexNames)
        // 隔离下来的索引在后台再得一次机会(重验),不是补建:没有待建的,但还有事要做。
        #expect(try !catalog.hasPendingSortIndexes())
        #expect(try catalog.hasPendingIndexRequalification())
        #expect(try catalog.hasPendingIndexMaintenance())
        for name in Self.allLocalized {
            #expect(try !catalog.sortIndexIsAvailable(named: name))
        }
        #expect(try catalog.albumKeys(visibleOnly: false).keys.count == albums)

        // 同一笔写入重试:成功,行真的删了。
        try catalog.apply(upserts: [], deletingIDs: fixture.songs.map(\.id))
        #expect(try catalog.songCount(.everything) == 0)

        // 再来一次同样的错误(文件真的坏了的情形):没有可拆的索引了,不再自愈,交还给原来的失败处理。
        #expect(try !catalog.healLocalizedIndexesAfterCorruptWrite(corruption))
    }

    @Test("Healing is scoped to the identity too: a system change gives the indexes a new chance")
    func healedQuarantineIsClearedByAnIdentityChange() throws {
        let fixture = try LibraryCatalogSortParityTests.makeFixture(seed: 85, count: 100)
        let path = fixture.temporary.path
        fixture.temporary.catalog.close()
        do {
            let catalog = try Self.openInconsistent(path)
            #expect(try catalog.healLocalizedIndexesAfterCorruptWrite(LibraryCatalogWriteFailure.makeCorruptIndexErrorForTesting()))
            catalog.close()
        }
        let changed = try LibraryCatalog(path: path, systemVersion: Self.newSystem)
        #expect(try changed.quarantinedLocalizedIndexNames().isEmpty)
        #expect(try !changed.hasPendingIndexRequalification())
        #expect(try changed.buildPendingSortIndexes())
        #expect(try Self.present(changed) == LibraryCatalogSchema.localizedIndexNames)
    }
}
