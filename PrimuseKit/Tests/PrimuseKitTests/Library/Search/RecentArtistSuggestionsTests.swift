import Testing
@testable import PrimuseKit

@Suite("Search suggestions before anything is typed")
struct RecentArtistSuggestionsTests {
    @Test func keepsTheNewestFirstAndDropsRepeats() {
        let names = RecentArtistSuggestions.names(from: ["陈试声", "王样例", "陈试声", "Testora", "王样例"])
        #expect(names == ["陈试声", "王样例", "Testora"])
    }

    @Test func comparesWithoutCaseOrSurroundingSpaces() {
        let names = RecentArtistSuggestions.names(from: ["Testora ", "testora", " TESTORA", "Arvessa"])
        #expect(names == ["Testora", "Arvessa"])
    }

    @Test func skipsBlankNames() {
        #expect(RecentArtistSuggestions.names(from: ["", "   ", "\n", "Arvessa"]) == ["Arvessa"])
    }

    @Test func stopsAtTheLimitWithoutReadingTheRest() {
        var read = 0
        let source = (1...1_000).lazy.map { index -> String in
            read += 1
            return "Artist \(index)"
        }
        #expect(RecentArtistSuggestions.names(from: source) == (1...5).map { "Artist \($0)" })
        #expect(read == 5)
        #expect(RecentArtistSuggestions.names(from: ["A", "B"], limit: 0).isEmpty)
    }
}
