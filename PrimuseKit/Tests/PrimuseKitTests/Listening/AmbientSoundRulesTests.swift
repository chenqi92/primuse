import Foundation
import Testing
@testable import PrimuseKit

@Suite("Ambient sound rules")
struct AmbientSoundRulesTests {
    static func song(
        _ id: String = "s",
        title: String = "Song",
        artist: String? = "Ada",
        album: String? = "Album",
        genre: String? = nil,
        path: String? = nil,
        duration: Double = 200,
        source: String = "nas"
    ) -> Song {
        Song(
            id: id, title: title, albumTitle: album, artistName: artist, duration: duration,
            fileFormat: .flac, filePath: path ?? "/Music/\(id).flac", sourceID: source, genre: genre
        )
    }

    static func rules(
        _ rules: [SmartPlaylistRule],
        combinator: SmartPlaylistCombinator = .and,
        excluded: Bool = false
    ) -> AmbientSoundRules {
        AmbientSoundRules(groups: [SmartPlaylistRuleGroup(rules: rules, combinator: combinator, isExcluded: excluded)])
    }

    static func rule(_ field: SmartPlaylistField, _ op: SmartPlaylistOperator, _ value: String) -> SmartPlaylistRule {
        SmartPlaylistRule(field: field, op: op, value: value)
    }

    @Test("Empty rules, and rules that can only use excluded fields, match nothing (a smart playlist would match everything)")
    func emptyMatchesNothing() {
        #expect(AmbientSoundRules.empty.isEmpty)
        #expect(!AmbientSoundRules.empty.matches(Self.song()))
        let onlyExcluded = Self.rules([
            Self.rule(.isFavorite, .equals, "true"),
            Self.rule(.playCount, .greaterThan, "3"),
            Self.rule(.dateAdded, .greaterThan, "days:7"),
            Self.rule(.sourceID, .equals, "nas"),
        ], combinator: .or)
        #expect(onlyExcluded.isEmpty)
        #expect(!onlyExcluded.matches(Self.song()))
        #expect(onlyExcluded.ruleCount == 4)
        #expect(onlyExcluded.fingerprint == "empty")
    }

    @Test("Excluded fields are kept but not evaluated; the other rules of the group still apply")
    func excludedFieldsAreSkipped() {
        let rules = Self.rules([
            Self.rule(.genre, .contains, "rain"),
            Self.rule(.isInPlaylist, .equals, "p1"),
            Self.rule(.lastPlayedAt, .greaterThan, "days:3"),
        ])
        #expect(!rules.isEmpty)
        #expect(rules.matches(Self.song(genre: "Rain Sounds")))
        #expect(!rules.matches(Self.song(genre: "Rock")))
        #expect(rules.groups.first?.rules.count == 3)
        #expect(!AmbientSoundRules.editableFields.contains(.isFavorite))
        #expect(!AmbientSoundRules.editableFields.contains(.sourceID))
        #expect(!AmbientSoundRules.editableFields.contains(.dateAdded))
        #expect(AmbientSoundRules.editableFields.contains(.genre))
        #expect(AmbientSoundRules.editableFields.contains(.directory))
    }

    @Test("Groups, any/all, nested subgroups and excluded groups work as in smart playlists")
    func groupSemantics() {
        let nested = AmbientSoundRules(groups: [
            SmartPlaylistRuleGroup(
                rules: [Self.rule(.durationSec, .greaterThan, "600")],
                combinator: .and,
                subgroups: [SmartPlaylistRuleGroup(
                    rules: [Self.rule(.title, .contains, "rain"), Self.rule(.title, .contains, "ocean")],
                    combinator: .or
                )]
            ),
            SmartPlaylistRuleGroup(rules: [Self.rule(.albumTitle, .contains, "live")], isExcluded: true),
        ])
        #expect(nested.matches(Self.song(title: "Heavy Rain", duration: 3600)))
        #expect(nested.matches(Self.song(title: "Ocean Waves", duration: 900)))
        #expect(!nested.matches(Self.song(title: "Heavy Rain", duration: 300)))
        #expect(!nested.matches(Self.song(title: "Fire", duration: 3600)))
        #expect(!nested.matches(Self.song(title: "Heavy Rain", album: "Live Album", duration: 3600)))

        let any = AmbientSoundRules(
            groups: [
                SmartPlaylistRuleGroup(rules: [Self.rule(.genre, .equals, "ambient")]),
                SmartPlaylistRuleGroup(rules: [Self.rule(.directory, .contains, "white noise")]),
            ],
            groupCombinator: .or
        )
        #expect(any.matches(Self.song(genre: "Ambient")))
        #expect(any.matches(Self.song(path: "/Volumes/Sleep/White Noise/fan.flac")))
        #expect(!any.matches(Self.song(genre: "Pop")))
    }

    @Test("The answer does not depend on this device's artist settings or language: unknown artist is an empty name")
    func fixedEvaluationContext() {
        let noArtist = Self.rules([Self.rule(.artistName, .equals, "")])
        #expect(noArtist.matches(Self.song(artist: nil)))
        #expect(!noArtist.matches(Self.song(artist: "Ada")))
        // 默认拆分:「Rain / Ocean」拆成两位,等于其中一位就算。
        let split = Self.rules([Self.rule(.artistName, .equals, "ocean")])
        #expect(split.matches(Self.song(artist: "Rain / Ocean")))
    }

    @Test("Saving drops draft rows and empty groups and renumbers ids; the stored form round-trips")
    func sanitizeAndRoundTrip() throws {
        let draft = AmbientSoundRules(
            groups: [
                SmartPlaylistRuleGroup(rules: [Self.rule(.title, .contains, "rain"), Self.rule(.title, .contains, "  ")]),
                SmartPlaylistRuleGroup(rules: [Self.rule(.genre, .contains, "")]),
            ],
            groupCombinator: .or
        )
        let saved = draft.sanitizedForSave()
        #expect(saved.groups.count == 1)
        #expect(saved.groups[0].id == "g1")
        #expect(saved.groups[0].rules.map(\.id) == ["r2"])
        #expect(saved.groupCombinator == .or)
        #expect(saved.matches(Self.song(title: "Rain")) && draft.matches(Self.song(title: "Rain")))

        let data = try #require(saved.storedData())
        let decoded = AmbientSoundRules.decode(data)
        #expect(decoded == saved)
        #expect(decoded.fingerprint == saved.fingerprint)
        #expect(decoded.matches(Self.song(title: "Rain")))

        #expect(AmbientSoundRules.empty.storedData() == nil)
        #expect(AmbientSoundRules.decode(nil) == .empty)
        #expect(AmbientSoundRules.decode(Data("not json".utf8)) == .empty)
    }

    @Test("Rules written by a newer version with unknown fields are kept on a round trip and not evaluated")
    func unknownFieldsSurvive() throws {
        let json = """
        {"groupCombinator":"or","groups":[{"id":"g1","combinator":"and","isExcluded":false,"rules":[
          {"id":"r1","field":"loudness","op":"greaterThan","value":"3"},
          {"id":"r2","field":"title","op":"contains","value":"rain"}]}]}
        """
        let rules = AmbientSoundRules.decode(Data(json.utf8))
        #expect(rules.ruleCount == 2)
        #expect(rules.matches(Self.song(title: "Rain")))
        let again = AmbientSoundRules.decode(try #require(rules.storedData()))
        #expect(String(decoding: try #require(again.storedData()), as: UTF8.self).contains("loudness"))
    }

    @Test("The fingerprint ignores rule ids and changes with the content")
    func fingerprint() {
        var first = Self.rule(.title, .contains, "rain")
        first.id = "a"
        var second = Self.rule(.title, .contains, "rain")
        second.id = "b"
        #expect(Self.rules([first]).fingerprint == Self.rules([second]).fingerprint)
        #expect(Self.rules([first]).fingerprint != Self.rules([Self.rule(.title, .contains, "ocean")]).fingerprint)
        #expect(Self.rules([first]).fingerprint != Self.rules([first], excluded: true).fingerprint)
    }

    @Test("A rule set needs a group that is not an exclusion")
    func includedGroup() {
        #expect(Self.rules([Self.rule(.title, .contains, "rain")]).hasIncludedGroup)
        #expect(!Self.rules([Self.rule(.title, .contains, "rain")], excluded: true).hasIncludedGroup)
    }
}
