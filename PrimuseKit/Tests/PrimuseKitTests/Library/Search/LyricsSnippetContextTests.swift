import Testing
@testable import PrimuseKit

struct LyricsSnippetContextTests {
    private let lines = ["  ", "Cobalt", "  Sky", " ", " Café Light ", "\t", "Moon", "Light", "\n"]
        .enumerated().map { LyricLine(timestamp: Double($0.offset), text: $0.element) }

    @Test func firstMatchTakesOnlyNonemptyNeighbors() {
        let match = LibrarySearchTextMatcher(query: "cafe").lyricsMatch(in: lines)
        #expect(match?.snippet == "...Sky\nCafé Light\nMoon...")
        #expect(match?.timestamp == 4)
        let first = LibrarySearchTextMatcher(query: "light").lyricsMatch(in: lines, contextLines: 0)
        #expect(first?.snippet == "...Café Light...")
        #expect(first?.timestamp == 4)
    }

    @Test func contextIsBoundedByAvailableLines() {
        let matcher = LibrarySearchTextMatcher(query: "Light")
        #expect(matcher.lyricsMatch(in: lines, contextLines: .min)?.snippet == "...Café Light...")
        #expect(matcher.lyricsMatch(in: lines, contextLines: .max)?.snippet == "Cobalt\nSky\nCafé Light\nMoon\nLight")
        #expect(LibrarySearchTextMatcher(query: " ").lyricsMatch(in: lines) == nil)
    }

    @Test func cancellationStopsEvenWhenTheFirstLineMatches() async {
        let lines = self.lines
        let cancelled = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return LibrarySearchTextMatcher(query: "Cobalt").lyricsMatch(in: lines) == nil
        }.value
        #expect(cancelled)
    }
}
