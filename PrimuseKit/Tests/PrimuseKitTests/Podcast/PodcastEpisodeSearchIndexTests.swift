import Foundation
import PrimuseKit
import Testing

@Suite("PodcastEpisodeSearchIndex")
struct PodcastEpisodeSearchIndexTests {
    @Test("Matches across title, subtitle, show title, and HTML show notes in a single pass")
    func matchesAcrossIndexedFieldsAndRespectsOrderAndLimit() {
        let base = Date(timeIntervalSince1970: 1_730_000_000)
        let ep1 = PodcastEpisode(
            id: "ep-1",
            showID: "show-a",
            guid: "g1",
            title: "Swift 6 Concurrency",
            subtitle: "Structured tasks",
            showNotes: "<p>Deep dive into <strong>actors</strong> &amp; sendable checking.</p>",
            publishedAt: base,
            enclosureURL: URL(string: "https://example.com/1.mp3")!,
            firstSeenAt: base
        )
        let ep2 = PodcastEpisode(
            id: "ep-2",
            showID: "show-a",
            guid: "g2",
            title: "Quarterly Update",
            showNotes: "<p>Discussing CoreAudio and spatial DSP graphs.</p>",
            publishedAt: base.addingTimeInterval(-3600),
            enclosureURL: URL(string: "https://example.com/2.mp3")!,
            firstSeenAt: base
        )
        let ep3 = PodcastEpisode(
            id: "ep-3",
            showID: "show-b",
            guid: "g3",
            title: "Audio Engine Notes",
            showNotes: "<p>More CoreAudio lessons from production.</p>",
            publishedAt: base.addingTimeInterval(3600),
            enclosureURL: URL(string: "https://example.com/3.mp3")!,
            firstSeenAt: base
        )

        let index = PodcastEpisodeSearchIndex(
            episodesByShow: ["show-a": [ep1, ep2], "show-b": [ep3]],
            showTitles: ["show-a": "Compiler Weekly", "show-b": "DSP Lab"]
        )

        #expect(index.matchingEpisodeIDs(query: "compiler actors", limit: 50) == ["ep-1"])
        #expect(index.matchingEpisodeIDs(query: "coreaudio", limit: 50) == ["ep-3", "ep-2"])
        #expect(index.matchingEpisodeIDs(query: "coreaudio", limit: 1) == ["ep-3"])
        #expect(index.matchingEpisodeIDs(query: "coreaudio", limit: 1, including: { $0.episodeID != "ep-3" }) == ["ep-2"])
        #expect(index.matchingEpisodeIDs(query: "unmatched-token", limit: 50).isEmpty)

        #expect(index.matchingEpisodeIDSet(inShowID: "show-a", query: "dsp") == ["ep-2"])
        #expect(index.matchingEpisodeIDSet(inShowID: "show-a", query: "") == ["ep-1", "ep-2"])
        #expect(index.matchingEpisodeIDSet(inShowID: "missing-show", query: "swift").isEmpty)
    }
}
