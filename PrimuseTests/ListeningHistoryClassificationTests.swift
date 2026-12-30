import CryptoKit
import Foundation
import Observation
import os
import PrimuseKit
import XCTest
import SwiftUI
@testable import Primuse

@MainActor
final class ListeningHistoryClassificationTests: XCTestCase {
    private var directory: URL!
    private var defaults: UserDefaults!
    private var spoken: SpokenWordStore!
    private var history: PlayHistoryStore!
    private let now = Date()

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defaults = UserDefaults(suiteName: directory.lastPathComponent)!
        spoken = SpokenWordStore(storeURL: directory.appendingPathComponent("spoken.json"))
        history = makeHistory()
    }

    override func tearDown() async throws {
        history.flush()
        defaults.removePersistentDomain(forName: directory.lastPathComponent)
        try FileManager.default.removeItem(at: directory)
    }

    private func makeHistory() -> PlayHistoryStore {
        PlayHistoryStore(storeURL: directory.appendingPathComponent("history.json"), temporaryLedger: true,
                         defaults: defaults, spokenWordStore: spoken)
    }

    private func song(_ id: String, genre: String? = nil, path: String? = nil, source: String = "nas") -> Song {
        Song(id: id, title: "Title \(id)", albumTitle: "Album \(id)", artistName: "Artist \(id)", duration: 4_800,
             fileFormat: .mp3, filePath: path ?? "/media/\(id).mp3", sourceID: source, genre: genre)
    }

    private func entry(_ song: Song, offset: TimeInterval = 60) -> PlayHistoryStore.Entry {
        .init(songID: song.id, songTitle: song.title, artistName: song.artistName ?? "", albumTitle: song.albumTitle ?? "",
              playedAt: now.addingTimeInterval(-offset), listenedSec: 120, sourceID: song.sourceID)
    }

    private func library(_ songs: [Song]) async throws -> MusicLibrary {
        let library = MusicLibrary(storageDirectory: directory.appendingPathComponent("library-\(UUID().uuidString)"))
        library.addSongs(songs)
        for _ in 0..<300 where library.visibleSongs.count != songs.count {
            try await Task.sleep(for: .milliseconds(10))
        }
        _ = await library.catalogHost?.waitUntilAuthoritativeWritesCommitted()
        XCTAssertEqual(library.visibleSongs.count, songs.count)
        return library
    }

    func testRecordedTypesSurviveRestartAndFilterEveryMusicSurface() async throws {
        let songs = [song("music"), song("book", path: "/Books/book.m4b"), song("local-podcast", genre: "Podcast"),
                     song("podcast:episode"), song("legacy-podcast", source: PodcastPlaybackSong.sourceID),
                     song("radio:station"), song("legacy-radio", source: RadioStation.playbackSourceID)]
        for song in songs { history.record(song: song, startedAt: now.addingTimeInterval(-60), listenedSec: 120) }
        history.flush()
        try await history.waitForHistoryWrites()
        let restored = makeHistory()
        XCTAssertEqual(restored.entries.count, songs.count)
        XCTAssertEqual(restored.musicEntries.map(\.songID), ["music"], "Long music must stay music")
        let context = restored.classification
        for range in PlayHistoryStore.Range.allCases {
            let snapshot = ListeningStatsChartsView.makeStatsSnapshot(entries: restored.entries, classification: context,
                range: range, displayYear: nil, now: now, calendar: ListeningCalendar.current)
            XCTAssertEqual(snapshot.summary.totalPlays, 1)
            XCTAssertEqual(snapshot.summary.totalSec, 120)
            XCTAssertEqual(snapshot.spokenWordSec, 120, "Podcasts must not count as audiobook time")
            XCTAssertEqual(snapshot.topSongs.map(\.title), ["Title music"])
            XCTAssertEqual(snapshot.topArtists.map(\.title), ["Artist music"])
            XCTAssertEqual(snapshot.topAlbums.map(\.title), ["Album music"])
        }
        let music = restored.musicEntries
        for period in HomeListeningPeriod.allCases {
            for category in [HomeListeningCategory.songs, .artists, .albums] {
                let ranks = HomeListeningRanking.ranks(events: music.map(\.listeningEvent), songs: [:], folders: nil,
                    period: period, category: category, now: now)
                XCTAssertEqual(ranks.count, 1)
                XCTAssertEqual(ranks.first?.songIDs, ["music"])
            }
        }
        let report = try await recap(in: restored, scope: .init(range: .all), now: now, calendar: ListeningCalendar.current)
        XCTAssertEqual(report.songs.map(\.title), ["Title music"])
        XCTAssertEqual(report.sources.reduce(0) { $0 + $1.plays }, 1)
        XCTAssertEqual(report.recap.totals.plays, 1)
        XCTAssertNil(report.personality)
    }

    func testListeningRecapDistinguishesAllTimeAndPastYearsEvenWithOnePlay() async throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        calendar.firstWeekday = 2
        let start = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 1, day: 1)))
        let now = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 2, day: 11)))
        history.record(song: song("previous"), startedAt: start.addingTimeInterval(-120), listenedSec: 120)
        history.record(song: song("january"), startedAt: start, listenedSec: 180)
        history.record(song: song("february"), startedAt: now.addingTimeInterval(-8 * 86400), listenedSec: 240)
        history.record(song: song("latest"), startedAt: now.addingTimeInterval(-3600), listenedSec: 300)
        let all = try await recap(in: history, scope: .init(range: .all), now: now, calendar: calendar)
        XCTAssertEqual(all.recap.totals.plays, 4)
        XCTAssertNil(all.growth)
        XCTAssertEqual(all.highlights.firstPlay?.songID, "previous")
        let past = try await recap(in: history, scope: .init(range: .year, selectedYear: 2025), now: now, calendar: calendar)
        XCTAssertEqual(past.recap.totals.plays, 1)
        XCTAssertEqual(past.sources.map(\.plays), [1], "The midnight play belongs to the next year")
        XCTAssertEqual(past.highlights.firstPlay?.songID, "previous")
        XCTAssertFalse(past.isInProgress)
        for (range, count) in [(PlayHistoryStore.Range.week, 1), (.month, 2), (.year, 3)] {
            let selected = try await recap(in: history, scope: .init(range: range), now: now, calendar: calendar)
            XCTAssertEqual(selected.recap.totals.plays, count)
            XCTAssertEqual(selected.sources.map(\.plays), [count])
        }
    }

    private func recap(
        in store: PlayHistoryStore, scope: ListeningReportScope, now: Date, calendar: Calendar
    ) async throws -> YearlyReportData {
        let input = try await store.reportInput(
            range: scope.range, selectedYear: scope.selectedYear, calendar: calendar, now: now,
            library: nil, sources: [], stats: nil, artistNameConfiguration: .defaultValue
        )
        let analysis = try await Task.detached {
            try YearlyReportAnalyzer.compute(input: input, scope: scope, now: now, calendar: calendar, live: [], deleted: [])
        }.value
        return try XCTUnwrap(analysis.report)
    }

    func testLegacyEntriesStayExcludedWhenSourceIsDisabledRemovedAndRestarted() async throws {
        let music = song("music", source: "music-source")
        let book = song("book", genre: "Audiobook")
        let podcast = song("podcast-file", genre: "Podcast")
        let library = try await library([music, book, podcast])
        history.mergeRemoteEntries([entry(music), entry(book), entry(podcast)])
        history.refreshClassification(library: library)
        XCTAssertEqual(history.musicEntries.map(\.songID), [music.id])
        // 判定套回记录是在主线程外读好歌以后:等它落地,记录里才有内容(源删了以后靠它认)。
        await history.waitForClassification()
        library.updateDisabledSourceIDs(["nas"])
        history.refreshClassification(library: library)
        XCTAssertTrue(library.spokenWordSongIDs.isEmpty)
        XCTAssertEqual(history.musicEntries.map(\.songID), [music.id])
        await history.waitForClassification()
        await library.removeSongsForSource("nas")
        history.refreshClassification(library: library)
        await history.waitForClassification()
        history.flush()
        XCTAssertEqual(makeHistory().musicEntries.map(\.songID), [music.id])
    }

    /// 一批记录的歌先一起读好再判定,与逐条按 id 读的答案相同(在曲库里的、不在的、同一首记了几次);
    /// 主线程外排的一年榜、挑出的音乐记录与当场算的相同。
    func testBatchedSongLookupMatchesPerEntryLookupAndOffMainRankingMatches() async throws {
        let music = song("batch-music", source: "music-source")
        let book = song("batch-book", genre: "Audiobook")
        let podcast = song("batch-podcast", genre: "Podcast")
        let library = try await library([music, book, podcast])
        let elsewhere = PlayHistoryStore.Entry(songID: "other-device-song", songTitle: "Elsewhere", artistName: "Someone",
                                               albumTitle: "Away", playedAt: now.addingTimeInterval(-30), listenedSec: 120,
                                               sourceID: "nas")
        history.mergeRemoteEntries([entry(music), entry(music, offset: 120), entry(book), entry(podcast), elsewhere])
        history.refreshClassification(library: library)
        await history.waitForClassificationRecovery()
        let entries = history.entries
        XCTAssertEqual(entries.count, 5)
        let context = history.classification
        XCTAssertNil(context.resolvedSongs)
        let batched = context.resolvingSongs(for: entries)
        XCTAssertEqual(batched.resolvedSongs?.count, 4, "one row per distinct song, the absent one included")
        let absent: Song?? = .some(nil)
        XCTAssertEqual(batched.resolvedSongs?[elsewhere.songID], absent)
        for entry in entries {
            XCTAssertEqual(batched.space(for: entry), context.space(for: entry), entry.songID)
            XCTAssertEqual(batched.enriching(entry), context.enriching(entry), entry.songID)
        }
        XCTAssertEqual(PlayHistoryStore.musicEntries(entries, classification: context),
                       entries.filter { context.space(for: $0) == .music })
        XCTAssertEqual(Set(history.musicEntries.map(\.songID)), [music.id, elsewhere.songID])
        let ranked = await history.topSongsOffTheMain(in: .year, limit: 36)
        XCTAssertEqual(ranked, history.topSongs(in: .year, limit: 36))
        XCTAssertEqual(ranked.first?.id, music.id)
        let offMain = await history.musicEntriesOffTheMain()
        XCTAssertEqual(offMain, history.musicEntries)
    }

    /// 判定依据变了的那一轮在主线程外读歌、回到主线程才套回:当场不改记录,套回的与当场一批读好再逐条判定的相同。
    /// 读的途中记录变了、判定依据变了,读好的那一份都不套(记录不动);一轮在读时来了新的播放,照此刻的记录再读一遍套上。
    func testClassificationReadsOffTheMainMatchesTheSynchronousPassAndDropsAStaleRead() async throws {
        let music = song("pass-music", source: "music-source")
        let book = song("pass-book", genre: "Audiobook")
        let podcast = song("pass-podcast", genre: "Podcast")
        let library = try await library([music, book, podcast])
        history.mergeRemoteEntries([entry(music), entry(book, offset: 90), entry(podcast, offset: 120)])
        let unclassified = history.entries
        XCTAssertEqual(unclassified.map(\.songID), [music.id, book.id, podcast.id])
        XCTAssertTrue(unclassified.allSatisfy { $0.content == nil })

        history.refreshClassification(library: library)
        XCTAssertEqual(history.entries, unclassified, "the songs are read off the main thread: nothing is applied on the spot")
        XCTAssertNotNil(history.classificationPass)
        await history.waitForClassification()
        XCTAssertNil(history.classificationPass)
        let context = history.classification
        XCTAssertEqual(history.entries, unclassified.map(context.resolvingSongs(for: unclassified).enriching))
        XCTAssertEqual(history.entries.map { $0.content?.kind }, [.music, .spokenWord, .podcast])

        // 读的途中多了一次播放:读好的那一份不套。
        let stale = await history.readClassificationPass(history.classification)
        history.record(song: song("pass-new", source: "music-source"), startedAt: now, listenedSec: 120)
        let recorded = history.entries
        XCTAssertFalse(history.applyClassificationPass(stale), "the history changed during the read")
        XCTAssertEqual(history.entries, recorded)

        // 读的途中判定依据变了:读好的那一份不套,由新的那一轮套。
        let outdated = await history.readClassificationPass(history.classification)
        spoken.setKind(.music, forSongIDs: [book.id])
        history.refreshClassification()
        XCTAssertFalse(history.applyClassificationPass(outdated), "the classification changed during the read")
        XCTAssertEqual(history.entries.first { $0.songID == book.id }?.content?.kind, .spokenWord)
        await history.waitForClassification()
        XCTAssertEqual(history.entries.first { $0.songID == book.id }?.content?.kind, .music)
        let corrected = history.classification
        XCTAssertEqual(history.entries, recorded.map(corrected.resolvingSongs(for: recorded).enriching))

        // 一轮正在读时来了新的播放:那一份不套,照此刻的记录(含新的那条)再读一遍套上。
        spoken.setKind(.podcast, forSongIDs: [music.id])
        history.refreshClassification()
        await Task.yield()
        history.record(song: song("pass-later", source: "music-source"), startedAt: now.addingTimeInterval(1), listenedSec: 120)
        let latestEntries = history.entries
        XCTAssertEqual(latestEntries.count, 5)
        await history.waitForClassification()
        let latest = history.classification
        XCTAssertEqual(history.entries, latestEntries.map(latest.resolvingSongs(for: latestEntries).enriching))
        XCTAssertEqual(history.entries.first { $0.songID == music.id }?.content?.kind, .podcast)
    }

    /// 主线程外那一轮一段一段地读:各段连着、不重不漏,每段不少于一段的量、不到两倍;一段一段读到的与一整批读的相同。
    func testSlicedSongReadMatchesTheBatchedRead() async throws {
        typealias Classification = PlayHistoryStore.Classification
        XCTAssertEqual(Classification.readSlices(count: 0, size: 900), [])
        XCTAssertEqual(Classification.readSlices(count: 899, size: 900), [0..<899])
        XCTAssertEqual(Classification.readSlices(count: 1799, size: 900), [0..<1799])
        XCTAssertEqual(Classification.readSlices(count: 1800, size: 900), [0..<900, 900..<1800])
        for count in [1, 900, 901, 2500, 4999, 5000] {
            let slices = Classification.readSlices(count: count, size: 900)
            XCTAssertEqual(slices.first?.lowerBound, 0)
            XCTAssertEqual(slices.last?.upperBound, count)
            XCTAssertTrue(zip(slices, slices.dropFirst()).allSatisfy { $0.upperBound == $1.lowerBound })
            XCTAssertTrue(slices.allSatisfy { $0.count >= min(count, 900) && $0.count < 1800 }, "\(count)")
        }

        let songs = (0..<7).map { song("slice-\($0)", genre: $0 == 3 ? "Audiobook" : nil) }
        let library = try await library(songs)
        let elsewhere = PlayHistoryStore.Entry(songID: "slice-elsewhere", songTitle: "Elsewhere", artistName: "Someone",
                                               albumTitle: "Away", playedAt: now, listenedSec: 120, sourceID: "nas")
        let entries = songs.map { entry($0) } + [entry(songs[0], offset: 300), elsewhere]
        let context = PlayHistoryStore.Classification(library: library.authoritativeCatalogLookup ?? library.lookupOutsideTheModel)
        let batched = context.resolvingSongs(for: entries)
        let sliced = context.resolvingSongsInSlices(for: entries, sliceSize: 2)
        XCTAssertEqual(sliced.resolvedSongs?.count, 8)
        XCTAssertEqual(sliced.resolvedSongs, batched.resolvedSongs)
        for entry in entries {
            XCTAssertEqual(sliced.enriching(entry), batched.enriching(entry), entry.songID)
        }
        XCTAssertEqual(context.resolvingSongsInSlices(for: entries).resolvedSongs, batched.resolvedSongs)
    }

    /// 文件夹标成「不放进资料库」(#651):标之前听过的、之后从文件页放的都照旧算,按它本来是什么分;书不会因此算成歌。
    func testAnExcludedFolderKeepsItsListeningAsWhatItIs() async throws {
        let loop = song("loop", path: "/Samples/loop.mp3"), chapter = song("chapter", path: "/Samples/part.m4b")
        let elsewhere = song("elsewhere")
        history.record(song: loop, startedAt: now.addingTimeInterval(-600), listenedSec: 120)
        spoken.updateFolderTagSources([MusicSource(id: "nas", name: "NAS", type: .smb)])
        spoken.setFolderKind(.excluded, sourceID: "nas", path: "/Samples")
        for (index, song) in [loop, chapter, elsewhere].enumerated() {
            history.record(song: song, startedAt: now.addingTimeInterval(-300 + Double(index) * 60), listenedSec: 120)
        }
        let library = try await library([loop, chapter, elsewhere])
        history.refreshClassification(library: library)
        await history.waitForClassification()
        XCTAssertEqual(history.musicEntries.map(\.songID).sorted(), ["elsewhere", "loop", "loop"])
        XCTAssertEqual(history.entries.first { $0.songID == "chapter" }?.content?.kind, .spokenWord)
    }

    func testLegacyIdentityRecoveryDoesNotGuessFromTitleAlone() async throws {
        let book = song("new-book", genre: "Audiobook")
        var old = entry(book)
        old = .init(songID: "old-book", songTitle: old.songTitle, artistName: old.artistName, albumTitle: old.albumTitle,
                    playedAt: old.playedAt, listenedSec: old.listenedSec, sourceID: "old-source")
        let library = try await library([book])
        history.mergeRemoteEntries([old])
        history.refreshClassification(library: library)
        await history.waitForClassificationRecovery()
        XCTAssertTrue(history.musicEntries.isEmpty)
        XCTAssertEqual(history.entries.first?.content?.kind, .spokenWord)
        var music = book
        music.id = "same-name-music"
        music.genre = "Rock"
        let ambiguousLibrary = try await self.library([book, music])
        let context = PlayHistoryStore.Classification(library: ambiguousLibrary.authoritativeCatalogLookup ?? ambiguousLibrary.lookupOutsideTheModel).recoveringLegacyEntries([old])
        XCTAssertNil(context.recoveredContent[old.songID])
        var incomplete = old
        incomplete = .init(songID: "unrelated", songTitle: book.title, artistName: "", albumTitle: "",
                            playedAt: old.playedAt, listenedSec: 120, sourceID: "nas")
        XCTAssertNil(context.recoveringLegacyEntries([incomplete]).recoveredContent[incomplete.songID])
    }

    func testLegacyRecoveryDoesNotRestoreClearedHistoryOrOverwriteNewPlays() async throws {
        let book = song("new-book", genre: "Audiobook")
        let old = PlayHistoryStore.Entry(songID: "old-book", songTitle: book.title,
            artistName: book.artistName ?? "", albumTitle: book.albumTitle ?? "",
            playedAt: now, listenedSec: 120, sourceID: "old-source")
        let library = try await library([book])
        history.mergeRemoteEntries([old])
        history.refreshClassification(library: library)
        history.clearAll()
        let music = song("new-play", source: "music")
        history.record(song: music, startedAt: now.addingTimeInterval(1), listenedSec: 120)
        await history.waitForClassificationRecovery()
        XCTAssertEqual(history.entries.map(\.songID), [music.id])
        XCTAssertEqual(history.musicEntries.map(\.songID), [music.id])
    }

    func testManualCorrectionsUpdateOldHistoryAndCanReturnItToMusic() {
        let item = song("manual")
        history.mergeRemoteEntries([entry(item)])
        var previous = history.snapshotRevision
        for kind: ListeningContentKind in [.spokenWord, .music, .podcast, .music] {
            spoken.setKind(kind, forSongIDs: [item.id])
            history.refreshClassification()
            XCTAssertNotEqual(history.snapshotRevision, previous)
            XCTAssertEqual(history.musicEntries.count, kind == .music ? 1 : 0)
            previous = history.snapshotRevision
        }
    }

    func testRemoteLegacyCopyCannotEraseClassificationAndTypedCorrectionNotifiesReaders() {
        let book = song("book", genre: "Audiobook")
        history.record(song: book, startedAt: now.addingTimeInterval(-60), listenedSec: 120)
        history.mergeRemoteEntries([entry(book)])
        XCTAssertEqual(history.entries.first?.content?.kind, .spokenWord)
        XCTAssertTrue(history.musicEntries.isEmpty)
        let changed = expectation(description: "Remote correction refreshes readers without a sync echo")
        let token = NotificationCenter.default.addObserver(forName: .primuseListeningStatsDidChange, object: history, queue: nil) { note in
            if note.userInfo?["origin"] as? String == "remote" { changed.fulfill() }
        }
        defer { NotificationCenter.default.removeObserver(token) }
        var correction = entry(book)
        correction.content = .init(kind: .music)
        history.mergeRemoteEntries([correction])
        XCTAssertEqual(history.musicEntries.count, 1)
        wait(for: [changed], timeout: 1)
    }

    func testArchiveMergeAndIDRemapPreserveContentEvidence() throws {
        let book = song("book", genre: "Audiobook")
        var classified = entry(book)
        classified.content = .init(kind: .spokenWord)
        let legacy = entry(book)
        for merged in [PlayHistoryArchiver.merged(live: [legacy], archived: [classified], clearedAt: nil),
                       PlayHistoryArchiver.merged(live: [classified], archived: [legacy], clearedAt: nil)] {
            XCTAssertEqual(merged.count, 1)
            XCTAssertTrue(PlayHistoryStore.musicEntries(merged).isEmpty)
        }
        history.mergeRemoteEntries([classified])
        history.remapSongIDs([book.id: "remapped"])
        XCTAssertEqual(history.entries.first?.songID, "remapped")
        XCTAssertTrue(makeHistory().musicEntries.isEmpty)
        let oldPayload = try JSONEncoder().encode([legacy])
        XCTAssertNil(try JSONDecoder().decode([PlayHistoryStore.Entry].self, from: oldPayload).first?.content)
    }

    func testLegacyProgressFolderAndServerLibraryEvidenceExcludeNonMusic() {
        let item = song("legacy-progress")
        var context = PlayHistoryStore.Classification(legacySpokenWordIDs: [item.id])
        XCTAssertEqual(context.space(for: entry(item)), .spokenWord)
        context.inputs.overrides[item.id] = .music
        XCTAssertEqual(context.space(for: entry(item)), .music)

        let sources = [MusicSource(id: "nas", name: "NAS", type: .webdav),
                       MusicSource(id: "server", name: "Server", type: .jellyfin)]
        let rules = SpokenWordFolderRules(folderTags: [
            "nas": ["/Podcasts": .podcast], "server": ["/libraries/books": .spokenWord]
        ], sources: sources.map { LibraryFolderSourceDescriptor(source: $0) })
        context = .init(inputs: .init(folderRules: rules))
        var local = entry(song("untagged", path: "/Podcasts/show/01.mp3"))
        local.content = .init(kind: .music, filePath: "/Podcasts/show/01.mp3")
        XCTAssertEqual(context.space(for: local), .podcast)
        let payload = ServerListeningStatsPayload(accountFingerprint: "account", temporalDetail: .aggregate, tracks: [
            .init(remoteTrackID: "1", title: "Chapter", playCount: 20,
                  content: .init(songID: "hashed", filePath: "/items/1.mp3", serverLibraryID: "books"))
        ])
        XCTAssertTrue(ServerListeningStatsService.musicPayload(payload, sourceID: "server", classification: context).tracks.isEmpty)
        context.inputs.overrides["hashed"] = .music
        XCTAssertEqual(ServerListeningStatsService.musicPayload(payload, sourceID: "server", classification: context).tracks.count, 1)
    }

    func testArchiveOnlyLegacyRecordsAreEnrichedWithoutChangingDatesOrCounts() async throws {
        let book = song("archived-book", genre: "Audiobook")
        let library = try await library([book])
        let archived = PlayHistoryArchiver.ArchivedYear(year: 2025, entries: [entry(book)], archivedAt: now)
        let url = directory.appendingPathComponent("year-2025.json")
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(archived).write(to: url)
        let original = try Data(contentsOf: url)
        let ledger = try await history.historyDatabase()
        try PlayHistoryArchiver.importArchive(at: url, into: ledger)
        history.refreshClassification(library: library)
        await history.archiveClassificationTask?.value
        let restored = try await history.historyPage(before: nil, since: nil, limit: 50)
        XCTAssertEqual(restored.count, 1)
        XCTAssertEqual(restored.first?.listenedSec, 120)
        XCTAssertEqual(try XCTUnwrap(restored.first?.playedAt).timeIntervalSince1970,
                       archived.entries[0].playedAt.timeIntervalSince1970, accuracy: 1)
        XCTAssertTrue(PlayHistoryStore.musicEntries(restored).isEmpty)
        XCTAssertEqual(try Data(contentsOf: url), original)
        XCTAssertTrue(try ledger.ranks(period: .all, category: .songs, limit: 5).isEmpty)
    }

    func testArchiveCheckpointsResumeWithEscapedMetadataAndRespectClear() async throws {
        let ledger = try await history.historyDatabase()
        let source = song("sample-\"quoted\\{title}]")
        let archive = directory.appendingPathComponent("year-2025.json")
        let live = directory.appendingPathComponent("play_history.json")
        let items = (1...525).map { entry(source, offset: Double($0)) }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        try encoder.encode(Array(items.prefix(20))).write(to: live)
        try PlayHistoryArchiver.importArchive(at: live, into: ledger, live: true)
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(PlayHistoryArchiver.ArchivedYear(year: 2025, entries: items, archivedAt: now))
        try data.write(to: archive)
        try PlayHistoryArchiver.importArchive(at: archive, into: ledger)
        try PlayHistoryArchiver.importArchive(at: archive, into: ledger)
        XCTAssertEqual(try ledger.summary(period: .all).plays, 525)
        XCTAssertEqual(try ledger.page(limit: 50).first?.title, source.title)
        let latest = try XCTUnwrap(ledger.page(limit: 50).first)
        XCTAssertEqual(latest.playedAt.timeIntervalSince1970, items[0].playedAt.timeIntervalSince1970, accuracy: 0.000001)
        try ledger.clear(before: now, all: true)
        try data.write(to: directory.appendingPathComponent("year-2024.json"))
        try PlayHistoryArchiver.importArchive(at: directory.appendingPathComponent("year-2024.json"), into: ledger)
        XCTAssertEqual(try ledger.summary(period: .all).plays, 0)
    }

    func testServerHistoryLooksUpKnownIDsAndOnlyScansPathsForLegacyRecords() async throws {
        let music = song("music", path: "/songs/one.mp3")
        let book = song("book", genre: "Audiobook", path: "/songs/two.mp3")
        let library = try await library([music, book])
        let lookup = try XCTUnwrap(library.authoritativeCatalogLookup ?? library.lookupOutsideTheModel)
        let context = PlayHistoryStore.Classification(library: lookup)
        func filtered(_ id: String?) -> [String] {
            let payload = ServerListeningStatsPayload(accountFingerprint: "a", temporalDetail: .aggregate, tracks: [
                .init(remoteTrackID: "one", title: "Music", playCount: 1, content: .init(songID: music.id, filePath: music.filePath)),
                .init(remoteTrackID: "two", title: "Chapter", playCount: 1, content: id.map { .init(songID: $0, filePath: book.filePath) })
            ])
            return ServerListeningStatsService.musicPayload(payload, sourceID: "nas", classification: context).tracks.map(\.remoteTrackID)
        }
        let before = lookup.catalog.walkedRows
        XCTAssertEqual(filtered(book.id), ["one"])
        XCTAssertEqual(lookup.catalog.walkedRows.identities, before.identities)
        XCTAssertEqual(lookup.catalog.walkedRows.songs, before.songs)
        XCTAssertEqual(filtered(nil), ["one"])
        XCTAssertEqual(filtered("old-id"), ["one"])
        XCTAssertGreaterThan(lookup.catalog.walkedRows.identities, before.identities)
        XCTAssertEqual(lookup.catalog.walkedRows.songs, before.songs)
    }

    func testServerAggregateEventsAndCumulativeCountersUseTheSameClassification() async throws {
        let music = song("server-music", path: "/songs/music.mp3")
        let book = song("server-book", path: "/songs/book.m4b")
        let podcast = song("server-podcast", genre: "Podcast", path: "/songs/podcast.mp3")
        let library = try await library([music, book, podcast])
        var context = PlayHistoryStore.Classification(library: library.authoritativeCatalogLookup ?? library.lookupOutsideTheModel)
        let items = [music, book, podcast]
        let counters = zip(["music", "book", "podcast"], items).map { remote, song in
            ServerListeningTrackAggregate(remoteTrackID: remote, title: song.title, playCount: 50,
                content: .init(songID: song.id, filePath: song.filePath, genre: song.genre))
        }
        let events = counters.map { ServerListeningEvent(id: $0.remoteTrackID, remoteTrackID: $0.remoteTrackID,
            title: $0.title, playedAt: now, content: $0.content) }
        let aggregate = ServerListeningStatsPayload(accountFingerprint: "account", temporalDetail: .aggregate, tracks: counters)
        let eventPayload = ServerListeningStatsPayload(accountFingerprint: "account", temporalDetail: .events,
            events: events, allTimePlayCount: 150, cumulativeTracks: counters)
        for includeLibrary in [true, false] {
            context.library = includeLibrary ? (library.authoritativeCatalogLookup ?? library.lookupOutsideTheModel) : nil
            let filtered = ServerListeningStatsService.musicPayload(aggregate, sourceID: "nas", classification: context)
            XCTAssertEqual(filtered.tracks.map(\.remoteTrackID), ["music"])
            XCTAssertTrue(filtered.isStructurallyValid)
            let history = ServerListeningStatsService.musicPayload(eventPayload, sourceID: "nas", classification: context)
            XCTAssertEqual(history.events.map(\.remoteTrackID), ["music"])
            XCTAssertEqual(history.allTimePlayCount, 50, "Do not subtract a short history from all-time totals")
            XCTAssertTrue(history.isStructurallyValid)
        }
        context.inputs.overrides[music.id] = .podcast
        XCTAssertTrue(ServerListeningStatsService.musicPayload(eventPayload, sourceID: "nas", classification: context).events.isEmpty)
        context.inputs.overrides[music.id] = .music
        XCTAssertEqual(ServerListeningStatsService.musicPayload(eventPayload, sourceID: "nas", classification: context).events.count, 1)
        let legacy = ServerListeningStatsPayload(accountFingerprint: "account", temporalDetail: .events,
                                                events: events, allTimePlayCount: 150)
        XCTAssertNil(ServerListeningStatsService.musicPayload(legacy, sourceID: "nas", classification: context).allTimePlayCount)
        let roundTrip = try JSONDecoder().decode(ServerListeningStatsPayload.self, from: JSONEncoder().encode(eventPayload))
        XCTAssertEqual(roundTrip, eventPayload)
    }

    func testListeningRecapRefreshesAfterClassificationWithoutANewPlay() async throws {
        let item = song("annual-\(UUID().uuidString)")
        for index in 1...30 {
            history.record(song: item, startedAt: now.addingTimeInterval(-Double(index) * 60), listenedSec: 120)
        }
        let model = ListeningStatsView.Model()
        let sources = SourcesStore(storageDirectoryURL: directory.appendingPathComponent("sources"))
        let settings = AISettingsStore(defaults: defaults, syncsThroughICloud: false)
        let intelligence = MusicIntelligenceService(settingsStore: settings,
            lyricsTranscriptionSettingsStore: LyricsTranscriptionSettingsStore(
                defaults: defaults, legacySettingsStore: settings, syncsThroughICloud: false),
            recommendationReuseDefaults: defaults)
        let host = UIHostingController(rootView: ListeningStatsView(model: model, history: history)
            .environment(sources).environment(intelligence))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = host
        window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil }
        for _ in 0..<200 where model.snapshot == nil { try await Task.sleep(for: .milliseconds(25)) }
        func displayedPlays() -> Int? {
            model.snapshot.map { $0.report?.recap.totals.plays ?? 0 }
        }
        XCTAssertEqual(model.snapshot?.scope.range, .all)
        let before = try XCTUnwrap(displayedPlays())
        XCTAssertEqual(before, 30)
        spoken.setKind(.spokenWord, forSongIDs: [item.id])
        history.refreshClassification()
        for _ in 0..<200 where displayedPlays() != before - 30 { try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertEqual(displayedPlays(), before - 30)
        spoken.setKind(.music, forSongIDs: [item.id])
        history.refreshClassification()
        for _ in 0..<200 where displayedPlays() != before { try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertEqual(displayedPlays(), before)
    }

    /// #615：图表页的流派、艺人数和连续天数直接取自播放记录，不查曲库。
    func testChartsSnapshotCountsGenresArtistsAndStreakFromHistory() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        let evening = calendar.date(from: DateComponents(year: 2026, month: 5, day: 20, hour: 21))!
        func play(_ id: String, artist: String, genre: String?, daysAgo: Int) -> PlayHistoryStore.Entry {
            PlayHistoryStore.Entry(
                songID: id, songTitle: "Title \(id)", artistName: artist, albumTitle: "Album \(id)",
                playedAt: calendar.date(byAdding: .day, value: -daysAgo, to: evening)!, listenedSec: 180, sourceID: "nas",
                content: .init(kind: .music, filePath: "/media/\(id).mp3", genre: genre, serverLibraryID: nil, sourceID: "nas")
            )
        }
        let entries = [
            play("a", artist: "Lantern Choir", genre: "Moss Folk", daysAgo: 0),
            play("b", artist: "Lantern Choir", genre: "moss folk; Glass Rock", daysAgo: 1),
            play("c", artist: "Harbor Echo", genre: "Glass Rock", daysAgo: 2),
            play("d", artist: "Tide Motel", genre: nil, daysAgo: 4),
        ]
        let snapshot = ListeningStatsChartsView.makeStatsSnapshot(
            entries: entries, range: .all, displayYear: nil, now: evening, calendar: calendar
        )
        XCTAssertEqual(snapshot.summary.totalPlays, 4)
        XCTAssertEqual(snapshot.breakdown.genres, [.init(name: "Moss Folk", plays: 2), .init(name: "Glass Rock", plays: 1)])
        XCTAssertEqual(snapshot.breakdown.uniqueArtists, 3)
        XCTAssertEqual(snapshot.breakdown.streak, .init(current: 3, longest: 3))
    }
}
