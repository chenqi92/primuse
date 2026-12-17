import Foundation
import GRDB
import Testing
@testable import PrimuseKit

/// 专辑墙、艺人列表的排序键(`LibrarySortKey`)和键的索引(`LibraryCatalog+NameSortKeys.swift`)。
/// 例子里的名字都是合成的:Latin 词加 "Syn" / "Album" 之类的后缀,汉字、谚文、西里尔文只用一两个字,不是任何真实的专辑或艺人。
@Suite("Library catalog name sort keys", .serialized)
struct LibraryCatalogNameSortKeysTests {
    struct Kill: Error {}

    static let album = LibraryCatalog.NameKeyTable.album
    static let artist = LibraryCatalog.NameKeyTable.artist

    /// 各种文字、数字、符号开头的合成名字,按键的先后排好(数字与符号开头的排最前面,然后按读音的首字母)。
    static let albumTitlesInOrder = [
        "9 syn album", "_syn album", "Alpha Album", "\u{5317} album", "Charlie Album", "Delta Album",
        "\u{B098} album", "\u{41F}\u{440}\u{438}\u{432}\u{435}\u{442} album", "Zulu Album",
    ]
    static let artistNamesInOrder = [
        "9 syn artist", "_syn artist", "Alpha Syn", "\u{5317} syn", "Charlie Syn", "Delta Syn",
        "\u{B098} syn", "\u{41F}\u{440}\u{438}\u{432}\u{435}\u{442} syn", "Zulu Syn",
    ]

    static func shuffled(_ values: [String]) -> [String] {
        var rng = CatalogTestRandom(seed: 99)
        var result = values
        for index in result.indices.reversed() { result.swapAt(index, rng.int(0...index)) }
        return result
    }

    /// 一首歌一张专辑、一位艺人(名字互不相同,不会被合并)。
    @Test("An artist renamed to a spelling with the same key keeps its key (the stale-key trigger must not clear it)")
    func renameToAnEqualKeySpellingKeepsTheKey() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        // 同一位艺人的两种写法(半角、全角):键相同。先入库的那首决定显示名;删掉它,名字换成全角的那种。
        let halfWidth = "Synthetic Artist"
        let fullWidth = "\u{FF33}ynthetic Artist"
        #expect(LibrarySortKey.nameKey(for: halfWidth) == LibrarySortKey.nameKey(for: fullWidth))
        let first = Song(id: "rename-1", title: "synthetic one", albumTitle: "synthetic album", artistName: halfWidth,
                         duration: 200, fileFormat: .flac, filePath: "r/1.flac", sourceID: "s")
        let second = Song(id: "rename-2", title: "synthetic two", albumTitle: "synthetic album", artistName: fullWidth,
                          duration: 200, fileFormat: .flac, filePath: "r/2.flac", sourceID: "s")
        let other = Song(id: "rename-3", title: "synthetic three", albumTitle: "another album", artistName: "Aardvark",
                         duration: 200, fileFormat: .flac, filePath: "r/3.flac", sourceID: "s")
        try catalog.apply(upserts: [first, second, other])
        try catalog.apply(upserts: [], deletingIDs: [first.id])
        let names = try catalog.pool.read { db in
            try Row.fetchAll(db, sql: "SELECT name, nameSortKey FROM artist").map { row -> (String, Data?) in
                (row["name"], row["nameSortKey"])
            }
        }
        #expect(names.contains { $0.0 == fullWidth }, "the display name moved to the remaining spelling")
        #expect(names.allSatisfy { $0.1 != nil }, "no artist row lost its key")
    }

    static func songs(albums: [String], artists: [String]) -> [Song] {
        albums.indices.map { index in
            Song(id: "ns-\(index)", title: "synthetic title \(index)", albumID: albums[index], albumTitle: albums[index],
                 artistName: artists[index % artists.count], trackNumber: 1, duration: 200, fileFormat: .flac,
                 filePath: "d\(index)/f\(index).flac", sourceID: "s", dateAdded: Date(timeIntervalSinceReferenceDate: 100))
        }
    }

    static func indexNames(_ catalog: LibraryCatalog) throws -> Set<String> {
        try catalog.pool.read { db in
            try Set(String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type = 'index'"))
        }
    }

    static func meta(_ catalog: LibraryCatalog, _ key: String) throws -> String? {
        try catalog.pool.read { db in try LibraryCatalog.metaValue(key, in: db) }
    }

    static func plan(_ catalog: LibraryCatalog, _ sql: String) throws -> String {
        try catalog.pool.read { db in
            try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN \(sql)").map { $0["detail"] as String }.joined(separator: " | ")
        }
    }

    static func albumTitles(_ catalog: LibraryCatalog) throws -> [String] {
        try catalog.albums(keys: catalog.albumKeys(visibleOnly: false).keys, visibleCounts: false).map(\.title)
    }

    static func artistNames(_ catalog: LibraryCatalog) throws -> [String] {
        try catalog.artists(keys: catalog.artistKeys(visibleOnly: false).keys, visibleCounts: false).map(\.name)
    }

    /// 像加这一步之前建的目录:键列在、键全是 NULL、没有记「keyed」、没有键的索引,旧的本地化索引在。
    /// 写完关掉,等重新打开(列都已经有了;列不在的情形另有一条测试)。
    static func makePreKeyedFixture() throws -> TemporaryCatalog {
        let temporary = try TemporaryCatalog()
        try temporary.catalog.apply(upserts: songs(albums: shuffled(albumTitlesInOrder), artists: shuffled(artistNamesInOrder)))
        try temporary.catalog.pool.write { db in
            for table in LibraryCatalog.NameKeyTable.allCases {
                try db.execute(sql: "DROP INDEX IF EXISTS \(table.keyedIndex)")
                try db.execute(sql: "DROP INDEX IF EXISTS \(table.missingIndex)")
                try db.execute(sql: "UPDATE \(table.rawValue) SET \(table.keyColumn) = NULL")
                for key in [table.stateKey, table.generationKey, table.cursorKey] {
                    try LibraryCatalog.removeMeta(key, in: db)
                }
            }
            let collation = LibraryCatalogSchema.localizedCollation
            try db.execute(sql: "CREATE INDEX album_title ON album(title COLLATE \(collation), firstRowid)")
            try db.execute(sql: "CREATE INDEX artist_name ON artist(name COLLATE \(collation), firstRowid, firstOrdinal)")
        }
        temporary.catalog.close()
        return temporary
    }

    static func nullKeyCount(_ catalog: LibraryCatalog, _ table: LibraryCatalog.NameKeyTable) throws -> Int {
        try catalog.pool.read { db in
            try Int.fetchOne(db, sql: "SELECT count(*) FROM \(table.rawValue) WHERE \(table.keyColumn) IS NULL") ?? -1
        }
    }

    // MARK: - 键本身

    @Test("The key orders names by pronunciation letter, then accents, then case; digits and symbols come first")
    func keyOrder() {
        let shuffledTitles = Self.shuffled(Self.albumTitlesInOrder)
        #expect(LibrarySortKey.ordered(shuffledTitles) { $0 } == Self.albumTitlesInOrder)
        // 只差大小写、只差重音:没有重音的排前面,同样没有重音的小写排前面(与 `localizedCompare` 一样)。
        let variants = ["\u{E1}lpha", "Alpha", "alpha"]
        #expect(LibrarySortKey.ordered(variants) { $0 } == ["alpha", "Alpha", "\u{E1}lpha"])
        #expect(LibrarySortKey.compare("alpha", "Alpha") == .orderedAscending)
        #expect(LibrarySortKey.compare("Alpha", "Alpha Syn") == .orderedAscending)
        // 空名字排最前;只有空白、控制字符的也是空名字。
        #expect(LibrarySortKey.compare("", "9") == .orderedAscending)
        #expect(LibrarySortKey.compare(" \u{1} ", "") == .orderedSame)
    }

    @Test("Names the system comparison treats as the same get the same key: width, composed forms, ignorable controls")
    func equalKeys() {
        #expect(LibrarySortKey.compare("\u{FF34}estora", "Testora") == .orderedSame)
        #expect(LibrarySortKey.compare("Te\u{1}stora", "Testora") == .orderedSame)
        #expect(LibrarySortKey.compare("e\u{301}", "\u{E9}") == .orderedSame)
        #expect(LibrarySortKey.compare(" Testora ", "Testora") == .orderedSame)
        // 长名字只看前 256 个字符。
        let prefix = String(repeating: "a", count: LibrarySortKey.maximumScalars)
        #expect(LibrarySortKey.compare(prefix + "x", prefix + "y") == .orderedSame)
    }

    @Test("A key has three levels whose bytes never contain the separator")
    func keyShape() {
        let key = [UInt8](LibrarySortKey.nameKey(for: "\u{C1}b Cd"))
        #expect(key.first == 1)
        let separators = key.indices.filter { key[$0] == 0 }
        #expect(separators.count == 2)
        #expect(key.dropFirst().filter { $0 == 1 }.isEmpty)
        #expect([UInt8](LibrarySortKey.nameKey(for: "9"))[0] == 0)
        #expect(LibrarySortKey.generation.hasPrefix("\(LibrarySortKey.version):"))
        #expect(LibrarySortKey.generation == LibrarySortKey.generation)
    }

    // MARK: - 新建的目录

    @Test("A new catalog is keyed from the start: columns, indexes and triggers, and no localized index on album or artist")
    func newCatalog() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        for table in LibraryCatalog.NameKeyTable.allCases {
            #expect(try Self.meta(catalog, table.stateKey) == "keyed")
            #expect(try Self.meta(catalog, table.generationKey) == LibrarySortKey.generation)
            let columns = try catalog.pool.read { db in try db.columns(in: table.rawValue).map(\.name) }
            #expect(columns.contains(table.keyColumn))
        }
        let names = try Self.indexNames(catalog)
        #expect(names.isSuperset(of: ["album_k_title", "artist_k_name", "album_k_missing", "artist_k_missing"]))
        #expect(names.isDisjoint(with: ["album_title", "artist_name"]))
        #expect(try !catalog.hasPendingSortIndexes())
        let triggers = try catalog.pool.read { db in
            try Set(String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type = 'trigger'"))
        }
        #expect(triggers.isSuperset(of: ["album_k_stale", "artist_k_stale"]))
    }

    @Test("The walls order albums and artists of every script by the key, like the in-memory comparator")
    func wallsFollowTheKey() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        try catalog.apply(upserts: Self.songs(
            albums: Self.shuffled(Self.albumTitlesInOrder), artists: Self.shuffled(Self.artistNamesInOrder)
        ))
        #expect(try Self.albumTitles(catalog) == Self.albumTitlesInOrder)
        #expect(try Self.artistNames(catalog) == Self.artistNamesInOrder)
        // 内存里的参照:同一批名字用同一个键稳定排序。
        let memory = LibrarySortKey.ordered(Self.shuffled(Self.albumTitlesInOrder)) { $0 }
        #expect(try Self.albumTitles(catalog) == memory)
        // 存下来的键就是名字的键。
        let stored = try catalog.pool.read { db in
            try Row.fetchAll(db, sql: "SELECT title, titleSortKey FROM album").map { row in
                (title: row[0] as String, key: row[1] as Data)
            }
        }
        #expect(stored.count == Self.albumTitlesInOrder.count)
        #expect(stored.allSatisfy { $0.key == LibrarySortKey.nameKey(for: $0.title) })
    }

    @Test("Both walls walk the keyed index in both directions without a sorter, also with the visible-only filter")
    func plans() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        let enabled = LibraryCatalog.enabledSourcesSQL
        let queries = [
            ("album_k_title", "SELECT key FROM album ORDER BY titleSortKey, firstRowid"),
            ("album_k_title", "SELECT key FROM album ORDER BY titleSortKey DESC, firstRowid DESC"),
            ("artist_k_name", "SELECT key FROM artist ORDER BY nameSortKey, firstRowid, firstOrdinal"),
            ("artist_k_name", "SELECT key FROM artist ORDER BY nameSortKey DESC, firstRowid DESC, firstOrdinal DESC"),
            ("album_k_title", """
                SELECT key FROM album WHERE +album.key IN (SELECT albumKey FROM albumSourceStat
                    WHERE kind = 0 AND sourceKey IN (\(enabled))) ORDER BY titleSortKey, firstRowid
                """),
            ("artist_k_name", """
                SELECT key FROM artist WHERE +artist.key IN (SELECT artistRef FROM artistSourceStat
                    WHERE kind = 0 AND sourceKey IN (\(enabled))) ORDER BY nameSortKey, firstRowid, firstOrdinal
                """),
        ]
        for (index, sql) in queries {
            let detail = try Self.plan(catalog, sql)
            #expect(detail.contains(index), "\(detail)")
            #expect(!detail.contains("TEMP B-TREE"), "\(detail)")
        }
        // 墙的查询用的就是键的 `ORDER BY`(没切换时才是本地化比较)。
        try catalog.pool.read { db in
            #expect(LibraryCatalog.albumWallOrder(db) == Self.album.keyedOrder)
            #expect(LibraryCatalog.artistWallOrder(db) == Self.artist.keyedOrder)
        }
    }

    // MARK: - 系统比较自相矛盾

    /// 与 K2 测试同样的办法:同名的、对「两个都带前缀的不同字符串」不论谁在前都答「降序」的本地化比较。以前的 `album_title`、
    /// `artist_name` 是普通列上的本地化索引,按它们比这些名字会不一致,删行时找不到旧条目、报索引损坏;键的索引不比任何系统比较。
    @Test("With a self-contradicting localized comparison the album and artist indexes stay consistent and writes never fail")
    func contradictoryComparison() throws {
        let prefix = "zz-synthetic-contradiction-"
        let contradictory = DatabaseCollation(LibraryCatalogSchema.localizedCollation) { lhs, rhs in
            if lhs == rhs { return .orderedSame }
            if lhs.hasPrefix(prefix), rhs.hasPrefix(prefix) { return .orderedDescending }
            return lhs < rhs ? .orderedAscending : .orderedDescending
        }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("catalog-names-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let catalog = try LibraryCatalog(
            path: directory.appendingPathComponent("c.sqlite").path, locale: .current,
            systemVersion: ProcessInfo.processInfo.operatingSystemVersionString,
            extraPrepare: { db in db.add(collation: contradictory) }
        )
        let albums = (0..<64).map { "\(prefix)album \($0)" }
        let artists = (0..<64).map { "\(prefix)artist \($0)" }
        let songs = Self.songs(albums: albums, artists: artists)
        try catalog.apply(upserts: songs)
        for table in ["album", "artist"] {
            #expect(try catalog.integrityCheckMessages(table: table) == ["ok"], "\(table)")
        }
        // 改艺人与专辑(整行重写)、删一半歌(专辑与艺人行随之删):都要在索引里找到旧条目。
        var renamed = songs
        for index in renamed.indices { renamed[index].artistName = "\(prefix)renamed \(index % 40)" }
        try catalog.apply(upserts: renamed)
        try catalog.apply(upserts: [], deletingIDs: renamed.indices.filter { $0.isMultiple(of: 2) }.map { "ns-\($0)" })
        // 歌曲表上的艺人、专辑索引是表达式索引,在这套矛盾的比较下仍会不一致(写入不报错,K2),所以这里只看专辑、艺人两张表。
        for table in ["album", "artist"] {
            #expect(try catalog.integrityCheckMessages(table: table) == ["ok"], "\(table)")
        }
        #expect(try Self.albumTitles(catalog).count == 32)
        let names = try Self.indexNames(catalog)
        #expect(names.isDisjoint(with: ["album_title", "artist_name"]))
    }

    // MARK: - 补键与切换

    @Test("An existing catalog is backfilled in the background in bounded batches; the wall keeps its old route until the switch")
    func backfillAndSwitch() throws {
        let temporary = try Self.makePreKeyedFixture()
        let catalog = try LibraryCatalog(path: temporary.path)
        #expect(try catalog.hasPendingSortIndexes())
        #expect(try Self.nullKeyCount(catalog, Self.album) == Self.albumTitlesInOrder.count)
        // 没切换之前走旧路:旧的本地化索引还在,墙按本地化比较排(这里只看路由,不比先后)。
        try catalog.pool.read { db in
            #expect(LibraryCatalog.albumWallOrder(db) == Self.album.legacyOrder)
            #expect(LibraryCatalog.artistWallOrder(db) == Self.artist.legacyOrder)
        }
        #expect(try Self.indexNames(catalog).isSuperset(of: ["album_title", "artist_name"]))
        #expect(try Self.albumTitles(catalog).count == Self.albumTitlesInOrder.count)

        var switched: [String] = []
        #expect(try catalog.runNameSortKeyWork(batchSize: 4, onSwitched: { switched.append($0.table) }))
        #expect(switched == ["album", "artist"])
        #expect(try !catalog.hasPendingSortIndexes())
        #expect(try Self.albumTitles(catalog) == Self.albumTitlesInOrder)
        #expect(try Self.artistNames(catalog) == Self.artistNamesInOrder)
        let names = try Self.indexNames(catalog)
        #expect(names.isSuperset(of: ["album_k_title", "artist_k_name", "album_k_missing", "artist_k_missing"]))
        #expect(names.isDisjoint(with: ["album_title", "artist_name"]))
        for table in LibraryCatalog.NameKeyTable.allCases {
            #expect(try Self.meta(catalog, table.stateKey) == "keyed")
            #expect(try Self.meta(catalog, table.cursorKey) == nil)
            #expect(try Self.nullKeyCount(catalog, table) == 0)
        }
    }

    @Test("A kill between two batches resumes at the cursor, and a kill before or after the switch leaves one state or the other")
    func killAndResume() throws {
        let temporary = try Self.makePreKeyedFixture()
        do {
            // 每批 4 行,第三次问「让路吗」时让路:前两批已提交,游标在、没切换、旧索引在。
            let catalog = try LibraryCatalog(path: temporary.path)
            var asked = 0
            #expect(try catalog.runNameSortKeyWork(batchSize: 4, isCancelled: { asked += 1; return asked >= 3 }) == false)
            let cursor = try #require(try Self.meta(catalog, Self.album.cursorKey))
            #expect(cursor.hasPrefix(LibrarySortKey.generation + "|"))
            #expect(try Self.meta(catalog, Self.album.stateKey) == nil)
            #expect(try Self.indexNames(catalog).contains("album_title"))
            let filled = try Self.albumTitlesInOrder.count - Self.nullKeyCount(catalog, Self.album)
            #expect(filled == 8)
            #expect(try catalog.hasPendingSortIndexes())
            catalog.close()
        }
        do {
            // 补完最后一批、正要切换时让路:所有键都在,但还没切换。
            let catalog = try LibraryCatalog(path: temporary.path)
            var asked = 0
            #expect(try catalog.runNameSortKeyWork(batchSize: 4, isCancelled: { asked += 1; return asked >= 2 }) == false)
            #expect(try Self.nullKeyCount(catalog, Self.album) == 0)
            #expect(try Self.meta(catalog, Self.album.stateKey) == nil)
            #expect(try Self.indexNames(catalog).contains("album_title"))
            #expect(try !Self.indexNames(catalog).contains("album_k_title"))
            catalog.close()
        }
        do {
            // 专辑切换的事务已提交、回调抛错(与此时被杀一样):专辑是新状态,艺人表还没动。
            let catalog = try LibraryCatalog(path: temporary.path)
            do {
                try catalog.runNameSortKeyWork(batchSize: 1_000, onSwitched: { _ in throw Kill() })
                Issue.record("the hook should have stopped the run")
            } catch is Kill {}
            #expect(try Self.meta(catalog, Self.album.stateKey) == "keyed")
            #expect(try Self.meta(catalog, Self.artist.stateKey) == nil)
            catalog.close()
        }
        let after = try LibraryCatalog(path: temporary.path)
        #expect(try Self.indexNames(after).contains("album_k_title"))
        #expect(try !Self.indexNames(after).contains("album_title"))
        #expect(try after.hasPendingSortIndexes())
        // 重新打开后补完剩下的(艺人表),专辑表什么也不重做。
        #expect(try after.runNameSortKeyWork())
        #expect(try !after.hasPendingSortIndexes())
        #expect(try Self.albumTitles(after) == Self.albumTitlesInOrder)
        #expect(try Self.artistNames(after) == Self.artistNamesInOrder)
    }

    @Test("The switch is one transaction: a failure inside it leaves the old indexes and no keyed mark")
    func switchIsAtomic() throws {
        let temporary = try Self.makePreKeyedFixture()
        let catalog = try LibraryCatalog(path: temporary.path)
        // 先把键补齐但不切换:一次让路在最后一批之后。
        var asked = 0
        _ = try catalog.runNameSortKeyWork(batchSize: 1_000, isCancelled: { asked += 1; return asked >= 2 })
        #expect(try Self.nullKeyCount(catalog, Self.album) == 0)
        #expect(try Self.meta(catalog, Self.album.stateKey) == nil)
        do {
            try catalog.pool.write { db in
                try LibraryCatalog.switchToKeyed(Self.album, in: db)
                throw Kill()
            }
        } catch is Kill {}
        let names = try Self.indexNames(catalog)
        #expect(names.contains("album_title"))
        #expect(!names.contains("album_k_title") && !names.contains("album_k_missing"))
        #expect(try Self.meta(catalog, Self.album.stateKey) == nil)
        #expect(try Self.meta(catalog, Self.album.generationKey) == nil)
    }

    @Test("A system change before the switch drops the old localized name indexes and does not rebuild them")
    func identityChangeBeforeTheSwitch() throws {
        let temporary = try Self.makePreKeyedFixture()
        let catalog = try LibraryCatalog(path: temporary.path, systemVersion: "Version 95 (Build NK)")
        let drop = try #require(catalog.localizedIndexDropAtOpen)
        // 旧的两条本地化名字索引也算拆掉的(三条本地化索引、没有旧标题索引)。
        #expect(drop.droppedCount == LibraryCatalogSchema.localizedIndexes.count + 2)
        #expect(try Self.indexNames(catalog).isDisjoint(with: ["album_title", "artist_name"]))
        // 墙在补键切换之前整表排,先后(旧路)有、行一个不少。
        #expect(try Self.albumTitles(catalog).count == Self.albumTitlesInOrder.count)
        #expect(try catalog.buildPendingSortIndexes())
        #expect(try Self.indexNames(catalog).isDisjoint(with: ["album_title", "artist_name"]))
        #expect(try Self.meta(catalog, Self.album.stateKey) == "keyed")
        #expect(try Self.albumTitles(catalog) == Self.albumTitlesInOrder)
    }

    @Test("The background builder backfills the keys first and reports each switch")
    func builderRunsTheBackfill() throws {
        let temporary = try Self.makePreKeyedFixture()
        let catalog = try LibraryCatalog(path: temporary.path)
        var switched: [String] = []
        var built: [String] = []
        #expect(try catalog.buildPendingSortIndexes(
            onIndexBuilt: { built.append($0.name) }, onNameKeysSwitched: { switched.append($0.table) }
        ))
        #expect(switched == ["album", "artist"])
        #expect(built.isEmpty)
        #expect(try !catalog.hasPendingSortIndexes())
    }

    // MARK: - 降级

    @Test("Columns are added at open to a catalog that has none, outside the migrator, and the triggers come with them")
    func columnsAddedAtOpen() throws {
        let temporary = try Self.makePreKeyedFixture()
        // 目录已关;用一条裸连接把键列拿掉(打开目录时才会补上)。
        let bare = try DatabaseQueue(path: temporary.path)
        try bare.write { db in
            for table in LibraryCatalog.NameKeyTable.allCases {
                try db.execute(sql: "DROP TRIGGER IF EXISTS \(table.rawValue)_k_stale")
                try db.execute(sql: "ALTER TABLE \(table.rawValue) DROP COLUMN \(table.keyColumn)")
            }
        }
        try bare.close()
        let catalog = try LibraryCatalog(path: temporary.path)
        for table in LibraryCatalog.NameKeyTable.allCases {
            let columns = try catalog.pool.read { db in try db.columns(in: table.rawValue).map(\.name) }
            #expect(columns.contains(table.keyColumn))
        }
        #expect(try catalog.hasPendingSortIndexes())
        #expect(try catalog.runNameSortKeyWork())
        #expect(try Self.albumTitles(catalog) == Self.albumTitlesInOrder)
        // 迁移器没有登记新的迁移:旧版打开这个文件时没有它不认识的迁移记录。
        let migrations = try catalog.pool.read { db in try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations") }
        #expect(Set(migrations) == [
            "catalog-v1", "catalog-v2-album-source-artists", "catalog-v3-maintenance", "catalog-v4-release-categories",
        ])
    }

    @Test("Rows an older build wrote after a downgrade (NULL keys) are found at once and repaired in the background")
    func downgradeRowsAreRepaired() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        try catalog.apply(upserts: Self.songs(albums: Self.albumTitlesInOrder, artists: Self.artistNamesInOrder))
        #expect(try !catalog.hasPendingSortIndexes())
        // 旧版的写法:INSERT 的列表里没有键列;改名字的 UPDATE 不动键(触发器把键清成 NULL)。
        try catalog.pool.write { db in
            try db.execute(sql: """
                INSERT INTO album (id, title, titleKey, artistRef, artistID, artistName, artistKey)
                VALUES ('old-build-album', 'Echo Album', x'0501', 1, 'a', 'Echo Syn', x'0501')
                """)
            try db.execute(sql: "UPDATE artist SET name = name || ' (old)' WHERE key = (SELECT min(key) FROM artist)")
        }
        #expect(try Self.nullKeyCount(catalog, Self.album) == 1)
        #expect(try Self.nullKeyCount(catalog, Self.artist) == 1)
        // 探测是一次部分索引上的查询;有就记成待补,墙仍走键(几行的位置暂时不对)。
        #expect(try catalog.hasPendingSortIndexes())
        try catalog.pool.read { db in #expect(LibraryCatalog.albumWallOrder(db) == Self.album.keyedOrder) }
        #expect(try catalog.runNameSortKeyWork())
        #expect(try Self.nullKeyCount(catalog, Self.album) == 0)
        #expect(try Self.nullKeyCount(catalog, Self.artist) == 0)
        #expect(try !catalog.hasPendingSortIndexes())
        let key = try catalog.pool.read { db in
            try Data.fetchOne(db, sql: "SELECT titleSortKey FROM album WHERE id = 'old-build-album'")
        }
        #expect(key == LibrarySortKey.nameKey(for: "Echo Album"))
        // 触发器让没有被旧版动过的行不受影响。
        #expect(try Self.albumTitles(catalog).contains("Echo Album"))
    }

    @Test("So many NULL keys that the keyed list would be wrong falls back to the old route until they are repaired")
    func tooManyStragglersFallBack() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        try catalog.apply(upserts: Self.songs(albums: Self.albumTitlesInOrder, artists: Self.artistNamesInOrder))
        let extra = LibraryCatalog.nameKeyStragglerLimit + 100
        try catalog.pool.write { db in
            let insert = try db.makeStatement(sql: """
                INSERT INTO album (id, title, titleKey, artistRef, artistID, artistName, artistKey)
                VALUES (?, ?, x'0501', 1, 'a', 'Echo Syn', x'0501')
                """)
            for index in 0..<extra { try insert.execute(arguments: ["bulk-\(index)", "Bulk Album \(index)"]) }
        }
        #expect(try catalog.hasPendingSortIndexes())
        // 一步:退回旧路(清掉 keyed),再整遍补、重新切换。
        var steps = 0
        #expect(try catalog.runNameSortKeyWork(batchSize: 500, isCancelled: {
            steps += 1
            return false
        }))
        #expect(steps >= 2)
        #expect(try Self.meta(catalog, Self.album.stateKey) == "keyed")
        #expect(try Self.nullKeyCount(catalog, Self.album) == 0)
        #expect(try Self.albumTitles(catalog).count == Self.albumTitlesInOrder.count + extra)
    }

    @Test("An older build's queries run on the new file, ignoring the new columns and indexes")
    func olderBuildQueriesStillWork() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        try catalog.apply(upserts: Self.songs(albums: Self.albumTitlesInOrder, artists: Self.artistNamesInOrder))
        let oldAlbumWall = """
            SELECT key FROM album ORDER BY title COLLATE \(LibraryCatalogSchema.localizedCollation), firstRowid
            """
        let oldArtistWall = """
            SELECT key FROM artist ORDER BY name COLLATE \(LibraryCatalogSchema.localizedCollation), firstRowid, firstOrdinal
            """
        // 先读出来再比:`#expect(try …)` 写在 GRDB 的闭包里时,闭包会被推断成不抛错的,编译不过。
        let (albumRows, artistRows) = try catalog.pool.read { db in
            (try Int64.fetchAll(db, sql: oldAlbumWall).count, try Int64.fetchAll(db, sql: oldArtistWall).count)
        }
        #expect(albumRows == Self.albumTitlesInOrder.count)
        #expect(artistRows == Self.artistNamesInOrder.count)
        // 旧版的专辑 INSERT 不带键列:能写进去(键 NULL),新版接手补上(见 `downgradeRowsAreRepaired`)。
        try catalog.pool.write { db in
            try db.execute(sql: """
                INSERT INTO album (id, title, titleKey, artistRef, artistID, artistName, artistKey)
                VALUES ('old-insert', 'Foxtrot Album', x'0601', 1, 'a', 'Echo Syn', x'0501')
                """)
        }
        #expect(try Self.nullKeyCount(catalog, Self.album) == 1)
    }

    @Test("A write failure also heals away an old localized name index that is still there before the switch")
    func healDropsTheOldNameIndexes() throws {
        let temporary = try Self.makePreKeyedFixture()
        let catalog = try LibraryCatalog(path: temporary.path)
        #expect(try Self.indexNames(catalog).isSuperset(of: ["album_title", "artist_name"]))
        let corruption = LibraryCatalogWriteFailure.makeCorruptIndexErrorForTesting()
        #expect(try catalog.healLocalizedIndexesAfterCorruptWrite(corruption))
        #expect(try Self.indexNames(catalog).isDisjoint(with: ["album_title", "artist_name"]))
    }

    // MARK: - 过时

    @Test("A changed generation recomputes every key in the background while the wall keeps using the keyed index")
    func staleGenerationIsRekeyed() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        try catalog.apply(upserts: Self.songs(albums: Self.albumTitlesInOrder, artists: Self.artistNamesInOrder))
        #expect(try !catalog.hasPendingSortIndexes())
        // 系统升级后的样子:记着的那一代不是现在这一代,存的键是旧的(这里是一串固定的、与名字无关的字节)。
        try catalog.pool.write { db in
            try LibraryCatalog.setMeta(Self.album.generationKey, "0:stale", in: db)
            try db.execute(sql: "UPDATE album SET titleSortKey = x'0102'")
        }
        #expect(try catalog.hasPendingSortIndexes())
        // 重算按批做;中途让路时墙仍走键(旧键仍是一致的索引)。
        var asked = 0
        #expect(try catalog.runNameSortKeyWork(batchSize: 4, isCancelled: { asked += 1; return asked >= 2 }) == false)
        try catalog.pool.read { db in #expect(LibraryCatalog.albumWallOrder(db) == Self.album.keyedOrder) }
        #expect(try Self.meta(catalog, Self.album.cursorKey) != nil)
        #expect(try catalog.integrityCheckMessages(table: "album") == ["ok"])
        #expect(try catalog.runNameSortKeyWork())
        #expect(try Self.meta(catalog, Self.album.generationKey) == LibrarySortKey.generation)
        #expect(try Self.meta(catalog, Self.album.cursorKey) == nil)
        #expect(try Self.albumTitles(catalog) == Self.albumTitlesInOrder)
        #expect(try !catalog.hasPendingSortIndexes())
        // 键的算法版本也在这一代里:它变了同样要重算。
        #expect(LibrarySortKey.generation.hasPrefix("\(LibrarySortKey.version):"))
    }

    @Test("No index on album or artist uses a localized collation after the switch")
    func noLocalizedCollationOnTheNameTables() throws {
        let temporary = try Self.makePreKeyedFixture()
        let catalog = try LibraryCatalog(path: temporary.path)
        #expect(try catalog.runNameSortKeyWork())
        let rows = try catalog.pool.read { db in
            try Row.fetchAll(db, sql: """
                SELECT name, sql FROM sqlite_master WHERE type = 'index' AND tbl_name IN ('album', 'artist') AND sql IS NOT NULL
                """)
        }
        #expect(!rows.isEmpty)
        for row in rows {
            let name: String = row["name"]
            let sql: String = row["sql"]
            let uses = LibraryCatalogSchema.systemDependentCollations.contains { sql.contains($0) }
            #expect(!uses, "\(name): \(sql)")
        }
    }
}
