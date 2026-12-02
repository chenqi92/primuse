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

    @Test("Keep-Last-N retains latest N non-trailer episodes and stays Codable backwards compatible")
    func keepLastNPolicyAndBackwardsCompatibility() throws {
        // Legacy Bool JSON decodes to count 1; new count encodes both count and Bool.
        let legacyJSON = #"{"keepOnlyLatestEpisode":true,"autoDownloadsNewEpisodes":true}"#.data(using: .utf8)!
        let decodedLegacy = try JSONDecoder().decode(PodcastShowSettings.self, from: legacyJSON)
        #expect(decodedLegacy.keepLatestEpisodeCount == 1)
        #expect(decodedLegacy.keepOnlyLatestEpisode == true)

        let multiSettings = PodcastShowSettings(autoDownloadsNewEpisodes: true, keepLatestEpisodeCount: 3)
        let encoded = try JSONEncoder().encode(multiSettings)
        let decodedMulti = try JSONDecoder().decode(PodcastShowSettings.self, from: encoded)
        #expect(decodedMulti.keepLatestEpisodeCount == 3)
        #expect(decodedMulti.keepOnlyLatestEpisode == true)
        #expect(PodcastShowSettings.skipChoices.contains(300))

        #expect(PodcastKeepLatestPolicy.tightensRetention(from: nil, to: 3))
        #expect(PodcastKeepLatestPolicy.tightensRetention(from: 5, to: 2))
        #expect(!PodcastKeepLatestPolicy.tightensRetention(from: 2, to: 5))
        #expect(!PodcastKeepLatestPolicy.tightensRetention(from: 2, to: nil))

        let baseDate = Date(timeIntervalSince1970: 1_730_000_000)
        let show = PodcastShow(
            id: "show-k",
            feedURL: URL(string: "https://example.com/feed.xml")!,
            title: "Tech Show",
            author: "Host",
            subscribedAt: baseDate,
            settings: PodcastShowSettings(keepLatestEpisodeCount: 2)
        )
        let episodes = (0..<4).map { idx in
            PodcastEpisode(
                id: "ep-\(idx)",
                showID: show.id,
                guid: "g-\(idx)",
                title: "Episode \(idx)",
                publishedAt: baseDate.addingTimeInterval(TimeInterval(-idx * 3600)),
                enclosureURL: URL(string: "https://example.com/ep-\(idx).mp3")!,
                firstSeenAt: baseDate
            )
        }
        let plan = PodcastKeepLatestPolicy.evaluate(
            show: show,
            episodes: episodes,
            downloadedOrQueuedEpisodeIDs: Set(episodes.map(\.id)),
            automaticDownloadEpisodeIDs: Set(episodes.map(\.id)),
            inProgressEpisodeIDs: ["ep-3"],
            addedEpisodeIDs: ["ep-0", "ep-1", "ep-2"]
        )
        #expect(plan.keptEpisodeID == "ep-0")
        #expect(plan.keptEpisodeIDs == ["ep-0", "ep-1"])
        #expect(plan.downloadEpisodeIDsToRemove == ["ep-2"]) // ep-3 is in progress so protected
        #expect(plan.autoDownloadEpisodeIDs == ["ep-0", "ep-1"])

        // PodcastPlaybackSong.bookID(for:) matches SpokenWordBookGrouping.bookID(for: episode song).
        let epSong = PodcastPlaybackSong.song(for: episodes[0], show: show)
        #expect(PodcastPlaybackSong.bookID(for: show) == SpokenWordBookGrouping.bookID(for: SpokenWordBookItem(song: epSong)))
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
        #expect(PodcastEpisodeSearchPolicy.matches(ep1, showTitle: "Compiler Weekly", query: "compiler actors"))
        #expect(!PodcastEpisodeSearchPolicy.matches(ep1, showTitle: "Compiler Weekly", query: "coreaudio"))
        #expect(PodcastEpisodeSearchPolicy.matches(ep2, showTitle: "Compiler Weekly", query: "coreaudio dsp"))

        let results = PodcastEpisodeListPolicy.latest(
            episodesByShow: ["show-a": [ep1, ep2]],
            state: { _ in .untouched },
            filter: .all,
            query: "coreaudio",
            showTitle: { _ in "Compiler Weekly" },
            limit: 1
        )
        #expect(results.map(\.id) == ["s-2"])
    }

    @Test("PodcastQueueMemoryPolicy skips finished episodes and preserves Up Next order")
    func podcastQueueMemoryPolicyAndCenteredClipRange() throws {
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

        let middle = try #require(AudioClipExportPolicy.centeredClipRange(around: 600, songDuration: 3600))
        #expect(middle.start == 585)
        #expect(middle.end == 615)

        let nearStart = try #require(AudioClipExportPolicy.centeredClipRange(around: 5, songDuration: 3600))
        #expect(nearStart.start == 0)
        #expect(nearStart.end == 30)

        let nearEnd = try #require(AudioClipExportPolicy.centeredClipRange(around: 3595, songDuration: 3600))
        #expect(nearEnd.start == 3570)
        #expect(nearEnd.end == 3600)
    }
}
