import Foundation
import GRDB
import Testing
@testable import PrimuseKit

/// T1:键完全相等的组在目录上按 id 排(`LibraryCatalogSongSort+Ties.swift`)。两种取 id 的办法(按行号点查、
/// 走一遍 id 索引)给出同一份列表;判并列的各列口径与比较器一致;读并列的列与走 id 索引都不回表。
@Suite("Library catalog sort ties", .serialized)
struct LibraryCatalogSortTieTests {
    @Test("Point reads and the id index scan give the same lists, equal to the comparator", arguments: [UInt64(5), 77, 2_026])
    func strategiesAgree(seed: UInt64) throws {
        let fixture = try LibraryCatalogSortParityTests.makeFixture(seed: seed, count: 500)
        let catalog = fixture.temporary.catalog
        var idByRowid: [Int32: String] = [:]
        for (song, rowid) in zip(fixture.songs, try catalog.rowids(forIDs: fixture.songs.map(\.id))) {
            idByRowid[try #require(rowid)] = song.id
        }
        var sawScan = false
        var sawNonASCIIGroup = false
        for order in LibrarySongSortOrder.allCases {
            let expected = SongListSnapshotBuilder.build(songs: fixture.songs, order: order, sortValues: fixture.sortValues)
            var lists: [LibraryRowList] = []
            for strategy in [LibrarySongTieOrder.Strategy.pointReads, .idIndexScan, .automatic] {
                let (list, ties) = try catalog.buildSongRowList(
                    order: order, scope: .everything, includeAggregates: false, sourceRanking: .name, tieStrategy: strategy
                )
                #expect(list.rowids.map { idByRowid[$0] ?? "?" } == expected.orderedSongIDs, "\(order.rawValue) \(strategy)")
                #expect(list.sections == expected.sectionIndexEntries, "\(order.rawValue) \(strategy)")
                if strategy == .idIndexScan { #expect(ties.usedIDIndexScan || ties.groups == 0) }
                if strategy == .pointReads { #expect(!ties.usedIDIndexScan) }
                if ties.usedIDIndexScan { sawScan = true }
                lists.append(list)
            }
            #expect(lists.allSatisfy { $0.rowids == lists[0].rowids }, "\(order.rawValue)")
            // 夹具里有非 NFC 的 id(组合字符):字节先后与 Swift 的先后不同,id 索引那条路要把这样的组重排。
            let tiedIDs = Set(expected.orderedSongIDs.filter { $0.unicodeScalars.contains { $0.value == 0x301 } })
            if !tiedIDs.isEmpty { sawNonASCIIGroup = true }
        }
        #expect(sawScan)
        #expect(sawNonASCIIGroup)
    }

    @Test("Big groups take the id index scan, a few tied rows take point reads")
    func automaticStrategy() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        // 400 首:同一位艺人,标题只有两首相同。
        let songs = (0..<400).map { index in
            Song(id: String(format: "id-%04d", (index * 7_919) % 400), title: index < 2 ? "Twin" : "Title \(index)",
                 artistName: "Ada", duration: 100, fileFormat: .flac, filePath: "a/\(index).flac", sourceID: "s")
        }
        try catalog.apply(upserts: songs)
        let artist = try catalog.buildSongRowList(order: .artist, scope: .everything, includeAggregates: false, sourceRanking: .name)
        #expect(artist.ties == .init(groups: 1, tiedRows: 400, usedIDIndexScan: true))
        let title = try catalog.buildSongRowList(order: .title, scope: .everything, includeAggregates: false, sourceRanking: .name)
        #expect(title.ties == .init(groups: 1, tiedRows: 2, usedIDIndexScan: false))
        let ids = try catalog.songIDs(atRowids: Array(artist.list.rowids)).map { $0 ?? "?" }
        #expect(ids == songs.map(\.id).sorted())
    }

    /// 判并列的口径:`localizedCompare` 判等而字节不同的(全角、可忽略字符、组合字符)算同一组;大小写不同的不算。
    /// `localizedStandardCompare` 带强制定序,字节不同就不等(大小写、补零、组合字符的两种写法都分得开)——
    /// 文件名与专辑内标题按字节判并列,靠的就是这一条。
    @Test("Tie comparisons follow the collations")
    func comparisons() {
        #expect("Ｔｅｓｔｏｒａ".localizedCompare("Testora") == .orderedSame)
        #expect("Te\u{1}stora".localizedCompare("Testora") == .orderedSame)
        #expect("e\u{301}".localizedCompare("\u{E9}") == .orderedSame)
        #expect("testora".localizedCompare("Testora") != .orderedSame)
        for (lhs, rhs) in [
            ("01 Intro.flac", "01 intro.flac"), ("01 Intro.flac", "1 Intro.flac"), ("e\u{301}", "\u{E9}"),
            ("Ａ", "A"), ("a\u{1}b", "ab"), ("a b", "a  b"), ("abc", "abc\u{200B}"), ("某首歌", "某首歌 "),
        ] {
            #expect(lhs.localizedStandardCompare(rhs) != .orderedSame, "\(lhs.debugDescription) vs \(rhs.debugDescription)")
        }
    }

    /// 读并列的列不回表(都在各自的覆盖索引里),降序照旧倒着扫同一条索引;id 索引那一遍也只读索引。
    @Test("Tie columns and the id index scan stay index-only")
    func queryPlans() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        let expectations: [(LibrarySongSortOrder, String)] = [
            (.title, "song_k_title"), (.titleDescending, "song_k_title"),
            (.artist, "song_sort_artist"), (.artistDescending, "song_sort_artist"),
            (.album, "song_sort_album"), (.albumDescending, "song_sort_album"),
            (.dateAdded, "song_sort_dateAdded"), (.dateAddedOldest, "song_sort_dateAdded"),
            (.fileName, "song_sort_fileName"), (.fileNameDescending, "song_sort_fileName"),
        ]
        for (order, index) in expectations {
            let plan = LibraryCatalogSongSort.plan(for: order, sourceRank: "0")
            let select = LibraryCatalogSongSort.selectSQL(
                order: order, plan: plan,
                whereSQL: "s.kind = 0 AND s.sourceKey NOT IN (SELECT key FROM source WHERE enabled = 0)"
            )
            let detail = try catalog.pool.read { db in
                try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN \(select)").map { $0["detail"] as String }.joined(separator: " | ")
            }
            #expect(detail.contains("COVERING INDEX \(index)"), "\(order.rawValue): \(detail)")
            #expect(!detail.contains("TEMP B-TREE"), "\(order.rawValue): \(detail)")
        }
        let scan = try catalog.pool.read { db in
            try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN SELECT rowid, id FROM song ORDER BY id")
                .map { $0["detail"] as String }.joined(separator: " | ")
        }
        #expect(scan.contains("COVERING INDEX song_id"), "\(scan)")
        #expect(!scan.contains("TEMP B-TREE"), "\(scan)")
    }

    /// 整份行号一次给全;按页切(页界落在组中间)拼起来就是整份,不重不漏,两次排出的一样。
    @Test("Pages cut inside tie groups neither repeat nor skip rows")
    func pagesInsideTieGroups() throws {
        let fixture = try LibraryCatalogSortParityTests.makeFixture(seed: 404, count: 400)
        let catalog = fixture.temporary.catalog
        for order in [LibrarySongSortOrder.artist, .formatDescending, .year, .albumDescending] {
            let list = try catalog.songRowList(order: order, scope: .everything)
            let again = try catalog.buildSongRowList(
                order: order, scope: .everything, includeAggregates: false, sourceRanking: .name
            ).list
            #expect(again.rowids == list.rowids)
            var paged: [Int32] = []
            var start = 0
            while start < list.count {
                let end = min(list.count, start + 7)
                paged.append(contentsOf: list.page(start..<end))
                start = end
            }
            #expect(paged == Array(list.rowids), "\(order.rawValue)")
            #expect(Set(paged).count == paged.count, "\(order.rawValue)")
        }
    }
}
