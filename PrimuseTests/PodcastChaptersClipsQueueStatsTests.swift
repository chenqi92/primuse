import Foundation
import os
import PrimuseKit
import XCTest
@testable import Primuse

@MainActor
final class PodcastChaptersClipsQueueStatsTests: XCTestCase {
    private var cleanups: [@MainActor () -> Void] = []

    override func tearDown() async throws {
        for cleanup in cleanups.reversed() {
            cleanup()
        }
        cleanups.removeAll()
        try await super.tearDown()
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
            title: "Sample Chronicle",
            artistName: "Kieran Vale",
            duration: 72_000,
            fileFormat: .m4a,
            filePath: "/books/sample-chronicle.m4b",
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

    func testTappingAnUnavailableBookChapterKeepsTheOtherChapterOutOfPlayback() async throws {
        let suite = "book-chapter-selection-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: directory) }
        let offline = MusicSource(id: suite, name: "Offline book source", type: .navidrome, host: "offline.invalid")
        let local = MusicSource(id: UUID().uuidString, name: "Books", type: .local, basePath: directory.path)
        let manager = SourceManager(sourcesProvider: { [offline, local] })
        manager.syncOfflineModeSources([offline, local])
        manager.setSourceManuallyOffline(true, sourceID: offline.id)
        defer { manager.setSourceManuallyOffline(false, sourceID: offline.id) }
        let player = AudioPlayerService(sourceManager: manager, playbackSettings: PlaybackSettingsStore(defaults: defaults),
                                        playbackSessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json")),
                                        activateAudioSession: { _ in XCTFail("An unavailable selection must not start audio") })
        defer { player.stop() }
        let songs = [offline, local].enumerated().map { offset, source in
            Song(id: "\(suite)-\(offset)", title: "Chapter \(offset + 1)", albumTitle: "One Book", albumArtistName: "Reader",
                 trackNumber: offset + 1, duration: 120, fileFormat: .m4a, filePath: "/Book/\(offset).m4b", sourceID: source.id)
        }
        let book = try XCTUnwrap(SpokenWordBookGrouping.books(from: songs.map { SpokenWordBookItem(song: $0) }).first)
        XCTAssertEqual(book.items.map(\.id), songs.map(\.id))
        SpokenWordBookSupport.play(book, songs: songs, from: songs[0].id, player: player)
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while player.lastPlaybackError == nil, player.queue.isEmpty, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(player.lastPlaybackError?.contains(offline.name), true)
        XCTAssertTrue(player.queue.isEmpty)
        XCTAssertNil(player.currentSong)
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
        let compiler = PodcastEpisodeSearchSource(
            version: PodcastEpisodeSearchVersion(title: "Compiler Weekly", episodes: UUID()), episodes: [ep1]
        )
        let audio = PodcastEpisodeSearchSource(
            version: PodcastEpisodeSearchVersion(title: "Audio Lab", episodes: UUID()), episodes: [ep2]
        )
        var sources = ["show-a": compiler, "show-b": audio]

        let first = await engine.matchingEpisodeIDs(sources: sources, query: "coreaudio", limit: 50)
        XCTAssertEqual(first, ["podcast:idx-2"])
        let second = await engine.matchingEpisodeIDs(sources: sources, query: "compiler isolation", limit: 50)
        XCTAssertEqual(second, ["podcast:idx-1"])
        let initialBuilds = await engine.builtEntryCount
        XCTAssertEqual(initialBuilds, 2)

        // The episode keeps its ID and date when the feed replaces its description.
        var updated = ep1
        updated.showNotes = "<p>Compile-time plugins.</p>"
        sources["show-a"] = PodcastEpisodeSearchSource(
            version: PodcastEpisodeSearchVersion(title: "Compiler Weekly", episodes: UUID()), episodes: [updated]
        )
        let refreshed = await engine.matchingEpisodeIDs(sources: sources, query: "plugins", limit: 50)
        XCTAssertEqual(refreshed, [ep1.id])
        let stale = await engine.matchingEpisodeIDs(sources: sources, query: "isolation", limit: 50)
        XCTAssertTrue(stale.isEmpty)
        let refreshBuilds = await engine.builtEntryCount
        XCTAssertEqual(refreshBuilds, 3)

        let playing = PodcastEpisodeFilterSnapshot.Played(episodeIDs: [ep1.id], shows: [:])
        let filtered = await engine.matchingEpisodeIDs(sources: sources, query: "lab", limit: 1, filter: .unplayed(playing))
        XCTAssertEqual(filtered, [ep2.id])
        sources.removeValue(forKey: "show-b")
        let removed = await engine.matchingEpisodeIDs(sources: sources, query: "dsp spatial", limit: 50)
        XCTAssertTrue(removed.isEmpty)
        let remainingEntries = await engine.indexedEpisodeCount
        XCTAssertEqual(remainingEntries, 1)

        await engine.discardIndex()
        let retainedEntries = await engine.indexedEpisodeCount
        XCTAssertEqual(retainedEntries, 0)
        let reopened = await engine.matchingEpisodeIDs(sources: sources, query: "plugins", limit: 1)
        XCTAssertEqual(reopened, [ep1.id])
        let rebuiltAfterDiscard = await engine.builtEntryCount
        XCTAssertEqual(rebuiltAfterDiscard, 4)
    }

    func testPlayHistoryTotalsCacheAndSavingsTickIsolation() async throws {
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
        XCTAssertFalse(history.podcastListeningTotals.hasListeningActivity)
        XCTAssertFalse(savings.hasMeaningfulSavings)

        // Recording while the stats section is closed never scans the history.
        let scansBeforeRecord = history.podcastStatsScanCount
        history.record(song: podcastSong, startedAt: now, listenedSec: 600)
        XCTAssertEqual(history.podcastStatsScanCount, scansBeforeRecord)

        // Repeated reads of cached totals do zero additional history scans.
        let scansAfterRecord = history.podcastStatsScanCount
        for _ in 0..<10 {
            let totals = history.podcastListeningTotals
            XCTAssertEqual(totals.weekSeconds, 600, accuracy: 0.5)
            XCTAssertEqual(totals.allTimeSeconds, 600, accuracy: 0.5)
            XCTAssertTrue(totals.hasListeningActivity)
        }
        XCTAssertEqual(history.podcastStatsScanCount, scansAfterRecord)

        // Recording a music play does not invalidate observers of podcast listening totals.
        let podcastTotalsInvalidated = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking {
            _ = history.podcastListeningTotals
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
            _ = history.podcastListeningTotals
            _ = savings.hasMeaningfulSavings
        } onChange: {
            stripContainerInvalidated.withLock { $0 = true }
        }
        withObservationTracking {
            _ = savings.formattedTotal
        } onChange: {
            savingsLabelInvalidated.withLock { $0 = true }
        }

        let scansBeforeTicks = history.podcastStatsScanCount
        savings.add(0.4)
        savings.add(0.8)
        XCTAssertEqual(history.podcastStatsScanCount, scansBeforeTicks)
        XCTAssertFalse(stripContainerInvalidated.withLock { $0 })
        XCTAssertTrue(savingsLabelInvalidated.withLock { $0 })

        let observer = UUID()
        let nextWeek = now.addingTimeInterval(8 * 86_400)
        history.refreshPodcastListeningTotalsIfNeeded(now: nextWeek)
        XCTAssertEqual(history.podcastStatsScanCount, scansBeforeTicks)
        history.beginObservingPodcastStats(observer)
        XCTAssertEqual(history.podcastStatsScanCount, scansBeforeTicks)
        history.refreshPodcastListeningTotalsIfNeeded(now: nextWeek)
        await history.podcastStatsRefresh?.value
        XCTAssertEqual(history.podcastStatsScanCount, scansBeforeTicks + 1)
        XCTAssertEqual(history.podcastListeningTotals.weekSeconds, 0, accuracy: 0.5)
        XCTAssertEqual(history.podcastListeningTotals.allTimeSeconds, 600, accuracy: 0.5)
        history.endObservingPodcastStats(observer)
    }

    func testInactivePodcastStatsSkipHistoryScanAndActiveTotalsSubtractEviction() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        cleanups.append { try? FileManager.default.removeItem(at: directory) }
        let suite = "primuse.test.statsEviction.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        cleanups.append { defaults.removePersistentDomain(forName: suite) }
        let now = Date()
        let podcastID = "podcast:retained"
        let legacyEntries = (0..<PlayHistoryStore.maxRetainedEntries).map { index in
            PlayHistoryStore.Entry(
                songID: index == 0 ? podcastID : "music-\(index)", songTitle: "Title",
                artistName: "", albumTitle: "", playedAt: now.addingTimeInterval(Double(index - 6_000)),
                listenedSec: 60, sourceID: "source"
            )
        }
        let historyURL = directory.appendingPathComponent("history.json")
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        try encoder.encode(legacyEntries).write(to: historyURL)
        let history = PlayHistoryStore(
            storeURL: historyURL, defaults: defaults,
            spokenWordStore: SpokenWordStore(storeURL: directory.appendingPathComponent("positions.json"))
        )
        XCTAssertEqual(history.podcastStatsScanCount, 0)
        let observer = UUID()
        history.beginObservingPodcastStats(observer)
        await history.podcastStatsRefresh?.value
        XCTAssertEqual(history.podcastStatsScanCount, 1)
        XCTAssertEqual(history.podcastListeningTotals.allTimeSeconds, 60)

        history.endObservingPodcastStats(observer)
        let song = Song(id: "podcast:new", title: "New", duration: 120, fileFormat: .mp3,
                        filePath: "/new.mp3", sourceID: "source")
        history.record(song: song, startedAt: now, listenedSec: 120)
        XCTAssertEqual(history.entries.count, PlayHistoryStore.maxRetainedEntries)
        XCTAssertFalse(history.entries.contains { $0.songID == podcastID })
        XCTAssertEqual(history.podcastStatsScanCount, 1)
        XCTAssertEqual(history.podcastListeningTotals.allTimeSeconds, 120)
        history.clearAll()
        XCTAssertEqual(history.podcastListeningTotals, .zero)
        XCTAssertEqual(history.podcastStatsScanCount, 1)
    }

    func testFeedSearchFilterKeysIgnorePositionChangesWithinAnEpisode() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        cleanups.append { try? FileManager.default.removeItem(at: directory) }
        let store = SpokenWordStore(storeURL: directory.appendingPathComponent("positions.json"))
        func snapshot(_ filter: PodcastEpisodeFilter) -> PodcastEpisodeFilterSnapshot {
            .capture(filter: filter, shows: [], spokenWord: store)
        }
        let unplayed = snapshot(.unplayed)
        let noPositions = snapshot(.inProgress)
        let episodeID = "podcast:in-progress"
        store.rememberPosition(60, duration: 600, forSongID: episodeID)
        let inProgress = snapshot(.inProgress)
        XCTAssertNotEqual(inProgress, noPositions)
        XCTAssertEqual(snapshot(.unplayed), unplayed)
        store.rememberPosition(75, duration: 600, forSongID: episodeID)
        XCTAssertEqual(snapshot(.inProgress), inProgress)
        XCTAssertEqual(snapshot(.unplayed), unplayed)
        store.markFinished(true, songIDs: [episodeID])
        XCTAssertNotEqual(snapshot(.inProgress), inProgress)
        XCTAssertNotEqual(snapshot(.unplayed), unplayed)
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
