import Foundation
import GRDB
import Testing
@testable import PrimuseKit

/// R1:推荐引擎的特征表从目录流式建(`discoveryFeatureColumns`)与按内存里那份音乐列表建的逐列相同 —— 同样的歌、同样的
/// 先后、同样的键与归属、同样的标志位(含冷启动看的原样字段非空)。随机曲库,含停用的源、不能播的歌、只有空白的写法。
@Suite("Discovery feature table from the catalog", .serialized)
struct LibraryCatalogDiscoveryTests {
    /// 一张表逐行逐列写成文字(比对用)。
    static func picture(_ table: DiscoveryFeatureTable) -> [String] {
        var rows: [String] = []
        rows.reserveCapacity(table.count + 2)
        for position in 0..<table.count {
            rows.append([
                table.ids[position], table.titles[position], "\(table.dateAdded[position].timeIntervalSinceReferenceDate)",
                "\(table.duration[position].bitPattern)", "\(table.year[position].map(String.init) ?? "-")",
                "\(table.artistIdentity[position])", "\(table.albumIdentity[position])", "\(table.albumID[position])",
                "\(table.albumTitle[position])", "\(table.artistID[position])", "\(table.artistName[position])",
                "\(table.genre[position])", "\(table.folder[position])", "\(table.source[position])",
                "\(table.playable[position])", "\(table.hasCoverArt[position])", "\(table.hasArtistName[position])",
                "\(table.hasAlbumTitle[position])", "\(table.hasGenre[position])",
            ].joined(separator: "|"))
        }
        rows.append(table.textKeys.entries.map { "\($0.text)=\($0.key)" }.joined(separator: ","))
        rows.append(table.sourceKeys.entries.map { "\($0.text)=\($0.key)" }.joined(separator: ","))
        return rows
    }

    @Test("The streamed columns equal the columns of the visible music list", arguments: [UInt64(3), 29, 71])
    func streamedEqualsInMemory(seed: UInt64) throws {
        for disabled in [Set<String>(), ["src-nas", "primuse.appleMusic.system"]] {
            let temporary = try LibraryCatalogDashboardQueriesTests.makeCatalog(seed: seed, disabled: disabled)
            let catalog = temporary.catalog
            var music = try LibraryCatalogDashboardQueriesTests.visibleMusic(catalog)
            #expect(music.count > 50, "seed \(seed): the fixture needs music")
            // 只有空白的艺人、专辑、风格:折叠成键时为空,原样却不空(冷启动按原样计分)。
            for index in stride(from: 0, to: music.count, by: 7) {
                music[index].artistName = "  "
                music[index].albumTitle = index.isMultiple(of: 2) ? " " : nil
                music[index].genre = index.isMultiple(of: 3) ? "\t" : ""
            }
            try catalog.apply(upserts: music)
            let reference = try #require(DiscoveryFeatureColumns(songs: LibraryCatalogDashboardQueriesTests.visibleMusic(catalog)))
            let streamed = try #require(try catalog.discoveryFeatureColumns())
            #expect(streamed.key == (try catalog.discoveryTableKey()), "the key of the version it read")
            let left = try reference.makeTable()
            let right = try streamed.columns.makeTable()
            #expect(left.count == music.count)
            #expect(left.byteCount == right.byteCount, "seed \(seed) disabled \(disabled.sorted())")
            let expected = Self.picture(left)
            let actual = Self.picture(right)
            #expect(expected == actual, "seed \(seed) disabled \(disabled.sorted())")
            // 只有空白的写法:键是空的,原样的标志是「非空」。
            if let position = (0..<right.count).first(where: { right.ids[$0] == music[0].id }) {
                #expect(right.artistName[position] == DiscoveryFeatureTable.noKey)
                #expect(right.hasArtistName[position])
            }
        }
    }

    @Test("Resuming a Home walk preserves order, original strings, external flags and album date precedence")
    func highlightProjection() throws {
        let temporary = try Self.exoticCatalog(seed: 23, disabled: ["src-smb"])
        let catalog = temporary.catalog
        var songs = try LibraryCatalogDashboardQueriesTests.visibleMusic(catalog)
        let template = try #require(songs.first)
        for index in 0...LibraryCatalogWalk<Int>.batchSize {
            var song = template
            song.id = "highlight-\(index)"
            song.filePath = "/Music/highlight-\(index).flac"
            song.coverArtFileName = "cover\0\(index)"
            song.albumID = "album\0\(index / 3)"
            song.isExternal = index.isMultiple(of: 3)
            song.serverDateAdded = Date(timeIntervalSinceReferenceDate: 10)
            song.serverAlbumDateAdded = index.isMultiple(of: 2) ? Date(timeIntervalSinceReferenceDate: 20) : nil
            songs.append(song)
        }
        try catalog.apply(upserts: Array(songs.suffix(LibraryCatalogWalk<Int>.batchSize + 1)))
        let expected = try LibraryCatalogDashboardQueriesTests.visibleMusic(catalog).map { song in
            LibraryHighlightFields(
                id: song.id, albumID: song.albumID, coverArtFileName: song.coverArtFileName,
                trackNumber: song.trackNumber, dateAdded: song.dateAdded,
                albumDateAdded: RecentlyAddedAlbumPolicy.date(for: song), isExternal: song.isExternal == true
            )
        }
        let before = catalog.walkedRows.songs
        var actual: [LibraryHighlightFields] = []
        let walk = LibraryCatalogWalk<Int>([.highlights(.visibleMusic) { actual.append($0) }]) { _ in actual.count }
            .finishing { count, _ in count }
        let stopped = try walk.advance(in: catalog) { !actual.isEmpty }
        #expect(stopped == nil)
        #expect(walk.rowsRead == LibraryCatalogWalk<Int>.batchSize)
        let count = try walk.advance(in: catalog) { false }
        #expect(count == expected.count)
        #expect(actual == expected)
        #expect(catalog.walkedRows.songs == before)
    }

    @Test("Artwork previews retain file paths, cover identities and catalog order without decoding unrelated tags")
    func artworkPreviewProjection() throws {
        let temporary = try Self.exoticCatalog(seed: 13, disabled: ["src-smb"])
        let catalog = temporary.catalog
        var expected: [LibraryArtworkPreviewSongRow] = []
        try catalog.forEachSong(.visibleMusic) { _, song in
            expected.append(LibraryArtworkPreviewSongRow(
                id: song.id, sourceID: song.sourceID, albumID: song.albumID, artistID: song.artistID,
                coverArtFileName: song.coverArtFileName, filePath: song.filePath, isMusic: true
            ))
            return true
        }
        #expect(expected.contains { $0.filePath.contains("\0") })
        #expect(expected.contains { $0.albumID?.contains("\0") == true })
        var actual: [LibraryArtworkPreviewSongRow] = []
        try catalog.forEachArtworkPreviewSong(.visibleMusic) { actual.append($0) }
        #expect(actual == expected)
    }

    @Test("A cancelled build gives nothing, not a partial table")
    func cancelledBuild() throws {
        let temporary = try LibraryCatalogDashboardQueriesTests.makeCatalog(seed: 11, disabled: [])
        var checks = 0
        let built = try temporary.catalog.discoveryFeatureColumns {
            checks += 1
            return checks > 0
        }
        #expect(built == nil)
    }

    @Test("Streaming the columns one song at a time builds the same table as the list initializer")
    func appendEqualsListInitializer() throws {
        var rng = CatalogTestRandom(seed: 5)
        let songs = (0..<700).map { CatalogSongFactory.randomSong(&rng, index: $0, exotic: false) }
        let listed = try #require(DiscoveryFeatureColumns(songs: songs))
        var appended = DiscoveryFeatureColumns()
        for song in songs { appended.append(song) }
        appended.finish()
        #expect(Self.picture(try listed.makeTable()) == Self.picture(try appended.makeTable()))
        // 原样字段非空的三个标志与 `?.isEmpty == false` 一一对应。
        let table = try appended.makeTable()
        for (position, song) in songs.enumerated() {
            #expect(table.hasArtistName[position] == (song.artistName?.isEmpty == false))
            #expect(table.hasAlbumTitle[position] == (song.albumTitle?.isEmpty == false))
            #expect(table.hasGenre[position] == (song.genre?.isEmpty == false))
            #expect(table.hasCoverArt[position] == (song.coverArtFileName?.isEmpty == false))
            #expect(table.year[position] == song.year)
        }
    }

    // MARK: - R2: the projection

    /// 一张表写成的字节(固定的标记与修订号):两份各列写出的字节逐个相同,表就相同。
    static func bytes(_ columns: DiscoveryFeatureColumns) throws -> Data {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("discovery-bytes-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: url) }
        try columns.write(to: url, revision: 7, token: UUID(uuid: (1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16)))
        return try Data(contentsOf: url)
    }

    /// 带极端值的随机曲库:字符串含 NUL(标题、专辑、封面,另把几首的艺人、风格、专辑 / 艺人 id、路径也塞进 NUL)、
    /// 时长与加入时间是 NaN / -0.0 / 无穷,只有空白与缺失的艺人、多值风格、离谱的年份、Apple Music 的行、停用的源。
    static func exoticCatalog(seed: UInt64, disabled: Set<String>) throws -> TemporaryCatalog {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        try catalog.setGroupingConfiguration(LibraryGroupingConfiguration(unknownArtist: "Unknown Artist"))
        var rng = CatalogTestRandom(seed: seed)
        var songs = (0..<400).map { CatalogSongFactory.randomSong(&rng, index: $0, exotic: true) }
        for index in songs.indices {
            switch index % 11 {
            case 0: songs[index].artistName = "  "
            case 1: songs[index].artistName = nil
            case 2: songs[index].genre = "Rock; Pop/Jazz"
            case 3: songs[index].artistName = "Ada\0Lovelace"
            case 4: songs[index].genre = "Ro\0ck"
            case 5:
                songs[index].albumID = "album\0id"
                songs[index].artistID = "artist\0id"
            case 6: songs[index].filePath = "Music/x\0y/\(index).flac"
            case 7: songs[index].year = rng.pick([Int.min, Int.max, -1, 0, 30_000])
            case 8: songs[index].duration = rng.pick([Double.nan, -0.0, 0, Double.infinity, -1])
            case 9: songs[index].dateAdded = Date(timeIntervalSinceReferenceDate: rng.pick([Double.nan, -0.0, 0]))
            default: songs[index].coverArtFileName = rng.pick([nil, "", "\0", "cover.jpg"])
            }
        }
        try catalog.apply(upserts: songs)
        for sourceID in disabled.sorted() { try catalog.setSourceEnabled(false, sourceID: sourceID) }
        // `Song` 现在把非有限的时长、加入时间规整掉了(C3),旧版本写下的行里还有:直接改几行的列与 extra 里的原值
        // (NaN、-0.0 记在 extra,无穷存在列里),看投影与整首解码是不是同样规整。
        let musicRowids = Array(try catalog.rowList(.visibleMusic).rowids.prefix(12))
        func bits(_ tag: UInt8, _ value: Double) -> [UInt8] {
            [tag] + withUnsafeBytes(of: value.bitPattern.littleEndian) { Array($0) }
        }
        typealias Column = LibraryCatalogSongCodec.Column
        let durationTag = LibraryCatalogSongCodec.Tag.doubleOverride + UInt8(Column.duration)
        let dateTag = LibraryCatalogSongCodec.Tag.doubleOverride + UInt8(Column.dateAdded)
        try catalog.pool.write { db in
            for (index, rowid) in musicRowids.enumerated() {
                switch index % 4 {
                case 0:
                    try db.execute(sql: "UPDATE song SET duration = 0, extra = ? WHERE rowid = ?",
                                   arguments: [Data([ExtraWriter.version] + bits(durationTag, .nan)), rowid])
                case 1:
                    try db.execute(sql: "UPDATE song SET duration = 0, extra = ? WHERE rowid = ?",
                                   arguments: [Data([ExtraWriter.version] + bits(durationTag, -0.0)), rowid])
                case 2:
                    // 列与 extra 一起改(写入方总是两边一起写):路径的原值若在 extra 里,也一并去掉。
                    try db.execute(sql: "UPDATE song SET duration = 9e999, filePath = '', extra = NULL WHERE rowid = ?",
                                   arguments: [rowid])
                default:
                    try db.execute(sql: "UPDATE song SET dateAdded = 0, extra = ? WHERE rowid = ?",
                                   arguments: [Data([ExtraWriter.version] + bits(dateTag, .nan) + bits(durationTag, .infinity)), rowid])
                }
            }
        }
        return temporary
    }

    @Test("The projection gives the same fields as decoding whole rows, and the same table bytes", arguments: [UInt64(2), 13, 47])
    func projectionEqualsWholeRows(seed: UInt64) throws {
        for disabled in [Set<String>(), ["src-smb", "primuse.appleMusic.system"]] {
            let temporary = try Self.exoticCatalog(seed: seed, disabled: disabled)
            let catalog = temporary.catalog
            let music = try LibraryCatalogDashboardQueriesTests.visibleMusic(catalog)
            #expect(music.count > 100, "seed \(seed): the fixture needs music")
            var projected: [DiscoveryFeatureFields] = []
            var matchRows: [String] = []
            _ = try catalog.readingOneVersion { read in
                try read.forEachDiscoveryFields(.visibleMusic) { projected.append($0); return true }
                try read.forEachSongTitleAndArtist(.visibleMusic) { id, title, artist, playable in
                    matchRows.append([id, title, artist ?? "<nil>", "\(playable)"].joined(separator: "|"))
                    return true
                }
            }
            #expect(projected.count == music.count)
            for (fields, song) in zip(projected, music) {
                let expected = DiscoveryFeatureFields(song)
                #expect(fields.hasSameTableInputs(as: expected), "seed \(seed): \(song.id)")
                #expect(fields.isPlayable == song.isPlayable)
                #expect(fields.coverArtFileName == song.coverArtFileName)
            }
            #expect(matchRows == music.map { [$0.id, $0.title, $0.artistName ?? "<nil>", "\($0.isPlayable)"].joined(separator: "|") })
            // 原值在 extra 里的那几种都出现过(否则这个比对证明不了什么)。
            #expect(music.contains { $0.title.contains("\0") } && music.contains { $0.artistName?.contains("\0") == true })
            #expect(music.contains { $0.duration.sign == .minus }, "a -0.0 duration from extra")
            #expect(music.contains { $0.dateAdded.timeIntervalSinceReferenceDate == 0 }, "a NaN date added, normalized")
            let reference = try #require(DiscoveryFeatureColumns(songs: music))
            let streamed = try #require(try catalog.discoveryFeatureColumns())
            #expect(try Self.bytes(streamed.columns) == Self.bytes(reference), "seed \(seed) disabled \(disabled.sorted())")
            #expect(Self.picture(try streamed.columns.makeTable()) == Self.picture(try reference.makeTable()))
        }
    }

    private final class CapturedSQL: @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [String] = []
        func append(_ sql: String) { lock.withLock { seen.append(sql) } }
        var all: [String] { lock.withLock { seen } }
    }

    @Test("Rowid-ordered scans never spill a temp B-tree, and song_kind_rowid drives minority-kind scans")
    func rowidOrderScansAvoidTempBTreeAndUseKindRowidIndex() throws {
        let fixture = try LibraryCatalogSortParityTests.makeFixture(seed: 407, count: 160)
        let catalog = fixture.temporary.catalog
        try catalog.setSourceEnabled(false, sourceID: fixture.songs[0].sourceID)

        let expectedSpokenSet = Set(try catalog.songs(
            ids: fixture.songs.map(\.id), scope: LibrarySongScope(kinds: [.spokenWord])
        ).map(\.id))
        let expectedRowidOrderedSpokenIDs = try catalog.pool.read { db in
            try String.fetchAll(db, sql: """
                SELECT s.id FROM song s
                WHERE +s.kind = \(LibraryCatalogContentKind.spokenWord.rawValue)
                  AND +s.sourceKey NOT IN (SELECT key FROM source WHERE enabled = 0)
                ORDER BY s.rowid
                """)
        }
        #expect(Set(expectedRowidOrderedSpokenIDs) == expectedSpokenSet)

        func explainPlans(_ run: (LibraryCatalog) throws -> Void) throws -> [(sql: String, plan: String)] {
            let captured = CapturedSQL()
            SlowStatementLogTesting.install(LibraryCatalogSlowStatementLog(threshold: 0) { _, _, sql in
                if sql.contains("ORDER BY s.rowid") { captured.append(sql) }
            })
            defer { SlowStatementLogTesting.uninstall() }
            let traced = try LibraryCatalog(path: fixture.temporary.path)
            defer { traced.close() }
            try run(traced)
            return try traced.pool.read { db in
                try Array(Set(captured.all)).map { sql in
                    let placeholders = sql.filter { $0 == "?" }.count
                    let args = StatementArguments(Array(repeating: DatabaseValue(value: 0), count: placeholders))
                    let detail = try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN \(sql)", arguments: args)
                        .map { row -> String in row["detail"] }
                        .joined(separator: " | ")
                    return (sql, detail)
                }
            }
        }

        var streamedSpoken: [String] = []
        let withIndexPlans = try explainPlans { traced in
            _ = try traced.discoveryFeatureColumns()
            _ = try traced.rowList(LibrarySongScope(kinds: [.spokenWord]))
            _ = try traced.firstSongIDs(LibrarySongScope(kinds: [.ambient]), limit: 3)
            try traced.forEachSong(LibrarySongScope(kinds: [.spokenWord])) { _, song in
                streamedSpoken.append(song.id)
                return true
            }
        }
        #expect(streamedSpoken == expectedRowidOrderedSpokenIDs)
        #expect(!withIndexPlans.isEmpty)
        for entry in withIndexPlans {
            #expect(!entry.plan.contains("TEMP B-TREE FOR ORDER BY"), "temp B-tree in \(entry.sql): \(entry.plan)")
            #expect(!entry.plan.contains("song_sort_dateAdded"), "dateAdded index in \(entry.sql): \(entry.plan)")
        }
        #expect(withIndexPlans.contains { $0.plan.contains("song_kind_rowid") })

        // 旧目录尚未在后台建好 `song_kind_rowid` 时:退回主键顺序扫描,同样不建临时排序 B-tree,之后由后台补建。
        try catalog.pool.write { db in
            try db.execute(sql: "DROP INDEX \(LibraryCatalogSchema.kindRowidIndexName)")
            try LibraryCatalog.removeMeta(LibraryCatalog.MetaKey.sortIndexesPending, in: db)
        }
        var fallbackSpoken: [String] = []
        let withoutIndexPlans = try explainPlans { traced in
            try traced.forEachSong(LibrarySongScope(kinds: [.spokenWord])) { _, song in
                fallbackSpoken.append(song.id)
                return true
            }
        }
        #expect(fallbackSpoken == expectedRowidOrderedSpokenIDs)
        for entry in withoutIndexPlans {
            #expect(!entry.plan.contains("TEMP B-TREE FOR ORDER BY"), "temp B-tree without index: \(entry.plan)")
        }
        let reopened = try LibraryCatalog(path: fixture.temporary.path)
        defer { reopened.close() }
        #expect(try reopened.hasPendingSortIndexes())
        #expect(try reopened.buildPendingSortIndexes())
        let indexNames = try reopened.pool.read { db in
            try Set(String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type = 'index'"))
        }
        #expect(indexNames.contains(LibraryCatalogSchema.kindRowidIndexName))
    }

    @Test("firstGenreIDs matches genres().prefix(limit).map(\\.id) across disabled sources and mixed kinds")
    func firstGenreIDsMatchesFullGenresPrefix() throws {
        let fixture = try LibraryCatalogSortParityTests.makeFixture(seed: 409, count: 220)
        let catalog = fixture.temporary.catalog
        for disabledFirst in [false, true] {
            if disabledFirst {
                try catalog.setSourceEnabled(false, sourceID: fixture.songs[0].sourceID)
            }
            let fullIDs = try catalog.genres().map(\.id)
            #expect(fullIDs.count >= 3)
            #expect(try catalog.firstGenreIDs(limit: 0).isEmpty)
            for limit in [1, 3, fullIDs.count, fullIDs.count + 5] {
                let actual = try catalog.firstGenreIDs(limit: limit)
                #expect(actual == Array(fullIDs.prefix(limit)), "limit=\(limit) disabledFirst=\(disabledFirst)")
            }
        }
    }
}
