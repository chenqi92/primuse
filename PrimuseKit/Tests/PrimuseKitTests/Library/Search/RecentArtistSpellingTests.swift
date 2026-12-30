import Testing
@testable import PrimuseKit

struct RecentArtistSpellingTests {
    @Test func displaySpellingAndDistinctAccentsSurviveDeduplication() {
        let history = ["  Ｓｕｎ   Hill ", "SUN\tHILL", "Sun Hill", "Café", "Cafe\u{301}", "Cafe", "Sun-Hill"]
        #expect(RecentArtistSuggestions.names(from: history) == ["Ｓｕｎ   Hill", "Café", "Cafe", "Sun-Hill"])
    }

    @Test func duplicateSpellingsDoNotConsumeSlotsOrReadPastLastMatch() {
        var reads = 0
        let names = ["Fog", "ＦＯＧ", "Moon", "Last"].lazy.map { name in
            reads += 1
            return name
        }
        #expect(RecentArtistSuggestions.names(from: names, limit: -1).isEmpty)
        #expect(reads == 0)
        #expect(RecentArtistSuggestions.names(from: names, limit: 2) == ["Fog", "Moon"])
        #expect(reads == 3)
    }
}
