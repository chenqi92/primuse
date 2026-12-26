import XCTest
import PrimuseKit
import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif
#if os(tvOS)
@testable import PrimuseTV
#else
@testable import Primuse
#endif

@MainActor
final class SpokenChapterGeneratorTests: XCTestCase {
    typealias G = SpokenChapterGeneration
    private func song(_ id: String = "one") -> Song {
        Song(id: id, title: "Book \(id)", duration: 4_000, fileFormat: .mp3, filePath: "\(id).mp3", sourceID: "test")
    }
    private let transcript = [LyricLine(timestamp: 0, text: "Opening", isSynchronized: true),
                              LyricLine(timestamp: 2_000, text: "Next topic", isSynchronized: true)]
    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("ChapterTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    private func answer(_ request: G.Request) -> G.Answer {
        .init(summary: "Topics", chapters: request.stage == .curate ? request.candidates : request.lines.map { .init(lineID: $0.id, title: $0.text) })
    }

    func testWholeBookApplyEditingAndReopening() async throws {
        let url = try directory(); defer { try? FileManager.default.removeItem(at: url) }
        let library = MusicLibrary(storageDirectory: url)
        let generator = SpokenChapterGenerator(usesDefaultStorage: false)
        generator.start(songs: [song(), song("two")], library: library, loadTranscript: { _ in self.transcript }, request: answer)
        await generator.waitForCompletion()
        XCTAssertNil(generator.failure)
        XCTAssertEqual(generator.completedItems, 2)
        XCTAssertNil(library.generatedChapters(for: "one"), "Preview must not replace playback chapters")
        generator.rename(songID: "one", index: 0, title: "Edited opening")
        generator.remove(songID: "two", index: 1)
        try await generator.apply(to: library)
        XCTAssertEqual(library.generatedChapters(for: "one")?.map(\.startTime), [0, 2_000])
        XCTAssertEqual(library.generatedChapters(for: "two")?.count, 1)
        guard case .success = await library.persistNowAndWait() else { return XCTFail("Persistence failed") }
        let reopened = MusicLibrary(storageDirectory: url)
        XCTAssertEqual(reopened.generatedChapters(for: "one")?.first?.title, "Edited opening")
        var disabled = try XCTUnwrap(reopened.generatedChapterRecord(id: "one"))
        disabled.isEnabled = false; disabled.updatedAt = Date().addingTimeInterval(1)
        reopened.saveGeneratedChapterRecord(disabled)
        XCTAssertNil(reopened.generatedChapters(for: "one"))
        XCTAssertEqual(reopened.generatedChapterRecord(id: "one")?.chapters.count, 2)
    }

    func testChangedTranscriptPreventsApplyingAnyPartOfBook() async throws {
        let url = try directory(); defer { try? FileManager.default.removeItem(at: url) }
        let library = MusicLibrary(storageDirectory: url)
        let generator = SpokenChapterGenerator(usesDefaultStorage: false)
        @MainActor final class TranscriptState { var changed = false }
        let state = TranscriptState()
        generator.start(songs: [song(), song("two")], library: library, loadTranscript: { song in
            state.changed && song.id == "two" ? [.init(timestamp: 0, text: "New transcript", isSynchronized: true)] : self.transcript
        }, request: answer)
        await generator.waitForCompletion()
        state.changed = true
        do { try await generator.apply(to: library); XCTFail("Expected stale transcript rejection") }
        catch { XCTAssertEqual(error as? G.Failure, .changedDuringGeneration) }
        XCTAssertNil(library.generatedChapterRecord(id: "one"))
        XCTAssertNil(library.generatedChapterRecord(id: "two"))
    }

    func testConcurrentUserEditIsNotOverwritten() async throws {
        let url = try directory(); defer { try? FileManager.default.removeItem(at: url) }
        let library = MusicLibrary(storageDirectory: url)
        let generator = SpokenChapterGenerator(usesDefaultStorage: false)
        generator.start(songs: [song()], library: library, loadTranscript: { _ in self.transcript }, request: answer)
        await generator.waitForCompletion()
        let edit = SpokenChapterRecord(id: "one", chapters: [.init(startTime: 0, title: "From another device")], transcriptFingerprint: "other", providerName: "AI")
        library.saveGeneratedChapterRecord(edit)
        do { try await generator.apply(to: library); XCTFail("Expected revision conflict") }
        catch { XCTAssertEqual(error as? G.Failure, .changedDuringGeneration) }
        XCTAssertEqual(library.generatedChapterRecord(id: "one"), edit)
    }

    func testFailedRequestResumesAfterRestartWithoutRepeatingCompletedRequests() async throws {
        let url = try directory(); defer { try? FileManager.default.removeItem(at: url) }
        let library = MusicLibrary(storageDirectory: url)
        let checkpoint = url.appendingPathComponent("resume.json")
        let first = SpokenChapterGenerator(checkpointURL: checkpoint, usesDefaultStorage: false)
        var calls = 0
        first.start(songs: [song()], library: library, loadTranscript: { _ in self.transcript }, request: { request in
            calls += 1
            if calls == 2 { throw G.Failure.invalidResponse }
            return self.answer(request)
        })
        await first.waitForCompletion()
        XCTAssertNotNil(first.failure)
        XCTAssertTrue(first.previews.isEmpty)
        XCTAssertNil(library.generatedChapterRecord(id: "one"))
        let resumed = SpokenChapterGenerator(checkpointURL: checkpoint, usesDefaultStorage: false)
        var resumedCalls = 0
        resumed.start(songs: [song()], library: library, loadTranscript: { _ in self.transcript }, request: { request in
            resumedCalls += 1; return self.answer(request)
        })
        await resumed.waitForCompletion()
        XCTAssertNil(resumed.failure)
        XCTAssertEqual(resumedCalls, 2, "Only the failed window and curation should run")
        try await resumed.apply(to: library)
        XCTAssertFalse(FileManager.default.fileExists(atPath: checkpoint.path))
    }

    func testElevenHourJobKeepsMoreThanOneThousandCheckpoints() async throws {
        let url = try directory(); defer { try? FileManager.default.removeItem(at: url) }
        let checkpoint = url.appendingPathComponent("resume.json")
        let library = MusicLibrary(storageDirectory: url)
        var item = song(); item.duration = 11 * 3_600
        let lines = (0..<1_005).map { LyricLine(timestamp: Double($0 * 39), text: "Topic \($0)", isSynchronized: true) }
        var limits = G.Limits.onDevice; limits.maximumLines = 1
        let first = SpokenChapterGenerator(checkpointURL: checkpoint, usesDefaultStorage: false)
        var calls = 0
        let reset = Date(timeIntervalSince1970: 2_000_000_000)
        first.start(songs: [item], library: library, loadTranscript: { _ in lines }, limits: limits, request: { request in
            calls += 1
            if calls == 1_002 { throw SpokenChapterServiceFailure(failure: .failed(.dailyLimit), retryAt: reset) }
            return self.answer(request)
        })
        await first.waitForCompletion()
        XCTAssertEqual(first.savedJobs.first?.completedRequests, 1_001)
        XCTAssertEqual(first.savedJobs.first?.status, .waitingForQuota)
        let resumed = SpokenChapterGenerator(checkpointURL: checkpoint, usesDefaultStorage: false)
        await resumed.waitForStorageLoad()
        let job = try XCTUnwrap(resumed.savedJobs.first)
        XCTAssertEqual(job.retryAt, reset)
        var analyzed: [String] = []
        resumed.start(songs: [item], library: library, loadTranscript: { _ in lines }, limits: limits,
                      resuming: job.id, request: { request in
            if request.stage == .analyze { analyzed.append(try XCTUnwrap(request.lines.last?.id)) }
            return self.answer(request)
        })
        await resumed.waitForCompletion()
        XCTAssertNil(resumed.failure)
        XCTAssertEqual(analyzed, ["1001", "1002", "1003", "1004"])
        XCTAssertEqual(resumed.previews.first?.record.chapters.first?.startTime, 0)
        let chapters = try XCTUnwrap(resumed.previews.first?.record.chapters)
        XCTAssertLessThan(chapters.count, 100)
        XCTAssertGreaterThan(try XCTUnwrap(chapters.last?.startTime), 10 * 3_600)
    }

    func testApplyingAnotherJobPreservesPausedJobAndEditedPreviewSurvivesRestart() async throws {
        let url = try directory(); defer { try? FileManager.default.removeItem(at: url) }
        let checkpoint = url.appendingPathComponent("resume.json")
        let library = MusicLibrary(storageDirectory: url)
        let first = SpokenChapterGenerator(checkpointURL: checkpoint, usesDefaultStorage: false)
        var calls = 0
        first.start(songs: [song()], library: library, loadTranscript: { _ in self.transcript }, request: { request in
            calls += 1
            if calls == 2 { throw G.Failure.invalidResponse }
            return self.answer(request)
        })
        await first.waitForCompletion()
        let pausedID = try XCTUnwrap(first.savedJobs.first?.id)
        first.start(songs: [song("two")], library: library, loadTranscript: { _ in self.transcript }, request: answer)
        await first.waitForCompletion()
        try await first.apply(to: library)
        XCTAssertEqual(first.savedJobs.map(\.id), [pausedID])
        let resumed = SpokenChapterGenerator(checkpointURL: checkpoint, usesDefaultStorage: false)
        var resumedCalls = 0
        resumed.start(songs: [song()], library: library, loadTranscript: { _ in self.transcript }, resuming: pausedID, request: { request in
            resumedCalls += 1; return self.answer(request)
        })
        await resumed.waitForCompletion()
        XCTAssertEqual(resumedCalls, 2)
        resumed.rename(songID: "one", index: 0, title: "Reviewed title")
        await resumed.waitForPendingPersistence()
        let reopened = SpokenChapterGenerator(checkpointURL: checkpoint, usesDefaultStorage: false)
        reopened.start(songs: [song()], library: library, loadTranscript: { _ in self.transcript }, resuming: pausedID, request: { _ in
            XCTFail("A finished preview must not spend quota again"); throw G.Failure.invalidResponse
        })
        await reopened.waitForCompletion()
        XCTAssertEqual(reopened.previews.first?.record.chapters.first?.title, "Reviewed title")
    }

    func testPauseKeepsResponseThatCompletedInFlight() async throws {
        let url = try directory(); defer { try? FileManager.default.removeItem(at: url) }
        let checkpoint = url.appendingPathComponent("resume.json")
        let library = MusicLibrary(storageDirectory: url)
        let first = SpokenChapterGenerator(checkpointURL: checkpoint, usesDefaultStorage: false)
        first.start(songs: [song()], library: library, loadTranscript: { _ in self.transcript }, request: { request in
            first.cancel(); return self.answer(request)
        })
        await first.waitForCompletion()
        XCTAssertEqual(first.savedJobs.first?.completedRequests, 1)
        XCTAssertEqual(first.savedJobs.first?.status, .paused)
        let resumed = SpokenChapterGenerator(checkpointURL: checkpoint, usesDefaultStorage: false)
        var calls = 0
        resumed.start(songs: [song()], library: library, loadTranscript: { _ in self.transcript }, request: { request in
            calls += 1; return self.answer(request)
        })
        await resumed.waitForCompletion()
        XCTAssertEqual(calls, 2)
        XCTAssertNil(resumed.failure)
    }

    func testStorageFailureStopsFurtherRequestsAndDoesNotClaimSavedProgress() async throws {
        let url = try directory(); defer { try? FileManager.default.removeItem(at: url) }
        let library = MusicLibrary(storageDirectory: url)
        let first = SpokenChapterGenerator(checkpointURL: url.appendingPathComponent("resume.json"), usesDefaultStorage: false)
        var calls = 0
        first.start(songs: [song()], library: library, loadTranscript: { _ in self.transcript }, request: { request in
            calls += 1
            try Data("blocked".utf8).write(to: url.appendingPathComponent("resume.chunks"))
            return self.answer(request)
        })
        await first.waitForCompletion()
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(first.savedJobs.first?.completedRequests, 0)
        XCTAssertEqual(first.failure, String(localized: "chapter_generation_save_failed"))
        XCTAssertTrue(first.previews.isEmpty)
    }

    func testChangedTranscriptAndExplicitResumeWithChangedProviderDoNotReuseSavedWork() async throws {
        let url = try directory(); defer { try? FileManager.default.removeItem(at: url) }
        let library = MusicLibrary(storageDirectory: url)
        let first = SpokenChapterGenerator(checkpointURL: url.appendingPathComponent("resume.json"), usesDefaultStorage: false)
        first.start(songs: [song()], library: library, loadTranscript: { _ in self.transcript }, request: answer)
        await first.waitForCompletion()
        let id = try XCTUnwrap(first.savedJobs.first?.id)
        first.start(songs: [song()], library: library, loadTranscript: { _ in self.transcript },
                    checkpointNamespace: "new-model", resuming: id, request: { _ in
            XCTFail("Changing a saved job's model requires a new job"); throw G.Failure.invalidResponse
        })
        XCTAssertEqual(first.failure, String(localized: "chapter_generation_settings_changed"))
        first.start(songs: [song()], library: library,
                    loadTranscript: { _ in [.init(timestamp: 0, text: "Changed", isSynchronized: true)] },
                    resuming: id, request: { _ in
            XCTFail("Changed transcripts must be reviewed before restarting"); throw G.Failure.invalidResponse
        })
        await first.waitForCompletion()
        XCTAssertEqual(first.failure, String(localized: "chapter_generation_changed"))
    }

    func testLegacyResponsesMigrateWithoutLeakingIntoRegeneration() async throws {
        let url = try directory(); defer { try? FileManager.default.removeItem(at: url) }
        let library = MusicLibrary(storageDirectory: url)
        let checkpoint = url.appendingPathComponent("resume.json")
        let lines = try G.lines(from: transcript, duration: song().duration)
        let request = G.Request(title: song().title, language: Bundle.main.preferredLocalizations.first ?? "en",
                                lines: G.windows(lines)[0].lines)
        let key = "v2:default:" + (try SpokenChapterGenerator.fingerprint(request))
        try JSONEncoder().encode([key: answer(request)]).write(to: checkpoint)
        let generator = SpokenChapterGenerator(checkpointURL: checkpoint, usesDefaultStorage: false)
        var calls = 0
        generator.start(songs: [song()], library: library, loadTranscript: { _ in self.transcript }, request: { request in
            calls += 1; return self.answer(request)
        })
        await generator.waitForCompletion()
        XCTAssertEqual(calls, 2)
        try await generator.apply(to: library)
        let regenerated = SpokenChapterGenerator(checkpointURL: checkpoint, usesDefaultStorage: false)
        calls = 0
        regenerated.start(songs: [song()], library: library, loadTranscript: { _ in self.transcript }, request: { request in
            calls += 1; return self.answer(request)
        })
        await regenerated.waitForCompletion()
        XCTAssertEqual(calls, 3)
    }

    func testCorruptCheckpointIsNotOverwrittenOrSilentlyRestarted() async throws {
        let url = try directory(); defer { try? FileManager.default.removeItem(at: url) }
        let checkpoint = url.appendingPathComponent("resume.json")
        let corrupt = Data("incomplete write".utf8)
        try corrupt.write(to: checkpoint)
        let generator = SpokenChapterGenerator(checkpointURL: checkpoint, usesDefaultStorage: false)
        generator.start(songs: [song()], library: MusicLibrary(storageDirectory: url), loadTranscript: { _ in self.transcript }, request: { _ in
            XCTFail("A damaged checkpoint must not silently consume quota again"); throw G.Failure.invalidResponse
        })
        await generator.waitForCompletion()
        XCTAssertFalse(generator.isRunning)
        XCTAssertNotNil(generator.failure)
        XCTAssertEqual(try Data(contentsOf: checkpoint), corrupt)
    }

    func testChangingProviderDoesNotReuseAnotherModelsCheckpoint() async throws {
        let url = try directory(); defer { try? FileManager.default.removeItem(at: url) }
        let library = MusicLibrary(storageDirectory: url)
        let checkpoint = url.appendingPathComponent("resume.json")
        let generator = SpokenChapterGenerator(checkpointURL: checkpoint, usesDefaultStorage: false)
        generator.start(songs: [song()], library: library, loadTranscript: { _ in self.transcript },
                        checkpointNamespace: "local", request: answer)
        await generator.waitForCompletion()
        let cloud = SpokenChapterGenerator(checkpointURL: checkpoint, usesDefaultStorage: false)
        var calls = 0
        cloud.start(songs: [song()], library: library, loadTranscript: { _ in self.transcript },
                    checkpointNamespace: "cloud", request: { request in calls += 1; return self.answer(request) })
        await cloud.waitForCompletion()
        XCTAssertNil(cloud.failure)
        XCTAssertEqual(calls, 3)
    }

    func testCancellationAndMissingTimelineNeverPublishChapters() async throws {
        let url = try directory(); defer { try? FileManager.default.removeItem(at: url) }
        let library = MusicLibrary(storageDirectory: url)
        let generator = SpokenChapterGenerator(usesDefaultStorage: false)
        generator.start(songs: [song()], library: library, loadTranscript: { _ in self.transcript }, request: { _ in
            throw CancellationError()
        })
        await generator.waitForCompletion()
        XCTAssertFalse(generator.isRunning)
        XCTAssertTrue(generator.previews.isEmpty)
        XCTAssertNil(library.generatedChapterRecord(id: "one"))
        var requested = false
        generator.start(songs: [song()], library: library, loadTranscript: { _ in [] }, request: { request in
            requested = true; return self.answer(request)
        })
        await generator.waitForCompletion()
        XCTAssertNotNil(generator.failure)
        XCTAssertFalse(requested)
    }

    #if !os(tvOS)
    func testBookContentsFollowLockScreenAndSavedChapterNames() async throws {
        let url = try directory(); defer { try? FileManager.default.removeItem(at: url) }
        let library = MusicLibrary(storageDirectory: url)
        func part(_ number: Int) -> Song {
            let name = "\(number)_纸塔（预告）"
            return Song(id: UUID().uuidString, title: name, albumTitle: "纸塔", trackNumber: number,
                        duration: 440, fileFormat: .mp3, filePath: "/Books/纸塔/\(name).mp3",
                        sourceID: "books", genre: "Audiobook")
        }
        let first = part(1), second = part(2)
        library.addSongs([first, second])
        await library.waitForPendingIndex()
        try await library.persistNowAndWait().get()
        library.saveGeneratedChapterRecord(.init(
            id: first.id, chapters: [.init(startTime: 0, title: "第1集 纸船")],
            transcriptFingerprint: "text", providerName: "Local"
        ))
        let player = AudioPlayerService(library: library,
            playbackSessionStore: PlaybackSessionStore(url: url.appendingPathComponent("session.json")),
            activateAudioSession: { _ in XCTFail("Reading contents must not start playback") })
        defer { player.currentSong = nil }
        player.currentSong = second
        let marks = [MediaChapter(startTime: 0, title: "第2集 归途")]
        player.serverSpokenWordChapters = .init(chapters: marks, fileTitles: [first.id: "旧名", second.id: marks[0].title])
        player.spokenWordChapters = marks
        player.currentTime = 206
        player.refreshCurrentChapter()
        let rows = player.spokenWordContentsRows()
        XCTAssertEqual(rows.map(\.title), ["第1集 纸船", "第2集 归途"])
        XCTAssertEqual(rows.last?.title, player.audiobookNowPlayingPresentation?.artist)
        player.currentSong = first
        player.refreshCurrentChapter()
        // 目录左边已有序号列,名字里和它相同的「2_」不再写一遍(书页一直是这样);没有序号列的地方写回来。
        XCTAssertEqual(player.spokenWordContentsRows().map(\.title), ["第1集 纸船", "纸塔（预告）"])
        XCTAssertEqual(player.spokenWordContentsRows().map(\.line), ["第1集 纸船", "2. 纸塔（预告）"])
        XCTAssertEqual(player.audiobookNowPlayingPresentation?.artist, "第1集 纸船")
    }

    func testImportedChaptersDriveSelectedSleepAndRestoreOriginals() async throws {
        let url = try directory(); defer { try? FileManager.default.removeItem(at: url) }
        let suite = "ImportedChapterSleep-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let library = MusicLibrary(storageDirectory: url)
        let player = AudioPlayerService(library: library, playbackSettings: PlaybackSettingsStore(defaults: defaults),
                                        playbackSessionStore: PlaybackSessionStore(url: url.appendingPathComponent("session.json")),
                                        activateAudioSession: { _ in XCTFail("Chapter selection must not start playback") })
        defer { player.cancelSleep(); player.currentSong = nil }
        var item = song(); item.genre = "Audiobook"
        player.currentSong = item
        player.currentItemIsSpokenWord = true
        let original = [MediaChapter(startTime: 0, title: "Original")]
        player.spokenWordChapters = original
        let preview = try SpokenChapterImportPreview(songID: item.id,
            data: Data("00:00 Opening\n10:00 Chapter two\n20:00 Last chapter".utf8), duration: item.duration, previousRevision: nil)
        XCTAssertEqual(player.spokenWordChapters, original)
        library.saveGeneratedChapterRecord(try preview.record(replacing: nil))
        player.currentTime = 100
        let selected = try XCTUnwrap(player.sleepChapterChoices.first { $0.title == "Chapter two" })
        XCTAssertTrue(player.scheduleSleep(after: selected))
        XCTAssertEqual(player.sleepStopAfterSongID, item.id)
        NotificationCenter.default.post(name: .primuseGeneratedChaptersDidChange, object: nil)
        XCTAssertNotNil(player.selectedChapterSleep, "An unrelated snapshot refresh must preserve the timer")
        player.currentTime = 900
        XCTAssertFalse(player.enforceSelectedChapterSleepIfNeeded())
        player.currentTime = 1_200
        XCTAssertTrue(player.enforceSelectedChapterSleepIfNeeded())
        XCTAssertFalse(player.isSleepTimerActive)
        XCTAssertFalse(player.isPlaying)

        player.currentTime = 1_300
        XCTAssertFalse(player.scheduleSleep(after: selected))
        let last = try XCTUnwrap(player.sleepChapterChoices.last)
        XCTAssertTrue(player.scheduleSleep(after: last))
        XCTAssertEqual(player.sleepStopAfterSongID, item.id)
        player.sleepStopAfterSongID = nil
        XCTAssertNil(player.selectedChapterSleep)

        player.currentTime = 100
        XCTAssertTrue(player.scheduleSleep(after: selected))
        var record = try XCTUnwrap(library.generatedChapterRecord(id: item.id))
        record.isEnabled = false; record.revision = UUID().uuidString; record.updatedAt = Date().addingTimeInterval(1)
        library.saveGeneratedChapterRecord(record)
        player.enforceSelectedChapterSleepIfNeeded()
        XCTAssertFalse(player.isSleepTimerActive)
        XCTAssertEqual(player.spokenWordChapters, original)
    }

    func testSelectedSleepFollowsFutureBookFileAndCancelsWhenLeaving() async throws {
        let url = try directory(); defer { try? FileManager.default.removeItem(at: url) }
        let library = MusicLibrary(storageDirectory: url)
        var one = song("one"); one.genre = "Audiobook"; one.albumTitle = "Book"; one.trackNumber = 1
        var two = song("two"); two.genre = "Audiobook"; two.albumTitle = "Book"; two.trackNumber = 2
        library.addSongs([one, two])
        await library.waitForPendingIndex()
        let player = AudioPlayerService(library: library,
            playbackSessionStore: PlaybackSessionStore(url: url.appendingPathComponent("session.json")),
            activateAudioSession: { _ in XCTFail("Chapter selection must not start playback") })
        defer { player.cancelSleep(); player.currentSong = nil }
        player.queueEntries = [one, two].map { QueueEntry(song: $0) }
        player.currentSong = one
        player.currentItemIsSpokenWord = true
        player.currentTime = 10
        let target = try XCTUnwrap(player.sleepChapterChoices.first { $0.songID == two.id })
        XCTAssertTrue(player.scheduleSleep(after: target))
        XCTAssertNil(player.sleepStopAfterSongID)
        player.currentSong = two
        XCTAssertEqual(player.sleepStopAfterSongID, two.id)
        XCTAssertNotNil(player.selectedChapterSleep)
        player.currentSong = song("unrelated")
        XCTAssertFalse(player.isSleepTimerActive)
    }

    func testPlaybackUsesGeneratedChaptersAndRestoresOriginals() throws {
        let url = try directory(); defer { try? FileManager.default.removeItem(at: url) }
        let suite = "ChapterPlayback-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let library = MusicLibrary(storageDirectory: url)
        let player = AudioPlayerService(library: library, playbackSettings: PlaybackSettingsStore(defaults: defaults),
                                        playbackSessionStore: PlaybackSessionStore(url: url.appendingPathComponent("session.json")),
                                        activateAudioSession: { _ in XCTFail("Editing chapters must not start playback") })
        player.currentSong = song()
        let original = [MediaChapter(startTime: 0, title: "Embedded opening"), .init(startTime: 2_000, title: "Embedded next")]
        player.spokenWordChapters = original
        var generated = SpokenChapterRecord(id: "one", chapters: [.init(startTime: 0, title: "AI opening"), .init(startTime: 900, title: "AI next")], transcriptFingerprint: "text", providerName: "AI")
        library.saveGeneratedChapterRecord(generated)
        player.currentTime = 1_200; player.refreshCurrentChapter()
        XCTAssertEqual(player.currentChapterIndex, 1)
        XCTAssertEqual(player.currentChapter?.title, "AI next")
        XCTAssertEqual(player.originalSpokenWordChapters, original)
        generated.isEnabled = false; generated.updatedAt = Date().addingTimeInterval(1)
        library.saveGeneratedChapterRecord(generated)
        player.refreshCurrentChapter()
        XCTAssertEqual(player.spokenWordChapters, original)
        XCTAssertEqual(player.currentChapterIndex, 0)
        player.currentSong = nil
    }
    #endif

    func testImportedChapterPersistenceAndSnapshotSync() async throws {
        let url = try directory(); defer { try? FileManager.default.removeItem(at: url) }
        let library = MusicLibrary(storageDirectory: url)
        let preview = try SpokenChapterImportPreview(songID: "one", data: Data("00:00 First\n05:00 Second".utf8),
                                                     duration: 900, previousRevision: nil)
        let imported = try preview.record(replacing: nil)
        library.saveGeneratedChapterRecord(imported)
        guard case .success = await library.persistNowAndWait() else { return XCTFail("Persistence failed") }
        let reopened = MusicLibrary(storageDirectory: url)
        XCTAssertEqual(reopened.generatedChapterRecord(id: "one")?.origin, .imported)
        XCTAssertEqual(reopened.generatedChapterRecord(id: "one")?.revision, imported.revision)
        XCTAssertEqual(reopened.generatedChapters(for: "one"), imported.chapters)
        struct Snapshot: Encodable { var songs: [Song] = []; var playlists: [Playlist] = []; var generatedChapters: [SpokenChapterRecord] }
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        let merged = try MusicLibrary.mergingSnapshotUserState(localData: encoder.encode(Snapshot(generatedChapters: [])),
            incomingData: encoder.encode(Snapshot(generatedChapters: [imported])), locallyRetainedSongIDs: [])
        try merged.write(to: url.appendingPathComponent("library-cache.json"))
        let synced = MusicLibrary(storageDirectory: url)
        XCTAssertEqual(synced.generatedChapterRecord(id: "one")?.origin, .imported)
        XCTAssertEqual(synced.generatedChapters(for: "one")?.map(\.title), ["First", "Second"])
    }

    #if os(tvOS)
    func testTVImportedChapterSleepStopsAndCancelsAfterEdits() async throws {
        let url = try directory(); defer { try? FileManager.default.removeItem(at: url) }
        let suite = "TVChapterSleep-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let sources = SourcesStore(storageDirectoryURL: url)
        let source = MusicSource(id: "test", name: "Books", type: .local)
        try sources.addDurably(source)
        let library = MusicLibrary(storageDirectory: url)
        var item = song(); item.genre = "Audiobook"
        library.addSongs([item])
        await library.waitForPendingIndex()
        let preview = try SpokenChapterImportPreview(songID: item.id, data: Data("00:00 First\n05:00 Last".utf8),
                                                     duration: item.duration, previousRevision: nil)
        library.saveGeneratedChapterRecord(try preview.record(replacing: nil))
        let session = PlaybackSessionStore(url: url.appendingPathComponent("session.json"))
        try session.save(.init(queueSongIDs: [item.id], currentSongID: item.id, currentIndex: 0,
                               currentTime: 10, duration: item.duration, wasPlaying: false, shuffleEnabled: false,
                               shuffledIndices: [], shufflePosition: 0, repeatMode: .off, isAtTrackEnd: false))
        let store = TVStore(sourcesStore: sources, library: library, defaults: defaults, sessionStore: session)
        await store.prepareLocalLibrary()
        defer { store.cancelSleepTimer(); store.engine.stop() }
        let first = try XCTUnwrap(store.sleepChapterChoices.first)
        XCTAssertTrue(store.scheduleSleep(after: first))
        store.engine.prepareForSelection(startAt: 299)
        XCTAssertFalse(store.enforceSelectedChapterSleepIfNeeded())
        store.engine.prepareForSelection(startAt: 300)
        XCTAssertTrue(store.enforceSelectedChapterSleepIfNeeded())
        XCTAssertFalse(store.isSleepTimerActive)
        store.engine.prepareForSelection(startAt: 10)
        let last = try XCTUnwrap(store.sleepChapterChoices.last)
        XCTAssertTrue(store.scheduleSleep(after: last))
        XCTAssertTrue(store.shouldStopForSleep(afterEnding: item.id))
        XCTAssertFalse(store.isSleepTimerActive)
        XCTAssertTrue(store.scheduleSleep(after: first))
        var record = try XCTUnwrap(library.generatedChapterRecord(id: item.id))
        record.isEnabled = false; record.updatedAt = Date().addingTimeInterval(1); record.revision = UUID().uuidString
        library.saveGeneratedChapterRecord(record)
        XCTAssertFalse(store.shouldStopForSleep(afterEnding: item.id))
        XCTAssertFalse(store.isSleepTimerActive)
    }
    #endif

    func testPreviewAndSavedChapterScreensRender() async throws {
        let url = try directory(); defer { try? FileManager.default.removeItem(at: url) }
        let library = MusicLibrary(storageDirectory: url)
        let generator = SpokenChapterGenerator(usesDefaultStorage: false)
        let item = Song(id: "screen", title: "城市的声音：从街头到录音室", duration: 4_000, fileFormat: .mp3, filePath: "screen.mp3", sourceID: "test")
        let lines = [LyricLine(timestamp: 0, text: "开场：城市声音的记忆", isSynchronized: true),
                     LyricLine(timestamp: 900, text: "街头采样与声音设计", isSynchronized: true),
                     LyricLine(timestamp: 2_000, text: "从生活素材到音乐作品", isSynchronized: true)]
        generator.start(songs: [item], library: library, loadTranscript: { _ in lines }, request: answer)
        await generator.waitForCompletion()
        let content = SpokenChapterGenerationSheet(song: item, bookSongs: [item, song("two")], library: library,
                                                   loadTranscript: { _ in lines }, generator: generator)
            .environment(MusicIntelligenceService())
            .environment(\.locale, Locale(identifier: "zh-Hans"))
        #if os(macOS)
        let host = NSHostingController(rootView: content)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 740), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.contentViewController = host; window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil); window.contentViewController = nil }
        #else
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        let host = UIHostingController(rootView: content)
        #if os(tvOS)
        window.overrideUserInterfaceStyle = .dark
        #endif
        window.rootViewController = host; window.makeKeyAndVisible()
        #endif
        for state in ["preview", "saved"] {
            if state == "saved" { try await generator.apply(to: library) }
            try await Task.sleep(for: .milliseconds(700))
            #if os(macOS)
            host.view.layoutSubtreeIfNeeded()
            XCTAssertTrue(window.isVisible)
            XCTAssertGreaterThan(host.view.bounds.width, 400)
            let bitmap = try XCTUnwrap(host.view.bitmapImageRepForCachingDisplay(in: host.view.bounds))
            host.view.cacheDisplay(in: host.view.bounds, to: bitmap)
            let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("chapters-\(state).png")
            try data.write(to: file)
            print("CHAPTER_SCREEN=\(file.path)")
            #else
            host.view.layoutIfNeeded()
            let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
                window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
            }
            let data = try XCTUnwrap(image.pngData())
            XCTAssertGreaterThan(data.count, 10_000)
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("chapters-\(state).png")
            try data.write(to: file)
            print("CHAPTER_SCREEN=\(file.path)")
            let attachment = XCTAttachment(image: image); attachment.name = "chapters-\(state)"; add(attachment)
            #endif
        }
    }

    func testSnapshotSyncKeepsDeletionAndAcceptsNewerEdit() async throws {
        let url = try directory(); defer { try? FileManager.default.removeItem(at: url) }
        let library = MusicLibrary(storageDirectory: url)
        let old = SpokenChapterRecord(id: "one", chapters: [.init(startTime: 0, title: "Old")], transcriptFingerprint: "x", providerName: "AI", updatedAt: Date(timeIntervalSince1970: 10))
        var deleted = old; deleted.isDeleted = true; deleted.chapters = []; deleted.updatedAt = Date(timeIntervalSince1970: 20)
        library.saveGeneratedChapterRecord(deleted)
        guard case .success = await library.persistNowAndWait() else { return XCTFail("Persistence failed") }
        let local = try Data(contentsOf: url.appendingPathComponent("library-cache.json"))
        struct Snapshot: Encodable { var songs: [Song] = []; var playlists: [Playlist] = []; var generatedChapters: [SpokenChapterRecord] }
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        let merged = try MusicLibrary.mergingSnapshotUserState(localData: local, incomingData: encoder.encode(Snapshot(generatedChapters: [old])), locallyRetainedSongIDs: [])
        try merged.write(to: url.appendingPathComponent("library-cache.json"))
        let reopened = MusicLibrary(storageDirectory: url)
        XCTAssertNil(reopened.generatedChapters(for: "one"))
        XCTAssertTrue(reopened.generatedChapterRecord(id: "one")?.isDeleted == true)
        var fresh = old; fresh.updatedAt = Date(timeIntervalSince1970: 30); fresh.chapters[0].title = "Regenerated"
        let next = try MusicLibrary.mergingSnapshotUserState(localData: merged, incomingData: encoder.encode(Snapshot(generatedChapters: [fresh])), locallyRetainedSongIDs: [])
        try next.write(to: url.appendingPathComponent("library-cache.json"))
        XCTAssertEqual(MusicLibrary(storageDirectory: url).generatedChapters(for: "one")?.first?.title, "Regenerated")
    }
}
