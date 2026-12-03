import Foundation
import os
import PrimuseKit
import XCTest
@testable import Primuse

@MainActor
final class PodcastChaptersClipsQueueStatsTests: XCTestCase {
    private var cleanups: [@MainActor () -> Void] = []

    override func tearDown() {
        for cleanup in cleanups.reversed() {
            cleanup()
        }
        cleanups.removeAll()
        super.tearDown()
    }

    func testShowNotesChapterFallbackAndRichInlineChapters() async throws {
        let notesEpisode = PodcastEpisode(
            id: "notes-chapters-\(UUID().uuidString)",
            showID: "show-1",
            guid: "guid-notes",
            title: "Episode With Timestamps",
            showNotes: "00:00 Intro\n10:00 <a href=\"https://example.com/deep\">Main Discussion</a>\n25:00 Wrap Up",
            duration: 1_800,
            enclosureURL: URL(string: "https://example.com/ep.mp3")!,
            firstSeenAt: Date()
        )
        let synthesized = await PodcastChapterLoader.chapters(for: notesEpisode, readsRemoteFile: false)
        XCTAssertEqual(synthesized.map(\.title), ["Intro", "Main Discussion", "Wrap Up"])
        XCTAssertEqual(synthesized.map(\.startTime), [0, 600, 1_500])
        XCTAssertEqual(synthesized[1].webURL, URL(string: "https://example.com/deep"))

        let artURL = try XCTUnwrap(URL(string: "https://cdn.example.com/chapter-art.jpg"))
        let webURL = try XCTUnwrap(URL(string: "https://example.com/chapter-1"))
        let unsafeURL = try XCTUnwrap(URL(string: "javascript:alert(1)"))
        let richEpisode = PodcastEpisode(
            id: "rich-chapters-\(UUID().uuidString)",
            showID: "show-1",
            guid: "guid-rich",
            title: "Rich Chapters Episode",
            duration: 1_800,
            enclosureURL: URL(string: "https://example.com/rich.mp3")!,
            chapters: [
                PodcastChapter(start: 0, title: "Opening", url: webURL, imageURL: artURL),
                PodcastChapter(start: 300, title: "Unsafe", url: unsafeURL, imageURL: nil),
            ],
            firstSeenAt: Date()
        )
        let rich = await PodcastChapterLoader.chapters(for: richEpisode, readsRemoteFile: false)
        XCTAssertEqual(rich.count, 2)
        XCTAssertEqual(rich[0].webURL, webURL)
        XCTAssertEqual(rich[0].imageURL, artURL)
        XCTAssertNil(rich[1].webURL)
    }

    func testClipExportAvailabilityUnlocksPodcastsAndAudiobooksOnlyForClips() {
        let show = PodcastShow(
            id: "show-clip",
            feedURL: URL(string: "https://example.com/feed.xml")!,
            title: "Clip Show",
            subscribedAt: Date()
        )
        let episode = PodcastEpisode(
            id: "podcast:clip-ep-\(UUID().uuidString)",
            showID: show.id,
            guid: "clip-g1",
            title: "Episode 1",
            duration: 1_800,
            enclosureURL: URL(string: "https://example.com/clip.mp3")!,
            firstSeenAt: Date()
        )
        let podcastSong = PodcastPlaybackSong.song(for: episode, show: show)
        XCTAssertFalse(SongPlaybackRangeAvailability.supports(podcastSong))
        XCTAssertTrue(SongPlaybackRangeAvailability.supportsClipExport(podcastSong))

        let audiobook = Song(
            id: "book-clip-\(UUID().uuidString)",
            title: "Chapter 1",
            duration: 2_400,
            fileFormat: .m4a,
            filePath: "/books/ch1.m4b",
            sourceID: "local-books",
            genre: "Audiobook"
        )
        XCTAssertFalse(SongPlaybackRangeAvailability.supports(audiobook))
        XCTAssertTrue(SongPlaybackRangeAvailability.supportsClipExport(audiobook))

        let music = Song(
            id: "music-clip-\(UUID().uuidString)",
            title: "Song",
            duration: 240,
            fileFormat: .flac,
            filePath: "/music/song.flac",
            sourceID: "local-music",
            genre: "Pop"
        )
        XCTAssertTrue(SongPlaybackRangeAvailability.supports(music))
        XCTAssertTrue(SongPlaybackRangeAvailability.supportsClipExport(music))

        let radioStation = RadioStation(id: "r-clip", name: "FM", streamURL: "https://radio.example.com/live.mp3")
        XCTAssertFalse(SongPlaybackRangeAvailability.supports(radioStation.playbackSong))
        XCTAssertFalse(SongPlaybackRangeAvailability.supportsClipExport(radioStation.playbackSong))
    }

    func testPodcastQueueMemoryPersistsReloadsAndCapturesSpaceSwitch() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("podcast-q-mem-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        cleanups.append { try? FileManager.default.removeItem(at: dir) }

        let previousShared = PodcastQueueMemoryStore.shared.memory
        cleanups.append {
            if let previousShared {
                PodcastQueueMemoryStore.shared.save(
                    items: previousShared.items,
                    currentIndex: previousShared.currentIndex,
                    now: previousShared.savedAt
                )
            } else {
                PodcastQueueMemoryStore.shared.clear()
            }
        }

        let show = PodcastShow(
            id: "show-mem",
            feedURL: URL(string: "https://example.com/feed.xml")!,
            title: "Memory Show",
            subscribedAt: Date()
        )
        let ep1 = PodcastEpisode(
            id: "podcast:mem-ep-1-\(UUID().uuidString)",
            showID: show.id,
            guid: "g1",
            title: "Episode 1",
            duration: 1_800,
            enclosureURL: URL(string: "https://example.com/1.mp3")!,
            firstSeenAt: Date()
        )
        let ep2 = PodcastEpisode(
            id: "podcast:mem-ep-2-\(UUID().uuidString)",
            showID: show.id,
            guid: "g2",
            title: "Episode 2",
            duration: 1_800,
            enclosureURL: URL(string: "https://example.com/2.mp3")!,
            firstSeenAt: Date()
        )
        let epSong1 = PodcastPlaybackSong.song(for: ep1, show: show)
        let epSong2 = PodcastPlaybackSong.song(for: ep2, show: show)

        let storeURL = dir.appendingPathComponent("remembered-queue.json")
        let queueStore = PodcastQueueMemoryStore(url: storeURL)
        let player = AudioPlayerService()
        cleanups.append { player.stop() }
        player.queueEntries = [QueueEntry(song: epSong1), QueueEntry(song: epSong2)]
        player.currentIndex = 0
        player.currentSong = epSong1
        player.rememberCurrentPodcastQueue(store: queueStore)

        let reloaded = PodcastQueueMemoryStore(url: storeURL)
        XCTAssertEqual(reloaded.memory?.items.map(\.id), [epSong1.id, epSong2.id])
        XCTAssertEqual(reloaded.memory?.currentIndex, 0)

        let musicSong = Song(
            id: "music-leave-\(UUID().uuidString)",
            title: "Track 1",
            duration: 210,
            fileFormat: .flac,
            filePath: "/music/track1.flac",
            sourceID: "local-music",
            genre: "Rock"
        )
        PodcastQueueMemoryStore.shared.clear()
        player.rememberMusicSessionIfLeaving(from: epSong1, to: musicSong)
        XCTAssertEqual(PodcastQueueMemoryStore.shared.memory?.items.map(\.id), [epSong1.id, epSong2.id])

        player.currentSong = musicSong
        let summary = try XCTUnwrap(player.rememberedPodcastQueueSummary)
        XCTAssertEqual(summary.lead.id, epSong1.id)
        XCTAssertEqual(summary.remainingCount, 2)
    }

    func testPlayHistoryListeningSecondsSeparatesSpacesAndSingleFileChapterSeekOverride() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("history-stats-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        cleanups.append { try? FileManager.default.removeItem(at: dir) }

        let now = Date()
        let historyURL = dir.appendingPathComponent("play_history.json")
        let suite = "primuse.test.history.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        cleanups.append { defaults.removePersistentDomain(forName: suite) }

        let history = PlayHistoryStore(storeURL: historyURL, defaults: defaults)
        let audiobook = Song(
            id: "single-m4b-\(UUID().uuidString)",
            title: "Dune",
            artistName: "Frank Herbert",
            duration: 72_000,
            fileFormat: .m4a,
            filePath: "/books/dune.m4b",
            sourceID: "local-books",
            genre: "Audiobook"
        )
        let show = PodcastShow(
            id: "stats-show",
            feedURL: URL(string: "https://example.com/feed.xml")!,
            title: "Stats Show",
            subscribedAt: now
        )
        let episode = PodcastEpisode(
            id: "podcast:stats-ep-1",
            showID: show.id,
            guid: "stats-g1",
            title: "Stats Episode",
            duration: 3_600,
            enclosureURL: URL(string: "https://example.com/stats.mp3")!,
            firstSeenAt: now
        )
        let podcastSong = PodcastPlaybackSong.song(for: episode, show: show)
        history.spokenWordSongIDs.insert(audiobook.id)
        history.record(song: audiobook, startedAt: now.addingTimeInterval(-900), listenedSec: 900)
        history.record(song: podcastSong, startedAt: now.addingTimeInterval(-1_500), listenedSec: 1_500)

        XCTAssertEqual(history.listeningSeconds(for: .spokenWord, in: .week, now: now), 900, accuracy: 0.5)
        XCTAssertEqual(history.spokenWordListeningSeconds(in: .week, now: now), 900, accuracy: 0.5)
        XCTAssertEqual(history.listeningSeconds(for: .podcast, in: .week, now: now), 1_500, accuracy: 0.5)
        XCTAssertEqual(history.listeningSeconds(for: .podcast, in: .all, now: now), 1_500, accuracy: 0.5)

        let bookItem = SpokenWordBookItem(song: audiobook)
        let book = try XCTUnwrap(SpokenWordBookGrouping.books(from: [bookItem]).first)
        let player = AudioPlayerService()
        cleanups.append { player.stop() }
        SpokenWordBookSupport.play(book, songs: [audiobook], from: audiobook.id, at: 1_800, player: player)
        XCTAssertEqual(player.pendingSpokenWordSeekOverride?.songID, audiobook.id)
        XCTAssertEqual(player.pendingSpokenWordSeekOverride?.position ?? -1, 1_800, accuracy: 0.1)
    }

    func testPodcastEpisodeSearchEngineReusesCachedIndexAcrossQueriesAndIncrementalRefresh() async {
        let engine = PodcastEpisodeSearchEngine()
        let base = Date(timeIntervalSince1970: 1_730_000_000)
        let ep1 = PodcastEpisode(
            id: "podcast:idx-1",
            showID: "show-a",
            guid: "g1",
            title: "Swift Actors",
            showNotes: "<p>Structured concurrency and <b>isolation</b>.</p>",
            publishedAt: base,
            enclosureURL: URL(string: "https://example.com/1.mp3")!,
            firstSeenAt: base
        )
        let ep2 = PodcastEpisode(
            id: "podcast:idx-2",
            showID: "show-b",
            guid: "g2",
            title: "Quarterly News",
            showNotes: "<p>CoreAudio spatial rendering notes.</p>",
            publishedAt: base.addingTimeInterval(-600),
            enclosureURL: URL(string: "https://example.com/2.mp3")!,
            firstSeenAt: base
        )
        let episodesByShow = ["show-a": [ep1], "show-b": [ep2]]
        let showTitles = ["show-a": "Compiler Weekly", "show-b": "Audio Lab"]

        let first = await engine.searchAll(
            episodesByShow: episodesByShow,
            showTitles: showTitles,
            query: "coreaudio",
            limit: 50
        )
        XCTAssertEqual(first.map(\.id), ["podcast:idx-2"])
        let buildsAfterFirst = await engine.builtEntryCount
        XCTAssertEqual(buildsAfterFirst, 2)

        // Subsequent queries across all shows and single-show detail reuse the cached index without re-parsing HTML.
        let second = await engine.searchAll(
            episodesByShow: episodesByShow,
            showTitles: showTitles,
            query: "compiler isolation",
            limit: 50
        )
        XCTAssertEqual(second.map(\.id), ["podcast:idx-1"])
        let singleShowMatches = await engine.matchingEpisodeIDs(
            showID: "show-b",
            showTitle: "Audio Lab",
            episodes: [ep2],
            query: "spatial"
        )
        XCTAssertEqual(singleShowMatches, ["podcast:idx-2"])
        let buildsAfterCachedQueries = await engine.builtEntryCount
        XCTAssertEqual(buildsAfterCachedQueries, 2)

        // Adding a single new episode to one show only indexes that new episode.
        let ep3 = PodcastEpisode(
            id: "podcast:idx-3",
            showID: "show-a",
            guid: "g3",
            title: "Macro Expansion",
            showNotes: "<p>Compile-time plugins.</p>",
            publishedAt: base.addingTimeInterval(600),
            enclosureURL: URL(string: "https://example.com/3.mp3")!,
            firstSeenAt: base
        )
        let refreshed = await engine.searchAll(
            episodesByShow: ["show-a": [ep3, ep1], "show-b": [ep2]],
            showTitles: showTitles,
            query: "plugins",
            limit: 50
        )
        XCTAssertEqual(refreshed.map(\.id), ["podcast:idx-3"])
        let buildsAfterRefresh = await engine.builtEntryCount
        XCTAssertEqual(buildsAfterRefresh, 3)

        // Filter snapshot filters before applying limit in a single pass.
        let filterSnapshot = PodcastEpisodeFilterSnapshot(
            filter: .unplayed,
            finishedEpisodeIDs: ["podcast:idx-3"],
            inProgressEpisodeIDs: [],
            downloadedEpisodeIDs: [],
            playedThroughByShow: [:],
            reopenedByShow: [:]
        )
        let filtered = await engine.searchAll(
            episodesByShow: ["show-a": [ep3, ep1], "show-b": [ep2]],
            showTitles: showTitles,
            query: "compiler",
            limit: 1,
            filter: filterSnapshot
        )
        XCTAssertEqual(filtered.map(\.id), ["podcast:idx-1"])
    }

    func testPlayHistoryTotalsCacheAndSavingsTickIsolation() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("history-cache-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        cleanups.append { try? FileManager.default.removeItem(at: dir) }

        let suite = "primuse.test.statsCache.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        cleanups.append { defaults.removePersistentDomain(forName: suite) }

        let history = PlayHistoryStore(
            storeURL: dir.appendingPathComponent("play_history.json"),
            defaults: defaults
        )
        let savings = SpokenWordSmartSpeedSavings(defaults: defaults)

        let now = Date()
        let show = PodcastShow(
            id: "cache-show",
            feedURL: URL(string: "https://example.com/feed.xml")!,
            title: "Cache Show",
            subscribedAt: now
        )
        let episode = PodcastEpisode(
            id: "podcast:cache-ep-1",
            showID: show.id,
            guid: "cache-g1",
            title: "Cache Episode",
            duration: 1_800,
            enclosureURL: URL(string: "https://example.com/cache.mp3")!,
            firstSeenAt: now
        )
        let podcastSong = PodcastPlaybackSong.song(for: episode, show: show)
        let musicSong = Song(
            id: "music-cache-\(UUID().uuidString)",
            title: "Track",
            duration: 240,
            fileFormat: .flac,
            filePath: "/music/track.flac",
            sourceID: "local-music",
            genre: "Pop"
        )

        // Initially empty -> no activity (hidden).
        XCTAssertFalse(history.cachedListeningTotals(for: .podcast).hasListeningActivity)
        XCTAssertFalse(savings.hasMeaningfulSavings)

        // Recording a podcast listen updates cached totals in a single scan.
        let scansBeforeRecord = history.spaceListeningTotalsScanCount
        history.record(song: podcastSong, startedAt: now.addingTimeInterval(-600), listenedSec: 600)
        XCTAssertEqual(history.spaceListeningTotalsScanCount, scansBeforeRecord + 1)

        // Repeated reads of cached totals do zero additional history scans.
        let scansAfterRecord = history.spaceListeningTotalsScanCount
        for _ in 0..<10 {
            let totals = history.cachedListeningTotals(for: .podcast)
            XCTAssertEqual(totals.weekSeconds, 600, accuracy: 0.5)
            XCTAssertEqual(totals.allTimeSeconds, 600, accuracy: 0.5)
            XCTAssertTrue(totals.hasListeningActivity)
        }
        XCTAssertEqual(history.spaceListeningTotalsScanCount, scansAfterRecord)

        // Recording a music play does not invalidate observers of podcast listening totals.
        let podcastTotalsInvalidated = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking {
            _ = history.cachedListeningTotals(for: .podcast)
        } onChange: {
            podcastTotalsInvalidated.withLock { $0 = true }
        }
        history.record(song: musicSong, startedAt: now.addingTimeInterval(-200), listenedSec: 180)
        XCTAssertFalse(podcastTotalsInvalidated.withLock { $0 })

        // Cross savings threshold (30s) once, then verify per-tick updates ONLY notify the savings label.
        savings.add(35)
        XCTAssertTrue(savings.hasMeaningfulSavings)

        let stripContainerInvalidated = OSAllocatedUnfairLock(initialState: false)
        let savingsLabelInvalidated = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking {
            _ = history.cachedListeningTotals(for: .podcast)
            _ = savings.hasMeaningfulSavings
        } onChange: {
            stripContainerInvalidated.withLock { $0 = true }
        }
        withObservationTracking {
            _ = savings.formattedTotal
        } onChange: {
            savingsLabelInvalidated.withLock { $0 = true }
        }

        let scansBeforeTicks = history.spaceListeningTotalsScanCount
        savings.add(0.4)
        savings.add(0.8)
        XCTAssertEqual(history.spaceListeningTotalsScanCount, scansBeforeTicks)
        XCTAssertFalse(stripContainerInvalidated.withLock { $0 })
        XCTAssertTrue(savingsLabelInvalidated.withLock { $0 })

        // Week rollover recomputes only when entering a new calendar week.
        history.refreshSpaceListeningTotalsIfWeekChanged(now: now)
        XCTAssertEqual(history.spaceListeningTotalsScanCount, scansBeforeTicks)
        let nextWeek = now.addingTimeInterval(8 * 86_400)
        history.refreshSpaceListeningTotalsIfWeekChanged(now: nextWeek)
        XCTAssertEqual(history.spaceListeningTotalsScanCount, scansBeforeTicks + 1)
        XCTAssertEqual(history.cachedListeningTotals(for: .podcast).weekSeconds, 0, accuracy: 0.5)
        XCTAssertEqual(history.cachedListeningTotals(for: .podcast).allTimeSeconds, 600, accuracy: 0.5)
    }

    func testChapterArtworkThumbnailUsesDeterministicCacheKey() throws {
        let artURL = try XCTUnwrap(URL(string: "https://cdn.example.com/chapters/2000x2000-art.jpg"))
        let thumbA = PodcastArtwork(chapterImageURL: artURL, size: 36, cornerRadius: 6)
        let thumbB = PodcastArtwork(chapterImageURL: artURL, size: 34, cornerRadius: 6)
        XCTAssertEqual(thumbA.url, artURL)
        XCTAssertEqual(thumbA.size, 36)
        XCTAssertEqual(thumbB.size, 34)
        XCTAssertEqual(thumbA.cacheKey, thumbB.cacheKey)
        XCTAssertTrue(thumbA.cacheKey.hasPrefix("podcast-chapter:"))
    }
}
