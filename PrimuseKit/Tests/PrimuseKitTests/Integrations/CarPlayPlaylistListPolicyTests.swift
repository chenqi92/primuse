import Foundation
import Testing
@testable import PrimuseKit

@Suite("CarPlay playlist list")
struct CarPlayPlaylistListPolicyTests {
    typealias Policy = CarPlayPlaylistListPolicy

    private func date(_ offset: TimeInterval) -> Date { Date(timeIntervalSince1970: 1_000_000 + offset) }

    private func playlist(_ id: String, updated: TimeInterval, deleted: Bool = false) -> Playlist {
        Playlist(id: id, name: id, updatedAt: date(updated), isDeleted: deleted)
    }

    private func smart(_ id: String, updated: TimeInterval, ai: Bool = false, deleted: Bool = false) -> SmartPlaylist {
        SmartPlaylist(
            id: id, name: id, kind: ai ? .ai : .rules,
            aiConfiguration: ai ? AISmartPlaylistConfiguration() : nil,
            updatedAt: date(updated), isDeleted: deleted
        )
    }

    @Test func bothGroupsAreListedInFullWhenTheyFit() {
        #expect(Policy.budget(playlistCount: 4, smartCount: 3, limit: 12) == .init(playlists: 4, smart: 3))
        #expect(Policy.budget(playlistCount: 0, smartCount: 12, limit: 12) == .init(playlists: 0, smart: 12))
        #expect(Policy.budget(playlistCount: 12, smartCount: 0, limit: 12) == .init(playlists: 12, smart: 0))
    }

    @Test func aFullListKeepsAtLeastHalfForEachGroup() {
        // 普通歌单多:智能歌单少的几条全放,剩下的给普通歌单。
        #expect(Policy.budget(playlistCount: 40, smartCount: 3, limit: 12) == .init(playlists: 9, smart: 3))
        // 智能歌单多:普通歌单全放,剩下的给智能歌单。
        #expect(Policy.budget(playlistCount: 3, smartCount: 40, limit: 12) == .init(playlists: 3, smart: 9))
        // 两组都多:各一半,单数那一条给普通歌单。
        #expect(Policy.budget(playlistCount: 40, smartCount: 40, limit: 12) == .init(playlists: 6, smart: 6))
        #expect(Policy.budget(playlistCount: 40, smartCount: 40, limit: 13) == .init(playlists: 7, smart: 6))
    }

    @Test func theTotalNeverExceedsTheLimit() {
        for playlists in 0...14 {
            for smart in 0...14 {
                for limit in 0...12 {
                    let budget = Policy.budget(playlistCount: playlists, smartCount: smart, limit: limit)
                    #expect(budget.playlists + budget.smart <= limit)
                    #expect(budget.playlists <= playlists && budget.smart <= smart)
                    #expect(budget.playlists >= 0 && budget.smart >= 0)
                    // 放得下的不少放;各组至少能拿到一半(组里有那么多时)。
                    #expect(budget.playlists + budget.smart == min(limit, playlists + smart))
                    #expect(budget.smart >= min(smart, limit / 2))
                    #expect(budget.playlists >= min(playlists, limit - limit / 2))
                }
            }
        }
    }

    @Test func negativeInputsAreTreatedAsEmpty() {
        #expect(Policy.budget(playlistCount: -3, smartCount: 2, limit: -1) == .init(playlists: 0, smart: 0))
        #expect(Policy.budget(playlistCount: -3, smartCount: 2, limit: 5) == .init(playlists: 0, smart: 2))
    }

    @Test func playlistsStayNewestFirstAndSmartPlaylistsFollowThePhoneOrder() {
        let arrangement = Policy.arrange(
            playlists: [playlist("old", updated: 1), playlist("new", updated: 9), playlist("gone", updated: 20, deleted: true)],
            smartPlaylists: [
                smart("rules-old", updated: 1), smart("ai-old", updated: 2, ai: true),
                smart("rules-new", updated: 8), smart("ai-new", updated: 7, ai: true),
                smart("trashed", updated: 30, deleted: true),
            ],
            limit: 20
        )
        #expect(arrangement.playlists.map(\.id) == ["new", "old"])
        #expect(arrangement.smartPlaylists.map(\.id) == ["ai-new", "ai-old", "rules-new", "rules-old"])
    }

    @Test func legacySmartPlaylistsWithoutAKindCountAsAIOnlyWhenTheyCarryAnAIConfiguration() {
        var legacyAI = SmartPlaylist(id: "legacy-ai", name: "a", aiConfiguration: AISmartPlaylistConfiguration(), updatedAt: date(1))
        legacyAI.kind = nil
        let legacyRules = SmartPlaylist(id: "legacy-rules", name: "r", updatedAt: date(5))
        #expect(Policy.orderedSmartPlaylists([legacyRules, legacyAI]).map(\.id) == ["legacy-ai", "legacy-rules"])
    }

    @Test func equalTimesKeepTheLibraryOrder() {
        let list = [smart("b", updated: 3), smart("a", updated: 3), smart("c", updated: 3)]
        #expect(Policy.orderedSmartPlaylists(list).map(\.id) == ["b", "a", "c"])
    }

    @Test func arrangeCutsBothGroupsToTheBudget() {
        let playlists = (0..<30).map { playlist("p\($0)", updated: TimeInterval($0)) }
        let smarts = (0..<30).map { smart("s\($0)", updated: TimeInterval($0)) }
        let arrangement = Policy.arrange(playlists: playlists, smartPlaylists: smarts, limit: 10)
        #expect(arrangement.playlists.map(\.id) == ["p29", "p28", "p27", "p26", "p25"])
        #expect(arrangement.smartPlaylists.map(\.id) == ["s29", "s28", "s27", "s26", "s25"])
    }
}
