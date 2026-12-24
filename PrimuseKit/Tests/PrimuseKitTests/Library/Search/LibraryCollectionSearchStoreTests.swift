import Foundation
import GRDB
import SQLite3
import Testing
@testable import PrimuseKit

/// 用内存版对照搜索结果、名单准备次数和候选数，包括先查字面、再补拼音、再用已有索引查找。
@Suite("Album and artist search text in the search database", .serialized)
struct LibraryCollectionSearchStoreTests {
    @Test("An album-only credit is searchable by pinyin without another catalog pass")
    func albumCreditPinyin() throws {
        let fixture = try TemporaryCatalog()
        let catalog = fixture.catalog
        let song = Song(id: "song", title: "Synthetic", albumTitle: "Static", artistName: "Blue Night",
                        albumArtistName: "陈星河", fileFormat: .flac, filePath: "/song.flac", sourceID: "a")
        try catalog.apply(upserts: [song])
        let names = try catalog.searchArtistNames(after: 0)
        let credit = try #require(names.first { $0.name == "陈星河" })
        #expect(try catalog.visibleArtist(id: credit.id) == nil)
        #expect(try catalog.visibleAlbumArtist(id: credit.id)?.songCount == 1)

        for includeAlbums in [false, true] {
            let store = try LibraryCollectionSearchStore.temporary()
            var artistReads = 0
            func search(_ query: String, pinyin: Bool = true) throws -> LibraryCollectionSearchStore.RowsOutput {
                try store.searchRows(
                    query: query, generation: 1, includeAlbums: includeAlbums,
                    albumRows: { page in
                        #expect(includeAlbums)
                        return page == 0 ? [.init(id: "album", text: "Static", secondary: credit.name)] : []
                    },
                    artistRows: { page in
                        guard page == 0 else { return [] }
                        artistReads += 1
                        return names.map { .init(id: $0.id, text: $0.name) }
                    }, includePinyin: pinyin
                )
            }
            #expect(try search("陈星河").artistIDs == [credit.id])
            #expect(try search("chenxinghe", pinyin: false).artistIDs.isEmpty)
            let expanded = try search("chenxinghe")
            #expect(expanded.albumIDs == (includeAlbums ? ["album"] : []))
            #expect(expanded.artistIDs == [credit.id])
            #expect(try search("Chen Xing He").artistIDs == [credit.id])
            #expect(try search("cxh").artistIDs == [credit.id])
            #expect(try search("bn").artistIDs.isEmpty)
            #expect(artistReads == 1)
        }
    }

    @Test("Cancelled pinyin expansion can retry across batches and reuses the warm artist index")
    func artistPinyinExpansion() throws {
        let database = try DatabaseQueue()
        try database.write { try LibraryCollectionSearchStore.createTables(in: $0) }
        let store = LibraryCollectionSearchStore(writer: database)
        func writes() throws -> Int {
            try database.read { try Int.fetchOne($0, sql: "SELECT total_changes()") ?? 0 }
        }
        let artists = [Artist(id: "start", name: "陈星河")]
            + (0..<LibraryScale.importBatchSize).map { Artist(id: "other\($0)", name: "Echo") }
            + [Artist(id: "end", name: "林沐风")]
        #expect(try store.search(query: "linmufeng", albums: [], artists: artists, includePinyin: false).artists.isEmpty)
        var checks = 0
        let cancelled = try store.search(query: "linmufeng", albums: [], artists: artists, isCancelled: {
            checks += 1
            return checks > 10
        })
        #expect(cancelled.artists.isEmpty)
        #expect(try store.search(query: "cxh", albums: [], artists: artists, includePinyin: false).artists.isEmpty)
        let expanded = try store.search(query: "linmufeng", albums: [], artists: artists)
        #expect(expanded.artists.map(\.id) == ["end"])
        let after = try writes()
        #expect(try store.search(query: "cxh", albums: [], artists: artists).artists.map(\.id) == ["start"])
        #expect(try store.search(query: "lmf", albums: [], artists: artists, includePinyin: false).artists.map(\.id) == ["end"])
        #expect(try writes() == after)
    }

    @Test("Compact artist queries preserve punctuation and work without the album section")
    func compactArtistSearch() throws {
        let store = try LibraryCollectionSearchStore.temporary()
        let rows = try LibraryCollectionSearchStore.temporary()
        let artists = [Artist(id: "a", name: "JJ Lin"), Artist(id: "b", name: "JJ-Lin")]
        for query in ["jjlin", "JJ Lin", "jj   lin"] {
            for semantic in [false, true] {
                let results = try store.search(query: query, albums: [], artists: artists, semanticArtists: semantic)
                let ids = try rows.searchRows(
                    query: query, generation: 1, includeAlbums: false,
                    albumRows: { _ in Issue.record("Album section disabled"); return [] },
                    artistRows: { $0 == 0 ? artists.map { .init(id: $0.id, text: $0.name) } : [] },
                    semanticArtists: semantic
                )
                #expect(ids.artistIDs == results.artists.map(\.id))
                #expect(ids.artistIDs == (semantic && query.contains(" ") ? ["a", "b"] : ["a"]))
            }
        }
    }

    static let titles = [
        "灯塔夜", "灯塔夜 ", "晚风", "Moonlight", "moonlight", "Café live", "Cafe\u{301} live", "Other", "dty live",
        "Paper, Salt & Glass", "XY/ZW", "陈试声精选", "Ünïcode", "独立专辑名称", "Ångström", "第一季", "1999", "",
    ]
    static let artists = [
        "陈试声", "陳試聲", "Artist", "Someone", "Else", "Paper, Salt & Glass", "Café", "Cafe\u{301}", "XY/ZW",
        "Testora", "testora", "", "王样例 / 孙示英", "Ólöf Testdóttir",
    ]
    static let queries = [
        "灯塔", "dengtaye", "dty", "chenshisheng", "css", "mnlt", "cafe", "café", "unmatched", "&", "salt", "glass paper",
        "陈试声", "  ", "xy/zw", "XY", "moon light", "1999", "o", "e", "第一", "dyj", "Ångström", "angstrom",
    ]

    static func albums(_ rng: inout CatalogTestRandom, count: Int, round: Int) -> [Album] {
        (0..<count).map { index in
            let title = rng.chance(15) ? "Fresh \(round)-\(index) \(rng.pick(titles))" : rng.pick(titles)
            return Album(id: rng.chance(10) ? "dup-\(index % 4)" : "a\(round)-\(index)", title: title,
                         artistName: rng.maybe(80) { $0.pick(artists) })
        }
    }

    static func artists(_ rng: inout CatalogTestRandom, count: Int, round: Int) -> [Artist] {
        (0..<count).map { index in
            Artist(id: "r\(round)-\(index)", name: rng.chance(15) ? "New \(round)-\(index)" : rng.pick(artists))
        }
    }

    @Test("Random query sequences give the same results as the in-memory index", arguments: Array(UInt64(1)...UInt64(10)))
    func sequencesMatch(seed: UInt64) throws {
        var rng = CatalogTestRandom(seed: seed)
        let reference = ReferenceCollectionSearchIndex()
        let store = try LibraryCollectionSearchStore.temporary()
        var albums = Self.albums(&rng, count: rng.int(0...40), round: 0)
        var artists = Self.artists(&rng, count: rng.int(0...25), round: 0)
        for step in 0..<120 {
            if rng.chance(12) { albums = Self.albums(&rng, count: rng.int(0...60), round: step) }
            if rng.chance(10) { artists = Self.artists(&rng, count: rng.int(0...40), round: step) }
            let query = rng.pick(Self.queries)
            let includePinyin = rng.chance(60)
            let semantic = rng.chance(30)
            let related: [Album] = rng.chance(30)
                ? (0..<rng.int(0...5)).map { _ in
                    rng.chance(50) && !albums.isEmpty ? rng.pick(albums) : Album(id: "gone-\(rng.int(0...3))", title: "Gone")
                }
                : []
            let expected = reference.search(query: query, albums: albums, artists: artists, relatedAlbums: related,
                                            semanticArtists: semantic, includePinyin: includePinyin)
            let actual = try store.search(query: query, albums: albums, artists: artists, relatedAlbums: related,
                                          semanticArtists: semantic, includePinyin: includePinyin)
            let context = "seed \(seed) step \(step) query \(query) pinyin \(includePinyin)"
            #expect(actual.albums.map(\.id) == expected.albums.map(\.id), "\(context): albums")
            #expect(actual.artists.map(\.id) == expected.artists.map(\.id), "\(context): artists")
            #expect(store.preparationCount == reference.preparationCount, "\(context): preparations")
            #expect(store.lastAlbumCandidateCount == reference.lastAlbumCandidateCount, "\(context): candidates")
        }
    }

    @Test("Rows from the catalog give the same ids in the same order as the arrays", arguments: Array(UInt64(1)...UInt64(8)))
    func rowsMatchArrays(seed: UInt64) throws {
        var rng = CatalogTestRandom(seed: seed &+ 100)
        let arrays = try LibraryCollectionSearchStore.temporary()
        let rows = try LibraryCollectionSearchStore.temporary()
        var albums = Self.albums(&rng, count: rng.int(0...40), round: 0)
        var artists = Self.artists(&rng, count: rng.int(0...25), round: 0)
        var generation: Int64 = 0
        func chunks<T>(_ values: [T], _ make: @escaping (T) -> LibraryCollectionSearchStore.CollectionRow)
            -> (Int) -> [LibraryCollectionSearchStore.CollectionRow] {
            { chunk in Array(values.dropFirst(chunk * 7).prefix(7)).map(make) }
        }
        for step in 0..<120 {
            if rng.chance(12) { albums = Self.albums(&rng, count: rng.int(0...60), round: step); generation += 1 }
            if rng.chance(10) { artists = Self.artists(&rng, count: rng.int(0...40), round: step); generation += 1 }
            let query = rng.pick(Self.queries)
            let includePinyin = rng.chance(60)
            let semantic = rng.chance(30)
            let related: [Album] = rng.chance(30)
                ? (0..<rng.int(0...5)).map { _ in
                    rng.chance(50) && !albums.isEmpty ? rng.pick(albums) : Album(id: "gone-\(rng.int(0...3))", title: "Gone")
                }
                : []
            let expected = try arrays.search(query: query, albums: albums, artists: artists, relatedAlbums: related,
                                             semanticArtists: semantic, includePinyin: includePinyin)
            let actual = try rows.searchRows(
                query: query, generation: generation,
                albumRows: chunks(albums) { .init(id: $0.id, text: $0.title, secondary: $0.artistName ?? "") },
                artistRows: chunks(artists) { .init(id: $0.id, text: $0.name) },
                relatedAlbumIDs: related.map(\.id), semanticArtists: semantic, includePinyin: includePinyin
            )
            let context = "seed \(seed) step \(step) query \(query) pinyin \(includePinyin)"
            #expect(actual.albumIDs == expected.albums.map(\.id), "\(context): albums")
            #expect(actual.artistIDs == expected.artists.map(\.id), "\(context): artists")
        }
    }

    @Test("Rebuilding arrays with the same searchable fields does not rewrite them")
    func equivalentCollections() throws {
        let database = try DatabaseQueue()
        try database.write { try LibraryCollectionSearchStore.createTables(in: $0) }
        let store = LibraryCollectionSearchStore(writer: database)
        func changes() throws -> Int {
            try database.read { try Int.fetchOne($0, sql: "SELECT total_changes()") ?? 0 }
        }
        func search(_ suffix: String) throws -> LibraryCollectionSearchStore.Output {
            let albums = (0..<100).map { Album(id: "a\($0)", title: "Cloud \($0)") }
            let artists = (0..<20).map { Artist(id: "r\($0)\(suffix)", name: "Cloud \($0)") }
            return try store.search(query: "Cloud", albums: albums, artists: artists, includePinyin: false)
        }
        let first = try search("")
        let before = try changes()
        let second = try search("-new")
        #expect(first.albums.count == 100)
        #expect(second.albums.map(\.id) == first.albums.map(\.id))
        #expect(second.artists.count == 20 && second.artists.allSatisfy { $0.id.hasSuffix("-new") })
        let written = try changes() - before
        #expect(written == 0)
    }

    @Test("Cancelling artist preparation must not commit the replacement albums")
    func cancelledArtistPreparation() throws {
        let store = try LibraryCollectionSearchStore.temporary()
        let original = [Album(id: "original", title: "Cloud")]
        let artists = [Artist(id: "r", name: "Cloud")]
        _ = try store.search(query: "Cloud", albums: original, artists: artists)
        let before = store.preparationCount
        var checks = 0
        let cancelled = try store.search(query: "Cloud", albums: [Album(id: "x", title: "Cloud")],
            artists: [Artist(id: "new", name: "Cloud")], isCancelled: {
                checks += 1
                return checks >= 3
            })
        #expect(cancelled.albums.isEmpty && cancelled.artists.isEmpty)
        let previous = try store.search(query: "Cloud", albums: original, artists: artists)
        #expect(previous.albums.map(\.id) == ["original"])
        #expect(store.preparationCount == before)
    }

    @Test("Switching search scope keeps hidden rows and only refreshes stale visible sections")
    func scopeSwitches() throws {
        typealias Item = LibraryCollectionSearchStore.CollectionRow
        let database = try DatabaseQueue()
        try database.write { try LibraryCollectionSearchStore.createTables(in: $0) }
        let store = LibraryCollectionSearchStore(writer: database)
        var albums = [Item(id: "a", text: "Light"), Item(id: "related", text: "Mist")]
        var artists = [Item(id: "r", text: "Light")]
        var reads = [0, 0]
        func search(_ revision: Int64, _ listsAlbums: Bool, _ listsArtists: Bool) throws -> LibraryCollectionSearchStore.RowsOutput {
            try store.searchRows(query: "Light", generation: revision, includeAlbums: listsAlbums, includeArtists: listsArtists,
                albumRows: { reads[0] += 1; return $0 == 0 ? albums : [] },
                artistRows: { reads[1] += 1; return $0 == 0 ? artists : [] },
                relatedAlbumIDs: ["related"], includePinyin: false)
        }
        func changes() throws -> Int {
            try database.read { try Int.fetchOne($0, sql: "SELECT total_changes()") ?? 0 }
        }
        let both = try search(1, true, true)
        let written = try changes()
        reads = [0, 0]
        #expect(try search(1, false, true) == .init(albumIDs: [], artistIDs: ["r"]))
        #expect(try search(1, true, false) == .init(albumIDs: ["a", "related"], artistIDs: []))
        #expect(try search(1, true, true) == both)
        #expect(reads == [0, 0])
        #expect(try changes() == written)
        albums = []
        artists = [Item(id: "next", text: "Light")]
        #expect(try search(2, false, true).artistIDs == ["next"])
        #expect(reads[0] == 0)
        let previousReads = reads[1]
        #expect(try search(2, true, true) == .init(albumIDs: [], artistIDs: ["next"]))
        #expect(reads[0] > 0 && reads[1] == previousReads)
    }

    @Test("Catalog edits outside collection search do not rewrite album or artist rows")
    func incrementalRows() throws {
        typealias Item = LibraryCollectionSearchStore.CollectionRow
        let database = try DatabaseQueue()
        try database.write { try LibraryCollectionSearchStore.createTables(in: $0) }
        let store = LibraryCollectionSearchStore(writer: database)
        func changes() throws -> Int {
            try database.read { try Int.fetchOne($0, sql: "SELECT total_changes()") ?? 0 }
        }
        var albums = (0..<80).map { Item(id: "a\($0)", text: "Cloud \($0)", secondary: "Band") }
        var artists = [Item(id: "r0", text: "Cloud Band"), Item(id: "r1", text: "Cloud Choir")]
        func search(_ revision: Int64) throws -> LibraryCollectionSearchStore.RowsOutput {
            try store.searchRows(query: "Cloud", generation: revision,
                albumRows: { Array(albums.dropFirst($0 * 7).prefix(7)) },
                artistRows: { $0 == 0 ? artists : [] }, includePinyin: false)
        }
        let initial = try search(1)
        let written = try changes()
        #expect(written > 0)
        let same = try search(2)
        #expect(same.albumIDs == initial.albumIDs)
        #expect(same.artistIDs == initial.artistIDs)
        #expect(try changes() == written)
        albums[10] = Item(id: "new", text: "Cloud 10", secondary: "Band")
        albums.removeLast()
        artists.removeFirst()
        let update = try search(3)
        #expect(update.albumIDs.count == 79)
        #expect(update.albumIDs.contains("new"))
        #expect(!update.albumIDs.contains("a10") && !update.albumIDs.contains("a79"))
        #expect(update.artistIDs == ["r1"])
        #expect(try changes() - written <= 8)
    }

    @Test("An interrupted artist pass keeps the last complete collection searchable")
    func cancellationPreservesGeneration() throws {
        let store = try LibraryCollectionSearchStore.temporary()
        let old = try store.searchRows(query: "cloud", generation: 1,
            albumRows: { $0 == 0 ? [.init(id: "first", text: "Cloud")] : [] },
            artistRows: { $0 == 0 ? [.init(id: "artist", text: "Cloud")] : [] })
        let cancelled = try store.searchRows(query: "rain", generation: 2,
            albumRows: { $0 == 0 ? [.init(id: "next", text: "Rain")] : [] },
            artistRows: { _ in throw CancellationError() })
        #expect(cancelled.albumIDs.isEmpty)
        let restored = try store.searchRows(query: "cloud", generation: 1,
            albumRows: { _ in Issue.record("reloaded committed albums"); return [] },
            artistRows: { _ in Issue.record("reloaded committed artists"); return [] })
        #expect(restored.albumIDs == old.albumIDs)
        #expect(restored.artistIDs == old.artistIDs)
    }

    @Test("A search cancelled in the middle of a large collection keeps what it prepared and continues from there")
    func cancelledPreparationContinues() throws {
        typealias Item = LibraryCollectionSearchStore.CollectionRow
        let database = try DatabaseQueue()
        try database.write { try LibraryCollectionSearchStore.createTables(in: $0) }
        let store = LibraryCollectionSearchStore(
            writer: database, limits: CollectionSearchTransactionLimits(rows: 40, newTexts: 40)
        )
        let albums = (0..<500).map { Item(id: "a\($0)", text: "Cloud Album \($0)", secondary: "Band \($0 % 9)") }
        let artists = (0..<300).map { Item(id: "r\($0)", text: "Cloud Singer \($0)") }
        var albumChunks: [Int] = []
        var artistChunks: [Int] = []
        func search(_ generation: Int64, checks limit: Int = .max) throws -> LibraryCollectionSearchStore.RowsOutput {
            var checks = 0
            return try store.searchRows(
                query: "Cloud", generation: generation,
                albumRows: { albumChunks.append($0); return Array(albums.dropFirst($0 * 50).prefix(50)) },
                artistRows: { artistChunks.append($0); return Array(artists.dropFirst($0 * 50).prefix(50)) },
                includePinyin: false, isCancelled: { checks += 1; return checks > limit }
            )
        }
        func preparedTexts() throws -> Int {
            try database.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM collectionSearchTextVersion") ?? 0 }
        }
        // 每敲一个字就取消一次:专辑排到一半、专辑排完艺人排到一半。
        #expect(try search(1, checks: 250).albumIDs.isEmpty)
        let afterFirst = try preparedTexts()
        #expect(afterFirst >= 200, "the finished transactions stay")
        #expect(albumChunks.max() ?? 0 >= 4)
        albumChunks = []
        #expect(try search(1, checks: 400).albumIDs.isEmpty)
        #expect(albumChunks.min() ?? 0 >= 4, "the finished chunks are not read again")
        #expect(try preparedTexts() > afterFirst)
        #expect(!artistChunks.isEmpty)
        albumChunks = []
        artistChunks = []
        let finished = try search(1)
        #expect(albumChunks.isEmpty, "the finished albums are not read again")
        #expect(artistChunks.min() ?? 0 > 0)
        #expect(finished.albumIDs.count == 500 && finished.artistIDs.count == 300)
        #expect(try preparedTexts() == 500 + 9 + 300)
        let reference = try LibraryCollectionSearchStore.temporary().searchRows(
            query: "Cloud", generation: 1, albumRows: { $0 == 0 ? albums : [] }, artistRows: { $0 == 0 ? artists : [] },
            includePinyin: false
        )
        #expect(finished == reference)
        // 排好的这一代不再读;换一代从头读一遍,没变的文本不再预处理。
        albumChunks = []
        artistChunks = []
        #expect(try search(1) == reference)
        #expect(albumChunks.isEmpty && artistChunks.isEmpty)
        #expect(try search(2) == reference)
        #expect(albumChunks.min() == 0 && artistChunks.min() == 0)
        #expect(try preparedTexts() == 500 + 9 + 300)
    }

    @Test("Small transactions with random cancellations give the same ids as one transaction", arguments: Array(UInt64(1)...UInt64(8)))
    func smallTransactionsMatch(seed: UInt64) throws {
        var rng = CatalogTestRandom(seed: seed &+ 900)
        let whole = try LibraryCollectionSearchStore.temporary()
        let database = try DatabaseQueue()
        try database.write { try LibraryCollectionSearchStore.createTables(in: $0) }
        let sliced = LibraryCollectionSearchStore(
            writer: database, limits: CollectionSearchTransactionLimits(rows: rng.int(1...9), newTexts: rng.int(1...9), growth: rng.int(1...4))
        )
        var albums = Self.albums(&rng, count: rng.int(0...40), round: 0)
        var artists = Self.artists(&rng, count: rng.int(0...25), round: 0)
        var generation: Int64 = 0
        for step in 0..<100 {
            if rng.chance(15) { albums = Self.albums(&rng, count: rng.int(0...60), round: step); generation += 1 }
            if rng.chance(15) { artists = Self.artists(&rng, count: rng.int(0...40), round: step); generation += 1 }
            let query = rng.pick(Self.queries)
            let includePinyin = rng.chance(60)
            let includeAlbums = rng.chance(80)
            func search(_ store: LibraryCollectionSearchStore, checks limit: Int = .max) throws -> LibraryCollectionSearchStore.RowsOutput {
                var checks = 0
                return try store.searchRows(
                    query: query, generation: generation, includeAlbums: includeAlbums,
                    albumRows: { chunk in
                        albums.dropFirst(chunk * 7).prefix(7).map { .init(id: $0.id, text: $0.title, secondary: $0.artistName ?? "") }
                    },
                    artistRows: { chunk in artists.dropFirst(chunk * 7).prefix(7).map { .init(id: $0.id, text: $0.name) } },
                    includePinyin: includePinyin, isCancelled: { checks += 1; return checks > limit }
                )
            }
            for _ in 0..<rng.int(0...3) { _ = try search(sliced, checks: rng.int(1...60)) }
            let expected = try search(whole)
            #expect(try search(sliced) == expected, "seed \(seed) step \(step) query \(query) pinyin \(includePinyin)")
        }
    }

    /// 事务切得碎、页缓存又小时,倒排和备忘的同一页要写很多遍:12,000 段文本,一千段一个事务、默认 2 MB 缓存时写出的页是库的 5.5 倍,
    /// 只改其中一样也在 2.6 倍以上;现在 1.3 倍。
    @Test("Preparing a large collection writes each database page about once")
    func preparationWritesFewPages() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("collection-writes-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let pool = try DatabasePool(path: directory.appendingPathComponent("search.sqlite").path)
        defer { try? pool.close() }
        try pool.write { try LibraryCollectionSearchStore.createTables(in: $0) }
        /// 写连接从上次问到现在写出去的页数,和它现在的页缓存大小。
        func writerState() throws -> (pages: Int, cacheSize: Int) {
            try pool.writeWithoutTransaction { db in
                var pages: Int32 = 0
                var peak: Int32 = 0
                sqlite3_db_status(db.sqliteConnection, SQLITE_DBSTATUS_CACHE_WRITE, &pages, &peak, 1)
                return (Int(pages), try Int.fetchOne(db, sql: "PRAGMA cache_size") ?? 0)
            }
        }
        var rng = CatalogTestRandom(seed: 41)
        let syllables = ["ba", "lo", "mi", "ter", "an", "so", "ri", "ne", "ka", "du", "el", "va", "sho", "tin", "gra", "pe"]
        let rows = (0..<12_000).map { index -> LibraryCollectionSearchStore.CollectionRow in
            var name = ""
            if rng.chance(50) {
                for _ in 0..<rng.int(2...9) {
                    let common = rng.int(0...5_999)
                    let offset = rng.int(0...common)
                    name.unicodeScalars.append(Unicode.Scalar(UInt32(0x4E00 + offset)) ?? "a")
                }
            } else {
                for _ in 0..<rng.int(2...8) { name += rng.pick(syllables) + (rng.chance(30) ? " " : "") }
            }
            return .init(id: String(rng.next(), radix: 16), text: "\(name) \(index)", secondary: "Band \(index % 7)")
        }
        let before = try writerState()
        let store = LibraryCollectionSearchStore.catalog(writer: pool)
        let chunk = LibraryScale.maxMaterializedRows
        let output = try store.searchRows(
            query: "band 3", generation: 1, albumRows: { Array(rows.dropFirst($0 * chunk).prefix(chunk)) },
            artistRows: { _ in [] }, includePinyin: false
        )
        #expect(output.albumIDs.count >= rows.count / 7)
        let after = try writerState()
        let databasePages = try pool.read { try Int.fetchOne($0, sql: "PRAGMA page_count") ?? 0 }
        #expect(databasePages > 2_000)
        #expect(after.pages < databasePages * 2, "\(after.pages) pages written for a database of \(databasePages)")
        #expect(after.cacheSize == before.cacheSize, "the larger page cache is only for the preparation")
    }

    @Test("Asking for pinyin does not lay the rows out again when every text already has it")
    func pinyinAlreadyPrepared() throws {
        typealias Item = LibraryCollectionSearchStore.CollectionRow
        let store = try LibraryCollectionSearchStore.temporary()
        var albumReads = 0
        func search(_ query: String, _ generation: Int64, pinyin: Bool) throws -> [String] {
            try store.searchRows(
                query: query, generation: generation,
                albumRows: { chunk in
                    albumReads += 1
                    return chunk == 0 ? [Item(id: "lamp", text: "灯塔夜"), Item(id: "live", text: "Night Live")] : []
                },
                artistRows: { _ in [] }, includePinyin: pinyin
            ).albumIDs
        }
        #expect(try search("dty", 1, pinyin: false).isEmpty)
        #expect(try search("dty", 1, pinyin: true) == ["lamp"])
        albumReads = 0
        _ = try search("night", 2, pinyin: false)
        let oncePerGeneration = albumReads
        #expect(try search("dty", 2, pinyin: true) == ["lamp"])
        #expect(albumReads == oncePerGeneration)
    }

    @Test("The catalog's search text is kept across launches and not prepared again")
    func catalogRowsSurviveARelaunch() throws {
        typealias Item = LibraryCollectionSearchStore.CollectionRow
        let database = try DatabaseQueue()
        try database.write { try LibraryCollectionSearchStore.createTables(in: $0) }
        func changes() throws -> Int {
            try database.read { try Int.fetchOne($0, sql: "SELECT total_changes()") ?? 0 }
        }
        var albums = (0..<60).map { Item(id: "a\($0)", text: "灯塔夜 \($0)", secondary: "Paper Boats") }
        func search(_ store: LibraryCollectionSearchStore, _ query: String) throws -> LibraryCollectionSearchStore.RowsOutput {
            try store.searchRows(
                query: query, generation: 1, albumRows: { $0 == 0 ? albums : [] },
                artistRows: { $0 == 0 ? [Item(id: "r0", text: "灯塔合唱团"), Item(id: "r1", text: "Paper Boats")] : [] }
            )
        }
        var first: LibraryCollectionSearchStore.RowsOutput?
        do {
            let store = LibraryCollectionSearchStore.catalog(writer: database)
            first = try search(store, "dengta")
        }
        // 实例没了、下次启动打开搜索库:都不删这一份。
        try LibraryCollectionSearchStore.removeLeftoverRows(in: database)
        let written = try changes()
        let relaunched = LibraryCollectionSearchStore.catalog(writer: database)
        let second = try search(relaunched, "dengta")
        #expect(second == first)
        #expect(second.albumIDs.count == 60 && second.artistIDs == ["r0"])
        #expect(try changes() == written, "nothing is transliterated or written again")
        // 名字变了的照样跟上。
        albums[3] = Item(id: "a3", text: "Glass Paper", secondary: "Paper Boats")
        let third = LibraryCollectionSearchStore.catalog(writer: database)
        #expect(try search(third, "dengta").albumIDs.count == 59)
        #expect(try search(third, "glass").albumIDs == ["a3"])
    }

    @Test("Opening the search database drops the rows of earlier instances and keeps the catalog's")
    func leftoverRows() throws {
        let database = try DatabaseQueue()
        try database.write { try LibraryCollectionSearchStore.createTables(in: $0) }
        func prepare(_ store: LibraryCollectionSearchStore) throws {
            _ = try store.searchRows(
                query: "moon", generation: 1, albumRows: { $0 == 0 ? [.init(id: "a", text: "Moonlight")] : [] },
                artistRows: { $0 == 0 ? [.init(id: "r", text: "Moon Band")] : [] }
            )
        }
        func spaces() throws -> Set<String> {
            try database.read { try LibraryCollectionSearchStore.storedSpaces(in: $0) }
        }
        // 只有旧的(换过规则的目录那份、搜索页实例的):整个清空。
        let outdated = LibraryCollectionSearchStore(writer: database, space: "c-outdated")
        let page = LibraryCollectionSearchStore(writer: database)
        try prepare(outdated)
        try prepare(page)
        #expect(try spaces().count == 2)
        try LibraryCollectionSearchStore.removeLeftoverRows(in: database)
        #expect(try database.read { try !LibraryCollectionSearchStore.hasStoredRows(in: $0) })
        // 目录现在这一份在:只清别的。
        let catalog = LibraryCollectionSearchStore.catalog(writer: database)
        let other = LibraryCollectionSearchStore(writer: database, space: "zz-page")
        try prepare(catalog)
        try prepare(other)
        try LibraryCollectionSearchStore.removeLeftoverRows(in: database)
        #expect(try spaces() == [LibraryCollectionSearchStore.catalogSpace])
        withExtendedLifetime((outdated, page, catalog, other)) {}
    }

    @Test("The text memo is trimmed the same way when many titles come and go")
    func trimmingMatches() throws {
        var rng = CatalogTestRandom(seed: 4_242)
        let reference = ReferenceCollectionSearchIndex()
        let store = try LibraryCollectionSearchStore.temporary()
        var kept: [Album] = []
        for round in 0..<30 {
            var albums = (0..<45).map { Album(id: "t\(round)-\($0)", title: "Title \(round)-\($0) 灯塔夜", artistName: "A\(round)") }
            if round % 7 == 0 { albums += kept }
            if round == 3 { kept = Array(albums.prefix(10)) }
            let artists = (0..<5).map { Artist(id: "x\(round)-\($0)", name: "Artist \(round)-\($0)") }
            for query in ["dty", "灯塔", "title"] {
                let includePinyin = rng.chance(50)
                let expected = reference.search(query: query, albums: albums, artists: artists, includePinyin: includePinyin)
                let actual = try store.search(query: query, albums: albums, artists: artists, includePinyin: includePinyin)
                #expect(actual.albums.map(\.id) == expected.albums.map(\.id), "round \(round) \(query)")
                #expect(actual.artists.map(\.id) == expected.artists.map(\.id), "round \(round) \(query)")
                #expect(store.lastAlbumCandidateCount == reference.lastAlbumCandidateCount, "round \(round) \(query)")
            }
        }
        #expect(store.preparationCount == reference.preparationCount)
    }

    @Test("The App's literal-then-pinyin expectations hold")
    func literalThenPinyin() throws {
        let albums = [Album(id: "literal", title: "dty live"), Album(id: "pinyin", title: "灯塔夜")]
        let store = try LibraryCollectionSearchStore.temporary()
        #expect(try store.search(query: "dty", albums: albums, artists: [], includePinyin: false).albums.map(\.id) == ["literal"])
        #expect(Set(try store.search(query: "dty", albums: albums, artists: []).albums.map(\.id)) == ["literal", "pinyin"])
        let warm = try store.search(query: "dty", albums: albums, artists: [], includePinyin: false)
        #expect(Set(warm.albums.map(\.id)) == ["literal", "pinyin"])
        #expect(store.preparationCount == 2)
    }

    @Test("Instances sharing one database keep apart, and a cancelled rebuild keeps the old rows")
    func instancesAndCancellation() throws {
        let first = try LibraryCollectionSearchStore.temporary()
        let albums = [Album(id: "a", title: "Moonlight"), Album(id: "b", title: "Other")]
        #expect(try first.search(query: "moon", albums: albums, artists: []).albums.map(\.id) == ["a"])
        let replaced = [Album(id: "c", title: "Moonlight two"), Album(id: "d", title: "Moonlight three")]
        var checks = 0
        let cancelled = try first.search(query: "moon", albums: replaced, artists: [], isCancelled: {
            checks += 1
            return checks > 2
        })
        #expect(cancelled.albums.isEmpty)
        #expect(try first.search(query: "moon", albums: albums, artists: []).albums.map(\.id) == ["a"])
        #expect(first.preparationCount == 1)

        // 两个实例共用一个库(各占一个 space)。
        let queue = try DatabaseQueue()
        try queue.write { db in try LibraryCollectionSearchStore.createTables(in: db) }
        let left = LibraryCollectionSearchStore(writer: queue)
        let right = LibraryCollectionSearchStore(writer: queue)
        #expect(try left.search(query: "moon", albums: albums, artists: []).albums.map(\.id) == ["a"])
        #expect(try right.search(query: "moon", albums: replaced, artists: []).albums.map(\.id) == ["d", "c"])
        #expect(try left.search(query: "moon", albums: albums, artists: []).albums.map(\.id) == ["a"])
    }

    @Test("Unused instances perform no teardown writes, and used instances clean up their space asynchronously")
    func unusedInstanceAndAsyncCleanup() throws {
        let queue = try DatabaseQueue()
        try queue.write { db in try LibraryCollectionSearchStore.createTables(in: db) }
        #expect(try queue.read { try !LibraryCollectionSearchStore.hasStoredRows(in: $0) })

        let beforeChanges = try queue.read { try Int.fetchOne($0, sql: "SELECT total_changes()") ?? 0 }
        do {
            _ = LibraryCollectionSearchStore(writer: queue)
        }
        let afterUnusedDeinit = try queue.read { try Int.fetchOne($0, sql: "SELECT total_changes()") ?? 0 }
        #expect(afterUnusedDeinit == beforeChanges)
        #expect(try queue.read { try !LibraryCollectionSearchStore.hasStoredRows(in: $0) })

        do {
            let active = LibraryCollectionSearchStore(writer: queue)
            let hit = try active.searchRows(
                query: "moon", generation: 1,
                albumRows: { $0 == 0 ? [.init(id: "a1", text: "Moonlight")] : [] },
                artistRows: { $0 == 0 ? [.init(id: "r1", text: "Moon Band")] : [] }
            )
            #expect(hit.albumIDs == ["a1"])
            #expect(try queue.read { try LibraryCollectionSearchStore.hasStoredRows(in: $0) })
        }
        // `DatabaseQueue` serializes `asyncWrite` ahead of subsequent queue reads/writes.
        try queue.write { _ in }
        #expect(try queue.read { try !LibraryCollectionSearchStore.hasStoredRows(in: $0) })
    }
}

// MARK: - In-memory reference

final class ReferenceCollectionSearchIndex {
    struct Output {
        let albums: [Album]
        let artists: [Artist]
    }

    private struct AlbumText {
        let title: LibrarySearchTextMatcher.PreparedText
        let artist: LibrarySearchTextMatcher.PreparedText
    }
    private var albums: [Album] = []
    private var artists: [Artist] = []
    private var albumText: [AlbumText] = []
    private var artistText: [LibrarySearchTextMatcher.PreparedText] = []
    private var albumIDs = Set<String>()
    private var albumIncludesPinyin = false
    private var albumPostings: [Unicode.Scalar: Set<Int>] = [:]
    private var artistPostings: [Unicode.Scalar: Set<Int>] = [:]
    private var texts: [String: LibrarySearchTextMatcher.PreparedText] = [:]
    private(set) var preparationCount = 0
    private(set) var lastAlbumCandidateCount = 0

    private static func sharesStorage<Element>(_ lhs: [Element], _ rhs: [Element]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        return lhs.withUnsafeBufferPointer { left in
            rhs.withUnsafeBufferPointer { right in left.baseAddress == right.baseAddress }
        }
    }

    private func prepared(_ text: String, includesPinyin: Bool) -> LibrarySearchTextMatcher.PreparedText {
        if let cached = texts[text], cached.includesPinyin || !includesPinyin { return cached }
        let value = LibrarySearchTextMatcher.PreparedText(text, includesPinyin: includesPinyin)
        texts[text] = value
        return value
    }

    private func prepare(albums nextAlbums: [Album], artists nextArtists: [Artist], includesPinyin: Bool) -> Bool {
        if !Self.sharesStorage(albums, nextAlbums) || (includesPinyin && !albumIncludesPinyin) {
            var rows: [AlbumText] = []
            var postings: [Unicode.Scalar: Set<Int>] = [:]
            rows.reserveCapacity(nextAlbums.count)
            for (index, album) in nextAlbums.enumerated() {
                let row = AlbumText(
                    title: prepared(album.title, includesPinyin: includesPinyin),
                    artist: prepared(album.artistName ?? "", includesPinyin: includesPinyin)
                )
                rows.append(row)
                for character in row.title.characters.union(row.artist.characters) {
                    postings[character, default: []].insert(index)
                }
            }
            albums = nextAlbums
            albumText = rows
            albumPostings = postings
            albumIDs = Set(nextAlbums.map(\.id))
            albumIncludesPinyin = includesPinyin
            preparationCount += 1
        }
        let artistsChanged = !Self.sharesStorage(artists, nextArtists)
        if artistsChanged || (includesPinyin && artistText.contains { !$0.includesPinyin && LibrarySearchTextMatcher.containsHan($0.raw) }) {
            var rows: [LibrarySearchTextMatcher.PreparedText] = []
            var postings: [Unicode.Scalar: Set<Int>] = [:]
            for (index, artist) in nextArtists.enumerated() {
                let row = prepared(artist.name, includesPinyin: includesPinyin && LibrarySearchTextMatcher.containsHan(artist.name))
                rows.append(row)
                for character in row.characters { postings[character, default: []].insert(index) }
            }
            artists = nextArtists
            artistText = rows
            artistPostings = postings
            if artistsChanged { preparationCount += 1 }
        }
        if texts.count > max(1_024, 2 * (nextAlbums.count * 2 + nextArtists.count)) {
            var retained = Set(nextAlbums.flatMap { [$0.title, $0.artistName ?? ""] })
            retained.formUnion(nextArtists.map(\.name))
            texts = texts.filter { retained.contains($0.key) }
        }
        return true
    }

    private func candidates(
        _ query: String, postings: [Unicode.Scalar: Set<Int>], alphanumericOnly: Bool = true
    ) -> Set<Int> {
        let characters = Set(query.unicodeScalars.filter {
            alphanumericOnly ? CharacterSet.alphanumerics.contains($0) : !CharacterSet.whitespacesAndNewlines.contains($0)
        })
        guard !characters.isEmpty else { return [] }
        let lists = characters.map { postings[$0] ?? [] }.sorted { $0.count < $1.count }
        var result = lists[0]
        for list in lists.dropFirst() {
            result.formIntersection(list)
            if result.isEmpty { break }
        }
        return result
    }

    func search(
        query: String, albums: [Album], artists: [Artist],
        relatedAlbums: [Album] = [], semanticArtists: Bool = false,
        includePinyin: Bool = true
    ) -> Output {
        let matcher = LibrarySearchTextMatcher(query: query)
        guard !matcher.rawQuery.isEmpty,
              prepare(albums: albums, artists: artists, includesPinyin: includePinyin && matcher.requiresPinyinCandidates) else {
            return Output(albums: [], artists: [])
        }
        let offsets = candidates(matcher.normalizedQuery, postings: albumPostings)
        lastAlbumCandidateCount = offsets.count
        var ranked: [(Album, Int)] = []
        for offset in offsets.sorted() {
            let row = albumText[offset]
            let titleScore = matcher.score(prepared: row.title).map { $0 + 20 } ?? 0
            let artistScore = matcher.score(prepared: row.artist).map { $0 + 10 } ?? 0
            let score = max(titleScore, artistScore)
            if score > 0 { ranked.append((self.albums[offset], score)) }
        }
        var matchedAlbums = ranked.sorted {
            if $0.1 != $1.1 { return $0.1 > $1.1 }
            return $0.0.title.localizedCaseInsensitiveCompare($1.0.title) == .orderedAscending
        }.map(\.0)
        var seen = Set(matchedAlbums.map(\.id))
        matchedAlbums += relatedAlbums.filter { albumIDs.contains($0.id) && seen.insert($0.id).inserted }
        let semanticQuery = ListeningSpaceSearchPolicy.normalized(query)
        let words = semanticQuery.split(separator: " ")
        let artistCandidates = candidates(semanticQuery, postings: artistPostings, alphanumericOnly: false)
        let matchedArtists = artistCandidates.sorted().compactMap { offset -> Artist? in
            let text = artistText[offset]
            let matches = semanticArtists
                ? text.semantic.contains(semanticQuery) || (words.count > 1 && words.allSatisfy { text.semantic.contains($0) })
                : text.raw.localizedCaseInsensitiveContains(matcher.rawQuery)
            let pinyin = text.includesPinyin && LibrarySearchTextMatcher.containsHan(text.raw)
                && matcher.requiresPinyinCandidates && (matcher.score(prepared: text) ?? 0) >= 100
            return matches || pinyin ? self.artists[offset] : nil
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        return Output(albums: matchedAlbums, artists: matchedArtists)
    }
}
