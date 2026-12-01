import Foundation
import PrimuseKit
import Testing

@Suite("Podcast show-notes synthesized chapters")
struct PodcastShowNotesChaptersTests {
    @Test("Synthesizes chapters from plain and HTML show-note timestamps with links")
    func synthesizesRichChaptersFromShowNotes() {
        let html = """
        <p>Welcome to the show! At 12:34 Bob made an offhand comment in prose that should be ignored.</p>
        <ul>
          <li>00:00 Intro &amp; News</li>
          <li>(12:34) - <a href="https://example.com/topic">Main Topic</a></li>
          <li>[1:05:20] Q&amp;A</li>
        </ul>
        """
        let chapters = PodcastShowNotes.chapters(from: html, duration: 4800)
        #expect(chapters.count == 3)
        #expect(chapters[0].title == "Intro & News")
        #expect(chapters[0].startTime == 0)
        #expect(chapters[0].endTime == 754)
        #expect(chapters[1].title == "Main Topic")
        #expect(chapters[1].startTime == 754)
        #expect(chapters[1].endTime == 3920)
        #expect(chapters[1].webURL == URL(string: "https://example.com/topic"))
        #expect(chapters[2].title == "Q&A")
        #expect(chapters[2].startTime == 3920)
        #expect(chapters[2].endTime == 4800)
    }

    @Test("Handles ranges, trailing timestamps, and drops out-of-range or single-entry notes")
    func handlesRangesTrailingAndFiltersNoise() {
        let notes = """
        00:00 - 05:30 Opening Remarks
        Deep Dive — 05:30
        Closing (20:00)
        Bonus Out Of Range 99:00
        """
        let chapters = PodcastShowNotes.chapters(from: notes, duration: 1800)
        #expect(chapters.map(\.title) == ["Opening Remarks", "Deep Dive", "Closing"])
        #expect(chapters.map(\.startTime) == [0, 330, 1200])
        #expect(chapters.last?.endTime == 1800)

        #expect(PodcastShowNotes.chapters(from: "05:00 Only one timestamp", duration: 1800).isEmpty)
        #expect(PodcastShowNotes.chapters(from: "No timestamps at all", duration: 1800).isEmpty)
    }
}
