import Testing
@testable import PrimuseKit

struct PodcastSearchInputTests {
    @Test func pastedBoundariesAndWidthMatchAcrossFields() {
        let entry = PodcastEpisodeSearchEntry(
            episodeID: "one", showID: "demo", publishedAt: nil,
            primaryText: PodcastEpisodeSearchPolicy.normalized("Ｃａｆé １２"), summaryText: PodcastEpisodeSearchPolicy.normalized("Evening\u{200B}Breeze")
        )
        let index = PodcastEpisodeSearchIndex(entries: [entry])
        let pasted = "\u{FEFF}Cafe\u{200B}12\u{00A0}ＢＲＥＥＺＥ Café"
        #expect(PodcastEpisodeSearchPolicy.tokens(from: pasted) == ["cafe", "12", "breeze"])
        #expect(index.matchingEpisodeIDs(query: pasted, limit: 2) == ["one"])
        #expect(index.matchingEpisodeIDs(query: "ＣＡＦＥ wind", limit: 1).isEmpty)
    }

    @Test func meaningfulPunctuationAndJoinersRemainInKeywords() {
        let joined = "\u{1F469}\u{200D}\u{1F4BB}"
        #expect(PodcastEpisodeSearchPolicy.tokens(from: "C++ R&B \(joined) C++") == ["c++", "r&b", joined])
        #expect(PodcastEpisodeSearchPolicy.tokens(from: "\u{200B} \u{FEFF}").isEmpty)
    }
}
