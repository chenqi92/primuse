import Foundation
import GRDB
import Testing
@testable import PrimuseKit

/// 目录的 SQL 排序与 `SongListSnapshotBuilder` 的比较器逐行一致(15 种排序 × 升降、分节索引、汇总)。
/// 夹具打乱了写入顺序(行号的先后不是 id 的先后),并故意做出各种键完全相等的组:键全等时比较器按 id 兜底
/// (升序按 id 升序、降序按 id 降序,专辑组内总是升序),目录也要给出同一个顺序(T1)。
@Suite("Library catalog sort parity", .serialized)
struct LibraryCatalogSortParityTests {
    struct Fixture {
        let temporary: TemporaryCatalog
        let songs: [Song]
        let sortValues: SongListSortValues
    }

    static func makeFixture(seed: UInt64, count: Int) throws -> Fixture {
        var rng = CatalogTestRandom(seed: seed)
        var songs = (0..<count).map { CatalogSongFactory.randomSong(&rng, index: $0, exotic: false) }
        for index in songs.indices {
            songs[index] = songs[index].withoutAppliedPlaybackRange
            // 少量非 NFC 的 id:id 兜底要按 Swift 的字符串比较。
            if rng.chance(3) { songs[index].id = "id-e\u{301}-\(index)" }
            // 制造并列:同名、同年、同时长、同加入时间。
            if rng.chance(20) { songs[index].title = rng.pick(["Intro", "intro", "某首歌", "e\u{301}", "\u{E9}"]) }
            if rng.chance(15) { songs[index].dateAdded = Date(timeIntervalSinceReferenceDate: 1_000) }
            if rng.chance(15) { songs[index].duration = 200 }
            if rng.chance(20) { songs[index].albumTitle = rng.pick(["Greatest Hits", "greatest hits", "晨光集"]) }
            // 字节不同、`localizedCompare` 判等的艺人名(全角、可忽略的控制字符)与同名艺人一组。
            if rng.chance(12) { songs[index].artistName = rng.pick(["Testora", "Ｔｅｓｔｏｒａ", "Te\u{1}stora", "testora"]) }
            // 同一张专辑的同一碟、同一轨、同一标题;专辑 id 有组合字符的两种写法(Swift 判等)。
            if rng.chance(10) {
                songs[index].albumTitle = "Greatest Hits"
                songs[index].albumID = rng.pick(["gh-\u{E9}", "gh-e\u{301}", "gh-x"])
                songs[index].discNumber = 1
                songs[index].trackNumber = 3
                songs[index].title = rng.pick(["Same", "Same", "same"])
            }
            // 不同目录里的同名文件;大小写、补零不同的名字在 `localizedStandardCompare` 下不相等。
            if rng.chance(10), songs[index].sourceID != AppleMusicLibraryIdentity.sourceID {
                songs[index].filePath = rng.pick(["Music/A", "Music/B", "x"]) + "/" + rng.pick(["01 Intro.flac", "01 intro.flac", "1 Intro.flac"])
            }
            // 大组:同年、同码率、同位深、同服务器播放次数(含缺值)。
            if rng.chance(25) { songs[index].year = rng.pick([1999, 2001, nil]) }
            if rng.chance(25) { songs[index].bitRate = rng.pick([320, 1_411, nil]) }
            if rng.chance(25) { songs[index].bitDepth = rng.pick([16, 24, nil]) }
            if rng.chance(25) { songs[index].serverPlayCount = rng.pick([0, 3, nil]) }
            if rng.chance(15) { songs[index].lastModified = rng.pick([Date(timeIntervalSinceReferenceDate: 5_000), nil]) }
        }
        // 流派也像艺人那样:字节不同而 `localizedCompare` 判等(全角、控制字符、组合字符)的排在同一名次,首尾空白裁掉,
        // 只有空白的算缺。另用一路随机数,上面各列的取值与加这一段之前一样。
        var genreRNG = CatalogTestRandom(seed: seed ^ 0x6765_6E72_65)
        for index in songs.indices where genreRNG.chance(12) {
            songs[index].genre = genreRNG.pick(["Rock", "Ｒｏｃｋ", "Ro\u{1}ck", "rock", " Rock\t", "Caf\u{E9}", "Cafe\u{301}", " \n"])
        }
        var playCounts: [String: Int] = [:]
        var downloaded: Set<String> = []
        for song in songs {
            if rng.chance(30) { playCounts[song.id] = rng.int(0...5) }
            if rng.chance(25) { downloaded.insert(song.id) }
        }
        let sourceNames = ["src-smb": "家里的 NAS", "src-nas": "Testora 盘", "src-サーバ": "家里的 NAS"]
        var indexItems: [String: SourceSyncIndexedItem] = [:]
        for song in songs where song.sourceID == "src-webdav" && rng.chance(60) {
            indexItems["path:" + song.filePath + song.id] = SourceSyncIndexedItem(
                stableKey: song.id, path: song.filePath, displayName: rng.maybe(80) { CatalogSongFactory.text(&$0) },
                parentPath: nil, isDirectory: rng.chance(5), songIDs: [song.id], size: 1,
                modifiedDate: nil, revision: nil
            )
        }
        let webdavIndex = SourceSyncIndex(indexItems)
        let sortValues = SongListSortValues(
            playCountsBySongID: playCounts,
            downloadedSongIDs: downloaded,
            sourceNamesByID: sourceNames,
            fileNameIndexesBySourceID: ["src-webdav": webdavIndex, "src-nas": SourceSyncIndex()]
        )

        let temporary = try TemporaryCatalog()
        // 打乱写入顺序:行号的先后不是 id 的先后,键全等的组里两者不同(按 id 写入时目录的行号兜底恰好与 id 兜底一致,
        // 看不出差别)。分几批写,批与批之间也不按 id。
        songs.sort { $0.id < $1.id }
        var order = Array(songs.indices)
        for index in order.indices.reversed() { order.swapAt(index, rng.int(0...index)) }
        let shuffled = order.map { songs[$0] }
        for start in stride(from: 0, to: shuffled.count, by: 97) {
            try temporary.catalog.apply(upserts: Array(shuffled[start..<min(shuffled.count, start + 97)]))
        }
        try temporary.catalog.setSourceNames(sourceNames.mapValues { Optional($0) })
        try temporary.catalog.setFileNameIndex(sourceID: "src-webdav", index: webdavIndex)
        try temporary.catalog.setFileNameIndex(sourceID: "src-nas", index: SourceSyncIndex())
        try temporary.catalog.setLocalPlayCounts(playCounts)
        try temporary.catalog.setDownloaded(true, songIDs: downloaded)
        return Fixture(temporary: temporary, songs: songs, sortValues: sortValues)
    }

    /// 每种排序、升降两个方向都与比较器逐行一致(键全等的组内都是 id 升序),分节索引与汇总一致。
    /// `scope` 为一个源时比的是那个源的歌。
    /// `catalog` 给了就读它(同一个文件换了系统版本重新打开的那份),不给读夹具自己的。
    static func check(
        _ fixture: Fixture, catalog override: LibraryCatalog? = nil, seed: UInt64, scope: LibrarySongScope = .everything
    ) throws {
        let catalog = override ?? fixture.temporary.catalog
        var idByRowid: [Int32: String] = [:]
        let rowids = try catalog.rowids(forIDs: fixture.songs.map(\.id))
        for (song, rowid) in zip(fixture.songs, rowids) { idByRowid[rowid!] = song.id }
        let songs = scope.sourceID.map { source in fixture.songs.filter { $0.sourceID == source } } ?? fixture.songs
        func firstMismatch(_ actual: [String], _ expected: [String]) -> String {
            let mismatch = zip(actual, expected).enumerated().first { $0.element.0 != $0.element.1 }
            return "count \(actual.count)/\(expected.count) first mismatch at \(mismatch?.offset ?? -1): "
                + "catalog \(mismatch?.element.0 ?? "-") vs expected \(mismatch?.element.1 ?? "-")"
        }
        for order in LibrarySongSortOrder.allCases {
            let expected = SongListSnapshotBuilder.build(songs: songs, order: order, sortValues: fixture.sortValues)
            let list = try catalog.songRowList(order: order, scope: scope, includeAggregates: true)
            let actual = list.rowids.map { idByRowid[$0]! }
            if actual != expected.orderedSongIDs {
                Issue.record("seed \(seed) order \(order.rawValue): \(firstMismatch(actual, expected.orderedSongIDs))")
            }
            #expect(list.sections == expected.sectionIndexEntries, "seed \(seed) order \(order.rawValue)")
            #expect(list.aggregates?.count == songs.count, "seed \(seed)")
            #expect(list.aggregates?.playableCount == expected.playableCount, "seed \(seed)")
            let duration = list.aggregates?.totalDuration ?? -1
            #expect(abs(duration - expected.totalDuration) <= max(1e-6, expected.totalDuration * 1e-12), "seed \(seed)")
        }
    }

    @Test("Rows with fully equal keys are ordered by id in both directions, also after a delete and a new insert")
    func idTieBreak() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        // 同名、同艺人、同专辑、同加入时间、同时长;id 故意与写入顺序相反。
        func song(_ index: Int) -> Song {
            Song(id: "z\(9 - index)", title: "Same", albumID: "album", albumTitle: "Album", artistName: "Artist",
                 trackNumber: 1, duration: 200, fileFormat: .flac, filePath: "d\(index)/same.flac", sourceID: "s",
                 dateAdded: Date(timeIntervalSinceReferenceDate: 100))
        }
        let songs = (0..<6).map(song)
        let summary = try catalog.apply(upserts: songs)
        let inserted = Array(summary.insertedRowids)
        #expect(inserted == inserted.sorted())
        let orders: [LibrarySongSortOrder] = [.title, .artist, .album, .dateAddedOldest, .duration, .fileName, .format, .playCount]
        func ids(_ order: LibrarySongSortOrder) throws -> [String] {
            try catalog.songIDs(atRowids: Array(catalog.songRowList(order: order, scope: .everything).rowids)).map { $0 ?? "?" }
        }
        let byID = songs.map(\.id).sorted()
        // 降序时兜底的 id 也倒过来(换方向整份列表正好倒过来);专辑组内永远按曲号与 id 升序。
        func expected(_ order: LibrarySongSortOrder) -> [String] {
            order.isAscending || order.criterion == .album ? byID : byID.reversed()
        }
        for order in orders {
            #expect(try ids(order) == expected(order), "\(order.rawValue)")
            #expect(try ids(order.reversed) == expected(order.reversed), "\(order.reversed.rawValue)")
        }
        // 改一个与排序无关的字段:顺序不变。删掉一首再写回来(行号变到最后):它仍按 id 排在原处。
        var edited = songs[2]
        edited.lyricsFileName = "x.lrc"
        try catalog.apply(upserts: [edited])
        try catalog.apply(upserts: [], deletingIDs: [songs[4].id])
        try catalog.apply(upserts: [songs[4]])
        for order in orders {
            #expect(try ids(order) == expected(order), "\(order.rawValue) after edits")
            #expect(try ids(order.reversed) == expected(order.reversed), "\(order.reversed.rawValue) after edits")
        }
    }

    @Test("All 30 orders match the snapshot builder", arguments: [UInt64(11), 23, 57, 101, 404, 777, 1_234, 9_001])
    func parity(seed: UInt64) throws {
        let fixture = try Self.makeFixture(seed: seed, count: 700)
        try Self.check(fixture, seed: seed)
        try Self.check(fixture, seed: seed, scope: .source("src-smb"))
    }

    /// 页内查找在有并列的排序上:留下的行保持比较器的先后(查找不改顺序,顺序来自排好的列表)。
    @Test("Find keeps the comparator's order on orders with full ties")
    func findOnTiedOrders() throws {
        let fixture = try Self.makeFixture(seed: 31, count: 600)
        let catalog = fixture.temporary.catalog
        let byID = Dictionary(uniqueKeysWithValues: fixture.songs.map { ($0.id, $0) })
        for order in [LibrarySongSortOrder.artist, .artistDescending, .format, .yearDescending, .album, .fileName] {
            let expected = SongListSnapshotBuilder.build(songs: fixture.songs, order: order, sortValues: fixture.sortValues)
            for text in ["testora", "Same", "某首歌"] {
                let query = try #require(LibraryFindPolicy.query(text))
                let found = try catalog.songRowList(catalog.songRowList(order: order, scope: .everything), matching: query)
                let ids = try catalog.songIDs(atRowids: Array(found.rowids)).map { $0 ?? "?" }
                let wanted = expected.orderedSongIDs.filter { byID[$0].map { LibraryFindPolicy.matches(query, song: $0) } ?? false }
                #expect(ids == wanted, "\(order.rawValue) find \(text)")
            }
        }
    }

    /// 「来源」排序两种排名:按源名对 Mac 的排序值(带源名),按源 id 对 iOS 的排序值(空的,比源 id)。
    /// 分节字母跟着同一种名字。两种排名在这份夹具上给出不同的顺序。
    @Test("Source order ranks by name for the Mac sort values and by id for the empty iOS ones")
    func sourceRankings() throws {
        let fixture = try Self.makeFixture(seed: 4_242, count: 600)
        let catalog = fixture.temporary.catalog
        var idByRowid: [Int32: String] = [:]
        for (song, rowid) in zip(fixture.songs, try catalog.rowids(forIDs: fixture.songs.map(\.id))) {
            idByRowid[try #require(rowid)] = song.id
        }
        var ascendingByRanking: [LibrarySongSourceRanking: [String]] = [:]
        for (ranking, sortValues) in [(LibrarySongSourceRanking.name, fixture.sortValues), (.id, SongListSortValues())] {
            let ascending = SongListSnapshotBuilder.build(songs: fixture.songs, order: .source, sortValues: sortValues)
            let descending = SongListSnapshotBuilder.build(songs: fixture.songs, order: .sourceDescending, sortValues: sortValues)
            let up = try catalog.songRowList(order: .source, scope: .everything, sourceRanking: ranking)
            let down = try catalog.songRowList(order: .sourceDescending, scope: .everything, sourceRanking: ranking)
            // 升降都逐行一致(同一个源里的歌键全等,组内按 id 升序)。
            #expect(up.rowids.map { idByRowid[$0] ?? "?" } == ascending.orderedSongIDs, "\(ranking)")
            #expect(down.rowids.map { idByRowid[$0] ?? "?" } == descending.orderedSongIDs, "\(ranking)")
            #expect(up.sections == ascending.sectionIndexEntries, "\(ranking)")
            #expect(down.sections == descending.sectionIndexEntries, "\(ranking)")
            ascendingByRanking[ranking] = ascending.orderedSongIDs
        }
        #expect(ascendingByRanking[.name] != ascendingByRanking[.id], "the two rankings differ on this fixture")
        // 别的排序不看排名:同一份结果。
        let format = try catalog.songRowList(order: .format, scope: .everything)
        #expect(try catalog.songRowList(order: .format, scope: .everything, sourceRanking: .id) == format)
    }

    @Test("Parity holds after incremental edits and deletes")
    func parityAfterEdits() throws {
        let seed: UInt64 = 4_242
        let fixture = try Self.makeFixture(seed: seed, count: 500)
        var rng = CatalogTestRandom(seed: seed &+ 1)
        var songs = fixture.songs
        var deleted: [String] = []
        for index in songs.indices.reversed() where rng.chance(10) {
            deleted.append(songs.remove(at: index).id)
        }
        var edited: [Song] = []
        for index in songs.indices where rng.chance(20) {
            songs[index].title = CatalogSongFactory.text(&rng)
            songs[index].artistName = rng.pick(CatalogSongFactory.artists)
            songs[index].year = CatalogSongFactory.number(&rng, 50)
            edited.append(songs[index])
        }
        try fixture.temporary.catalog.apply(upserts: edited, deletingIDs: deleted)
        let remaining = Set(songs.map(\.id))
        let sortValues = SongListSortValues(
            playCountsBySongID: fixture.sortValues.playCountsBySongID.filter { remaining.contains($0.key) },
            downloadedSongIDs: fixture.sortValues.downloadedSongIDs.intersection(remaining),
            sourceNamesByID: fixture.sortValues.sourceNamesByID,
            fileNameIndexesBySourceID: fixture.sortValues.fileNameIndexesBySourceID
        )
        try Self.check(Fixture(temporary: fixture.temporary, songs: songs, sortValues: sortValues), seed: seed)
    }

    @Test("GRDB 7 registers the localized collations with Foundation semantics")
    func collationSemantics() throws {
        let temporary = try TemporaryCatalog()
        let row = try temporary.catalog.pool.read { db in
            try Row.fetchOne(db, sql: """
                SELECT 'a' < 'B' COLLATE swiftLocalizedCompare,
                       'a' < 'B',
                       'file2' < 'file10' COLLATE swiftLocalizedStandardCompare,
                       'file2' < 'file10' COLLATE swiftLocalizedCompare,
                       ('e' || char(769)) = char(233) COLLATE swiftLocalizedCompare
                """)!
        }
        #expect(row[0] as Int == 1)
        #expect(row[1] as Int == 0)
        #expect(row[2] as Int == 1)
        #expect(row[3] as Int == 0)
        #expect(row[4] as Int == 1)
        #expect(LibraryCatalogSchema.localizedCollation == "swiftLocalizedCompare")
        #expect(LibraryCatalogSchema.localizedStandardCollation == "swiftLocalizedStandardCompare")
        #expect(try temporary.catalog.collationLocaleIdentifier() == Locale.current.identifier)
    }

    @Test("A locale change rebuilds the localized indexes and records the new locale")
    func localeReindex() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("catalog-locale-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("c.sqlite").path
        do {
            let catalog = try LibraryCatalog(path: path, locale: Locale(identifier: "zz_TEST"))
            let stored = try catalog.collationLocaleIdentifier()
            #expect(stored == Locale(identifier: "zz_TEST").identifier)
        }
        let reopened = try LibraryCatalog(path: path, locale: .current)
        let stored = try reopened.collationLocaleIdentifier()
        #expect(stored == Locale.current.identifier)
        // 打开时只拆索引、记成待建,不在打开里重排;后台补建之后索引都回来了。
        #expect(reopened.localizedIndexDropAtOpen?.droppedCount == LibraryCatalogSchema.localizedIndexes.count)
        #expect(try reopened.hasPendingSortIndexes())
        #expect(try reopened.buildPendingSortIndexes())
        #expect(try !reopened.hasPendingSortIndexes())
    }

    @Test("A system update rebuilds the localized indexes, and so does a catalog that never recorded its system")
    func systemVersionReindex() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("catalog-system-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("c.sqlite").path
        let locale = Locale(identifier: "zz_TEST")
        do {
            let catalog = try LibraryCatalog(path: path, locale: locale, systemVersion: "Version 1 (Build A)")
            #expect(try catalog.collationSystemVersion() == "Version 1 (Build A)")
        }
        do {
            // 同一语言、系统升级了:拆掉本地化索引并记下新的系统版本。
            let catalog = try LibraryCatalog(path: path, locale: locale, systemVersion: "Version 2 (Build B)")
            #expect(try catalog.collationSystemVersion() == "Version 2 (Build B)")
            #expect(try catalog.collationLocaleIdentifier() == locale.identifier)
            // 打开只拆索引、记成待建(不在打开里 `REINDEX`):五条本地化索引都不在了(标题的二进制键索引不在其中,没动)。
            #expect(catalog.localizedIndexDropAtOpen?.droppedCount == LibraryCatalogSchema.localizedIndexes.count)
            #expect(try catalog.hasPendingSortIndexes())
            // 旧版建的目录没有这一项:抹掉它,下一次打开当成「系统变过」处理。
            try catalog.pool.write { db in try db.execute(sql: "DELETE FROM catalogMeta WHERE key = 'collationSystem'") }
            #expect(try catalog.collationSystemVersion() == nil)
        }
        let reopened = try LibraryCatalog(path: path, locale: locale, systemVersion: "Version 2 (Build B)")
        #expect(try reopened.collationSystemVersion() == "Version 2 (Build B)")
        // 没记系统版本的旧目录也走同一条路(上一次打开拆的还没补,这次没有可拆的):记成待建,补建之后回到完整。
        #expect(reopened.localizedIndexDropAtOpen?.droppedCount == 0)
        #expect(try reopened.hasPendingSortIndexes())
        #expect(try reopened.buildPendingSortIndexes())
        #expect(try !reopened.hasPendingSortIndexes())
        // 同一个系统再打开:不再拆。
        let again = try LibraryCatalog(path: path, locale: locale, systemVersion: "Version 2 (Build B)")
        #expect(again.localizedIndexDropAtOpen == nil)
    }

    @Test("Indexed orders use their covering index")
    func queryPlans() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        let expectations: [(LibrarySongSortOrder, String)] = [
            (.title, "song_k_title"), (.titleDescending, "song_k_title"),
            (.artist, "song_sort_artist"), (.artistDescending, "song_sort_artist"), (.album, "song_sort_album"),
            (.dateAdded, "song_sort_dateAdded"), (.dateAddedOldest, "song_sort_dateAdded"),
            (.fileName, "song_sort_fileName"), (.fileNameDescending, "song_sort_fileName"),
            (.albumDescending, "song_sort_album"),
        ]
        for (order, index) in expectations {
            let plan = LibraryCatalogSongSort.plan(for: order, sourceRank: "0")
            let detail = try catalog.pool.read { db in
                try Row.fetchAll(db, sql: """
                    EXPLAIN QUERY PLAN SELECT s.rowid FROM song AS s \(plan.joins)
                    WHERE s.kind = 0 AND s.sourceKey NOT IN (SELECT key FROM source WHERE enabled = 0)
                    ORDER BY \(plan.orderBy)
                    """).map { $0["detail"] as String }.joined(separator: " | ")
            }
            #expect(detail.contains("COVERING INDEX \(index)"), "\(order.rawValue): \(detail)")
            // 升降都直接扫索引(降序倒着扫),不要临时排序。
            #expect(!detail.contains("TEMP B-TREE"), "\(order.rawValue): \(detail)")
        }
    }
}
