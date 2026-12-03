import Foundation
import Testing
@testable import PrimuseKit

@Suite("AI recommendation saved as a playlist")
struct AIRecommendationPlaylistDraftTests {
    @Test("The suggested name is the group's title, or the fallback when the title is blank")
    func suggestedName() {
        #expect(AIRecommendationPlaylistDraft.suggestedName(groupTitle: "驾车", fallback: "为你推荐") == "驾车")
        #expect(AIRecommendationPlaylistDraft.suggestedName(groupTitle: "  Focus \n", fallback: "For You") == "Focus")
        #expect(AIRecommendationPlaylistDraft.suggestedName(groupTitle: " ", fallback: " 为你推荐 ") == "为你推荐")
    }

    @Test("A name the user typed is trimmed and must not be empty")
    func playlistName() {
        #expect(AIRecommendationPlaylistDraft.playlistName("  深夜 ") == "深夜")
        #expect(AIRecommendationPlaylistDraft.playlistName(" \n\t") == nil)
        #expect(AIRecommendationPlaylistDraft.playlistName("") == nil)
    }

    @Test("Members keep the recommended order, drop repeats and leave out songs outside the library")
    func memberIDs() {
        let library: Set<String> = ["a", "b", "c", "d"]
        let result = AIRecommendationPlaylistDraft.memberIDs(
            ["c", "catalog-1", "a", "c", "b", "catalog-1", "catalog-2"], isInLibrary: library.contains
        )
        #expect(result.ids == ["c", "a", "b"])
        #expect(result.skipped == 2)
        #expect(AIRecommendationPlaylistDraft.memberIDs([], isInLibrary: { _ in true }) == ([], 0))
    }
}
