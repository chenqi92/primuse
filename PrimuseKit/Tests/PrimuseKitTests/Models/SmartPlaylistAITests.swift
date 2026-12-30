import Foundation
import Testing
@testable import PrimuseKit

@Suite("AI smart playlist persistence")
struct SmartPlaylistAITests {
    @Test func editorialDescriptionSurvivesRegenerationAndCanBeCleared() throws {
        let original = AISmartPlaylistConfiguration().appending(prompt: "Night drive", selections: [])
        var smart = SmartPlaylist(name: "Radio", aiConfiguration: original)
        func roundTrip(_ value: SmartPlaylist) throws -> SmartPlaylist {
            try JSONDecoder().decode(SmartPlaylist.self, from: JSONEncoder().encode(value))
        }
        #expect(try roundTrip(smart).displayDescription == "Night drive")
        smart.descriptionText = "After the last light"
        smart.aiConfiguration = original.appending(prompt: "More jazz", selections: [])
        #expect(try roundTrip(smart).displayDescription == "After the last light")
        smart.descriptionText = ""
        let cleared = try roundTrip(smart)
        #expect(cleared.displayDescription.isEmpty)
        #expect(cleared.aiConfiguration?.lastPrompt == "More jazz")
        smart.descriptionText = nil
        #expect(try roundTrip(smart).displayDescription == "More jazz")
    }

    @Test func editingSceneReplacesSongsAndRoundTripsThePrompt() throws {
        let old = selection(songID: "old", filePath: "/old.flac")
        let new = selection(songID: "new", filePath: "/new.flac")
        let initial = AISmartPlaylistConfiguration(generationSongCount: 50)
            .appending(prompt: "sad", selections: [old])
        let scene = initial.replacingScene(prompt: "  sweet\nromantic music  ", selections: [new, new])
        let restored = try JSONDecoder().decode(AISmartPlaylistConfiguration.self, from: JSONEncoder().encode(scene))
        #expect(restored.isListeningScene == true)
        #expect(restored.effectiveGenerationSongCount == 50)
        #expect(restored.lastPrompt == "sweet romantic music")
        #expect(restored.selections.map(\.identity.songID) == ["new"])
        #expect(initial.selections.map(\.identity.songID) == ["old"])
    }

    @Test func olderAIPlaylistsRemainOrdinaryPlaylists() throws {
        let data = Data(#"{"prompts":[],"selections":[]}"#.utf8)
        let restored = try JSONDecoder().decode(AISmartPlaylistConfiguration.self, from: data)
        #expect(restored.isListeningScene == nil)
        #expect(restored.effectiveGenerationSongCount == 25)
        #expect(restored.appending(prompt: "more", selections: []).isListeningScene == nil)
    }

    @Test(arguments: [0, 1001])
    func outOfRangeGenerationCountUsesTheDefault(count: Int) {
        let config = AISmartPlaylistConfiguration(generationSongCount: count)
        #expect(config.effectiveGenerationSongCount == 25)
    }

    @Test func aThousandTracksCanBeEnteredInTheEditorsLocaleAndRestored() throws {
        for identifier in ["en_US", "fr_FR", "ar_EG"] {
            let locale = Locale(identifier: identifier)
            let formatted = 1000.formatted(.number.locale(locale))
            #expect(AISmartPlaylistConfiguration.generationSongCount(from: formatted, locale: locale) == 1000)
            #expect(AISmartPlaylistConfiguration.generationSongCount(from: "１０１", locale: locale) == 101)
            #expect(AISmartPlaylistConfiguration.generationSongCount(from: "1.5", locale: locale) == nil)
        }
        let selections = (0..<1000).map { selection(songID: String($0), filePath: "/\($0).flac") }
        let original = AISmartPlaylistConfiguration(selections: selections, generationSongCount: 1000)
        let decoded = try JSONDecoder().decode(AISmartPlaylistConfiguration.self, from: JSONEncoder().encode(original))
        #expect(decoded.effectiveGenerationSongCount == 1000)
        #expect(decoded.selections == selections)
    }

    @Test func legacyPlaylistWithoutKindDecodesAsRuleBased() throws {
        let legacy = SmartPlaylist(
            id: "legacy",
            name: "Legacy",
            rules: [
                SmartPlaylistRule(field: .genre, op: .contains, value: "Jazz")
            ]
        )

        let data = try JSONEncoder().encode(legacy)
        let decoded = try JSONDecoder().decode(SmartPlaylist.self, from: data)

        #expect(decoded.kind == nil)
        #expect(decoded.aiConfiguration == nil)
        #expect(decoded.effectiveKind == .rules)
        #expect(decoded.ruleCount == 1)
    }

    @Test func aiPlaylistRoundTripsPromptHistoryAndSelections() throws {
        let first = selection(songID: "one", filePath: "/one.flac", reason: "  Warm\nopening  ")
        let duplicate = selection(songID: "other-id", filePath: "/one.flac")
        let second = selection(songID: "two", filePath: "/two.flac")
        let configuration = AISmartPlaylistConfiguration()
            .appending(prompt: "  quiet\nnight   music  ", selections: [first, duplicate])
            .appending(prompt: "add something brighter", selections: [second])
        let playlist = SmartPlaylist(
            id: "ai",
            name: "Night",
            kind: .ai,
            aiConfiguration: configuration
        )

        let data = try JSONEncoder().encode(playlist)
        let decoded = try JSONDecoder().decode(SmartPlaylist.self, from: data)

        #expect(decoded.effectiveKind == .ai)
        #expect(decoded.aiConfiguration?.prompts.map(\.text) == [
            "quiet night music",
            "add something brighter",
        ])
        #expect(decoded.aiConfiguration?.selections.map(\.identity.songID) == ["one", "two"])
        #expect(decoded.aiConfiguration?.selections.first?.reason == "Warm opening")
        #expect(decoded.aiConfiguration?.lastPrompt == "add something brighter")
    }

    private func selection(
        songID: String,
        filePath: String,
        reason: String? = nil
    ) -> AISmartPlaylistSelection {
        AISmartPlaylistSelection(
            identity: SongIdentity(
                songID: songID,
                title: songID,
                artistName: "Artist",
                duration: 180,
                cloudAccountID: "account",
                filePath: filePath
            ),
            reason: reason
        )
    }
}

@Suite("Smart playlist rule compatibility")
struct SmartPlaylistRuleCompatibilityTests {
    private func song(_ id: String, genre: String?, comment: String?) -> Song {
        var song = Song(id: id, title: id, fileFormat: .flac, filePath: "/\(id).flac", sourceID: "s", genre: genre)
        song.comment = comment
        return song
    }

    private func matchedIDs(_ rules: [SmartPlaylistRule], in songs: [Song]) -> [String] {
        let smart = SmartPlaylist(name: "T", ruleGroups: [SmartPlaylistRuleGroup(rules: rules)])
        let filter = SmartPlaylistCompiledFilter.compile(smart)
        return songs.filter { filter.matches(song: $0) }.map(\.id)
    }

    @Test("An equals rule with an empty value matches the songs that have no such value")
    func emptyValueEqualsMatchesSongsWithoutValue() {
        let songs = [song("tagged", genre: "Jazz", comment: "live"), song("bare", genre: nil, comment: nil)]
        #expect(matchedIDs([.init(field: .genre, op: .equals, value: "")], in: songs) == ["bare"])
        #expect(matchedIDs([.init(field: .genre, op: .notEquals, value: "")], in: songs) == ["tagged"])
        #expect(matchedIDs([.init(field: .comment, op: .equals, value: "")], in: songs) == ["bare"])
        // As it was before the rule language grew: an empty value is a value, not a blank row.
        #expect(matchedIDs([.init(field: .year, op: .equals, value: "")], in: songs).isEmpty)
    }

    @Test("A playlist made only of blank rules is evaluated as before, not turned into all songs; blank rows next to real rules are ignored")
    func blankRulesNeverWidenAPlaylist() {
        let songs = [song("tagged", genre: "Jazz", comment: nil), song("bare", genre: nil, comment: nil)]
        // Before: `contains ""` was evaluated literally (it matched nothing), never dropped to "everything".
        #expect(matchedIDs([.init(field: .title, op: .contains, value: "")], in: songs).isEmpty)
        // A half-filled draft row beside a real rule is still ignored.
        #expect(matchedIDs([.init(field: .title, op: .contains, value: ""), .init(field: .genre, op: .equals, value: "")], in: songs) == ["bare"])
    }

    @Test("Blank editor rows are still cleaned before saving, unrecognized rules are not")
    func sanitizingKeepsUnrecognizedRules() throws {
        let json = #"{"id":"r1","field":"futureField","op":"equals","value":""}"#
        let unknown = try JSONDecoder().decode(SmartPlaylistRule.self, from: Data(json.utf8))
        let blank = SmartPlaylistRule(field: .title, op: .contains, value: "")
        let group = SmartPlaylistRuleGroup(rules: [blank, unknown])
        #expect(group.sanitizedForSave()?.rules.map(\.id) == ["r1"])

        // 编辑器里没填值的行照旧清掉,不看运算符:「流派 是 (空)」的草稿行不会被存成「没有流派的歌」。
        let blankEquals = SmartPlaylistRule(field: .genre, op: .equals, value: "  ")
        #expect(blankEquals.isEffectivelyEmpty)
        #expect(!blankEquals.isIgnorableBlank)
        #expect(SmartPlaylistRuleGroup(rules: [blankEquals]).sanitizedForSave() == nil)
    }

    @Test("A playlist with unknown fields and operators decodes, is not evaluated for them, and re-encodes unchanged")
    func unknownFieldAndOperatorRoundTrip() throws {
        let json = """
        {"id":"p","name":"N","rules":[{"id":"a","field":"futureField","op":"equals","value":"x"},\
        {"id":"b","field":"genre","op":"futureOp","value":"y"},{"id":"c","field":"title","op":"contains","value":"t"}],\
        "combinator":"and","sortField":"dateAdded","sortDirection":"descending",\
        "createdAt":0,"updatedAt":0,"isDeleted":false}
        """
        let smart = try JSONDecoder().decode(SmartPlaylist.self, from: Data(json.utf8))
        #expect(smart.rules.map(\.isUnrecognized) == [true, true, false])

        let encoded = try JSONEncoder().encode(smart)
        let object = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        let rules = try #require(object["rules"] as? [[String: Any]])
        #expect(rules.map { $0["field"] as? String } == ["futureField", "genre", "title"])
        #expect(rules.map { $0["op"] as? String } == ["equals", "futureOp", "contains"])
        #expect(try JSONDecoder().decode(SmartPlaylist.self, from: encoded) == smart)

        // Not evaluated: only the recognized rule filters.
        let songs = [song("t1", genre: nil, comment: nil), song("x", genre: nil, comment: nil)]
        #expect(matchedIDs(smart.rules, in: songs) == ["t1"])

        // Editing the rule makes it a normal rule again.
        var edited = smart.rules[0]
        edited.field = .genre
        #expect(!edited.isUnrecognized)
    }
}
