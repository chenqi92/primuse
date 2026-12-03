import Foundation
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
}
