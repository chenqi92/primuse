import AVFoundation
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

    func testToggleCurrentRadioVoiceBoostStoresPerStationOverrideAndRespectsHLS() throws {
        let player = AudioPlayerService()
        let prevRadioVoice = player.playbackSettings.radioVoiceBoostEnabled
        cleanups.append { player.playbackSettings.radioVoiceBoostEnabled = prevRadioVoice }
        player.playbackSettings.radioVoiceBoostEnabled = false

        let talkStation = RadioStation(
            id: "toggle-talk-\(UUID().uuidString)",
            name: "Talk FM",
            streamURL: "https://radio.example.com/talk.aac",
            streamFormat: .aac
        )
        let scopeID = SpokenWordAudioEffectsPolicy.radioScopeID(forStationID: talkStation.id)
        cleanups.append { SpokenWordAudioEffectsPreferences.shared.clear(forScopeID: scopeID) }

        player.playbackKind = .liveRadio
        player.currentRadioStation = talkStation
        player.currentSong = talkStation.playbackSong
        player.radioStreamFormat = .aac
        player.radioResolvedStreamURL = URL(string: talkStation.streamURL)

        XCTAssertTrue(player.canToggleCurrentRadioVoiceBoost)
        XCTAssertFalse(player.currentEffectiveVoiceBoostEnabled)

        player.toggleCurrentRadioVoiceBoost()
        XCTAssertTrue(player.currentEffectiveVoiceBoostEnabled)

        player.toggleCurrentRadioVoiceBoost()
        XCTAssertFalse(player.currentEffectiveVoiceBoostEnabled)
        XCTAssertFalse(SpokenWordAudioEffectsPreferences.shared.hasOverride(forScopeID: scopeID))

        let hlsStation = RadioStation(
            id: "hls-\(UUID().uuidString)",
            name: "HLS FM",
            streamURL: "https://radio.example.com/live.m3u8",
            streamFormat: .hls
        )
        player.currentRadioStation = hlsStation
        player.radioStreamFormat = .hls
        player.radioResolvedStreamURL = URL(string: hlsStation.streamURL)
        XCTAssertFalse(player.canToggleCurrentRadioVoiceBoost)
    }

    func testFFmpegStreamDecoderDecodesChunkedAudioAndRejectsSeeking() throws {
        let sampleRate = 44_100
        let channels = 2
        let frameCount = 4_410
        let pcmByteCount = frameCount * channels * MemoryLayout<Int16>.size
        var wav = Data(capacity: 44 + pcmByteCount)
        func appendLE16(_ value: UInt16) {
            var le = value.littleEndian
            withUnsafeBytes(of: &le) { wav.append(contentsOf: $0) }
        }
        func appendLE32(_ value: UInt32) {
            var le = value.littleEndian
            withUnsafeBytes(of: &le) { wav.append(contentsOf: $0) }
        }
        wav.append(contentsOf: "RIFF".utf8)
        appendLE32(UInt32(36 + pcmByteCount))
        wav.append(contentsOf: "WAVEfmt ".utf8)
        appendLE32(16)
        appendLE16(1)
        appendLE16(UInt16(channels))
        appendLE32(UInt32(sampleRate))
        appendLE32(UInt32(sampleRate * channels * 2))
        appendLE16(UInt16(channels * 2))
        appendLE16(16)
        wav.append(contentsOf: "data".utf8)
        appendLE32(UInt32(pcmByteCount))
        for frame in 0..<frameCount {
            let sample = Int16(sin(2.0 * .pi * 440.0 * Double(frame) / Double(sampleRate)) * 12_000.0)
            for _ in 0..<channels {
                appendLE16(UInt16(bitPattern: sample))
            }
        }

        var cursor = 0
        let bridge = try FFmpegDecoderBridge(
            streamRead: { maximumLength, atEOF, _ in
                if cursor >= wav.count {
                    atEOF.pointee = true
                    return Data()
                }
                let step = min(min(maximumLength, 1024), wav.count - cursor)
                let slice = wav[cursor..<(cursor + step)]
                cursor += step
                atEOF.pointee = false
                return Data(slice)
            },
            formatHint: nil,
            ioTimeout: 5
        )

        XCTAssertEqual(bridge.fileInfo.sampleRate, Double(sampleRate))
        XCTAssertEqual(bridge.fileInfo.channelCount, channels)
        XCTAssertThrowsError(try bridge.seek(toTime: 0.05))

        var decodedFrames: AVAudioFrameCount = 0
        var peakAmplitude: Float = 0
        while let buffer = try bridge.readNextBuffer().buffer {
            decodedFrames += buffer.frameLength
            if let channelData = buffer.floatChannelData {
                for i in 0..<Int(buffer.frameLength) {
                    peakAmplitude = max(peakAmplitude, abs(channelData[0][i]))
                }
            }
        }
        XCTAssertEqual(Int(decodedFrames), frameCount)
        XCTAssertGreaterThan(peakAmplitude, 0.25)
    }

    func testSleepWakeAutoRewindRewindsSpokenWordEvenOnImmediateResume() async throws {
        let player = AudioPlayerService()
        let prevEnabled = player.playbackSettings.spokenWordSmartRewindEnabled
        let prevLimit = player.playbackSettings.spokenWordSmartRewindLimitSeconds
        cleanups.append {
            player.playbackSettings.spokenWordSmartRewindEnabled = prevEnabled
            player.playbackSettings.spokenWordSmartRewindLimitSeconds = prevLimit
            PodcastPlaybackState.shared.sleepTimerPausedSongID = nil
        }

        player.playbackSettings.spokenWordSmartRewindEnabled = true
        player.playbackSettings.spokenWordSmartRewindLimitSeconds = 60

        let song = Song(
            id: "sleep-wake-\(UUID().uuidString)",
            title: "Chapter 1",
            albumTitle: "Audiobook",
            artistName: "Author",
            duration: 1800,
            fileFormat: .m4a,
            filePath: "/tmp/sleep-wake.m4b",
            sourceID: "local-test",
            genre: "Audiobook"
        )
        player.currentSong = song
        player.currentItemIsSpokenWord = true
        player.isPlaying = false
        player.isAtTrackEnd = false
        player.spokenWordStoppedAt = (song.id, Date())

        // Without sleep-timer pause, immediate resume (0s away) does not rewind.
        PodcastPlaybackState.shared.sleepTimerPausedSongID = nil
        XCTAssertNil(player.spokenWordSmartRewindTarget(for: song, from: 600, seeksInPlace: false))

        // After sleep-timer pause, immediate resume rewinds by at least sleepWakeMinimumRewind (30s).
        PodcastPlaybackState.shared.sleepTimerPausedSongID = song.id
        let target = try XCTUnwrap(player.spokenWordSmartRewindTarget(for: song, from: 600, seeksInPlace: false))
        XCTAssertEqual(target, 570, accuracy: 0.5)

        // Show-note chapter fallback returns synthesized chapters without remote file probing.
        let episode = PodcastEpisode(
            id: "notes-chapters-\(UUID().uuidString)",
            showID: "show-1",
            guid: "guid-1",
            title: "Episode With Timestamps",
            showNotes: "00:00 Intro\n10:00 Main Discussion\n25:00 Wrap Up",
            duration: 1800,
            enclosureURL: URL(string: "https://example.com/ep.mp3")!,
            firstSeenAt: Date()
        )
        let chapters = await PodcastChapterLoader.chapters(for: episode, readsRemoteFile: false)
        XCTAssertEqual(chapters.map(\.title), ["Intro", "Main Discussion", "Wrap Up"])
        XCTAssertEqual(chapters.map(\.startTime), [0, 600, 1500])
    }

    func testServerProgressSyncCoordinatorAdoptsAudiobookshelfProgressAndProtectsPlayingItem() async throws {
        let suiteName = "primuse.abs-sync-test.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let storeDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("abs-sync-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: storeDir, withIntermediateDirectories: true)
        cleanups.append {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: storeDir)
        }
        let store = SpokenWordStore(storeURL: storeDir.appendingPathComponent("spoken.json"))
        let absSource = MusicSource(
            id: "abs-src-\(UUID().uuidString)",
            name: "My ABS",
            type: .audiobookshelf,
            host: "abs.example.com"
        )
        let path1 = AudiobookshelfAPIProtocol.trackPath(itemID: "li_1", kind: .file(ino: "1"), fileExtension: "m4b")
        let path2 = AudiobookshelfAPIProtocol.trackPath(itemID: "li_2", kind: .file(ino: "2"), fileExtension: "m4b")
        let song1 = Song(
            id: "abs-song-1-\(UUID().uuidString)",
            title: "Book 1",
            duration: 3600,
            fileFormat: .m4a,
            filePath: path1,
            sourceID: absSource.id,
            genre: "Audiobook"
        )
        let song2 = Song(
            id: "abs-song-2-\(UUID().uuidString)",
            title: "Book 2",
            duration: 3600,
            fileFormat: .m4a,
            filePath: path2,
            sourceID: absSource.id,
            genre: "Audiobook"
        )

        var adoptedIDs: [String] = []
        var finishCount = 0
        let stamp = Date(timeIntervalSince1970: 1_730_000_000)
        let coordinator = TingReaderProgressSyncCoordinator(
            defaults: defaults,
            store: store,
            sources: { [absSource] },
            songs: { $0 == absSource.id ? [song1, song2] : [] },
            fetch: { _ in [] },
            fetchAudiobookshelf: { _, paths in
                XCTAssertEqual(Set(paths), Set([path1, path2]))
                return [
                    ServerListeningProgress(songPath: path1, position: 420, duration: 3600, isFinished: false, updatedAt: stamp),
                    ServerListeningProgress(songPath: path2, position: 900, duration: 3600, isFinished: false, updatedAt: stamp)
                ]
            },
            protectedSongID: { song2.id },
            didAdopt: { adoptedIDs.append($0.id) },
            didFinishAdopting: { finishCount += 1 }
        )

        XCTAssertTrue(coordinator.hasSources)
        await coordinator.refresh(manual: true)

        XCTAssertEqual(adoptedIDs, [song1.id])
        XCTAssertEqual(finishCount, 1)
        XCTAssertEqual(store.position(forSongID: song1.id)?.position ?? -1, 420, accuracy: 0.5)
        XCTAssertNil(store.position(forSongID: song2.id))
    }

    func testRadioNetworkRecoveryResetsBackoffAndSchedulesImmediateReconnect() {
        let player = AudioPlayerService()
        cleanups.append { player.stopRadioTransport(clearSelection: true) }

        let station = RadioStation(
            id: "reconnect-\(UUID().uuidString)",
            name: "News FM",
            streamURL: "https://radio.example.com/news.mp3",
            streamFormat: .mp3
        )
        player.playbackKind = .liveRadio
        player.currentRadioStation = station
        player.currentSong = station.playbackSong
        player.playID = UUID()
        player.isPlaying = false
        player.radioReconnectAttempt = 4
        player.registerPlayIntent()
        player.radioReconnectTask = Task { try? await Task.sleep(for: .seconds(60)) }

        XCTAssertFalse(player.handleRadioNetworkRecoveryIfNeeded(isNetworkReachable: false))
        XCTAssertEqual(player.radioReconnectAttempt, 4)

        XCTAssertTrue(player.handleRadioNetworkRecoveryIfNeeded(isNetworkReachable: true))
        XCTAssertEqual(player.radioReconnectAttempt, 0)
        XCTAssertNotNil(player.radioReconnectTask)
    }

    func testClipExportAvailabilityAndPodcastQueueMemoryPersistence() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("podcast-q-mem-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        cleanups.append { try? FileManager.default.removeItem(at: dir) }

        let ep1 = PodcastEpisode(
            id: "podcast:mem-ep-1",
            showID: "show-1",
            guid: "g1",
            title: "Episode 1",
            duration: 1800,
            enclosureURL: URL(string: "https://example.com/1.mp3")!,
            firstSeenAt: Date()
        )
        let ep2 = PodcastEpisode(
            id: "podcast:mem-ep-2",
            showID: "show-1",
            guid: "g2",
            title: "Episode 2",
            duration: 1800,
            enclosureURL: URL(string: "https://example.com/2.mp3")!,
            firstSeenAt: Date()
        )
        let show = PodcastShow(
            id: "show-1",
            feedURL: URL(string: "https://example.com/feed.xml")!,
            title: "Show 1",
            subscribedAt: Date()
        )
        let epSong1 = PodcastPlaybackSong.song(for: ep1, show: show)
        let epSong2 = PodcastPlaybackSong.song(for: ep2, show: show)

        // Podcast episodes support clip export while keeping playback range music-only.
        XCTAssertFalse(SongPlaybackRangeAvailability.supports(epSong1))
        XCTAssertTrue(SongPlaybackRangeAvailability.supportsClipExport(epSong1))

        let audiobook = Song(
            id: "book-clip-\(UUID().uuidString)",
            title: "Chapter 1",
            duration: 2400,
            fileFormat: .m4a,
            filePath: "/books/ch1.m4b",
            sourceID: "local-books",
            genre: "Audiobook"
        )
        XCTAssertFalse(SongPlaybackRangeAvailability.supports(audiobook))
        XCTAssertTrue(SongPlaybackRangeAvailability.supportsClipExport(audiobook))

        let radioStation = RadioStation(id: "r1", name: "FM", streamURL: "https://radio.example.com/live.mp3")
        XCTAssertFalse(SongPlaybackRangeAvailability.supportsClipExport(radioStation.playbackSong))

        // PodcastQueueMemoryStore persists and reloads remembered podcast queues.
        let storeURL = dir.appendingPathComponent("remembered-queue.json")
        let queueStore = PodcastQueueMemoryStore(url: storeURL)
        let player = AudioPlayerService()
        player.queueEntries = [QueueEntry(song: epSong1), QueueEntry(song: epSong2)]
        player.currentIndex = 0
        player.currentSong = epSong1
        player.rememberCurrentPodcastQueue(store: queueStore)

        let reloaded = PodcastQueueMemoryStore(url: storeURL)
        XCTAssertEqual(reloaded.memory?.items.map(\.id), [epSong1.id, epSong2.id])
        XCTAssertEqual(reloaded.memory?.currentIndex, 0)
    }

    func testPlayHistoryListeningSecondsSeparatesPodcastAndAudiobookAndSingleFileChapterSeekOverride() throws {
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
        let episode = PodcastEpisode(
            id: "podcast:stats-ep-1",
            showID: "stats-show",
            guid: "stats-g1",
            title: "Stats Episode",
            duration: 3_600,
            enclosureURL: URL(string: "https://example.com/stats.mp3")!,
            firstSeenAt: now
        )
        let show = PodcastShow(
            id: "stats-show",
            feedURL: URL(string: "https://example.com/feed.xml")!,
            title: "Stats Show",
            subscribedAt: now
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

    func testToggleVoiceBoostAndCycleSmartSpeedForCurrentItemAcrossSpaces() {
        let player = AudioPlayerService()
        let prevVoice = player.playbackSettings.spokenWordVoiceBoostEnabled
        let prevRadioVoice = player.playbackSettings.radioVoiceBoostEnabled
        let prevSmartEnabled = player.playbackSettings.spokenWordSmartSpeedEnabled
        let prevSmartLevel = player.playbackSettings.spokenWordSmartSpeedLevel
        cleanups.append {
            player.playbackSettings.spokenWordVoiceBoostEnabled = prevVoice
            player.playbackSettings.radioVoiceBoostEnabled = prevRadioVoice
            player.playbackSettings.spokenWordSmartSpeedEnabled = prevSmartEnabled
            player.playbackSettings.spokenWordSmartSpeedLevel = prevSmartLevel
        }
        player.playbackSettings.spokenWordVoiceBoostEnabled = false
        player.playbackSettings.radioVoiceBoostEnabled = false
        player.setGlobalSmartSpeedLevel(.off)

        let bookSong = Song(
            id: "cycle-book-\(UUID().uuidString)",
            title: "Cycle Chapter",
            artistName: "Narrator",
            duration: 1_800,
            fileFormat: .m4a,
            filePath: "/books/cycle.m4b",
            sourceID: "local-books",
            genre: "Audiobook"
        )
        let bookScope = player.spokenWordBookID(for: bookSong)
        cleanups.append { SpokenWordAudioEffectsPreferences.shared.clear(forScopeID: bookScope) }

        player.currentSong = bookSong
        player.handleSpokenWordItemChange(to: bookSong)
        XCTAssertFalse(player.currentEffectiveVoiceBoostEnabled)
        player.toggleVoiceBoostForCurrentItem()
        XCTAssertTrue(player.currentEffectiveVoiceBoostEnabled)
        player.toggleVoiceBoostForCurrentItem()
        XCTAssertFalse(player.currentEffectiveVoiceBoostEnabled)
        XCTAssertFalse(SpokenWordAudioEffectsPreferences.shared.hasOverride(forScopeID: bookScope))

        XCTAssertEqual(player.cycleSmartSpeedLevelForCurrentItem(), .mild)
        XCTAssertEqual(player.currentEffectiveSmartSpeedLevel, .mild)
        XCTAssertEqual(player.cycleSmartSpeedLevelForCurrentItem(), .standard)
        XCTAssertEqual(player.cycleSmartSpeedLevelForCurrentItem(), .strong)
        XCTAssertEqual(player.cycleSmartSpeedLevelForCurrentItem(), .off)
        XCTAssertFalse(SpokenWordAudioEffectsPreferences.shared.hasOverride(forScopeID: bookScope))

        let station = RadioStation(
            id: "carplay-talk-\(UUID().uuidString)",
            name: "CarPlay Talk FM",
            streamURL: "https://radio.example.com/talk.aac",
            streamFormat: .aac
        )
        let radioScope = SpokenWordAudioEffectsPolicy.radioScopeID(forStationID: station.id)
        cleanups.append { SpokenWordAudioEffectsPreferences.shared.clear(forScopeID: radioScope) }
        player.playbackKind = .liveRadio
        player.currentRadioStation = station
        player.currentSong = station.playbackSong
        player.radioStreamFormat = .aac
        player.radioResolvedStreamURL = URL(string: station.streamURL)

        XCTAssertFalse(player.currentEffectiveVoiceBoostEnabled)
        player.toggleVoiceBoostForCurrentItem()
        XCTAssertTrue(player.currentEffectiveVoiceBoostEnabled)
        player.toggleVoiceBoostForCurrentItem()
        XCTAssertFalse(player.currentEffectiveVoiceBoostEnabled)
    }

    func testWatchLocalizationAndPodcastSmartIntentsExecuteAgainstSharedServices() async throws {
        XCTAssertEqual(WatchOfflineLocalization.string("ext.watch.voiceBoost", language: "zh-Hans"), "人声增强")
        XCTAssertEqual(WatchOfflineLocalization.string("ext.watch.voiceBoost", language: "en"), "Voice Boost")
        XCTAssertEqual(WatchOfflineLocalization.string("ext.watch.smartSpeed.strong", language: "ja"), "強")
        XCTAssertEqual(WatchOfflineLocalization.string("ext.watch.bookmark.add", language: "en"), "Add Bookmark")

        let playlistID = "intent-pl-\(UUID().uuidString)"
        let playlist = PodcastSmartPlaylist(id: playlistID, name: "Morning Briefing", symbol: "sun.max")
        PodcastSmartPlaylistStore.shared.save(playlist)
        cleanups.append { PodcastSmartPlaylistStore.shared.delete(id: playlistID) }

        let query = PrimusePodcastSmartPlaylistQuery()
        let matched = try await query.entities(matching: "Briefing")
        XCTAssertTrue(matched.contains { $0.id == playlistID })
        let byID = try await query.entities(for: [playlistID])
        XCTAssertEqual(byID.map(\.name), ["Morning Briefing"])

        let player = AppServices.shared.playerService
        let prevSong = player.currentSong
        let prevKind = player.playbackKind
        let prevSpoken = player.currentItemIsSpokenWord
        let prevTime = player.currentTime
        let prevVoice = player.playbackSettings.spokenWordVoiceBoostEnabled
        let prevSmartEnabled = player.playbackSettings.spokenWordSmartSpeedEnabled
        let prevSmartLevel = player.playbackSettings.spokenWordSmartSpeedLevel

        let bookSong = Song(
            id: "intent-book-\(UUID().uuidString)",
            title: "Intent Chapter",
            artistName: "Author",
            duration: 1_800,
            fileFormat: .m4a,
            filePath: "/books/intent.m4b",
            sourceID: "local-books",
            genre: "Audiobook"
        )
        let bookScope = player.spokenWordBookID(for: bookSong)
        cleanups.append {
            player.currentSong = prevSong
            player.playbackKind = prevKind
            player.currentItemIsSpokenWord = prevSpoken
            player.currentTime = prevTime
            player.playbackSettings.spokenWordVoiceBoostEnabled = prevVoice
            player.playbackSettings.spokenWordSmartSpeedEnabled = prevSmartEnabled
            player.playbackSettings.spokenWordSmartSpeedLevel = prevSmartLevel
            SpokenWordAudioEffectsPreferences.shared.clear(forScopeID: bookScope)
            for bm in SpokenWordStore.shared.bookmarks(forSongID: bookSong.id) {
                SpokenWordStore.shared.removeBookmark(id: bm.id, songID: bookSong.id)
            }
        }

        player.playbackKind = .track
        player.currentSong = bookSong
        player.handleSpokenWordItemChange(to: bookSong)
        player.currentTime = 240
        player.playbackSettings.spokenWordVoiceBoostEnabled = false
        player.setGlobalSmartSpeedLevel(.off)

        _ = try await PrimuseToggleVoiceBoostIntent().perform()
        XCTAssertTrue(player.currentEffectiveVoiceBoostEnabled)

        _ = try await PrimuseCycleSmartSpeedIntent().perform()
        XCTAssertEqual(player.currentEffectiveSmartSpeedLevel, .mild)

        _ = try await PrimuseAddSpokenWordBookmarkIntent().perform()
        XCTAssertEqual(SpokenWordStore.shared.bookmarks(forSongID: bookSong.id).count, 1)

        #if os(iOS)
        var extras = WatchStateExtras()
        WatchSessionBridge.shared.populateListeningSpaceExtras(&extras, player: player)
        XCTAssertTrue(extras.canToggleVoiceBoost)
        XCTAssertTrue(extras.voiceBoostEnabled)
        XCTAssertTrue(extras.canCyclePlaybackRate)
        XCTAssertTrue(extras.canAddBookmark)
        XCTAssertEqual(extras.payload["smartSpeedLevel"] as? String, SmartSpeedLevel.mild.rawValue)
        XCTAssertTrue(WatchSessionBridge.shared.handleListeningSpaceCommand("toggleVoiceBoost", player: player))
        XCTAssertFalse(player.currentEffectiveVoiceBoostEnabled)
        #endif
    }
}
