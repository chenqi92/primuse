import Foundation
import GRDB
import Testing
@testable import PrimuseKit

/// 系统版本或语言变了之后的本地化排序索引:打开只拆、记成待建,后台一条一条补回来。
/// 「重排时写索引会报 database disk image is malformed」在这里复现不了(要换系统自带的排序数据),
/// 所以测的是状态机:打开不 `REINDEX`、不建索引;没补齐的窗口里查询与写入照样对;被杀在任何一步,
/// 下次打开接着补且不重做;中途再变一次就从头拆。
@Suite("Library catalog collation change", .serialized)
struct LibraryCatalogCollationChangeTests {
    struct Kill: Error {}

    static let newSystem = "Version 99 (Build ZZZ)"
    static let thirdSystem = "Version 100 (Build YYY)"
    static let allLocalized = LibraryCatalogSchema.localizedIndexes.map(\.name)

    static func indexNames(_ catalog: LibraryCatalog) throws -> Set<String> {
        try catalog.pool.read { db in
            try Set(String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type = 'index'"))
        }
    }

    static func localizedPresent(_ catalog: LibraryCatalog) throws -> Set<String> {
        try indexNames(catalog).intersection(LibraryCatalogSchema.localizedIndexNames)
    }

    static func plan(_ catalog: LibraryCatalog, _ sql: String) throws -> String {
        try catalog.pool.read { db in
            try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN \(sql)").map { $0["detail"] as String }.joined(separator: " | ")
        }
    }

    /// 每条本地化索引的列定义(列、方向、排序规则):补回来的要与建库时那条一模一样。
    static func definitions(_ catalog: LibraryCatalog) throws -> [String: String] {
        try catalog.pool.read { db in
            var result: [String: String] = [:]
            for name in LibraryCatalogSchema.localizedIndexNames {
                result[name] = try Row.fetchAll(db, sql: "PRAGMA index_xinfo(\(name))").map { "\($0)" }.joined(separator: ";")
            }
            return result
        }
    }

    /// 专辑墙、艺人墙与几个按标题排的选择列表给出的键顺序。
    struct Walls: Equatable {
        var albums: [Int32]
        var artists: [Int32]
        var albumsByTitle: [Int32]
        var artistsByName: [Int32]
        var songsByTitle: [Int32]
    }

    static func walls(_ catalog: LibraryCatalog) throws -> Walls {
        Walls(
            albums: Array(try catalog.albumKeys().keys),
            artists: Array(try catalog.artistKeys().keys),
            albumsByTitle: Array(try catalog.albumKeysByStandardTitle().keys),
            artistsByName: Array(try catalog.artistKeysByStandardName().keys),
            songsByTitle: Array(try catalog.songKeysByStandardTitle().keys)
        )
    }

    /// 墙上的先后与 Swift 的名字排序键(`LibrarySortKey`)一致(同名保持墙的先后,不在这里比)。
    static func expectWallsFollowSwiftOrder(_ catalog: LibraryCatalog, _ label: String) throws {
        let albums = try catalog.albums(keys: catalog.albumKeys().keys)
        for (left, right) in zip(albums, albums.dropFirst()) {
            #expect(LibrarySortKey.compare(left.title, right.title) != .orderedDescending, "\(label): album \(left.title) / \(right.title)")
        }
        let artists = try catalog.artists(keys: catalog.artistKeys().keys)
        for (left, right) in zip(artists, artists.dropFirst()) {
            #expect(LibrarySortKey.compare(left.name, right.name) != .orderedDescending, "\(label): artist \(left.name) / \(right.name)")
        }
    }

    /// 写进夹具之后换一个系统版本重新打开同一个文件。
    static func reopen(_ fixture: LibraryCatalogSortParityTests.Fixture, system: String) throws -> LibraryCatalog {
        try LibraryCatalog(path: fixture.temporary.path, systemVersion: system)
    }

    @Test("A system change drops the localized indexes at open; queries and writes stay right until they are rebuilt")
    func pendingWindow() throws {
        let fixture = try LibraryCatalogSortParityTests.makeFixture(seed: 61, count: 300)
        let original = fixture.temporary.catalog
        let wallsBefore = try Self.walls(original)
        let definitionsBefore = try Self.definitions(original)
        #expect(try Self.localizedPresent(original) == LibraryCatalogSchema.localizedIndexNames)
        #expect(try !original.hasPendingSortIndexes())
        original.close()

        let catalog = try Self.reopen(fixture, system: Self.newSystem)
        // 没有 `REINDEX`、也没建任何一条:索引都不在,记成待建,新的身份已记下。
        let drop = try #require(catalog.localizedIndexDropAtOpen)
        #expect(drop.droppedCount == Self.allLocalized.count)
        #expect(drop.current.contains(Self.newSystem))
        #expect(try Self.localizedPresent(catalog).isEmpty)
        #expect(try catalog.hasPendingSortIndexes())
        #expect(try catalog.collationSystemVersion() == Self.newSystem)
        // 不按本地化比较的索引没动。
        #expect(try Self.indexNames(catalog).isSuperset(of: ["song_id", "song_sort_dateAdded", "song_source"]))

        // 每种排序都与 Swift 的比较器逐行一致;墙与选择列表与拆索引之前一样。
        try LibraryCatalogSortParityTests.check(fixture, catalog: catalog, seed: 61)
        try LibraryCatalogSortParityTests.check(fixture, catalog: catalog, seed: 61, scope: .source("src-smb"))
        #expect(try Self.walls(catalog) == wallsBefore)
        try Self.expectWallsFollowSwiftOrder(catalog, "pending")

        // 窗口里的写入:改、删、新增都成功,顺序仍对。
        var rng = CatalogTestRandom(seed: 777)
        var songs = fixture.songs
        let deleted = songs.prefix(15).map(\.id)
        songs.removeFirst(15)
        var upserts: [Song] = []
        for index in songs.indices where index % 7 == 0 {
            songs[index].title = CatalogSongFactory.text(&rng)
            songs[index].artistName = rng.pick(CatalogSongFactory.artists)
            upserts.append(songs[index])
        }
        for index in 0..<20 {
            var song = CatalogSongFactory.randomSong(&rng, index: 90_000 + index, exotic: false).withoutAppliedPlaybackRange
            song.sourceID = "src-smb"
            songs.append(song)
            upserts.append(song)
        }
        try catalog.apply(upserts: upserts, deletingIDs: deleted)
        #expect(try Self.localizedPresent(catalog).isEmpty)
        #expect(try catalog.hasPendingSortIndexes())
        let remaining = Set(songs.map(\.id))
        let sortValues = SongListSortValues(
            playCountsBySongID: fixture.sortValues.playCountsBySongID.filter { remaining.contains($0.key) },
            downloadedSongIDs: fixture.sortValues.downloadedSongIDs.intersection(remaining),
            sourceNamesByID: fixture.sortValues.sourceNamesByID,
            fileNameIndexesBySourceID: fixture.sortValues.fileNameIndexesBySourceID
        )
        let edited = LibraryCatalogSortParityTests.Fixture(temporary: fixture.temporary, songs: songs, sortValues: sortValues)
        try LibraryCatalogSortParityTests.check(edited, catalog: catalog, seed: 61)
        try Self.expectWallsFollowSwiftOrder(catalog, "pending after writes")

        // 后台补建:每条一个事务,按登记的顺序,最后一条回来时累计毫秒不小于任何一条。
        var built: [LibraryCatalog.LocalizedIndexBuild] = []
        let finished = try catalog.buildPendingSortIndexes(onIndexBuilt: { built.append($0) })
        #expect(finished)
        #expect(built.map(\.name) == Self.allLocalized)
        #expect(built.map(\.remaining) == Array((0..<Self.allLocalized.count).reversed()))
        #expect(built.last.map { $0.cumulativeMilliseconds >= $0.milliseconds } == true)
        #expect(try Self.localizedPresent(catalog) == LibraryCatalogSchema.localizedIndexNames)
        #expect(try !catalog.hasPendingSortIndexes())
        #expect(try Self.definitions(catalog) == definitionsBefore)
        try LibraryCatalogSortParityTests.check(edited, catalog: catalog, seed: 61)

        // 主要的排序查询又走各自的覆盖索引,不再临时排序。
        let orders: [(LibrarySongSortOrder, String)] = [
            (.title, "song_k_title"), (.artist, "song_sort_artist"), (.album, "song_sort_album"),
            (.fileName, "song_sort_fileName"), (.albumDescending, "song_sort_album"),
        ]
        for (order, index) in orders {
            let sorting = LibraryCatalogSongSort.plan(for: order, sourceRank: "0")
            let detail = try Self.plan(catalog, """
                SELECT s.rowid FROM song AS s \(sorting.joins)
                WHERE s.kind = 0 AND s.sourceKey NOT IN (SELECT key FROM source WHERE enabled = 0)
                ORDER BY \(sorting.orderBy)
                """)
            #expect(detail.contains("COVERING INDEX \(index)"), "\(order.rawValue): \(detail)")
            #expect(!detail.contains("TEMP B-TREE"), "\(order.rawValue): \(detail)")
        }
        // 专辑墙与艺人列表走键的索引(不是本地化索引,换系统、换语言时不拆),没有临时排序。
        let albumWall = try Self.plan(catalog, "SELECT key FROM album ORDER BY \(LibraryCatalog.NameKeyTable.album.keyedOrder)")
        #expect(albumWall.contains("album_k_title") && !albumWall.contains("TEMP B-TREE"), "\(albumWall)")
        let artistWall = try Self.plan(catalog, "SELECT key FROM artist ORDER BY \(LibraryCatalog.NameKeyTable.artist.keyedOrder)")
        #expect(artistWall.contains("artist_k_name") && !artistWall.contains("TEMP B-TREE"), "\(artistWall)")
    }

    @Test("A kill after the drop or after k of n index builds is completed by the next open without redoing anything",
          arguments: [0, 1, 2, 3])
    func killBetweenBuilds(builtBeforeKill k: Int) throws {
        let fixture = try LibraryCatalogSortParityTests.makeFixture(seed: UInt64(62 + k), count: 150)
        fixture.temporary.catalog.close()
        do {
            let catalog = try Self.reopen(fixture, system: Self.newSystem)
            #expect(catalog.localizedIndexDropAtOpen?.droppedCount == Self.allLocalized.count)
            if k > 0 {
                var count = 0
                do {
                    try catalog.buildPendingSortIndexes(onIndexBuilt: { _ in
                        count += 1
                        if count == k { throw Kill() }
                    })
                    Issue.record("the hook should have stopped the build")
                } catch is Kill {}
            }
            #expect(try Self.localizedPresent(catalog) == Set(Self.allLocalized.prefix(k)))
            #expect(try catalog.hasPendingSortIndexes())
            for name in Self.allLocalized {
                #expect(try catalog.sortIndexIsAvailable(named: name) == Self.allLocalized.prefix(k).contains(name))
            }
            catalog.close()
        }

        // 下次启动:身份没变,不再拆(已建好的留着),只补还缺的,补完记号清掉。
        let resumed = try Self.reopen(fixture, system: Self.newSystem)
        #expect(resumed.localizedIndexDropAtOpen == nil)
        #expect(try Self.localizedPresent(resumed) == Set(Self.allLocalized.prefix(k)))
        #expect(try resumed.hasPendingSortIndexes())
        try LibraryCatalogSortParityTests.check(fixture, catalog: resumed, seed: UInt64(62 + k))
        var built: [String] = []
        let finished = try resumed.buildPendingSortIndexes(onIndexBuilt: { built.append($0.name) })
        #expect(finished)
        #expect(built == Array(Self.allLocalized.dropFirst(k)))
        #expect(try Self.localizedPresent(resumed) == LibraryCatalogSchema.localizedIndexNames)
        #expect(try !resumed.hasPendingSortIndexes())
        try LibraryCatalogSortParityTests.check(fixture, catalog: resumed, seed: UInt64(62 + k))
    }

    @Test("A kill inside one index build rolls that index back and the next open builds it")
    func killDuringOneBuild() throws {
        let fixture = try LibraryCatalogSortParityTests.makeFixture(seed: 70, count: 150)
        fixture.temporary.catalog.close()
        let catalog = try Self.reopen(fixture, system: Self.newSystem)
        let index = try #require(LibraryCatalogSchema.localizedIndexes.first)
        do {
            try catalog.pool.write { db in
                try db.execute(sql: index.sql)
                throw Kill()
            }
        } catch is Kill {}
        #expect(try Self.localizedPresent(catalog).isEmpty)
        #expect(try catalog.hasPendingSortIndexes())
        catalog.close()

        let resumed = try Self.reopen(fixture, system: Self.newSystem)
        #expect(resumed.localizedIndexDropAtOpen == nil)
        #expect(try resumed.buildPendingSortIndexes())
        #expect(try Self.localizedPresent(resumed) == LibraryCatalogSchema.localizedIndexNames)
        #expect(try !resumed.hasPendingSortIndexes())
        try LibraryCatalogSortParityTests.check(fixture, catalog: resumed, seed: 70)
    }

    @Test("A second system change in the middle of the rebuild drops the indexes already rebuilt")
    func secondChangeDuringRebuild() throws {
        let fixture = try LibraryCatalogSortParityTests.makeFixture(seed: 71, count: 150)
        fixture.temporary.catalog.close()
        do {
            let catalog = try Self.reopen(fixture, system: Self.newSystem)
            var count = 0
            do {
                try catalog.buildPendingSortIndexes(onIndexBuilt: { _ in
                    count += 1
                    if count == 3 { throw Kill() }
                })
            } catch is Kill {}
            #expect(try Self.localizedPresent(catalog) == Set(Self.allLocalized.prefix(3)))
            catalog.close()
        }
        let third = try Self.reopen(fixture, system: Self.thirdSystem)
        // 按上一个系统建的三条也要拆:不能留着一条按旧排序建的索引。
        #expect(third.localizedIndexDropAtOpen?.droppedCount == 3)
        #expect(try Self.localizedPresent(third).isEmpty)
        #expect(try third.hasPendingSortIndexes())
        #expect(try third.collationSystemVersion() == Self.thirdSystem)
        try LibraryCatalogSortParityTests.check(fixture, catalog: third, seed: 71)
        #expect(try third.buildPendingSortIndexes())
        #expect(try Self.localizedPresent(third) == LibraryCatalogSchema.localizedIndexNames)
        #expect(try !third.hasPendingSortIndexes())
    }

    @Test("Opening with deferred indexes does not build a localized index inline")
    func deferredIndexesAtOpenSkipLocalizedOnes() throws {
        let temporary = try TemporaryCatalog()
        try temporary.catalog.pool.write { db in
            try LibraryCatalogSchema.dropDeferredIndexes(db)
            try LibraryCatalog.setMeta(LibraryCatalog.MetaKey.sortIndexesDeferred, "1", in: db)
        }
        temporary.catalog.close()
        let reopened = try LibraryCatalog(path: temporary.path)
        let names = try Self.indexNames(reopened)
        #expect(names.isSuperset(of: ["song_id", "song_source", "song_sort_dateAdded"]))
        // 标题的二进制键索引也不在打开里建:它与本地化的三条歌曲索引都留给后台。
        let background: Set = ["song_k_title", "song_sort_artist", "song_sort_album", "song_sort_fileName"]
        #expect(names.isDisjoint(with: background))
        #expect(try reopened.hasPendingSortIndexes())
        #expect(try reopened.buildPendingSortIndexes())
        #expect(try Self.localizedPresent(reopened) == LibraryCatalogSchema.localizedIndexNames)
        #expect(try Self.indexNames(reopened).contains("song_k_title"))
        #expect(try !Self.indexNames(reopened).contains("song_sort_title"))
    }

    @Test("Every index that uses a system-dependent collation is registered for the drop and the rebuild")
    func registryCoversEveryLocalizedIndex() throws {
        let temporary = try TemporaryCatalog()
        let rows = try temporary.catalog.pool.read { db in
            try Row.fetchAll(db, sql: "SELECT name, sql FROM sqlite_master WHERE type = 'index' AND sql IS NOT NULL")
        }
        for row in rows {
            let name: String = row["name"]
            let sql: String = row["sql"]
            if LibraryCatalogSchema.systemDependentCollations.contains(where: { sql.contains($0) }) {
                #expect(LibraryCatalogSchema.localizedIndexNames.contains(name), "\(name) uses a localized collation but is not registered")
            }
        }
        #expect(Set(Self.allLocalized) == LibraryCatalogSchema.localizedIndexNames)
        #expect(Self.allLocalized.count == LibraryCatalogSchema.localizedIndexBuildOrder.count)
        #expect(try Self.localizedPresent(temporary.catalog) == LibraryCatalogSchema.localizedIndexNames)
        #expect(try !temporary.catalog.hasPendingSortIndexes())
    }

    @Test("While the localized indexes are missing the by-kind check of the album and artist pages still uses an index")
    func visibleSplitsLibraryWithoutLocalizedIndexes() throws {
        let temporary = try TemporaryCatalog()
        temporary.catalog.close()
        let catalog = try LibraryCatalog(path: temporary.path, systemVersion: Self.newSystem)
        #expect(try Self.localizedPresent(catalog).isEmpty)
        let detail = try Self.plan(catalog, """
            SELECT EXISTS (SELECT 1 FROM song WHERE kind > 0 AND +sourceKey IN (\(LibraryCatalog.enabledSourcesSQL)))
            """)
        // 以 kind 打头的不按本地化排序的索引(加入时间,或按类别与行号的那条)接手,不退回整表扫描。
        #expect((detail.contains("song_sort_dateAdded") || detail.contains("song_kind_rowid")) && detail.contains("kind>?"), "\(detail)")
    }
}
