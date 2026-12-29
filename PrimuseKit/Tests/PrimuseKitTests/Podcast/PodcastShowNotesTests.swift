import Foundation
import PrimuseKit
import Testing

@Suite("Podcast show notes, search, and queue memory")
struct PodcastShowNotesTestsChapters {
    @Test("Preserves URLs containing several timestamps and keeps surrounding seek links in order")
    func inlineLinkTakesPriorityOverEmbeddedTimes() throws {
        let url = "https://example.com/01:02?q=02:03"
        let text = "序章 0:30 \(url)! 1:2:03 99:60 https://example.com/end. 03:45"
        let runs = PodcastShowNotes.blocks(from: "- " + text).flatMap(\.runs)
        #expect(runs.map(\.plainText).joined() == text)
        let targets = runs.filter {
            if case .text = $0 { return false }
            return true
        }
        let first = try #require(URL(string: url))
        let second = try #require(URL(string: "https://example.com/end"))
        #expect(targets == [
            .timestamp("0:30", 30), .link(url, first), .timestamp("1:2:03", 3723),
            .link("https://example.com/end", second), .timestamp("03:45", 225)
        ])
    }

    @Test("Retains an unclosed angle bracket and its trailing text after HTML")
    func malformedTrailingTag() {
        let blocks = PodcastShowNotes.blocks(from: "<p>Intro</p>2 < 3 &amp; 4")
        #expect(blocks.map { $0.runs.map(\.plainText).joined() } == ["Intro", "2 < 3 & 4"])
    }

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

        let hybrid = "00:00 Intro\n10:00 <a href=\"https://example.com/deep\">Main Discussion</a>\n25:00 Wrap Up"
        let hybridChapters = PodcastShowNotes.chapters(from: hybrid, duration: 1800)
        #expect(hybridChapters.map(\.title) == ["Intro", "Main Discussion", "Wrap Up"])
        #expect(hybridChapters.map(\.startTime) == [0, 600, 1500])
        #expect(hybridChapters[1].webURL == URL(string: "https://example.com/deep"))
    }

    @Test("Episode search matches multi-token queries across title, show title, and show notes before limit")
    func episodeSearchMatchesAcrossFieldsBeforeLimit() {
        let baseDate = Date(timeIntervalSince1970: 1_730_000_000)
        let ep1 = PodcastEpisode(
            id: "s-1",
            showID: "show-a",
            guid: "g1",
            title: "Swift 6 Concurrency",
            showNotes: "<p>Deep dive into actors and sendable checking.</p>",
            publishedAt: baseDate,
            enclosureURL: URL(string: "https://example.com/1.mp3")!,
            firstSeenAt: baseDate
        )
        let ep2 = PodcastEpisode(
            id: "s-2",
            showID: "show-a",
            guid: "g2",
            title: "Quarterly News",
            showNotes: "<p>Talking about CoreAudio and spatial DSP.</p>",
            publishedAt: baseDate.addingTimeInterval(-3600),
            enclosureURL: URL(string: "https://example.com/2.mp3")!,
            firstSeenAt: baseDate
        )
        let index = PodcastEpisodeSearchIndex(
            episodesByShow: ["show-a": [ep1, ep2]],
            showTitles: ["show-a": "Compiler Weekly"]
        )
        #expect(index.matchingEpisodeIDs(query: "compiler actors", limit: 2) == ["s-1"])
        #expect(index.matchingEpisodeIDs(query: "coreaudio dsp", limit: 2) == ["s-2"])
        #expect(index.matchingEpisodeIDs(query: "coreaudio", limit: 1) == ["s-2"])
    }

    @Test("PodcastQueueMemoryPolicy skips finished episodes and preserves Up Next order")
    func podcastQueueMemoryPolicySkipsFinishedAndPreservesOrder() throws {
        let restored = try #require(PodcastQueueMemoryPolicy.restored(
            songIDs: ["ep-0", "ep-1", "ep-2", "ep-3"],
            currentIndex: 1,
            isFinished: { $0 == "ep-1" }
        ))
        #expect(restored.songIDs == ["ep-2", "ep-3"])
        #expect(restored.startIndex == 0)
        #expect(PodcastQueueMemoryPolicy.restored(
            songIDs: ["ep-0", "ep-1"],
            currentIndex: 1,
            isFinished: { _ in true }
        ) == nil)
    }
}
