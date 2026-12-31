import Foundation
import Testing
@testable import PrimuseKit

@Suite("Smart playlist ratings")
struct SmartPlaylistRatingPolicyTests {
    private static let ratings = ["one": 1, "two": 2, "three": 3, "four": 4, "five": 5]

    private static func song(_ id: String) -> Song {
        Song(id: id, title: id, fileFormat: .flac, filePath: "/\(id).flac", sourceID: "source")
    }

    private static let songs = ["one", "two", "three", "four", "five", "none"].map(song)

    private func matched(_ smart: SmartPlaylist, ratings: [String: Int] = Self.ratings) -> [String] {
        let filter = SmartPlaylistCompiledFilter.compile(smart, context: .init(ratingBySongID: ratings))
        return Self.songs.filter { filter.matches(song: $0) }.map(\.id)
    }

    private func matched(_ op: SmartPlaylistOperator, _ value: String) -> [String] {
        matched(SmartPlaylist(name: "r", rules: [SmartPlaylistRule(field: .rating, op: op, value: value)]))
    }

    @Test func comparesTheStarsASongHas() {
        #expect(matched(.equals, "1") == ["one"])
        #expect(matched(.between, "1|3") == ["one", "two", "three"])
        #expect(matched(.between, "4|5") == ["four", "five"])
        #expect(matched(.greaterThan, "3") == ["four", "five"])
        #expect(matched(.notEquals, "5") == ["one", "two", "three", "four", "none"])
    }

    @Test func unratedSongsOnlyCountWhenAskedFor() {
        #expect(matched(.lessThan, "3") == ["one", "two"])
        #expect(matched(.equals, "0") == ["none"])
        #expect(matched(.notEquals, "0") == ["one", "two", "three", "four", "five"])
        #expect(matched(.greaterThan, "0") == ["one", "two", "three", "four", "five"])
    }

    @Test func valuesThatAreNotStarsMatchNothing() {
        for value in ["", "6", "-1", "loud", "4.5"] { #expect(matched(.equals, value).isEmpty, "\(value)") }
        for value in ["5|4", "4", "|5", "1|9"] { #expect(matched(.between, value).isEmpty, "\(value)") }
        #expect(matched(.contains, "4").isEmpty)
    }

    /// 没有一首歌打过这个分数时一首也没有,不是「全部歌曲」。
    @Test func noRatedSongsMeansAnEmptyPlaylist() throws {
        let smart = try #require(SmartPlaylistRatingPolicy.smartPlaylist(name: "r", selection: [4, 5]))
        #expect(matched(smart, ratings: [:]).isEmpty)
        let filter = SmartPlaylistCompiledFilter.compile(smart, context: .init())
        #expect(filter.sqlPrefilters == [.contradiction])
    }

    /// 收的歌不多时直接按 id 查,不把整库走一遍;连没打过分的也算时不能这样查。
    @Test func aFewRatedSongsAreReadByID() {
        func prefilters(_ op: SmartPlaylistOperator, _ value: String) -> [SmartPlaylistSQLPrefilter] {
            let smart = SmartPlaylist(name: "r", rules: [SmartPlaylistRule(field: .rating, op: op, value: value)])
            return SmartPlaylistCompiledFilter.compile(smart, context: .init(ratingBySongID: Self.ratings)).sqlPrefilters
        }
        #expect(prefilters(.between, "4|5") == [.idSubset(["five", "four"])])
        #expect(prefilters(.equals, "0").isEmpty)
        #expect(prefilters(.notEquals, "5").isEmpty)
    }

    @Test func tickedScoresBecomeRules() throws {
        #expect(SmartPlaylistRatingPolicy.runs(of: [1, 2, 3, 5]) == [1...3, 5...5])
        #expect(SmartPlaylistRatingPolicy.runs(of: [0, 6]).isEmpty)
        #expect(SmartPlaylistRatingPolicy.label(for: [5, 4]) == "4–5")
        #expect(SmartPlaylistRatingPolicy.label(for: [1, 3, 4, 5]) == "1, 3–5")
        #expect(SmartPlaylistRatingPolicy.smartPlaylist(name: "r", selection: []) == nil)

        let expected: [Set<Int>: [String]] = [
            [1]: ["one"], [1, 2, 3]: ["one", "two", "three"], [4, 5]: ["four", "five"],
            [1, 3, 5]: ["one", "three", "five"], [1, 2, 3, 4, 5]: ["one", "two", "three", "four", "five"],
        ]
        for (selection, ids) in expected {
            let smart = try #require(SmartPlaylistRatingPolicy.smartPlaylist(name: "r", selection: selection))
            #expect(matched(smart) == ids, "\(selection.sorted())")
            #expect(smart.readsRatings)
            let copy = try JSONDecoder().decode(SmartPlaylist.self, from: JSONEncoder().encode(smart))
            #expect(matched(copy) == ids, "\(selection.sorted()) after a round trip")
        }
    }

    @Test func theEditorKeepsRatingValuesUsable() {
        #expect(SmartPlaylistRuleEditorPolicy.valueControlKind(for: .rating, op: .equals) == .rating)
        #expect(SmartPlaylistRuleEditorPolicy.valueControlKind(for: .rating, op: .between) == .ratingRange)

        var rule = SmartPlaylistRule(field: .title, op: .contains, value: "Harbour")
        SmartPlaylistRuleEditorPolicy.applyFieldSelection(.rating, to: &rule)
        #expect(rule.op == .equals && rule.value == "5")
        SmartPlaylistRuleEditorPolicy.applyOperatorSelection(.between, to: &rule)
        #expect(rule.value == "5|5")
        rule.value = "2|4"
        SmartPlaylistRuleEditorPolicy.applyOperatorSelection(.greaterThan, to: &rule)
        #expect(rule.value == "2")
        SmartPlaylistRuleEditorPolicy.applyFieldSelection(.year, to: &rule)
        #expect(rule.value.isEmpty, "A score is not a year")

        rule = SmartPlaylistRule(field: .year, op: .between, value: "1990|1999")
        SmartPlaylistRuleEditorPolicy.applyFieldSelection(.rating, to: &rule)
        #expect(SmartPlaylistRatingPolicy.isValid(rule.value, for: rule.op))
    }

    @Test func ratingsNeitherLeakIntoOtherPlaylistsNorIntoAmbientRules() {
        let rock = SmartPlaylist(name: "rock", rules: [SmartPlaylistRule(field: .genre, op: .equals, value: "Rock")])
        #expect(!rock.readsRatings)
        #expect(AmbientSoundRules.excludedFields.contains(.rating))
        #expect(!AmbientSoundRules.editableFields.contains(.rating))
    }
}
