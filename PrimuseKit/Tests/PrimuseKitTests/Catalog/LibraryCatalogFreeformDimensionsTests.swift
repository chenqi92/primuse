import Foundation
import Testing
@testable import PrimuseKit

@Suite("Freeform dimension buckets and SQLite rule matching on LibraryCatalog", .serialized)
struct LibraryCatalogFreeformDimensionsTests {
    @Test func homeCategoriesMatchExactVisibleTagsInDisplayOrder() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        func track(_ id: String, _ genre: String, _ year: Int, _ mood: String, source: String = "main") -> Song {
            var song = Song(id: id, title: id, albumTitle: year < 2000 ? "First" : "Second", artistName: "Artist",
                            duration: 123, fileFormat: .flac, filePath: "/\(id).flac",
                            sourceID: source, genre: genre, year: year)
            song.contentMetadata = SongContentMetadata(mood: mood, language: "en; zh")
            return song
        }
        try catalog.apply(upserts: [
            track("B", "Pop; Rock", 1999, "Happy; Calm"),
            track("A", "Rock", 1990, "calm"),
            track("C", "Rockabilly", 2000, "Calmer"),
            track("D", "Rock", 1995, "Calm", source: "hidden")
        ])
        try catalog.setSourceEnabled(false, sourceID: "hidden")
        let rock = try #require(catalog.genres().first(where: { $0.name == "Rock" }))
        #expect(try catalog.genres(topBySongCount: 1) == [rock])
        let genre = HomeFreeformBlockSource.genre(genreID: rock.id, genreName: "Rock", granularity: .songs)
        #expect(try catalog.freeformCategorySongIDs(source: genre, sort: .title, limit: 8) == ["A", "B"])
        #expect(try catalog.freeformCategorySongIDs(source: genre, sort: .releaseYear, limit: 1) == ["B"])
        let albums = try catalog.freeformCategoryAlbums(source: genre, sort: .title, limit: 3)
        #expect(albums.map(\.title) == ["First"])
        func ids(_ field: HomeFreeformTagField, _ value: String) throws -> [String] {
            try catalog.freeformCategorySongIDs(source: .tagValue(field: field, value: value, granularity: .songs),
                                                sort: .title, limit: 10)
        }
        #expect(try ids(.decade, "1990") == ["A", "B"])
        #expect(try ids(.decade, "1991").isEmpty)
        #expect(try ids(.language, "zh") == ["A", "B", "C"])
        #expect(try ids(.mood, "Calm") == ["A", "B"])
        for (op, expected) in [(SmartPlaylistOperator.equals, ["A", "B"]), (.notEquals, ["C"])] {
            let group = SmartPlaylistRuleGroup(rules: [.init(field: .mood, op: op, value: "Calm")])
            let result = try catalog.matchFreeformRuleGroup(group, sortOrder: .title, limit: 10)
            #expect(result?.songIDs == expected)
        }
    }

    @Test("Aggregates visible languages, moods, and decades while excluding disabled sources")
    func aggregatesVisibleDimensions() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog

        var s1 = Song(
            id: "s1",
            title: "某首歌",
            albumTitle: "晨光集",
            artistName: "陈试声",
            duration: 269,
            fileFormat: .flac,
            filePath: "/Mandopop/a.flac",
            sourceID: "src-enabled",
            year: 2003
        )
        s1.contentMetadata = SongContentMetadata(mood: "温暖; 怀旧", language: "国语")

        var s2 = Song(
            id: "s2",
            title: "河岸来信",
            albumTitle: "What's the Sample",
            artistName: "林小测",
            duration: 259,
            fileFormat: .flac,
            filePath: "/Cantopop/b.flac",
            sourceID: "src-enabled",
            year: 2006
        )
        s2.contentMetadata = SongContentMetadata(mood: "抒情", language: "粤语")

        var s3 = Song(
            id: "s3",
            title: "Hidden Track",
            duration: 180,
            fileFormat: .mp3,
            filePath: "/Other/c.mp3",
            sourceID: "src-disabled",
            year: 1995
        )
        s3.contentMetadata = SongContentMetadata(mood: "激昂", language: "法语")

        try catalog.apply(upserts: [s1, s2, s3])
        try catalog.setSourceEnabled(false, sourceID: "src-disabled")

        let snapshot = try catalog.freeformDimensionsSnapshot()
        #expect(snapshot.languages.map(\.value).contains("国语"))
        #expect(snapshot.languages.map(\.value).contains("粤语"))
        #expect(!snapshot.languages.map(\.value).contains("法语"))

        #expect(snapshot.moods.map(\.value).contains("温暖"))
        #expect(snapshot.moods.map(\.value).contains("抒情"))
        #expect(!snapshot.moods.map(\.value).contains("激昂"))

        #expect(snapshot.decades == [LibraryFreeformTagBucket(value: "2000", songCount: 2)])
    }

    @Test("Fast SQLite rule matcher handles OR/AND presets, hybrid language tags, disabled sources, sort orders, and truncation")
    func matchesFreeformRuleGroupsFast() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog

        var mandoTagSong = Song(
            id: "mando-tag",
            title: "灯塔",
            albumTitle: "灯塔",
            artistName: "陈试声",
            duration: 299,
            fileFormat: .flac,
            filePath: "/Music/Track1.flac",
            sourceID: "src-main",
            sampleRate: 96_000,
            genre: "Pop",
            year: 2004
        )
        mandoTagSong.contentMetadata = SongContentMetadata(mood: "温暖", language: "国语")

        let mandoGenreSong = Song(
            id: "mando-genre",
            title: "暮色航线",
            albumTitle: "暮色航线",
            artistName: "张测友",
            duration: 304,
            fileFormat: .mp3,
            filePath: "/Music/Classic/Track2.mp3",
            sourceID: "src-main",
            sampleRate: 44_100,
            genre: "Mandopop",
            year: 1993
        )

        var cantoSong = Song(
            id: "canto-1",
            title: "晚风里的纸船",
            albumTitle: "远湾集",
            artistName: "Testora",
            duration: 326,
            fileFormat: .alac,
            filePath: "/Music/Cantonese/Testora.m4a",
            sourceID: "src-main",
            sampleRate: 48_000,
            genre: "Rock",
            year: 1993
        )
        cantoSong.contentMetadata = SongContentMetadata(language: "粤语")

        var disabledMando = Song(
            id: "disabled-mando",
            title: "隐身曲",
            duration: 200,
            fileFormat: .flac,
            filePath: "/Disabled/x.flac",
            sourceID: "src-off",
            genre: "华语流行",
            year: 1998
        )
        disabledMando.contentMetadata = SongContentMetadata(language: "国语")

        try catalog.apply(upserts: [mandoTagSong, mandoGenreSong, cantoSong, disabledMando])
        try catalog.setSourceEnabled(false, sourceID: "src-off")

        // 1. Hybrid OR preset (Mandopop: language=国语 OR genre=Mandopop, excluding disabled source)
        let mandopopMatch = try #require(
            try catalog.matchFreeformRuleGroup(
                HomeFreeformPreset.mandopop.ruleGroup,
                sortOrder: .releaseYear,
                limit: 10
            )
        )
        #expect(mandopopMatch.totalCount == 2)
        #expect(mandopopMatch.songIDs == ["mando-tag", "mando-genre"])

        // 2. Limit truncation still returns exact totalCount
        let truncated = try #require(
            try catalog.matchFreeformRuleGroup(
                HomeFreeformPreset.mandopop.ruleGroup,
                sortOrder: .releaseYear,
                limit: 1
            )
        )
        #expect(truncated.totalCount == 2)
        #expect(truncated.songIDs == ["mando-tag"])

        // 3. Cantopop hybrid OR (matches both language=粤语 and directory=Cantonese without duplicating)
        let cantopopMatch = try #require(
            try catalog.matchFreeformRuleGroup(
                HomeFreeformPreset.cantopop.ruleGroup,
                sortOrder: .title,
                limit: 10
            )
        )
        #expect(cantopopMatch.totalCount == 1)
        #expect(cantopopMatch.songIDs == ["canto-1"])

        // 4. Pure SQL AND range (90s: year >= 1990 AND year <= 1999)
        let ninetiesMatch = try #require(
            try catalog.matchFreeformRuleGroup(
                HomeFreeformPreset.nineties.ruleGroup,
                sortOrder: .title,
                limit: 10
            )
        )
        #expect(ninetiesMatch.totalCount == 2)
        #expect(Set(ninetiesMatch.songIDs) == Set(["mando-genre", "canto-1"]))

        // 5. Pure SQL OR lossless preset (flac + alac, excluding mp3)
        let losslessMatch = try #require(
            try catalog.matchFreeformRuleGroup(
                HomeFreeformPreset.lossless.ruleGroup,
                sortOrder: .releaseYear,
                limit: 10
            )
        )
        #expect(losslessMatch.totalCount == 2)
        #expect(losslessMatch.songIDs == ["mando-tag", "canto-1"])

        // 6. Play-history dependent field returns nil so SmartPlaylistEngine handles it
        let historyGroup = SmartPlaylistRuleGroup(
            rules: [SmartPlaylistRule(field: .playCount, op: .greaterThan, value: "3")],
            combinator: .and
        )
        #expect(try catalog.matchFreeformRuleGroup(historyGroup, sortOrder: .recentlyAdded, limit: 10) == nil)
    }
}
