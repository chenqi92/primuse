import Foundation
import Testing
@testable import PrimuseKit

@Suite("Smart playlist dependencies")
struct SmartPlaylistDependencyTests {
    private func rule(_ field: SmartPlaylistField, _ value: String = "x") -> SmartPlaylistRule {
        SmartPlaylistRule(field: field, op: .equals, value: value)
    }

    @Test func plainRulesDependOnTheLibraryAlone() {
        let smart = SmartPlaylist(name: "rock", rules: [rule(.genre, "Rock")], sortField: .title)
        #expect(!smart.readsPlaylistMembership)
        #expect(!smart.readsPlayStatistics)
        #expect(!smart.usesRelativeDates)
    }

    @Test func membershipRulesAreFoundInNestedGroups() {
        let nested = SmartPlaylistRuleGroup(subgroups: [SmartPlaylistRuleGroup(rules: [rule(.isInPlaylist, "p1")])])
        #expect(SmartPlaylist(name: "n", ruleGroups: [nested]).readsPlaylistMembership)
        #expect(SmartPlaylist(name: "f", rules: [rule(.isFavorite, "true")]).readsPlaylistMembership)
    }

    @Test func playStatisticsCountForRulesAndForTheSortOrder() {
        #expect(SmartPlaylist(name: "c", rules: [rule(.playCount, "3")], sortField: .title).readsPlayStatistics)
        #expect(SmartPlaylist(name: "l", rules: [rule(.lastPlayedAt, "2026-01-01")], sortField: .title).readsPlayStatistics)
        #expect(SmartPlaylist(name: "s", rules: [rule(.genre)], sortField: .playCount).readsPlayStatistics)
        #expect(SmartPlaylist(name: "t", rules: [rule(.genre)], sortField: .lastPlayedAt).readsPlayStatistics)
    }

    @Test func relativeDatesAreRecognisedByTheirValue() {
        #expect(SmartPlaylist(name: "recent", rules: [rule(.dateAdded, "days:30")]).usesRelativeDates)
        #expect(!SmartPlaylist(name: "fixed", rules: [rule(.dateAdded, "2026-01-01")]).usesRelativeDates)
    }
}
