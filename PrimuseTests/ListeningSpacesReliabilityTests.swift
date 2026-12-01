import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

@MainActor
final class ListeningSpacesReliabilityTests: XCTestCase {
    private var cleanups: [() -> Void] = []

    override func tearDown() {
        for cleanup in cleanups.reversed() { cleanup() }
        cleanups.removeAll()
        super.tearDown()
    }

    private func makeTempDirectory() -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("primuse-spaces-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        cleanups.append { try? FileManager.default.removeItem(at: url) }
        return url
    }

    func testRadioSongFromSpokenWordTaggedSourceNeverActivatesSpokenWordMode() {
        let sourceID = "abs-spoken-source-\(UUID().uuidString)"
        let store = SpokenWordStore.shared
        cleanups.append { store.setWholeSourceKind(nil, sourceID: sourceID) }
        store.setWholeSourceKind(.spokenWord, sourceID: sourceID)

        let station = RadioStation(
            id: "station-\(UUID().uuidString)",
            name: "Talk Radio",
            streamURL: "https://radio.example.com/live.mp3",
            sourceID: sourceID,
            serverStationID: "srv-1"
        )
        let radioSong = station.playbackSong
        let player = AudioPlayerService()

        XCTAssertEqual(player.listeningSpace(of: radioSong), .radio)
        player.currentSong = radioSong
        player.handleSpokenWordItemChange(to: radioSong)
        XCTAssertFalse(player.currentItemIsSpokenWord)

        player.refreshCurrentItemContentKind()
        XCTAssertFalse(player.currentItemIsSpokenWord)
    }

    func testSpokenWordStoreClearPositionsBatchesIntoSingleNotification() {
        let store = SpokenWordStore.shared
        let ids = (1...3).map { "batch-clear-\(UUID().uuidString)-\($0)" }
        cleanups.append { store.clearPositions(forSongIDs: ids) }
        for id in ids {
            store.rememberPosition(120, duration: 600, forSongID: id)
        }

        let startRevision = store.completionRevision
        var notificationCount = 0
        let token = NotificationCenter.default.addObserver(
            forName: .primuseSpokenWordDidChange,
            object: nil,
            queue: .main
        ) { _ in
            notificationCount += 1
        }
        cleanups.append { NotificationCenter.default.removeObserver(token) }

        store.clearPositions(forSongIDs: ids)

        XCTAssertEqual(store.completionRevision, startRevision + 1)
        XCTAssertEqual(notificationCount, 1)
        for id in ids {
            XCTAssertNil(store.position(forSongID: id))
        }
    }

    func testRadioTitleHistoryStoreClearsMultipleDeletedStations() {
        let dir = makeTempDirectory()
        let store = RadioTitleHistoryStore(storeURL: dir.appendingPathComponent("history.json"))
        let meta = RadioLiveMetadata(
            title: RadioStreamTitle(rawText: "Artist - Song", artist: "Artist", title: "Song"),
            artworkURL: nil,
            homepageURL: nil
        )
        store.record(meta, stationID: "s1")
        store.record(meta, stationID: "s2")
        store.record(meta, stationID: "s3")
        XCTAssertEqual(store.entries(forStationID: "s1").count, 1)
        XCTAssertEqual(store.entries(forStationID: "s2").count, 1)
        XCTAssertEqual(store.entries(forStationID: "s3").count, 1)

        store.clear(stationIDs: ["s1", "s3"])

        XCTAssertTrue(store.entries(forStationID: "s1").isEmpty)
        XCTAssertEqual(store.entries(forStationID: "s2").count, 1)
        XCTAssertTrue(store.entries(forStationID: "s3").isEmpty)
    }

    func testAirPlaySampleBufferBackendUsesSharedVoiceBoostPolicyAcrossSpaces() {
        let player = AudioPlayerService()
        let previousVoiceBoost = player.playbackSettings.spokenWordVoiceBoostEnabled
        let previousEQ = player.equalizerService.isEnabled
        let previousChain = player.audioEffectsService.effectChainEnabled
        let previousSpatial = player.playbackSettings.spatialAudioEnabled
        let previousCrossfade = player.playbackSettings.crossfadeEnabled
        cleanups.append {
            player.playbackSettings.spokenWordVoiceBoostEnabled = previousVoiceBoost
            player.equalizerService.isEnabled = previousEQ
            player.audioEffectsService.effectChainEnabled = previousChain
            player.playbackSettings.spatialAudioEnabled = previousSpatial
            player.playbackSettings.crossfadeEnabled = previousCrossfade
        }

        player.equalizerService.isEnabled = false
        player.audioEffectsService.effectChainEnabled = false
        player.playbackSettings.spatialAudioEnabled = false
        player.playbackSettings.crossfadeEnabled = false
        player.playbackSettings.spokenWordVoiceBoostEnabled = true

        let bookSong = Song(
            id: "book-\(UUID().uuidString)",
            title: "Chapter 1",
            artistName: "Author",
            duration: 1_800,
            fileFormat: .m4a,
            filePath: "/books/ch1.m4b",
            sourceID: "local-books",
            genre: "Audiobook"
        )
        let musicSong = Song(
            id: "music-\(UUID().uuidString)",
            title: "Track 1",
            artistName: "Artist",
            duration: 240,
            fileFormat: .flac,
            filePath: "/music/t1.flac",
            sourceID: "local-music",
            genre: "Rock"
        )

        XCTAssertFalse(player.shouldUseAirPlaySampleBufferBackend(for: bookSong, isAirPlayOutput: true))
        XCTAssertTrue(player.shouldUseAirPlaySampleBufferBackend(for: musicSong, isAirPlayOutput: true))
    }

    func testSpokenWordSleepTileLabelShowsSelectedChapterTitle() throws {
        let player = AudioPlayerService()
        let chapter = SpokenWordSleepChapter(songID: "ch-1", title: "Chapter 7", startTime: 0, endTime: 600)
        let selection = try XCTUnwrap(
            SpokenWordSleepSelection(
                chapter: chapter,
                orderedSongIDs: ["ch-1"],
                currentSongID: "ch-1",
                position: 10,
                chapterRevision: nil
            )
        )
        player.selectedChapterSleep = selection
        let label = SpokenWordPlayerText.sleepTileLabel(player)
        XCTAssertTrue(label.contains("Chapter 7"), "Expected selected chapter title in '\(label)'")
    }

    func testPerShowSmartSpeedAndVoiceBoostOverridesAndRadioVoiceBoostReuse() {
        let player = AudioPlayerService()
        let prevSmart = player.playbackSettings.spokenWordSmartSpeedEnabled
        let prevLevel = player.playbackSettings.spokenWordSmartSpeedLevel
        let prevVoice = player.playbackSettings.spokenWordVoiceBoostEnabled
        let prevRadioVoice = player.playbackSettings.radioVoiceBoostEnabled
        cleanups.append {
            player.playbackSettings.spokenWordSmartSpeedEnabled = prevSmart
            player.playbackSettings.spokenWordSmartSpeedLevel = prevLevel
            player.playbackSettings.spokenWordVoiceBoostEnabled = prevVoice
            player.playbackSettings.radioVoiceBoostEnabled = prevRadioVoice
        }

        player.playbackSettings.spokenWordSmartSpeedEnabled = true
        player.playbackSettings.spokenWordSmartSpeedLevel = .standard
        player.playbackSettings.spokenWordVoiceBoostEnabled = false
        player.playbackSettings.radioVoiceBoostEnabled = false

        let bookSong = Song(
            id: "override-book-\(UUID().uuidString)",
            title: "Chapter 1",
            artistName: "Author",
            duration: 1_800,
            fileFormat: .m4a,
            filePath: "/books/override-ch1.m4b",
            sourceID: "local-books",
            genre: "Audiobook"
        )
        let bookScope = player.spokenWordBookID(for: bookSong)
        cleanups.append { SpokenWordAudioEffectsPreferences.shared.clear(forScopeID: bookScope) }

        XCTAssertEqual(player.effectiveSmartSpeedLevel(for: bookSong), .standard)
        XCTAssertFalse(player.effectiveVoiceBoostActive(for: bookSong))

        SpokenWordAudioEffectsPreferences.shared.setSmartSpeedLevel(.strong, forScopeID: bookScope)
        SpokenWordAudioEffectsPreferences.shared.setVoiceBoostEnabled(true, forScopeID: bookScope)
        XCTAssertEqual(player.effectiveSmartSpeedLevel(for: bookSong), .strong)
        XCTAssertTrue(player.effectiveVoiceBoostActive(for: bookSong))

        let station = RadioStation(
            id: "talk-radio-\(UUID().uuidString)",
            name: "NPR",
            streamURL: "https://radio.example.com/talk.flac"
        )
        let radioSong = station.playbackSong
        let radioScope = SpokenWordAudioEffectsPolicy.radioScopeID(forStationID: station.id)
        cleanups.append { SpokenWordAudioEffectsPreferences.shared.clear(forScopeID: radioScope) }

        XCTAssertFalse(player.effectiveVoiceBoostActive(for: radioSong))
        SpokenWordAudioEffectsPreferences.shared.setVoiceBoostEnabled(true, forScopeID: radioScope)
        XCTAssertTrue(player.effectiveVoiceBoostActive(for: radioSong))
        XCTAssertEqual(player.effectiveSmartSpeedLevel(for: radioSong), .off)

        SpokenWordAudioEffectsPreferences.shared.clear(forScopeID: radioScope)
        player.playbackSettings.radioVoiceBoostEnabled = true
        XCTAssertTrue(player.effectiveVoiceBoostActive(for: radioSong))
    }

    func testSpokenWordRateUpToThreeXPropagatesToAudioEngineWhileMusicCapsAtTwoX() {
        let player = AudioPlayerService()
        let bookSong = Song(
            id: "fast-book-\(UUID().uuidString)",
            title: "Fast Chapter",
            artistName: "Author",
            duration: 1_200,
            fileFormat: .m4a,
            filePath: "/books/fast.m4b",
            sourceID: "local-books",
            genre: "Audiobook"
        )
        let bookID = player.spokenWordBookID(for: bookSong)
        cleanups.append { SpokenWordStore.shared.setPlaybackRate(nil, forBookID: bookID) }

        player.currentSong = bookSong
        player.handleSpokenWordItemChange(to: bookSong)
        player.setSpokenWordRate(2.75, forBookID: bookID)
        XCTAssertEqual(player.currentSpokenWordRate, 2.75, accuracy: 0.001)
        XCTAssertEqual(player.audioEngine.playbackRate, 2.75, accuracy: 0.001)

        player.audioEngine.applyPlaybackRate(2.75, isSpokenWord: false)
        XCTAssertEqual(player.audioEngine.playbackRate, 2.0, accuracy: 0.001)
    }

    func testSleepTimerShakeExtensionExtendsActiveTimerInClosingWindowAndRespectsCooldown() throws {
        let player = AudioPlayerService()
        let prevPref = player.sleepTimerShakeToExtend
        cleanups.append {
            player.cancelSleep()
            player.sleepTimerShakeToExtend = prevPref
            SleepTimerShakeExtender.shared.resetCooldownForTesting()
        }
        SleepTimerShakeExtender.shared.resetCooldownForTesting()

        let now = Date()
        player.sleepTimerShakeToExtend = true
        player.scheduleSleep(until: now.addingTimeInterval(20 * 60))
        XCTAssertFalse(player.handleSleepTimerShakeExtension(now: now))

        player.scheduleSleep(until: now.addingTimeInterval(45))
        XCTAssertTrue(player.handleSleepTimerShakeExtension(now: now))
        let extendedEnd = try XCTUnwrap(player.sleepTimerEndDate)
        XCTAssertGreaterThan(extendedEnd.timeIntervalSince(now), 14 * 60)

        player.scheduleSleep(until: now.addingTimeInterval(45))
        XCTAssertFalse(player.handleSleepTimerShakeExtension(now: now.addingTimeInterval(1)))
    }
}
