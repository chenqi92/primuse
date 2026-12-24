import Foundation
import GRDB
import Testing
@testable import PrimuseKit

/// Mac 首页在目录上的几个查询(6c 单元 4 U2a)与逐首数内存里的歌逐项一致:统计、最新加入的几首、
/// 「最近添加」的专辑顺序(随机曲库,含停用的源、外部条目、加入时间相同的歌)。
@Suite("Dashboard queries on the catalog", .serialized)
struct LibraryCatalogDashboardQueriesTests {
    /// 随机曲库;歌的 `albumID` 换成分组给它的专辑 id(App 里写进目录的就是这个),留几首对不上的。
    /// 三分之一的歌共用几个加入时间,两成标成外部条目。
    /// `adjust` 在写进目录之前再改一遍每首歌。
    static func makeCatalog(
        seed: UInt64, disabled: Set<String>, adjust: (inout Song, inout CatalogTestRandom) -> Void = { _, _ in }
    ) throws -> TemporaryCatalog {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        try catalog.setGroupingConfiguration(LibraryGroupingConfiguration(unknownArtist: "Unknown Artist"))
        var rng = CatalogTestRandom(seed: seed)
        let sharedDates = (0..<4).map { Date(timeIntervalSinceReferenceDate: 700_000_000 + Double($0) * 3_600) }
        var songs = (0..<500).map { index -> Song in
            var song = CatalogSongFactory.randomSong(&rng, index: index, exotic: false)
            if rng.chance(33) { song.dateAdded = rng.pick(sharedDates) }
            song.isExternal = rng.chance(20) ? true : (rng.chance(10) ? false : nil)
            adjust(&song, &rng)
            return song
        }
        try catalog.apply(upserts: songs)
        var albumIDBySongID: [String: String] = [:]
        for album in try catalog.albums(keys: catalog.albumKeys(visibleOnly: false).keys, visibleCounts: false) {
            for song in try catalog.songs(rowids: catalog.albumSongRowList(albumID: album.id).rowids) {
                albumIDBySongID[song.id] = album.id
            }
        }
        for index in songs.indices where !rng.chance(5) {
            songs[index].albumID = albumIDBySongID[songs[index].id]
        }
        try catalog.apply(upserts: songs)
        for sourceID in disabled.sorted() { try catalog.setSourceEnabled(false, sourceID: sourceID) }
        return temporary
    }

    /// 可见音乐,库内顺序(从目录本身读出来,和内存里的 `musicSongs` 同一组)。
    static func visibleMusic(_ catalog: LibraryCatalog) throws -> [Song] {
        let rowids = Array(try catalog.rowList(.visibleMusic).rowids)
        var songs: [Song] = []
        var start = 0
        while start < rowids.count {
            let end = min(rowids.count, start + LibraryScale.maxMaterializedRows)
            songs += try catalog.songs(rowids: rowids[start..<end])
            start = end
        }
        return songs
    }

    @Test("Statistics equal a pass over the visible music", arguments: [UInt64(5), 17, 64])
    func statistics(seed: UInt64) throws {
        for disabled in [Set<String>(), ["src-nas", "src-webdav"]] {
            let temporary = try Self.makeCatalog(seed: seed, disabled: disabled)
            let songs = try Self.visibleMusic(temporary.catalog)
            #expect(songs.count > 50, "seed \(seed): the fixture needs music")
            var expected = LibraryCatalogSongStatistics(count: songs.count)
            for song in songs {
                expected.totalDuration += max(0, song.duration)
                if song.isPlayable { expected.playableCount += 1 }
                if song.coverArtFileName?.isEmpty == false { expected.withCoverCount += 1 }
                if song.lyricsFileName?.isEmpty == false {
                    expected.withLyricsFileCount += 1
                } else if !LyricsExpectationPolicy.expectsLyrics(title: song.title, genre: song.genre) {
                    expected.lyricsNotExpectedCount += 1
                }
            }
            let actual = try temporary.catalog.songStatistics(.visibleMusic)
            let context = "seed \(seed) disabled \(disabled.sorted())"
            #expect(actual.count == expected.count, "\(context)")
            #expect(actual.playableCount == expected.playableCount, "\(context)")
            #expect(actual.withCoverCount == expected.withCoverCount, "\(context)")
            #expect(actual.withLyricsFileCount == expected.withLyricsFileCount, "\(context)")
            #expect(actual.lyricsNotExpectedCount == expected.lyricsNotExpectedCount, "\(context)")
            #expect(abs(actual.totalDuration - expected.totalDuration) < 0.001, "\(context): duration")
        }
    }

    /// 一半的歌换成古典、纯音乐和容易混淆的流派(一首可以有几个值),四分之一的歌名带上伴奏一类的字样。
    static let lyricsGenres = [
        "Classical", "古典音乐", "Piano", "Instrumental", "纯音乐", "Opera", "Pop", "Classical Crossover", "Symphonic Metal",
    ]
    static let lyricsTitleSuffixes = [
        " (Instrumental)", " OFF VOCAL ver.", "（伴奏）", "【伴奏】", " - 伴奏", "-伴奏", "_伴奏", "[伴奏]", "［伴奏］", "\u{3000}伴奏", "钢琴伴奏", "无伴奏合唱",
        " 纯音乐版", "(純伴奏)", "(消音版)", " (オフボーカル)", " (인스트루멘탈)", " (Live)",
    ]

    @Test("Songs that need no lyrics are the ones LyricsExpectationPolicy names", arguments: [UInt64(7), 41])
    func lyricsNotExpected(seed: UInt64) throws {
        let temporary = try Self.makeCatalog(seed: seed, disabled: ["src-nas"]) { song, rng in
            if rng.chance(50) { song.genre = (0..<rng.int(1...2)).map { _ in rng.pick(Self.lyricsGenres) }.joined(separator: "; ") }
            if rng.chance(25) { song.title += rng.pick(Self.lyricsTitleSuffixes) }
        }
        let songs = try Self.visibleMusic(temporary.catalog)
        let missing = songs.filter { $0.lyricsFileName?.isEmpty != false }
        let expected = missing.filter { !LyricsExpectationPolicy.expectsLyrics(title: $0.title, genre: $0.genre) }.count
        #expect(expected > 10 && expected < missing.count - 10, "seed \(seed): the fixture needs both kinds")
        let withLyrics = songs.filter { $0.lyricsFileName?.isEmpty == false }
        let sungAnyway = withLyrics.filter { !LyricsExpectationPolicy.expectsLyrics(title: $0.title, genre: $0.genre) }.count
        #expect(sungAnyway > 0, "seed \(seed): the fixture needs classical or instrumental songs with lyrics")
        let statistics = try temporary.catalog.songStatistics(.visibleMusic)
        #expect(statistics.lyricsNotExpectedCount == expected, "seed \(seed)")
        #expect(statistics.withLyricsFileCount == withLyrics.count, "seed \(seed): songs with lyrics all count")
    }

    @Test("The statistics scan the song table once instead of going through the date index")
    func statisticsPlan() throws {
        let temporary = try Self.makeCatalog(seed: 11, disabled: []) { song, rng in song.genre = rng.pick(Self.lyricsGenres) }
        let plan = try temporary.catalog.pool.read { db in
            let scope = LibrarySongScope.visibleMusic
            let (sql, arguments) = try scope.whereClause(in: db, indexingKind: scope.indexesKindInAggregates)
            let term = try LibraryCatalog.lyricsNotExpectedTerm(in: db)
            return try Row.fetchAll(
                db,
                sql: "EXPLAIN QUERY PLAN SELECT total(s.flags), count(CASE WHEN \(term) THEN 1 END) FROM song s WHERE \(sql)",
                arguments: arguments
            ).map { row -> String in row["detail"] }
        }
        #expect(plan.contains { $0 == "SCAN s" }, "plan: \(plan)")
        #expect(!plan.contains { $0.contains("song_sort_") }, "plan: \(plan)")
        #expect(!plan.contains { $0.contains("SCAN songGenre") || $0.contains("SCAN g") }, "plan: \(plan)")
    }

    @Test("Newest songs equal a stable sort of the visible music by date added", arguments: [UInt64(2), 31])
    func newestSongs(seed: UInt64) throws {
        let temporary = try Self.makeCatalog(seed: seed, disabled: ["src-smb"])
        let songs = try Self.visibleMusic(temporary.catalog)
        let expected = songs.sorted { $0.dateAdded > $1.dateAdded }.prefix(40).map(\.id)
        let rows = try temporary.catalog.newestSongRowList(.visibleMusic, limit: 40)
        #expect(try temporary.catalog.songs(rowids: rows.rowids).map(\.id) == expected)
        #expect(try temporary.catalog.newestSongRowList(.visibleMusic, limit: 0).rowids.isEmpty)
    }

    /// Mac 首页的写法(每首歌自己的加入时间、只看可见音乐)走 S5c 的 `recentlyAddedAlbumBrowseKeys`。
    @Test("Recently added albums of the Mac dashboard follow RecentlyAddedAlbumPolicy", arguments: [UInt64(3), 29, 88])
    func recentlyAddedAlbums(seed: UInt64) throws {
        for disabled in [Set<String>(), ["src-nas"]] {
            let temporary = try Self.makeCatalog(seed: seed, disabled: disabled)
            let catalog = temporary.catalog
            let songs = try Self.visibleMusic(catalog)
            let albums = try catalog.albums(keys: catalog.albumKeys(visibleOnly: true).keys, visibleCounts: true)
            #expect(albums.count > 20, "seed \(seed): the fixture needs a real album wall")
            for including in [true, false] {
                var index = RecentlyAddedAlbumPolicy.Index(includingExternalSongs: including)
                for song in songs { index.add(song, addedDate: song.dateAdded) }
                let expected = index.sorted(albums: albums).map(\.id)
                let context = "seed \(seed) disabled \(disabled.sorted()) including \(including)"
                let keys = try catalog.recentlyAddedAlbumBrowseKeys(
                    scope: .visibleMusic, includingExternalSongs: including, dateRule: .songDateAdded
                ).keys
                #expect(try catalog.albums(keys: keys, visibleCounts: true).map(\.id) == expected, "\(context): order")
            }
        }
    }
}
