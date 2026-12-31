import Foundation
import Testing
@testable import PrimuseKit

@Suite("Smart playlist directory rule and large-folder genre sort")
struct LibraryCatalogSmartPlaylistDirectoryTests {
    @Test("SmartPlaylistField.directory uses text valueKind and supports only string operators")
    func directoryFieldOperators() {
        #expect(SmartPlaylistField.directory.valueKind == .text)
        #expect(!SmartPlaylistField.directory.requiresPostFilter)
        let supported = SmartPlaylistOperator.allCases.filter { $0.supports(SmartPlaylistField.directory.valueKind) }
        #expect(supported == [.equals, .notEquals, .contains, .notContains])
    }

    @Test("Directory extraction normalizes leading/trailing slashes, case, URLs, home paths, sandbox Documents, and serverFilePath")
    func directoryExtractionAndMatching() {
        let nasSong = Song(
            id: "nas-1", title: "Track", fileFormat: .flac,
            filePath: "/Music/Lossless/Rock/01 Track.flac", sourceID: "nas"
        )
        #expect(SmartPlaylistDirectoryPolicy.candidateDirectories(for: nasSong) == ["music/lossless/rock"])
        for variant in ["/Music/Lossless/Rock", "/Music/Lossless/Rock/", "Music/Lossless/Rock/", "music/lossless/rock"] {
            let target = SmartPlaylistDirectoryPolicy.normalizedTarget(variant)
            #expect(SmartPlaylistDirectoryPolicy.matches(song: nasSong, op: .equals, normalizedTarget: target))
            #expect(!SmartPlaylistDirectoryPolicy.matches(song: nasSong, op: .notEquals, normalizedTarget: target))
        }
        for sub in ["/Lossless/", "Lossless/", "/lossless", "Music/Lossless"] {
            let target = SmartPlaylistDirectoryPolicy.normalizedTarget(sub)
            #expect(SmartPlaylistDirectoryPolicy.matches(song: nasSong, op: .contains, normalizedTarget: target))
            #expect(!SmartPlaylistDirectoryPolicy.matches(song: nasSong, op: .notContains, normalizedTarget: target))
        }

        // URL with credentials + CUE fragment strips authority, query, and fragment
        let urlCueSong = Song(
            id: "webdav-1", title: "Cue", fileFormat: .flac,
            filePath: "https://user:secret_dir@host.example.com/Library/Classical%20Works/CD1.flac?token=secret#cuetrack=2",
            sourceID: "webdav"
        )
        #expect(SmartPlaylistDirectoryPolicy.candidateDirectories(for: urlCueSong) == ["library/classical works"])
        #expect(!SmartPlaylistDirectoryPolicy.matches(
            song: urlCueSong, op: .contains,
            normalizedTarget: SmartPlaylistDirectoryPolicy.normalizedTarget("secret_dir")
        ))
        #expect(SmartPlaylistDirectoryPolicy.matches(
            song: urlCueSong, op: .contains,
            normalizedTarget: SmartPlaylistDirectoryPolicy.normalizedTarget("/Classical Works/")
        ))

        // macOS home directory matches both /Users/<name>/... and ~/...
        let macSong = Song(
            id: "mac-1", title: "Miles", fileFormat: .flac,
            filePath: "/Users/alice/Music/Jazz/KindOfBlue.flac", sourceID: "local"
        )
        #expect(SmartPlaylistDirectoryPolicy.matches(
            song: macSong, op: .equals,
            normalizedTarget: SmartPlaylistDirectoryPolicy.normalizedTarget("~/Music/Jazz/")
        ))
        #expect(SmartPlaylistDirectoryPolicy.matches(
            song: macSong, op: .equals,
            normalizedTarget: SmartPlaylistDirectoryPolicy.normalizedTarget("/Users/alice/Music/Jazz")
        ))

        // iOS sandbox container UUID is stripped before Documents
        let sandboxSong = Song(
            id: "ios-1", title: "Imported", fileFormat: .mp3,
            filePath: "/private/var/mobile/Containers/Data/Application/ABCD1234-5678/Documents/Imports/Indie/01.mp3",
            sourceID: "local"
        )
        #expect(SmartPlaylistDirectoryPolicy.candidateDirectories(for: sandboxSong) == ["documents/imports/indie"])
        #expect(!SmartPlaylistDirectoryPolicy.matches(
            song: sandboxSong, op: .contains,
            normalizedTarget: SmartPlaylistDirectoryPolicy.normalizedTarget("abcd1234")
        ))

        // Subsonic/Navidrome serverFilePath with opaque playback ID
        var serverSong = Song(
            id: "sub-1", title: "Server Track", fileFormat: .flac,
            filePath: "tr-987654", sourceID: "navidrome"
        )
        serverSong.serverFilePath = "/media/Soundtracks/OST/02.flac"
        #expect(SmartPlaylistDirectoryPolicy.candidateDirectories(for: serverSong) == ["media/soundtracks/ost"])

        // Apple Music songs have no file directory
        let appleMusicSong = Song(
            id: "am-1", title: "Stream", fileFormat: .aac,
            filePath: "apple-music://123456", sourceID: AppleMusicLibraryIdentity.sourceID
        )
        #expect(SmartPlaylistDirectoryPolicy.candidateDirectories(for: appleMusicSong).isEmpty)
        #expect(!SmartPlaylistDirectoryPolicy.matches(
            song: appleMusicSong, op: .contains,
            normalizedTarget: SmartPlaylistDirectoryPolicy.normalizedTarget("apple-music")
        ))
        #expect(SmartPlaylistDirectoryPolicy.matches(
            song: appleMusicSong, op: .notContains,
            normalizedTarget: SmartPlaylistDirectoryPolicy.normalizedTarget("rock")
        ))
    }

    @Test("Catalog SQL/cursor directory matching uses filePath, serverFilePath, and fileParent inferenceDirectory without materializing library")
    func catalogDirectoryMatchingAndCandidateStreaming() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog

        var serverSong = Song(
            id: "srv", title: "OST", fileFormat: .flac,
            filePath: "item-42", sourceID: "subsonic"
        )
        serverSong.serverFilePath = "/srv/OST/ Anime /01.flac"

        let cloudSong = Song(
            id: "cloud", title: "Cloud Track", fileFormat: .flac,
            filePath: "file-id-1", sourceID: "cloud-drive"
        )
        let localRock = Song(
            id: "rock", title: "Rock Track", fileFormat: .flac,
            filePath: "/Music/Rock/Live/01.flac", sourceID: "local"
        )
        let localJazz = Song(
            id: "jazz", title: "Jazz Track", fileFormat: .flac,
            filePath: "/Music/Jazz/01.flac", sourceID: "local"
        )
        let appleMusic = Song(
            id: "am", title: "AM Track", fileFormat: .aac,
            filePath: "apple-music://999", sourceID: AppleMusicLibraryIdentity.sourceID
        )

        try catalog.apply(upserts: [serverSong, cloudSong, localRock, localJazz, appleMusic])
        try catalog.setFolderParents(sourceID: "cloud-drive", parents: ["file-id-1": "/CloudMusic/Rock/Studio"])

        let rockRows = try catalog.matchingDirectorySongRowids(op: .contains, value: "/Rock/")
        #expect(try catalog.songIDs(rowids: rockRows) == ["cloud", "rock"])

        let exactJazz = try catalog.matchingDirectorySongRowids(op: .equals, value: "music/jazz/")
        #expect(try catalog.songIDs(rowids: exactJazz) == ["jazz"])

        let withoutRockExcludingAM = try catalog.matchingDirectorySongRowids(
            op: .notContains,
            value: "rock",
            excludedSourceID: AppleMusicLibraryIdentity.sourceID
        )
        #expect(try catalog.songIDs(rowids: withoutRockExcludingAM) == ["srv", "jazz"])

        var streamedIDs: [String] = []
        try catalog.forEachSmartPlaylistCandidate(
            .visible,
            excludedSourceID: AppleMusicLibraryIdentity.sourceID,
            requiredDirectoryRules: [(op: .equals, normalizedTarget: SmartPlaylistDirectoryPolicy.normalizedTarget("/CloudMusic/Rock/Studio/"))]
        ) { song, inferenceDirectory in
            streamedIDs.append(song.id)
            #expect(inferenceDirectory == "/CloudMusic/Rock/Studio")
            return true
        }
        #expect(streamedIDs == ["cloud"])
    }

    @Test("Catalog folderGenreOrdered matches LibraryFolderBrowsePolicy.sortedSongs with empty genres last and ID tie-break")
    func catalogFolderGenreOrderedParity() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        let songs: [Song] = [
            Song(id: "s-3", title: "Three", fileFormat: .flac, filePath: "/Music/03.flac", sourceID: "nas", genre: nil),
            Song(id: "s-1", title: "One", fileFormat: .flac, filePath: "/Music/01.flac", sourceID: "nas", genre: "   "),
            Song(id: "s-2", title: "Two", fileFormat: .flac, filePath: "/Music/02.flac", sourceID: "nas", genre: ""),
            Song(id: "r-2", title: "Rock B", fileFormat: .flac, filePath: "/Music/04.flac", sourceID: "nas", genre: "Rock"),
            Song(id: "r-1", title: "Rock A", fileFormat: .flac, filePath: "/Music/05.flac", sourceID: "nas", genre: "rock"),
            Song(id: "a-1", title: "Ambient", fileFormat: .flac, filePath: "/Music/06.flac", sourceID: "nas", genre: "Ambient"),
        ]
        try catalog.apply(upserts: songs)
        let source = LibraryFolderSourceDescriptor(
            sourceID: "nas", displayName: "NAS", scanRoots: ["/Music"], pathSemantics: .hierarchical
        )
        let index = try LibraryFolderIndexBuilder.build(
            sources: [source],
            catalog: LibraryFolderCatalogInput(catalog: catalog, kinds: nil, ordersSpokenWordLikeShelf: false),
            unlistedSource: { _ in nil }
        )
        let nodeID = try #require(index.nodeID(containingSongID: "r-1"))

        for (ascending, listOrder) in [(true, LibrarySongSortOrder.genre), (false, LibrarySongSortOrder.genreDescending)] {
            let fromCatalog = try catalog.folderGenreOrdered(
                in: nodeID, scope: .displayed, index: index, ascending: ascending
            )
            let expected = LibraryFolderBrowsePolicy.sortedSongs(songs, order: .sorted(listOrder)).map(\.id)
            #expect(fromCatalog.ids == expected)
            // 空流派排在最后;同为空的按 id,跟着方向。
            #expect(Array(fromCatalog.ids.suffix(3)) == (ascending ? ["s-1", "s-2", "s-3"] : ["s-3", "s-2", "s-1"]))
        }
    }

    @Test("All 9 expanded SmartPlaylistField cases declare expected valueKind, post-filter flags, and supported operators")
    func expandedFieldMetadataAndOperators() {
        let textFields: [SmartPlaylistField] = [.albumArtist, .composer, .comment, .mood, .language]
        for field in textFields {
            #expect(field.valueKind == .text)
            #expect(!field.requiresPostFilter)
            let ops = SmartPlaylistOperator.allCases.filter { $0.supports(field.valueKind) }
            #expect(ops == [.equals, .notEquals, .contains, .notContains])
        }

        let numericFields: [SmartPlaylistField] = [.discNumber, .bpm, .sampleRate]
        for field in numericFields {
            #expect(field.valueKind == .integer)
            #expect(!field.requiresPostFilter)
            let ops = SmartPlaylistOperator.allCases.filter { $0.supports(field.valueKind) }
            #expect(ops == [.equals, .notEquals, .greaterThan, .lessThan, .between])
        }

        #expect(SmartPlaylistField.isFavorite.valueKind == .boolean)
        #expect(SmartPlaylistField.isFavorite.requiresPostFilter)
        let boolOps = SmartPlaylistOperator.allCases.filter { $0.supports(SmartPlaylistField.isFavorite.valueKind) }
        #expect(boolOps == [.equals, .notEquals])
    }

    @Test("Legacy JSON snapshots without combinator/subgroups or with ruleCombinator and all/any aliases decode compatibly")
    func legacySmartPlaylistDecodingCompatibility() throws {
        // 1. Old v1 snapshot missing combinator, ruleGroups, isDeleted, sortDirection
        let legacyV1JSON = Data("""
        {
          "id": "legacy-v1",
          "name": "Old Favorites",
          "rules": [
            { "id": "r1", "field": "genre", "op": "equals", "value": "Rock" },
            { "id": "r2", "field": "year", "op": "greaterThan", "value": "1995" }
          ]
        }
        """.utf8)
        let v1 = try JSONDecoder().decode(SmartPlaylist.self, from: legacyV1JSON)
        #expect(v1.combinator == .all)
        #expect(v1.effectiveRuleGroups.count == 1)
        #expect(v1.effectiveRuleGroups[0].combinator == .and)
        #expect(v1.effectiveRuleGroups[0].subgroups.isEmpty)
        #expect(v1.ruleCount == 2)

        // 2. Snapshot using ruleCombinator + "any"/"all" strings and ruleGroups missing combinator/subgroups/isExcluded
        let legacyV2JSON = Data("""
        {
          "id": "legacy-v2",
          "name": "Migrated RuleCombinator",
          "ruleCombinator": "any",
          "ruleGroups": [
            {
              "id": "g1",
              "rules": [
                { "id": "r1", "field": "mood", "op": "contains", "value": "Chill" }
              ]
            },
            {
              "id": "g2",
              "ruleCombinator": "any",
              "isExcluded": true,
              "rules": [
                { "id": "r2", "field": "bpm", "op": "lessThan", "value": "80" }
              ]
            }
          ]
        }
        """.utf8)
        let v2 = try JSONDecoder().decode(SmartPlaylist.self, from: legacyV2JSON)
        #expect(v2.combinator == .or)
        #expect(v2.effectiveGroupCombinator == .and)
        #expect(v2.effectiveRuleGroups.count == 2)
        #expect(v2.effectiveRuleGroups[0].combinator == .all)
        #expect(!v2.effectiveRuleGroups[0].isExcluded)
        #expect(v2.effectiveRuleGroups[0].subgroups.isEmpty)
        #expect(v2.effectiveRuleGroups[1].combinator == .any)
        #expect(v2.effectiveRuleGroups[1].isExcluded)

        // 3. Round-trip nested subgroups and depth clamping beyond maxDepth (= 4)
        var deep = SmartPlaylistRuleGroup(
            id: "d6",
            rules: [SmartPlaylistRule(id: "r6", field: .title, op: .contains, value: "TooDeep")]
        )
        for level in (0...5).reversed() {
            deep = SmartPlaylistRuleGroup(
                id: "d\(level)",
                rules: [SmartPlaylistRule(id: "r\(level)", field: .title, op: .contains, value: "L\(level)")],
                combinator: level.isMultiple(of: 2) ? .all : .any,
                subgroups: [deep]
            )
        }
        let nestedPlaylist = SmartPlaylist(id: "nested-rt", name: "Nested", ruleGroups: [deep])
        let encoded = try JSONEncoder().encode(nestedPlaylist)
        let restored = try JSONDecoder().decode(SmartPlaylist.self, from: encoded)
        // Root (depth 0) + 4 subgroup levels (depths 1..4) = 5 rules kept; depth 5..6 pruned
        #expect(restored.ruleCount == SmartPlaylistRuleGroup.maxDepth + 1)
    }

    @Test("All 9 new fields evaluate accurately in memory and via LibraryCatalog cursor streaming")
    func allNineNewFieldsCatalogAndMemoryEvaluation() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog

        var songA = Song(
            id: "a", title: "Anthem", albumTitle: "Anthology", artistName: "Band A",
            albumArtistName: "Various Artists", discNumber: 1, duration: 210,
            fileFormat: .flac, filePath: "/Music/Disc1/01.flac", sourceID: "nas",
            bitRate: 1411, sampleRate: 96_000, genre: "Rock", year: 2020
        )
        songA.composer = "Kieran Vale"
        songA.comment = "Remastered 24bit"
        songA.mood = "Energetic Uplifting"
        songA.language = "English"
        songA.bpm = 128

        var songB = Song(
            id: "b", title: "Ballad", albumTitle: "Nocturne", artistName: "Singer B",
            albumArtistName: "Singer B", discNumber: 2, duration: 260,
            fileFormat: .flac, filePath: "/Music/Disc2/02.flac", sourceID: "nas",
            bitRate: 900, sampleRate: 44_100, genre: "Metal", year: 2018
        )
        songB.composer = "Juno Sample"
        songB.comment = "Live Acoustic"
        songB.mood = "Sad Melancholic"
        songB.language = "Japanese"
        songB.bpm = 76

        var songC = Song(
            id: "c", title: "Charger", albumTitle: "Forge", artistName: "Band C",
            albumArtistName: "Metal Collective", discNumber: 2, duration: 195,
            fileFormat: .mp3, filePath: "/Music/Disc2/03.mp3", sourceID: "nas",
            bitRate: 320, sampleRate: 48_000, genre: "Metal", year: 2022
        )
        songC.composer = "Ravi Placeholder"
        songC.comment = "Studio Cut"
        songC.mood = "Aggressive"
        songC.language = "Instrumental"
        songC.bpm = 150

        let songs = [songA, songB, songC]
        try catalog.apply(upserts: songs)
        let context = SmartPlaylistEvaluationContext(likedMembers: ["a", "c"], ratingBySongID: ["a": 5, "b": 2])

        func assertRule(_ rule: SmartPlaylistRule, expected: [String]) throws {
            let smart = SmartPlaylist(name: "Test", ruleGroups: [SmartPlaylistRuleGroup(rules: [rule])])
            let filter = SmartPlaylistCompiledFilter.compile(smart, context: context)
            let memoryIDs = songs.filter { filter.matches(song: $0) }.map(\.id)
            let catalogIDs = try catalog.matchingSmartPlaylistSongIDs(smart, context: context)
            #expect(memoryIDs == expected)
            #expect(catalogIDs == expected)
        }

        // 0. rating
        try assertRule(.init(field: .rating, op: .between, value: "4|5"), expected: ["a"])
        try assertRule(.init(field: .rating, op: .lessThan, value: "4"), expected: ["b"])
        try assertRule(.init(field: .rating, op: .notEquals, value: "5"), expected: ["b", "c"])
        try assertRule(.init(field: .rating, op: .equals, value: "0"), expected: ["c"])
        try assertRule(.init(field: .rating, op: .equals, value: "3"), expected: [])

        // 1. albumArtist
        try assertRule(.init(field: .albumArtist, op: .equals, value: "various artists"), expected: ["a"])
        try assertRule(.init(field: .albumArtist, op: .contains, value: "collective"), expected: ["c"])
        try assertRule(.init(field: .albumArtist, op: .notContains, value: "singer"), expected: ["a", "c"])

        // 2. composer
        try assertRule(.init(field: .composer, op: .contains, value: "vale"), expected: ["a"])
        try assertRule(.init(field: .composer, op: .equals, value: "juno sample"), expected: ["b"])
        try assertRule(.init(field: .composer, op: .notEquals, value: "juno sample"), expected: ["a", "c"])

        // 3. comment
        try assertRule(.init(field: .comment, op: .contains, value: "24bit"), expected: ["a"])
        try assertRule(.init(field: .comment, op: .notContains, value: "acoustic"), expected: ["a", "c"])

        // 4. mood
        try assertRule(.init(field: .mood, op: .contains, value: "sad"), expected: ["b"])
        try assertRule(.init(field: .mood, op: .equals, value: "aggressive"), expected: ["c"])

        // 5. language
        try assertRule(.init(field: .language, op: .equals, value: "japanese"), expected: ["b"])
        try assertRule(.init(field: .language, op: .notEquals, value: "japanese"), expected: ["a", "c"])

        // 6. discNumber
        try assertRule(.init(field: .discNumber, op: .equals, value: "2"), expected: ["b", "c"])
        try assertRule(.init(field: .discNumber, op: .lessThan, value: "2"), expected: ["a"])
        try assertRule(.init(field: .discNumber, op: .between, value: "1|1"), expected: ["a"])

        // 7. bpm
        try assertRule(.init(field: .bpm, op: .greaterThan, value: "120"), expected: ["a", "c"])
        try assertRule(.init(field: .bpm, op: .lessThan, value: "90"), expected: ["b"])
        try assertRule(.init(field: .bpm, op: .between, value: "100|140"), expected: ["a"])

        // 8. sampleRate
        try assertRule(.init(field: .sampleRate, op: .greaterThan, value: "48000"), expected: ["a"])
        try assertRule(.init(field: .sampleRate, op: .between, value: "44100|48000"), expected: ["b", "c"])
        try assertRule(.init(field: .sampleRate, op: .notEquals, value: "44100"), expected: ["a", "c"])

        // 9. isFavorite
        try assertRule(.init(field: .isFavorite, op: .equals, value: "true"), expected: ["a", "c"])
        try assertRule(.init(field: .isFavorite, op: .equals, value: "false"), expected: ["b"])
        try assertRule(.init(field: .isFavorite, op: .notEquals, value: "true"), expected: ["b"])
        try assertRule(.init(field: .isFavorite, op: .notEquals, value: "false"), expected: ["a", "c"])
    }

    @Test("Several moods in one tag each match an is / is not rule, in memory and through the catalog")
    func multiValueMoodsMatchEachMood() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        let moods: [(id: String, mood: String?)] = [
            ("joined", "Happy; Calm"), ("wide", "平静；Happy"), ("tight", "Dreamy;Calm"),
            ("single", " happy "), ("phrase", "Calm Night"), ("none", nil),
        ]
        let songs = moods.map { entry -> Song in
            var song = Song(
                id: entry.id, title: entry.id, fileFormat: .mp3,
                filePath: "/Music/\(entry.id).mp3", sourceID: "nas"
            )
            song.mood = entry.mood
            return song
        }
        try catalog.apply(upserts: songs)

        func assertRule(_ op: SmartPlaylistOperator, _ value: String, expected: [String]) throws {
            let smart = SmartPlaylist(
                name: "Mood", ruleGroups: [SmartPlaylistRuleGroup(rules: [.init(field: .mood, op: op, value: value)])]
            )
            let filter = SmartPlaylistCompiledFilter.compile(smart)
            #expect(songs.filter { filter.matches(song: $0) }.map(\.id) == expected)
            #expect(try catalog.matchingSmartPlaylistSongIDs(smart) == expected)
        }

        try assertRule(.equals, "Happy", expected: ["joined", "wide", "single"])
        try assertRule(.equals, "calm", expected: ["joined", "tight"])
        try assertRule(.equals, "平静", expected: ["wide"])
        try assertRule(.notEquals, "happy", expected: ["tight", "phrase", "none"])
        try assertRule(.contains, "calm", expected: ["joined", "tight", "phrase"])
        try assertRule(.notContains, "calm", expected: ["wide", "single", "none"])
        try assertRule(.equals, "", expected: ["none"])
    }

    @Test func tagSuggestionsPreferEditsAndRespectSourceVisibility() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        var edited = Song(id: "a", title: "A", fileFormat: .mp3, filePath: "/a.mp3", sourceID: "nas")
        edited.mood = "Energetic; Live, Acoustic"
        edited.userMetadataEditedAt = Date()
        var fromFile = Song(id: "b", title: "B", fileFormat: .mp3, filePath: "/b.mp3", sourceID: "disk")
        fromFile.mood = "energetic；Calm"
        try catalog.apply(upserts: [edited, fromFile])
        #expect(try catalog.customTagSuggestions(limit: 2) == ["Energetic", "Live, Acoustic"])
        #expect(try catalog.customTagSuggestions() == ["Energetic", "Live, Acoustic", "Calm"])
        #expect(try catalog.customTagSuggestions(limit: 0).isEmpty)
        try catalog.setSourceEnabled(false, sourceID: "nas")
        #expect(try catalog.customTagSuggestions() == ["energetic", "Calm"])
    }

    @Test("Moods split at semicolons and the user's genre separators, without the genre slash convention")
    func moodNamesFollowTheGenreSeparators() {
        #expect(MoodTagValues.browseNames(in: nil).isEmpty)
        #expect(MoodTagValues.browseNames(in: " ; ").isEmpty)
        #expect(MoodTagValues.browseNames(in: "Happy; Calm；happy\0Dreamy") == ["Happy", "Calm", "Dreamy"])

        // ID3 标签里流派的斜杠按惯例拆，情绪不套这个惯例，只跟着用户打开的符号拆。
        var song = Song(id: "id3", title: "id3", fileFormat: .mp3, filePath: "/Music/id3.mp3", sourceID: "nas")
        song.mood = "Calm/Dreamy, Warm"
        #expect(MoodTagValues.browseNames(for: song)
            == GenreTagValues.names(in: song.mood, alsoSplitting: GenreSplitPreference.current))
        if GenreSplitPreference.current.isEmpty {
            #expect(MoodTagValues.browseNames(for: song) == ["Calm/Dreamy, Warm"])
        }
    }

    @Test("Multilayer nested rule tree evaluates (Genre == Rock OR Genre == Metal) AND NOT (Mood contains Sad OR BPM < 90) without false SQL prefiltering")
    func multilayerNestedRuleTreeAndPrefilterSafety() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog

        func makeSong(
            id: String, genre: String, mood: String, bpm: Int, sampleRate: Int, dir: String
        ) -> Song {
            var s = Song(
                id: id, title: id, fileFormat: .flac,
                filePath: "/Music/\(dir)/\(id).flac", sourceID: "nas",
                sampleRate: sampleRate, genre: genre
            )
            s.mood = mood
            s.bpm = bpm
            return s
        }

        let songs = [
            makeSong(id: "rock-upbeat", genre: "Rock", mood: "Energetic", bpm: 128, sampleRate: 96_000, dir: "Studio"),
            makeSong(id: "rock-sad", genre: "Rock", mood: "Sad Ballad", bpm: 110, sampleRate: 96_000, dir: "Studio"),
            makeSong(id: "metal-slow", genre: "Metal", mood: "Dark", bpm: 82, sampleRate: 96_000, dir: "Studio"),
            makeSong(id: "metal-fast", genre: "Metal", mood: "Fierce", bpm: 165, sampleRate: 48_000, dir: "Live"),
            makeSong(id: "jazz-fast", genre: "Jazz", mood: "Joyful", bpm: 140, sampleRate: 96_000, dir: "Studio"),
        ]
        try catalog.apply(upserts: songs)

        // (Genre == Rock OR Genre == Metal) AND NOT (Mood contains Sad OR BPM < 90)
        // plus empty rule & empty excluded subgroup (must be safely ignored!)
        let exactTree = SmartPlaylist(
            name: "Workout Rock & Metal",
            ruleGroups: [
                SmartPlaylistRuleGroup(
                    rules: [SmartPlaylistRule(field: .comment, op: .contains, value: "")],
                    combinator: .all,
                    subgroups: [
                        SmartPlaylistRuleGroup(
                            rules: [
                                SmartPlaylistRule(field: .genre, op: .equals, value: "Rock"),
                                SmartPlaylistRule(field: .genre, op: .equals, value: "Metal"),
                            ],
                            combinator: .any
                        ),
                        SmartPlaylistRuleGroup(
                            rules: [
                                SmartPlaylistRule(field: .mood, op: .contains, value: "Sad"),
                                SmartPlaylistRule(field: .bpm, op: .lessThan, value: "90"),
                            ],
                            combinator: .any,
                            isExcluded: true
                        ),
                        SmartPlaylistRuleGroup(rules: [], isExcluded: true),
                    ]
                )
            ]
        )
        let exactFilter = SmartPlaylistCompiledFilter.compile(exactTree)
        // Neither OR branch nor negated subgroup may leak into SQL/directory prefilters!
        #expect(exactFilter.sqlPrefilters.isEmpty)
        #expect(exactFilter.requiredDirectoryRules.isEmpty)
        #expect(songs.filter { exactFilter.matches(song: $0) }.map(\.id) == ["rock-upbeat", "metal-fast"])
        #expect(try catalog.matchingSmartPlaylistSongIDs(exactTree) == ["rock-upbeat", "metal-fast"])

        // Deterministic top-level AND + nested positive AND subgroup DOES push down prefilters safely,
        // while sibling OR subgroup with directory/sampleRate does NOT prune other branches.
        let mixedPrefilterTree = SmartPlaylist(
            name: "Mixed Prefilter",
            ruleGroups: [
                SmartPlaylistRuleGroup(
                    rules: [SmartPlaylistRule(field: .sampleRate, op: .greaterThan, value: "44100")],
                    combinator: .all,
                    subgroups: [
                        SmartPlaylistRuleGroup(
                            rules: [SmartPlaylistRule(field: .directory, op: .contains, value: "music")],
                            combinator: .all,
                            subgroups: [
                                SmartPlaylistRuleGroup(
                                    rules: [
                                        SmartPlaylistRule(field: .directory, op: .contains, value: "live"),
                                        SmartPlaylistRule(field: .sampleRate, op: .equals, value: "96000"),
                                    ],
                                    combinator: .any
                                )
                            ]
                        )
                    ]
                )
            ]
        )
        let mixedFilter = SmartPlaylistCompiledFilter.compile(mixedPrefilterTree)
        #expect(mixedFilter.requiredDirectoryRules.count == 1)
        #expect(mixedFilter.requiredDirectoryRules.first?.normalizedTarget == "music")
        #expect(mixedFilter.sqlPrefilters == [.integerColumn(.sampleRate, .greaterThan, 44_100, 44_100)])
        let expectedMixed = songs.filter { mixedFilter.matches(song: $0) }.map(\.id)
        #expect(expectedMixed == ["rock-upbeat", "rock-sad", "metal-slow", "metal-fast", "jazz-fast"])
        #expect(try catalog.matchingSmartPlaylistSongIDs(mixedPrefilterTree) == expectedMixed)
    }
}
