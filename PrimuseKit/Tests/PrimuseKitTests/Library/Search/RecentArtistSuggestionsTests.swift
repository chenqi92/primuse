import Testing
@testable import PrimuseKit

@Suite("Search suggestions before anything is typed")
struct RecentArtistSuggestionsTests {
    @Test func keepsTheNewestFirstAndDropsRepeats() {
        let names = RecentArtistSuggestions.names(from: ["周杰伦", "王菲", "周杰伦", "Beyond", "王菲"])
        #expect(names == ["周杰伦", "王菲", "Beyond"])
    }

    @Test func comparesWithoutCaseOrSurroundingSpaces() {
        let names = RecentArtistSuggestions.names(from: ["Beyond ", "beyond", " BEYOND", "Adele"])
        #expect(names == ["Beyond", "Adele"])
    }

    @Test func skipsBlankNames() {
        #expect(RecentArtistSuggestions.names(from: ["", "   ", "\n", "Adele"]) == ["Adele"])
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
