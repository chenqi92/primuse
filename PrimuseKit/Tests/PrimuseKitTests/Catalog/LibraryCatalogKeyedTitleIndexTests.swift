import Foundation
import GRDB
import Testing
@testable import PrimuseKit

/// 标题排序的索引改成读音键加二进制比较(`song_k_title`,见 `LibraryCatalog+KeyedTitleIndex.swift`):索引里没有本地化排序规则,
/// 所以系统的比较自不自洽都碰不到它;旧的 `song_sort_title` 在新索引建好的同一个事务里拆掉。
/// 这里测:读音键相同的标题按字节排(目录与内存一致)、查询计划两个方向都扫新索引不排序、系统比较自相矛盾时索引仍一致、
/// 各种起点(旧索引在、被隔离、待建)都走到「新的在、旧的不在」,被杀也一样。
@Suite("Library catalog binary title index", .serialized)
struct LibraryCatalogKeyedTitleIndexTests {
    struct Kill: Error {}

    static let keyed = LibraryCatalogSchema.keyedTitleIndexName
    static let legacy = LibraryCatalogSchema.legacyTitleIndexName
    static let contradictionPrefix = "zz-synthetic-contradiction-"

    /// 旧版建的标题索引(`title COLLATE localized` 收尾),原样。
    static var legacySQL: String {
        """
        CREATE INDEX IF NOT EXISTS song_sort_title ON song(
            kind, titleKey, title COLLATE \(LibraryCatalogSchema.localizedCollation), rowid, sourceKey, sectionBucket)
        """
    }

    /// 与 GRDB 的本地化比较同名、对「两个都带前缀的不同字符串」不论谁在前都答「降序」的比较(与真机上自相矛盾的那一对同一个性质)。
    static let contradictory = DatabaseCollation(LibraryCatalogSchema.localizedCollation) { lhs, rhs in
        if lhs == rhs { return .orderedSame }
        if lhs.hasPrefix(contradictionPrefix), rhs.hasPrefix(contradictionPrefix) { return .orderedDescending }
        return lhs < rhs ? .orderedAscending : .orderedDescending
    }

    static func indexNames(_ catalog: LibraryCatalog) throws -> Set<String> {
        try catalog.pool.read { db in
            try Set(String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type = 'index'"))
        }
    }

    static func plan(_ catalog: LibraryCatalog, _ sql: String) throws -> String {
        try catalog.pool.read { db in
            try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN \(sql)").map { $0["detail"] as String }.joined(separator: " | ")
        }
    }

    /// 像旧版建的目录:没有二进制键索引,有(或没有)旧的标题索引,没有「待建」记号。写完关掉,等重新打开。
    static func makeOldBuildFixture(seed: UInt64, legacyPresent: Bool) throws -> LibraryCatalogSortParityTests.Fixture {
        let fixture = try LibraryCatalogSortParityTests.makeFixture(seed: seed, count: 200)
        try fixture.temporary.catalog.pool.write { db in
            try db.execute(sql: "DROP INDEX IF EXISTS \(keyed)")
            if legacyPresent { try db.execute(sql: legacySQL) }
            try LibraryCatalog.removeMeta(LibraryCatalog.MetaKey.sortIndexesPending, in: db)
        }
        fixture.temporary.catalog.close()
        return fixture
    }

    static func reopen(_ fixture: LibraryCatalogSortParityTests.Fixture, system: String? = nil) throws -> LibraryCatalog {
        if let system { return try LibraryCatalog(path: fixture.temporary.path, systemVersion: system) }
        return try LibraryCatalog(path: fixture.temporary.path)
    }

    /// 标题的两个方向与内存里的比较器逐行一致。
    static func expectTitleOrders(
        _ fixture: LibraryCatalogSortParityTests.Fixture, _ catalog: LibraryCatalog, _ label: String
    ) throws {
        for order in [LibrarySongSortOrder.title, .titleDescending] {
            let expected = SongListSnapshotBuilder.build(songs: fixture.songs, order: order, sortValues: fixture.sortValues)
            let list = try catalog.songRowList(order: order, scope: .everything)
            let ids = try catalog.songIDs(atRowids: Array(list.rowids)).map { $0 ?? "?" }
            #expect(ids == expected.orderedSongIDs, "\(label) \(order.rawValue)")
        }
    }

    /// 没有任何一条以 `titleKey` 为键的索引带本地化排序规则。
    static func expectNoLocalizedTitleIndex(_ catalog: LibraryCatalog, _ label: String) throws {
        let rows = try catalog.pool.read { db in
            try Row.fetchAll(db, sql: "SELECT name, sql FROM sqlite_master WHERE type = 'index' AND sql IS NOT NULL")
        }
        for row in rows {
            let name: String = row["name"]
            let sql: String = row["sql"]
            guard sql.contains("titleKey") else { continue }
            let usesLocalized = LibraryCatalogSchema.systemDependentCollations.contains { sql.contains($0) }
            #expect(!usesLocalized, "\(label): \(name) keys on titleKey and uses a localized collation")
        }
        #expect(try !indexNames(catalog).contains(legacy), "\(label)")
    }

    // MARK: - 顺序

    /// 读音键相同的标题(大小写、重音、全角的各种写法)按字节排,升序降序都是,目录与内存一致。
    /// 以前收尾用 `localizedCompare`(小写先于大写),所以这条断言写的是字节先后本身,不只是「两边一致」。
    @Test("Titles with the same pronunciation key are ordered by their bytes, in the catalog and in memory")
    func tiesFollowTheBytes() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        let tied = ["tie abc", "tie ABC", "tie \u{E1}bc", "tie a\u{301}bc", "tie \u{FF21}\u{FF22}\u{FF23}", "tie Abc"]
        let others = [
            "synthetic Track 10", "synthetic Track 2", "\u{7532}\u{4E59}\u{4E19}", "\u{AC00}\u{B098}\u{B2E4}",
            "\u{3042}\u{3044}\u{3046}", "\u{430}\u{431}\u{432}", "Zeta synthetic", "9 synthetic", "tie", "Tie",
        ]
        let titles = tied + others
        // 写入顺序与 id 的先后相反:并列的行靠比较器,不靠碰巧的行号。
        let songs = titles.enumerated().map { index, title in
            Song(id: String(format: "k-%03d", index), title: title, artistName: "synthetic artist", duration: 100,
                 fileFormat: .flac, filePath: "d/\(index).flac", sourceID: "s")
        }
        try catalog.apply(upserts: Array(songs.reversed()))

        let groups = Dictionary(grouping: songs) { song in
            LibraryCatalogDerivedFields.keyData(LibraryCollationPolicy.songTitleKey(for: song.title))
        }
        #expect((groups.values.map { $0.count }.max() ?? 0) >= 3, "the fixture must contain a group of tied keys")

        for order in [LibrarySongSortOrder.title, .titleDescending] {
            let expected = SongListSnapshotBuilder.build(songs: songs, order: order, sortValues: SongListSortValues())
            let list = try catalog.songRowList(order: order, scope: .everything)
            let ids = try catalog.songIDs(atRowids: Array(list.rowids)).map { $0 ?? "?" }
            #expect(ids == expected.orderedSongIDs, "\(order.rawValue)")
            // 按字节比,不按 Swift 的 String 比:String 的相等是规范等价,预组合与分解写法的两个标题会被当成同一个。
            let bytesByID = Dictionary(uniqueKeysWithValues: songs.map { ($0.id, Array($0.title.utf8)) })
            let sequence = ids.compactMap { bytesByID[$0] }
            for group in groups.values where group.count > 1 {
                let members = Set(group.map { Array($0.title.utf8) })
                let ascending = members.sorted { $0.lexicographicallyPrecedes($1) }
                let wanted: [[UInt8]] = order.isAscending ? ascending : Array(ascending.reversed())
                #expect(sequence.filter { members.contains($0) } == wanted, "\(order.rawValue)")
            }
        }
    }

    @Test("The binary comparison used by the in-memory comparator is SQLite's BINARY order")
    func binaryComparisonMatchesSQLite() throws {
        let samples = [
            "", "a", "A", "ab", "abc", "e\u{301}", "\u{E9}", "\u{FF21}", "\u{7532}", "\u{AC00}", "a\u{FFFD}b", "a\0b", "a\u{1}b",
        ]
        let queue = try DatabaseQueue()
        try queue.read { db in
            for lhs in samples {
                for rhs in samples {
                    let left = LibraryCatalogDerivedFields.columnText(lhs)
                    let right = LibraryCatalogDerivedFields.columnText(rhs)
                    let less = try Bool.fetchOne(db, sql: "SELECT ? < ?", arguments: [left, right]) ?? false
                    let equal = try Bool.fetchOne(db, sql: "SELECT ? = ?", arguments: [left, right]) ?? false
                    let ours = LibraryCatalogDerivedFields.compareBinary(lhs, rhs)
                    #expect((ours == .orderedAscending) == less, "\(lhs.debugDescription) < \(rhs.debugDescription)")
                    #expect((ours == .orderedSame) == equal, "\(lhs.debugDescription) = \(rhs.debugDescription)")
                }
            }
        }
        #expect(LibraryCatalogDerivedFields.compareBinary("e\u{301}", "\u{E9}") != .orderedSame)
    }

    // MARK: - 查询计划

    @Test("The title orders walk song_k_title in both directions without a sorter and without a localized comparison")
    func plansWalkTheKeyedIndex() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        for order in [LibrarySongSortOrder.title, .titleDescending] {
            let plan = LibraryCatalogSongSort.plan(for: order, sourceRank: "0")
            #expect(!plan.orderBy.contains("COLLATE"), "\(plan.orderBy)")
            let select = LibraryCatalogSongSort.selectSQL(
                order: order, plan: plan,
                whereSQL: "s.kind = 0 AND s.sourceKey NOT IN (SELECT key FROM source WHERE enabled = 0)"
            )
            let detail = try Self.plan(catalog, select)
            #expect(detail.contains("COVERING INDEX \(Self.keyed)"), "\(order.rawValue): \(detail)")
            #expect(!detail.contains("TEMP B-TREE"), "\(order.rawValue): \(detail)")
            #expect(!detail.contains(Self.legacy), "\(order.rawValue): \(detail)")
        }
        // 新建的目录只有新的,没有旧的。
        let names = try Self.indexNames(catalog)
        #expect(names.contains(Self.keyed))
        #expect(!names.contains(Self.legacy))
        #expect(try Self.sortIndexAvailable(catalog))
        try Self.expectNoLocalizedTitleIndex(catalog, "new catalog")
    }

    static func sortIndexAvailable(_ catalog: LibraryCatalog) throws -> Bool {
        try catalog.sortIndexIsAvailable(named: keyed)
    }

    // MARK: - 系统比较自相矛盾

    /// 用与 K2 测试同样的办法(同名的、对一对字符串自相矛盾的比较)。标题只有大小写不同的 64 首:读音键相同,
    /// 旧索引会拿 `title COLLATE localized` 去比它们,于是不一致、改行时 SQLite 找不到旧条目;新索引只比字节。
    @Test("With a self-contradicting localized comparison the title index stays consistent and title writes never fail")
    func contradictoryComparisonCannotBreakTheTitleIndex() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("catalog-k4-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let catalog = try LibraryCatalog(
            path: directory.appendingPathComponent("c.sqlite").path, locale: .current,
            systemVersion: ProcessInfo.processInfo.operatingSystemVersionString,
            extraPrepare: { db in db.add(collation: LibraryCatalogKeyedTitleIndexTests.contradictory) }
        )
        func variant(_ mask: Int) -> String {
            let letters = Array("abcdef")
            let cased = letters.enumerated().map { offset, letter in
                (mask >> offset) & 1 == 1 ? String(letter).uppercased() : String(letter)
            }
            return Self.contradictionPrefix + cased.joined()
        }
        func song(_ index: Int, title: String) -> Song {
            Song(id: "c-\(index)", title: title, artistName: "synthetic artist", duration: 100, fileFormat: .flac,
                 filePath: "d/\(index).flac", sourceID: "s")
        }
        let variants = (0..<64).map { song($0, title: variant($0)) }
        let ordinary = (64..<84).map { song($0, title: "synthetic ordinary \($0)") }
        try catalog.apply(upserts: variants + ordinary)
        #expect(try catalog.integrityCheckMessages(table: "song") == ["ok"])

        // 改标题(每一首都换成另一种大小写)、删一半:索引里要找到旧条目,不能报「malformed」。
        let flipped = (0..<64).map { song($0, title: variant($0 ^ 63)) }
        try catalog.apply(upserts: flipped)
        try catalog.apply(upserts: [], deletingIDs: (0..<64).filter { $0.isMultiple(of: 2) }.map { "c-\($0)" })
        #expect(try catalog.integrityCheckMessages(table: "song") == ["ok"])
        #expect(try catalog.songCount(.everything) == 32 + 20)
        for order in [LibrarySongSortOrder.title, .titleDescending] {
            let list = try catalog.songRowList(order: order, scope: .everything)
            #expect(list.rowids.count == 52, "\(order.rawValue)")
        }
        try Self.expectNoLocalizedTitleIndex(catalog, "contradictory")
    }

    // MARK: - 各种起点

    @Test("A catalog with the old index gets the keyed index in the background; the old one goes in the same transaction")
    func oldIndexPresent() throws {
        let fixture = try Self.makeOldBuildFixture(seed: 301, legacyPresent: true)
        let catalog = try Self.reopen(fixture)
        // 打开:没有 REINDEX、没建索引;旧的还在、新的还没有,记成待建。
        #expect(catalog.localizedIndexDropAtOpen == nil)
        let before = try Self.indexNames(catalog)
        #expect(before.contains(Self.legacy) && !before.contains(Self.keyed))
        #expect(try catalog.hasPendingSortIndexes())
        #expect(try !Self.sortIndexAvailable(catalog))
        // 窗口里标题排序整表排一遍,结果与内存的比较器一致。
        try Self.expectTitleOrders(fixture, catalog, "pending")

        var built: [String] = []
        #expect(try catalog.buildPendingSortIndexes(onIndexBuilt: { built.append($0.name) }))
        #expect(built == [Self.keyed])
        let after = try Self.indexNames(catalog)
        #expect(after.contains(Self.keyed) && !after.contains(Self.legacy))
        #expect(try !catalog.hasPendingSortIndexes())
        #expect(try Self.sortIndexAvailable(catalog))
        try Self.expectTitleOrders(fixture, catalog, "built")
        try Self.expectNoLocalizedTitleIndex(catalog, "old index present")
    }

    @Test("A catalog whose old title index was quarantined still gets the keyed index")
    func oldIndexQuarantined() throws {
        let fixture = try Self.makeOldBuildFixture(seed: 302, legacyPresent: false)
        let catalog = try Self.reopen(fixture)
        try catalog.pool.write { db in
            try LibraryCatalog.setMeta(LibraryCatalog.MetaKey.indexQuarantineNames, Self.legacy, in: db)
            try LibraryCatalog.setMeta(
                LibraryCatalog.MetaKey.indexQuarantineIdentity, try LibraryCatalog.collationIdentity(in: db), in: db
            )
        }
        #expect(try catalog.quarantinedLocalizedIndexNames() == [Self.legacy])
        #expect(try catalog.hasPendingSortIndexes())
        try Self.expectTitleOrders(fixture, catalog, "quarantined, pending")

        var built: [String] = []
        #expect(try catalog.buildPendingSortIndexes(onIndexBuilt: { built.append($0.name) }))
        #expect(built == [Self.keyed])
        let after = try Self.indexNames(catalog)
        #expect(after.contains(Self.keyed) && !after.contains(Self.legacy))
        #expect(try Self.sortIndexAvailable(catalog))
        #expect(try !catalog.hasPendingSortIndexes())
        try Self.expectTitleOrders(fixture, catalog, "quarantined, built")
        try Self.expectNoLocalizedTitleIndex(catalog, "quarantined")
    }

    @Test("A catalog whose indexes are all pending after a system change builds the keyed title index first")
    func everythingPending() throws {
        let fixture = try Self.makeOldBuildFixture(seed: 303, legacyPresent: true)
        let catalog = try Self.reopen(fixture, system: "Version 97 (Build K4)")
        // 打开时因系统变了拆掉五条本地化索引和旧的标题索引;新的还没有。
        let drop = try #require(catalog.localizedIndexDropAtOpen)
        #expect(drop.droppedCount == LibraryCatalogSchema.localizedIndexes.count + 1)
        let gone = LibraryCatalogSchema.localizedIndexNames.union([Self.legacy, Self.keyed])
        #expect(try Self.indexNames(catalog).isDisjoint(with: gone))
        #expect(try catalog.hasPendingSortIndexes())
        try Self.expectTitleOrders(fixture, catalog, "all pending")

        var built: [String] = []
        #expect(try catalog.buildPendingSortIndexes(onIndexBuilt: { built.append($0.name) }))
        #expect(built == [Self.keyed] + LibraryCatalogSchema.localizedIndexBuildOrder)
        #expect(try !catalog.hasPendingSortIndexes())
        try Self.expectTitleOrders(fixture, catalog, "all built")
        try Self.expectNoLocalizedTitleIndex(catalog, "all pending")
    }

    @Test("A kill inside the switch rolls both halves back; after it the new state stays; the next open completes")
    func killAroundTheSwitch() throws {
        let fixture = try Self.makeOldBuildFixture(seed: 304, legacyPresent: true)
        let catalog = try Self.reopen(fixture)
        let keyedSQL = try #require(LibraryCatalogSchema.sortIndexes.first { $0.name == Self.keyed }).sql
        // 切换的事务被杀在中间(新的建了、旧的拆了、还没提交):两半一起回滚。
        do {
            try catalog.pool.write { db in
                try db.execute(sql: keyedSQL)
                try LibraryCatalog.dropLegacyTitleIndex(in: db)
                throw Kill()
            }
        } catch is Kill {}
        let rolledBack = try Self.indexNames(catalog)
        #expect(rolledBack.contains(Self.legacy) && !rolledBack.contains(Self.keyed))
        #expect(try catalog.hasPendingSortIndexes())
        catalog.close()

        // 重新打开:还是待建;建好之后被杀在提交之后(`onIndexBuilt` 抛错):新的在、旧的不在,不会两条都在。
        let resumed = try Self.reopen(fixture)
        #expect(try resumed.hasPendingSortIndexes())
        do {
            try resumed.buildPendingSortIndexes(onIndexBuilt: { _ in throw Kill() })
            Issue.record("the hook should have stopped the build")
        } catch is Kill {}
        let committed = try Self.indexNames(resumed)
        #expect(committed.contains(Self.keyed) && !committed.contains(Self.legacy))
        resumed.close()

        // 两条都在的目录(降级到旧版再升回来:旧版按自己的办法把旧的建了回来):打开时拆旧的,新的原样。
        let both = try Self.reopen(fixture)
        let pages = try both.pool.read { db in
            try Int.fetchOne(db, sql: "SELECT rootpage FROM sqlite_master WHERE name = ?", arguments: [Self.keyed])
        }
        try both.pool.write { db in try db.execute(sql: Self.legacySQL) }
        #expect(try Self.indexNames(both).isSuperset(of: [Self.keyed, Self.legacy]))
        both.close()
        let final = try Self.reopen(fixture)
        let names = try Self.indexNames(final)
        #expect(names.contains(Self.keyed) && !names.contains(Self.legacy))
        let after = try final.pool.read { db in
            try Int.fetchOne(db, sql: "SELECT rootpage FROM sqlite_master WHERE name = ?", arguments: [Self.keyed])
        }
        #expect(after == pages)
        // 被杀在回调里时「待建」记号没来得及清;下一轮后台补建什么也不建、顺手清掉。
        #expect(try final.buildPendingSortIndexes())
        #expect(try !final.hasPendingSortIndexes())
        try Self.expectTitleOrders(fixture, final, "final")
    }

    @Test("A system change leaves the keyed title index alone; it needs no drop, verification or quarantine")
    func systemChangeDoesNotTouchTheKeyedIndex() throws {
        let fixture = try LibraryCatalogSortParityTests.makeFixture(seed: 305, count: 150)
        let pages = try fixture.temporary.catalog.pool.read { db in
            try Int.fetchOne(db, sql: "SELECT rootpage FROM sqlite_master WHERE name = ?", arguments: [Self.keyed])
        }
        #expect(pages != nil)
        fixture.temporary.catalog.close()
        let catalog = try Self.reopen(fixture, system: "Version 96 (Build K4b)")
        #expect(catalog.localizedIndexDropAtOpen?.droppedCount == LibraryCatalogSchema.localizedIndexes.count)
        let after = try catalog.pool.read { db in
            try Int.fetchOne(db, sql: "SELECT rootpage FROM sqlite_master WHERE name = ?", arguments: [Self.keyed])
        }
        #expect(after == pages)
        #expect(try Self.sortIndexAvailable(catalog))
        // 本地化索引还没补建的窗口里,标题排序照样走新索引。
        let plan = LibraryCatalogSongSort.plan(for: .title, sourceRank: "0")
        let detail = try Self.plan(catalog, "SELECT s.rowid FROM song AS s WHERE s.kind = 0 ORDER BY \(plan.orderBy)")
        #expect(detail.contains(Self.keyed) && !detail.contains("TEMP B-TREE"), "\(detail)")
        // 验证与重验的名单里没有它。
        #expect(!LibraryCatalogSchema.localizedIndexNames.contains(Self.keyed))
        #expect(try catalog.buildPendingSortIndexes())
        let verification = try catalog.verifyLocalizedIndexesIfNeeded()
        #expect(verification?.indexCount == LibraryCatalogSchema.localizedIndexes.count)
        #expect(verification?.quarantined.isEmpty == true)
    }

    @Test("A write failure heals the old title index away too, even when every registered index is already quarantined")
    func healDropsTheOldTitleIndex() throws {
        let fixture = try Self.makeOldBuildFixture(seed: 306, legacyPresent: true)
        let catalog = try Self.reopen(fixture)
        let corruption = LibraryCatalogWriteFailure.makeCorruptIndexErrorForTesting()
        #expect(try catalog.healLocalizedIndexesAfterCorruptWrite(corruption))
        #expect(try !Self.indexNames(catalog).contains(Self.legacy))
        // 只剩旧的标题索引(别的早就隔离了):也算动了索引,值得重试;再来一次就没有可拆的了。
        try catalog.pool.write { db in try db.execute(sql: Self.legacySQL) }
        #expect(try catalog.healLocalizedIndexesAfterCorruptWrite(corruption))
        #expect(try !Self.indexNames(catalog).contains(Self.legacy))
        #expect(try !catalog.healLocalizedIndexesAfterCorruptWrite(corruption))
    }

    /// 旧版打开新版的文件(有 `song_k_title`、没有 `song_sort_title`):旧版的标题查询是 `ORDER BY titleKey, title COLLATE localized`,
    /// 没有索引照样跑、结果对,只是整表排序。这里原样执行旧版的那句查询。旧版自己的「待建」记号没立,不会为它补建旧索引。
    @Test("The old build's title query still returns every row on a file that has only the keyed index")
    func anOlderBuildStillSortsCorrectly() throws {
        let fixture = try LibraryCatalogSortParityTests.makeFixture(seed: 307, count: 150)
        let catalog = fixture.temporary.catalog
        let oldQuery = """
            SELECT s.rowid FROM song AS s WHERE s.kind = 0
            ORDER BY s.titleKey, s.title COLLATE \(LibraryCatalogSchema.localizedCollation), s.rowid
            """
        let rowids = try catalog.pool.read { db in try Int64.fetchAll(db, sql: oldQuery) }
        // 那句查询只要音乐(kind = 0);夹具里还有播客与有声内容,所以对的是音乐的行数。
        let music = try catalog.pool.read { db in try Int.fetchOne(db, sql: "SELECT count(*) FROM song WHERE kind = 0") }
        #expect(rowids.count == music)
        #expect(rowids.count > 0 && rowids.count <= fixture.songs.count)
        let keyedDetail = try Self.plan(catalog, oldQuery)
        #expect(!keyedDetail.contains(Self.legacy))
        // 旧版的可用性判断(待建记号没立就当索引在)不会触发补建:记号是清的。
        #expect(try !catalog.hasPendingSortIndexes())
    }
}
