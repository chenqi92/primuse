import AVFoundation
import Compression
import PrimuseKit
import SFBAudioEngine
import XCTest
@testable import Primuse
#if os(iOS)
import SwiftUI
import Vision
#endif

final class ReplayGainPlaybackTests: XCTestCase {
    @MainActor func testRestoredShuffleWaitsForPlayBeforeActivatingAudio() async throws {
        let suite = "replaygain-restore-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let settings = PlaybackSettingsStore(defaults: defaults, cloudSync: CloudKVSSync(store: nil, defaults: defaults, observing: nil))
        settings.replayGainEnabled = true
        settings.replayGainMode = .album
        let url = directory.appendingPathComponent("track.wav")
        try writeFixture(to: url, seconds: 12)
        var song = Song(id: suite, title: "Restored", duration: 12, fileFormat: .wav, filePath: url.path, sourceID: "local")
        song.replayGainAlbumGain = -6
        let library = MusicLibrary(storageDirectory: directory)
        library.addSongs([song], affectedSourceIDs: [song.sourceID])
        await library.waitForPendingIndex()
        let store = PlaybackSessionStore(url: directory.appendingPathComponent("session.json"))
        try store.save(.init(
            queueSongIDs: [song.id], currentSongID: song.id, currentIndex: 0,
            currentTime: 5, duration: 12, wasPlaying: true, shuffleEnabled: true,
            shuffledIndices: [0], shufflePosition: 0, repeatMode: .off, isAtTrackEnd: false
        ))
        var activations = 0
        let player = AudioPlayerService(library: library, playbackSettings: settings, playbackSessionStore: store,
                                        activateAudioSession: { _ in activations += 1 })
        player.audioEngine.setVolume(0, persist: false)
        defer { player.stop() }

        await player.restorePlaybackSessionIfAvailable()
        await Task { @MainActor in }.value
        XCTAssertTrue(player.shuffleEnabled)
        XCTAssertNil(player.playID, "Restoring shuffle must not start a seek")

        settings.dsdPlaybackMode = .pcm
        settings.replayGainPreampDB = 2
        await Task { @MainActor in }.value
        XCTAssertNil(player.playID, "Changing settings on a cold queue must not prepare audio")
        XCTAssertEqual(activations, 0)
        XCTAssertFalse(player.isPlaying)
        XCTAssertEqual(player.currentTime, 5)

        player.resume()
        await player.seekTask?.value
        XCTAssertEqual(activations, 1)
        XCTAssertTrue(player.isPlaying)
        XCTAssertEqual(player.currentTime, 5, accuracy: 0.5)
        XCTAssertEqual(try XCTUnwrap(player.replayGainPlaybackInfo.appliedGainDB), -4, accuracy: 0.01)
    }

    @MainActor func testSpokenWordBypassesTagsCacheAndPreparationAndCancelsPreviousWork() async throws {
        let suite = "replaygain-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = PlaybackSettingsStore(defaults: defaults, cloudSync: CloudKVSSync(store: nil, defaults: defaults, observing: nil))
        settings.replayGainEnabled = true
        let sessionURL = FileManager.default.temporaryDirectory.appendingPathComponent("replaygain-session-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: sessionURL) }
        let player = AudioPlayerService(playbackSettings: settings, playbackSessionStore: PlaybackSessionStore(url: sessionURL))
        var book = Song(id: UUID().uuidString, title: "Chapter", duration: 1800,
                        fileFormat: .mp3, filePath: "chapter.mp3", sourceID: "test", genre: "Audiobook")
        book.replayGainTrackGain = -8
        let oldTask = Task<Void, Never> { try? await Task.sleep(for: .seconds(60)) }
        player.replayGainAnalysisTask = oldTask
        player.replayGainAnalysisIdentity = "old-music"
        player.currentSong = book
        XCTAssertTrue(oldTask.isCancelled)
        XCTAssertNil(player.replayGainAnalysisIdentity)
        let url = URL(fileURLWithPath: "/not-opened.mp3")
        let volume = await player.targetProgramVolume(for: book, url: url, allowFileRead: true, isDSDCarrier: false, directProcessorFormatUnsupported: false)
        XCTAssertEqual(volume, 1)
        XCTAssertFalse(player.replayGainPlaybackInfo.showsBadge)
        await player.applyReplayGain(for: book, url: url, mode: .track)
        XCTAssertEqual(player.audioEngine.primaryProgramVolume, 1)
        try await ReplayGainAnalysisService.shared.prepare([book]) { _ in
            XCTFail("Spoken word must not request an audio file")
            return nil
        }
        let status = await ReplayGainAnalysisService.shared.status(for: book)
        XCTAssertEqual(status, .unavailable)
    }

    func testAnalysisBudgetPacesWorkAndCancellationInterruptsTheWait() throws {
        let budget = ReplayGainAnalysisBudget()
        budget.beginWork()
        let start = ProcessInfo.processInfo.systemUptime
        Thread.sleep(forTimeInterval: 0.02)
        try budget.pace()
        XCTAssertGreaterThanOrEqual(ProcessInfo.processInfo.systemUptime - start, 0.12)

        let waiting = expectation(description: "Budget wait interrupted")
        DispatchQueue.global(qos: .utility).async {
            budget.beginWork()
            Thread.sleep(forTimeInterval: 0.1)
            do { try budget.pace(); XCTFail("Cancelled budget completed") }
            catch { XCTAssertTrue(error is CancellationError) }
            waiting.fulfill()
        }
        Thread.sleep(forTimeInterval: 0.15)
        budget.cancel()
        wait(for: [waiting], timeout: 0.3)
    }

    @MainActor func testBadgePreferenceIsIndependentOfAudioInfoAndReplayGain() throws {
        let suite = "replaygain-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let playback = PlaybackSettingsStore(defaults: defaults, cloudSync: CloudKVSSync(store: nil, defaults: defaults, observing: nil))
        playback.replayGainEnabled = true
        defaults.set(NowPlayingAudioInfoMode.off.rawValue, forKey: PlayerAppearancePreferences.audioInfoModeKey)
        let service = SettingsActionService(playback: playback, defaults: defaults)
        let id = "appearance.replayGainBadge"
        XCTAssertNotNil(SettingsCatalog.byID[id])
        XCTAssertTrue(SettingsCatalog.search("ReplayGain").contains { $0.id == id })
        XCTAssertTrue(InterfaceLayoutSync.keys.contains(PlayerAppearancePreferences.showsReplayGainBadgeKey))
        XCTAssertEqual(service.booleanValue(for: id), true)
        try service.setEnabled(false, for: id)
        XCTAssertEqual(service.booleanValue(for: id), false)
        XCTAssertTrue(playback.replayGainEnabled)
        XCTAssertEqual(defaults.string(forKey: PlayerAppearancePreferences.audioInfoModeKey), NowPlayingAudioInfoMode.off.rawValue)
        let restored = SettingsActionService(playback: playback, defaults: defaults)
        try restored.setEnabled(true, for: id)
        XCTAssertEqual(service.booleanValue(for: id), true)
        XCTAssertTrue(playback.replayGainEnabled)
    }

    @MainActor func testFailedPreparationDoesNotLeaveLoadingStatus() async throws {
        let song = Song(id: UUID().uuidString, title: "Unavailable", duration: 3, fileFormat: .flac, filePath: "missing.flac", sourceID: "test")
        let info = ReplayGainPlaybackInfo(enabled: true)
        try await ReplayGainAnalysisService.shared.prepare([song]) { song in
            let status = await ReplayGainAnalysisService.shared.status(for: song)
            XCTAssertTrue(info.displayState(analysis: status).isLoading)
            throw CocoaError(.fileNoSuchFile)
        }
        let status = await ReplayGainAnalysisService.shared.status(for: song)
        XCTAssertEqual(info.displayState(analysis: status), .original)
        XCTAssertFalse(info.displayState(analysis: status).isLoading)
    }

    @MainActor func testLateAnalysisDoesNotChangeCurrentPlaybackOrSeekButNextStartUsesIt() async throws {
        let suite = "replaygain-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = PlaybackSettingsStore(defaults: defaults, cloudSync: CloudKVSSync(store: nil, defaults: defaults, observing: nil))
        settings.replayGainEnabled = true
        settings.replayGainMode = .track
        let sessionURL = FileManager.default.temporaryDirectory.appendingPathComponent("replaygain-session-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: sessionURL) }
        let player = AudioPlayerService(playbackSettings: settings, playbackSessionStore: PlaybackSessionStore(url: sessionURL))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("replaygain-\(UUID()).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        try writeFixture(to: url)
        let song = Song(id: UUID().uuidString, title: "Stable", duration: 3, fileFormat: .wav, filePath: url.path, sourceID: "test")
        player.currentSong = song
        player.playID = UUID()
        let opening = await player.targetProgramVolume(for: song, url: url, allowFileRead: true, isDSDCarrier: false, directProcessorFormatUnsupported: false)
        XCTAssertEqual(opening, 1)
        XCTAssertFalse(player.replayGainPlaybackInfo.isActive)
        _ = try await ReplayGainAnalysisService.shared.analyze(song, url: url)
        player.playID = UUID() // A seek rebuilds the transport, not the selection.
        await player.applyReplayGain(for: song, url: url, mode: .track)
        XCTAssertEqual(player.audioEngine.primaryProgramVolume, opening)
        XCTAssertFalse(player.replayGainPlaybackInfo.isActive)
        XCTAssertNil(player.replayGainPlaybackInfo.appliedGainDB)
        let status = await ReplayGainAnalysisService.shared.status(for: song)
        XCTAssertEqual(status, .cached)
        let afterQueueRefill = await player.resolveReplayGainValues(for: song, url: url, mode: .album, allowFileRead: true)
        XCTAssertEqual(player.programVolume(for: afterQueueRefill), opening)
        player.retainReplayGainSnapshot(for: nil)
        let replay = await player.targetProgramVolume(for: song, url: url, allowFileRead: true, isDSDCarrier: false, directProcessorFormatUnsupported: false)
        XCTAssertLessThan(replay, opening)
        XCTAssertTrue(player.replayGainPlaybackInfo.isActive)
        XCTAssertEqual(player.replayGainPlaybackInfo.snapshot?.origin, .analysis)
        let measured = await ReplayGainAnalysisService.cachedAdjustment(for: song, mode: .track, album: [])
        XCTAssertEqual(replay, ReplayGainPolicy.linearGain(gainDB: measured.gain, peak: measured.peak), accuracy: 0.0001)
        XCTAssertEqual(try XCTUnwrap(player.replayGainPlaybackInfo.appliedGainDB), 20 * log10(Double(replay)), accuracy: 0.0001)
    }

    @MainActor func testAlbumModeShowsTrackWhenOnlyTrackTagsAreAvailable() async throws {
        let suite = "replaygain-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = PlaybackSettingsStore(defaults: defaults, cloudSync: CloudKVSSync(store: nil, defaults: defaults, observing: nil))
        settings.replayGainEnabled = true
        settings.replayGainMode = .album
        let sessionURL = FileManager.default.temporaryDirectory.appendingPathComponent("replaygain-session-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: sessionURL) }
        let player = AudioPlayerService(playbackSettings: settings, playbackSessionStore: PlaybackSessionStore(url: sessionURL))
        var song = Song(id: UUID().uuidString, title: "Tagged", duration: 3, fileFormat: .flac, filePath: "tagged.flac", sourceID: "test")
        song.replayGainTrackGain = -6
        player.currentSong = song
        _ = await player.targetProgramVolume(for: song, url: URL(fileURLWithPath: "/unused.flac"), allowFileRead: false, isDSDCarrier: false, directProcessorFormatUnsupported: false)
        XCTAssertEqual(player.replayGainPlaybackInfo.snapshot?.mode, .track)
        XCTAssertEqual(player.replayGainPlaybackInfo.snapshot?.origin, .tags)
        XCTAssertEqual(try XCTUnwrap(player.replayGainPlaybackInfo.appliedGainDB), -6, accuracy: 0.001)
        settings.outputMode = .highFidelity
        XCTAssertTrue(player.replayGainPlaybackInfo.isActive)
        XCTAssertTrue(player.replayGainPlaybackInfo.showsBadge)
    }

    @MainActor func testCueTrackWithoutLibraryGainUsesItsCueSheet() async throws {
        let suite = "replaygain-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = PlaybackSettingsStore(defaults: defaults, cloudSync: CloudKVSSync(store: nil, defaults: defaults, observing: nil))
        settings.replayGainEnabled = true
        settings.replayGainMode = .track
        let sessionURL = FileManager.default.temporaryDirectory.appendingPathComponent("replaygain-session-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: sessionURL) }
        let player = AudioPlayerService(playbackSettings: settings, playbackSessionStore: PlaybackSessionStore(url: sessionURL))
        // 远端源扫描时留下的 .cue 原文;曲库行是能读 CUE 增益之前扫进来的,没带增益。
        let sourceID = "cue-\(UUID().uuidString)"
        let cacheDirectory = CueSheetScanCache.directory(sourceID: sourceID)
        defer { try? FileManager.default.removeItem(at: cacheDirectory.deletingLastPathComponent()) }
        let sheet = Data(#"""
        REM REPLAYGAIN_ALBUM_GAIN -7.89 dB
        FILE "album.wav" WAVE
          TRACK 01 AUDIO
            REM REPLAYGAIN_TRACK_GAIN -6.00 dB
            INDEX 01 00:00:00
          TRACK 02 AUDIO
            REM REPLAYGAIN_TRACK_GAIN -8.00 dB
            INDEX 01 00:01:00
        """#.utf8)
        await CueSheetScanCache(directory: cacheDirectory).storeSheet(
            sheet,
            path: "/Album/album.cue",
            version: CueSheetScanCache.FileVersion(size: Int64(sheet.count), modifiedDate: Date(), revision: nil),
            requestedLength: 64 * 1024
        )
        let song = Song(id: UUID().uuidString, title: "Second", trackNumber: 2, duration: 2, fileFormat: .wav,
                        filePath: "/Album/album.wav", sourceID: sourceID, cueSheetPath: "/Album/album.cue",
                        cueStartTime: 1, cueEndTime: 3)
        player.currentSong = song
        player.playID = UUID()
        let volume = await player.targetProgramVolume(for: song, url: URL(fileURLWithPath: "/unused.wav"), allowFileRead: false, isDSDCarrier: false, directProcessorFormatUnsupported: false)
        XCTAssertEqual(volume, ReplayGainPolicy.linearGain(gainDB: -8, peak: nil), accuracy: 0.0001)
        XCTAssertEqual(player.replayGainPlaybackInfo.snapshot?.origin, .tags)
        XCTAssertEqual(player.replayGainPlaybackInfo.snapshot?.mode, .track)
    }

    @MainActor func testPreparationCachesUpcomingTracksAndDoesNotReadThemAgain() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("replaygain-\(UUID()).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        try writeFixture(to: url)
        let songs = (0..<2).map { Song(id: UUID().uuidString, title: "Upcoming \($0)", duration: 3,
                                      fileFormat: .wav, filePath: url.path, sourceID: "test") }
        var reads = [String]()
        let files = Dictionary(uniqueKeysWithValues: songs.map { (ReplayGainAnalysisCache.key(for: $0), url) })
        for _ in 0..<2 {
            try await ReplayGainAnalysisService.shared.prepare(songs, knownFiles: files) { song in
                reads.append(song.id)
                let status = await ReplayGainAnalysisService.shared.status(for: song)
                XCTAssertEqual(status, .queued)
                XCTAssertTrue(ReplayGainPlaybackInfo(enabled: true).displayState(analysis: status).isLoading)
                return KaraokeAudioFile(url: url)
            }
        }
        XCTAssertEqual(reads, songs.map(\.id))
        for song in songs {
            let cached = await ReplayGainAnalysisService.cachedAdjustment(for: song, mode: .track, album: [])
            XCTAssertTrue(cached.hasValue)
            let status = await ReplayGainAnalysisService.shared.status(for: song)
            XCTAssertEqual(ReplayGainPlaybackInfo(enabled: true).displayState(analysis: status), .cached)
        }
    }

    func testExistingSettingsKeepModeAndNewPreampRoundTrips() throws {
        let old = try JSONDecoder().decode(PlaybackSettings.self, from: Data("{\"replayGainEnabled\":true,\"replayGainMode\":\"album\"}".utf8))
        XCTAssertTrue(old.replayGainEnabled)
        XCTAssertEqual(old.replayGainMode, .album)
        XCTAssertEqual(old.replayGainPreampDB, 0)
        let settings = PlaybackSettings(replayGainEnabled: true, replayGainMode: .automatic, replayGainPreampDB: 4.5)
        XCTAssertEqual(try JSONDecoder().decode(PlaybackSettings.self, from: JSONEncoder().encode(settings)), settings)
        XCTAssertEqual(PlaybackSettings(replayGainPreampDB: .infinity).replayGainPreampDB, 0)
    }

    func testWholeFileAndCUESegmentAnalysisLeaveAudioUnchanged() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("replaygain-\(UUID()).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        try writeFixture(to: url)
        let original = try Data(contentsOf: url)
        var song = Song(id: UUID().uuidString, title: "Analysis", duration: 3, fileFormat: .wav, filePath: url.path, sourceID: "test")
        let full = try await ReplayGainFileAnalyzer.analyze(url: url, song: song)
        XCTAssertEqual(full.duration, 3, accuracy: 0.01)
        XCTAssertEqual(full.peak, 0.2, accuracy: 0.001)
        song.cueStartTime = 1
        song.cueEndTime = 2
        let segment = try await ReplayGainFileAnalyzer.analyze(url: url, song: song)
        XCTAssertEqual(segment.duration, 1, accuracy: 0.01)
        XCTAssertEqual(try XCTUnwrap(segment.integratedLUFS), -13.98, accuracy: 0.1)
        XCTAssertEqual(try Data(contentsOf: url), original)
    }

    func testCancelledAnalysisDoesNotPublishAPartialMeasurement() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("replaygain-\(UUID()).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        try writeFixture(to: url)
        let song = Song(id: UUID().uuidString, title: "Cancel", duration: 3, fileFormat: .wav, filePath: url.path, sourceID: "test")
        let task = Task { try await ReplayGainAnalysisService.shared.analyze(song, url: url) }
        task.cancel()
        do { _ = try await task.value; XCTFail("Cancelled analysis completed") }
        catch { XCTAssertTrue(error is CancellationError) }
        let cached = await ReplayGainAnalysisCache.shared.measurement(for: song)
        XCTAssertNil(cached)
    }

    func testRunningAnalysisCancelsPromptlyWithoutCachingPartialAudio() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("replaygain-\(UUID()).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        try writeFixture(to: url, seconds: 15)
        let song = Song(id: UUID().uuidString, title: "Running cancellation", duration: 15,
                        fileFormat: .wav, filePath: url.path, sourceID: "test")
        let task = Task { try await ReplayGainAnalysisService.shared.analyze(song, url: url) }
        defer { task.cancel() }
        let deadline = ProcessInfo.processInfo.systemUptime + 2
        while await ReplayGainAnalysisService.shared.status(for: song) != .analyzing,
              ProcessInfo.processInfo.systemUptime < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let status = await ReplayGainAnalysisService.shared.status(for: song)
        XCTAssertEqual(status, .analyzing)
        let cancelledAt = ProcessInfo.processInfo.systemUptime
        task.cancel()
        do { _ = try await task.value; XCTFail("Running analysis ignored cancellation") }
        catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - cancelledAt, 1)
        let cached = await ReplayGainAnalysisCache.shared.measurement(for: song)
        XCTAssertNil(cached)
    }

    func testPlayerNodeAppliesPositiveGainToPCMOffline() throws {
        let engine = AVAudioEngine()
        let node = AVAudioPlayerNode()
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2))
        engine.attach(node)
        // crash-pattern: allow avaudioengine-connect 离线图使用上方已验证的 PCM 格式。
        engine.connect(node, to: engine.mainMixerNode, format: format)
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 1024)
        let input = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1024))
        input.frameLength = 1024
        for channel in 0..<2 {
            for frame in 0..<1024 { input.floatChannelData![channel][frame] = 0.1 }
        }
        node.volume = ReplayGainPolicy.linearGain(gainDB: 6.0206, peak: 0.1)
        node.scheduleBuffer(input)
        try engine.start()
        defer { node.stop(); engine.stop() }
        // crash-pattern: allow audio-player-node-play 离线图已连接且 engine.start() 成功, 无设备路由变更。
        node.play()
        let output = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1024))
        XCTAssertEqual(try engine.renderOffline(1024, to: output), .success)
        let peak = (0..<Int(output.frameLength)).map { abs(output.floatChannelData![0][$0]) }.max() ?? 0
        XCTAssertEqual(peak, 0.2, accuracy: 0.001)
    }

    private func writeFixture(to url: URL, seconds: Int = 3) throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2))
        let frames = 48000 * seconds
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)))
        buffer.frameLength = AVAudioFrameCount(frames)
        for channel in 0..<2 {
            for frame in 0..<frames {
                let amplitude = frame < 48000 ? 0.05 : 0.2
                buffer.floatChannelData![channel][frame] = Float(amplitude * sin(2 * .pi * 1000 * Double(frame) / 48000))
            }
        }
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        try file.write(from: buffer)
    }
}

#if os(iOS)
@MainActor
final class NowPlayingAudioTagRenderingTests: XCTestCase {
    func testStandardAudioTagSurvivesTrackChangesWithAndWithoutArtwork() async throws {
        try await withHost { host in
            for (index, format) in [AudioFormat.flac, .dts, .aac, .mp3, .dts].enumerated() {
                var song = self.song(format: format, id: String(index))
                song.coverArtFileName = index.isMultiple(of: 2) ? nil : "cover.jpg"
                host.rootView = Harness(song: song)
                let text = try await self.visibleText(in: host)
                XCTAssertTrue(text.contains("RG"), text)
                if format == .flac {
                    XCTAssertTrue(text.contains("16/44.1"), text)
                } else {
                    XCTAssertTrue(text.contains(format.displayName), text)
                    XCTAssertTrue(text.contains("4234"), text)
                }
            }
        }
    }

    func testAudioTagRemainsVisibleWhenReplayGainArrivesLater() async throws {
        try await withHost { host in
            let song = self.song(format: .dts)
            host.rootView = Harness(song: song, replayGain: .init(enabled: false))
            let original = try await self.visibleText(in: host)
            XCTAssertTrue(original.contains("DTS"), original)
            host.rootView = Harness(song: song)
            let text = try await self.visibleText(in: host)
            XCTAssertTrue(text.contains("DTS"), text)
            XCTAssertTrue(text.contains("RG"), text)
        }
    }

    func testNarrowLayoutKeepsReplayGainAndRestoresAudioWhenSpaceReturns() async throws {
        try await withHost { host in
            let song = self.song(format: .dts)
            host.rootView = Harness(song: song, width: 210)
            let narrow = try await self.visibleText(in: host)
            XCTAssertTrue(narrow.contains("RG"), narrow)
            XCTAssertFalse(narrow.contains("DTS"), narrow)
            host.rootView = Harness(song: song)
            let restored = try await self.visibleText(in: host)
            XCTAssertTrue(restored.contains("DTS"), restored)
            XCTAssertTrue(restored.contains("RG"), restored)
        }
    }

    private func song(format: AudioFormat, id: String = "tag-layout") -> Song {
        Song(id: id, title: "Tag layout", duration: 234, fileFormat: format,
             filePath: "fixture", sourceID: "test", bitRate: 4234, sampleRate: 44100, bitDepth: 16)
    }

    private func withHost(_ check: (UIHostingController<Harness>) async throws -> Void) async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousKeyWindow = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 120)
        let host = UIHostingController(rootView: Harness(song: song(format: .dts)))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previousKeyWindow?.makeKeyAndVisible()
        }
        try await check(host)
    }

    private func visibleText(in host: UIHostingController<Harness>) async throws -> String {
        try await Task.sleep(for: .milliseconds(400))
        host.view.layoutIfNeeded()
        let format = UIGraphicsImageRendererFormat()
        format.scale = 3
        let image = UIGraphicsImageRenderer(bounds: host.view.bounds, format: format).image { _ in
            host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
        }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["en-US"]
        try VNImageRequestHandler(cgImage: XCTUnwrap(image.cgImage)).perform([request])
        return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
            .joined(separator: " ").replacingOccurrences(of: " ", with: "")
    }

    private struct Harness: View {
        let song: Song
        var replayGain = ReplayGainPlaybackInfo(enabled: true, snapshot: .init(
            mode: .track, values: .init(gain: -18.4), origin: .analysis))
        var width: CGFloat = 402

        var body: some View {
            HStack {
                Text(verbatim: "0:08")
                Spacer()
                Text(verbatim: "-3:46")
            }
            .font(.caption2).monospacedDigit()
            .overlay {
                NowPlayingAudioTagRow(
                    song: song, showsAudio: true, isDownloadingFromICloud: false,
                    source: nil, showsSourceTag: false, outputSampleRate: 48000,
                    allowsOutputDetail: true, replayGain: replayGain, tint: .black
                )
                .padding(.horizontal, 50)
            }
            .padding(.horizontal, 26)
            .frame(width: width, height: 100)
            .environment(\.dynamicTypeSize, .large)
            .background(.white)
        }
    }
}
#endif

final class SplitTrackAllSourcesAndFormatsPlaybackTests: XCTestCase {
    private static let tones: [Double] = [375, 750, 1500]
    private static let sampleRate: Double = 48_000

    private static let ac3FramesZlib = ["eNrjLu+x43Fwfsj2gZGHh0exsbE97P6+dT8/Pz8/367m56GTP98d/n714f7amIJNddU/D4LFjf4rOrUqyK3fOk2aceqezqNLbTk/yH7aJC+wcB6DrijHtYVrs6Oubb/6bdPhBKPtEy22LF9ox7wvzPmRiLEBA3/4rdO8DafuuTy6NK/lB9/PSP6OgPMMYl0t2QHXtq7Njn71OzJxg2T0iTlRwRfmM97XVvzIJTmDgX3129S2A6n5SoWZ/k417DVr2o9opDdwuzqZrgBatXXt19o1G27wrH3ip6v5wr/h/dQJP1p5zjAwY3PCAdZFC6WumIKc+GvftYgctrBP6mJTvqgfKD91osapLY2BEZsTHjBdDOjNkgI5sTY+W8eMWbtSuNurSviB9dMUO0VnYwYGbE74wJixwm0rL8iJ+7CE1gwG5uMAXbu6Fg==", "eNrjLr8hzuPg/JDtAyMPD49iY2N72Bq75Vy7n5+fb1fz+wCjbP/TE/n3963n+cDgnvzz82qQuNF/BodGBeZ5CuIlyz9U3Q0JO8mbwJQoGC6UPfdp+4NHAg18FQ2xl+YffF0aGK1i2sDZ4hrjua58mgRDGgOD5SPGcq969rVXXXMmXGNQExQtVNt5L6KOT5GD4XkH613NP3LbQ0U3OUcwzHAJPTLreWViA1sCw3C0igEETFcCAOUZm3g=", "eNrjLu8o5HFwfsj2gZGHh0exsbE9LPt6O9ehV/nzrYL9f9nZMOjMn/f6etuff/39zD8/Nz8/P9/O6N/r4/0KjDeOzLRZyix/4NmC4ypsfGWzs3OVFlbKr9n0ZfK7dV9il0XwHVM5+VRD4h+7KZulgvFcBgaGTAMGhjdJPvOCGvsfFAckT2Jmt/bdum1iwJ7+a5FVnt/Dq/Qu67AnC6V8msJTzzyrWWaC5LkGBgaTGQwMZYZq/poOxz9YrjA8ydg8d9mt2x4r4txf6+xV+b16r3jmNOaNnUaVXmz2jWcd+zx4njswMEj5MDBYS0xWn7Ig+YfMFYknDQfPXc7NXRKir/x1Wtyk2qv3urecRvVC8QIGBl41BgbZHs/JpwIM//Bl8RQ5JDzP3Lbtkpb4xF+n9T3tXr13vZXagOIFywsMDGyTGRhQfGtQvOV2dKYo94m/qdOXzC8tX/TW6ACKF+a8YGBg9mDg6wUAg16mbw=="]
    private static let eac3FramesZlib = ["eNrjLmfYb9J+gEGBgYHB5QADGxsbY2Nje/798Jqfn5+fn29X8zDlz/fE368+3N+3ziLS3vbPA7A4g218to4Zs3alcLdXlfAD66cpdorO1mKsB5qlrpiuzY669mvftYgctrBP6mJTvqgfKD91osapLaehCotomQ53I5vpCqCerWu/1q7ZcINn7RM/Xc0X/g3vp0740cpzkwGb6JsIcSae7ACgnuzoV78jEzdIRp+YExV8YT7jfW3Fj1ySmxixid7YoMcicW0hyIHbr37bdDjBaPtEiy3LF9ox7wtzfiRinMKMTXRjQgyH4VpnkAPzV79NbTuQmq9UmOnvVMNes6b9iEbaCXYsoulJB3YIJEe1AR0YdT/81mnehlP3XB5dmtfyg+9nJH9HwNkJwBCXDgIA/PW47A==", "eNrjLmfYb9J+gEGBgYHBToGBjY2NsbGxPUw+uDX28/Pz8+1qHzD0Hf/0xPz9/fC2CgbljX9+XgWJM7BbNOxeat987dWibR7ZDMIcXTsmx7xXk594aMtyQ5/iDu5dwT9s81Zpp7RtYDToWN1peu5TYgMzg+UR1ruaf+S2h4puco5gmOESemTW80qDP32iSy27kuc4xF6af/B1aWC0imkDZ4trjOe68sk8DBKM5xT0Xvo/+LprxdpJUgdYDimtU7lufbL9ScFazTPBMo+Y3k35xx+9quum4hoGHyWtR77Fe2YkMBzgK2Qs96pnX3vVNWfCNQY1QdFCtZ33fOyVWzP9kmY8FxAvWf6h6m5I2EneBKZEwXCh7LlPDjOwMWB3+U8Zba9ikeNYvSzBYMCM1eX8Jx5GBc9Yht3LBxgbgAHO4OgOAIiKpxQ=", "eNrjLmfYb9J+gEGBgYHBUoGBjY2NsbGx3fT14dbEUvPzczWX/5WXYxDzP1/6+nBdvfvxxj8/D35+fn4+A/MzzcmnFpx8UByQPInp4LmS29GZotwn/qZOXzK/ZOeTrV0XtpyxS5pps4pnHrspm6WC8ZwHDAzsDPKGPvNC2fyZZzXLTBDjK15267bHijj31zp7VX4vPa+6Jqx1WeJnkZNPA1I+WK4wPMk45znQVRYMP7tSPq0wqpC5IvGkYUPxXLNrt1ydPtlHpr5Uv6tXqZu0RdeYf8Yyf61m9cazjn0ePM8tGBgYD7CfCVaf6jj5wLMFx1VYm+e83Lbtkpb4xF+n9T3tXhafzBZdmDmj5qhRZYikDV8WT5FDuuUBBgY+BmQ368g89926bWLAnv5rkVWe373neUes5fY5jORxZstzQAcWMCK7OeG5Ve7aLV2tT+o2nb7kvyvmU9TRjKg0ZI9LnitgYGBuAOpkcNgPAMrypoE="]
    private static let dtsFramesZlib = ["eNqr/9fA+MfG/sPWB4wWDMzv6x+w3ZaTk9/+O7eBgUGBAQKYg+csFd95Nlts61ovz1MGLYocTgLtWMRaoOqZHi31DJqvEbDg4yNHJhYOAZg5BOWMbn3Ok0o3mRLkPm2x7nqzh8uKPV1VKjMYFzCt/pf9NwVKp/8/wrCBwft/NJSOYFBgrP8f//MAE4P4/6//5/9/wPCAof6P/T8GPgb2/wcYDJgdGP5fgVDX/x+wYKy/DybvMDD4///XwMDy///r/w0KjP/tfzAxyH9gYmSQ/wMmGGHE/3+M///XP5D///0P+//PQPyBQ4D9DwRzMAAxM1T8Y5RrlOueS/cyrTe8O7U1YtRvo34bxH5j/v+HAQAmcqtB", "eNqr/9fA+MfG/sPWB4wWDMzv6x+w3WZ8+Pbf7QQGBgYmBigwXXnKoHrONd3sqClLFhwRcBJoUeQoxSLmAFWvcyNkys9FrVz8QhwCCg6NcHMIySk2/d7zi6ON+93nF0oS+rvPL+hI2Pferkk+Vt3RdXNtyVxWsbNfL5WIRJtf97wQmPP/8wEeZHyA9f8XBvH/Fxji/zsw1v+1/8ag/D+BCUox8P6/wFz/heH+Xwbz//VfGP/D0AH+vwz2XxiAsv/rPzD+P8D+n0H+D4ODAgsTjFDg4GBiYmjY/x8VHGhABcvUgCAtLS1r1apVfXOtStdmO4x6bdRrg9Vr9v8PgCgASNbQYQ==", "eNqr/9fA+MfG/sPWB4wWDMzv6x+w3Wb8x7v9/wMGBgYFBghgunVlMfvOc0E3lq7NMuwLZFHkcBJowyLWAlXPuLZb03+WRsBCB4eWJhYOAZg5hOSY/z+o/8P/v/H/B/t/7P8P/P8h/5/xFs/tLZLbM4zzLqTdXXB2t+Pssmazt2x5zCIybBoWPAEFEgseGDoeSGpuOMrO2MXD2MDMwMbAwyDBYMCQwHD4X/8v+xf/F0OoBYwJ3AwRTAfEGDawNuj//X8fhu4wMiiwMDQIMDE4cP+rP//zv/3zP//nf2BsMGBjOCDBzJDAp6SkpPwfCv7++1+///77779WrVq1ggMCuH+jgh+QYFu1YtRvo34bzH77wwAAYCjYMQ=="]
    private static let mlpAlbumZlib = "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"
    private static let truehdAlbumZlib = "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"
    private static let wvAlbumZlib = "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"
    private static let oggAlbumZlib = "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"
    private static let ttaAlbumZlib = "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"
    private static let wmaAlbumZlib = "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"
    private static let mkaAlbumZlib = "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"
    private static let w64AlbumZlib = "eNrt3aFOm1EYh/EXUlczDAZTWQWqAQSyetklNNm+BDFDGnBkqSSEBLfg53YHNVtIIGBWsmQITA0JaMDDv0MgUWB+x5yc87zPeb47+LY2m2b58M/Cj3/dq9bvqptPc5W1M9j+cvfz78L+Rf36eHC113wddl6eu/V/zdV8TZervo2rWvWhPg+Gg5dz35/fy9pob7Tbi+3F6lRn3B13r1euV1Z7q73dtd21o/Wj9ew55z48c5mPF//4/vj+4fbhtqY17V/2L5cmS5Oz87Pz0enotDlpTrLnnPvwzGU+nr6+vr6+vr6+vr6+vr6+vr6+vr6+vr6+vr6+vr6+vr6+vr6+vr6+vr6+vr6+vr6+vr6+vr6+vr6+vr6+vr6+vr6+vr6+vr6+vr6+vr6+vr6+vr6+vr6+vr6+vr6+vr6+vr6+vr6+vr6+vr6+vr6+/uv6eSvvppFe9pxn3/S0Mhsvb+S97DnPmnw+n8/n8/l8Pp/P5/P5fD6fz+fz+Xw+n8/n8/l8Pp/P5/P5fD6fz+fz+Xw+n8/n8/l8Pp/P5/P5fD6fz+fz+Xw+n8/n8/l8Pp/P5/P5fD6fz+fz+Xw+n8/n8/l8Pp/P5/PfxM9svNm/DZ9WWOZm/yrEcRzHcRzHcRzHcRzHcRzHcRzHcRzHcRzHcRzHcRzHcRzHcRzHcRzHcRzHcRzHcRzHcRzHcRzHcRzHcRzHcRzHcRzHcRzHcRzHcRzHcRzHcRzHcfzd+SPnUog2"
    private static let mp2AlbumZlib = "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"

    func testAllNativeAndAssetReaderFormatsPlayDistinctSplitTracksLocallyAndOverRangeStream() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("split-native-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let pcmFormat = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: Self.sampleRate, channels: 2))
        let threeTonePCM = try makeThreeToneBuffer(segmentSeconds: 1.5)

        let wavURL = dir.appendingPathComponent("Album.wav")
        try writeAVAudioFixture(buffer: threeTonePCM, to: wavURL, settings: pcmFormat.settings)
        let aiffURL = dir.appendingPathComponent("Album.aiff")
        try writeAVAudioFixture(buffer: threeTonePCM, to: aiffURL, settings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: Self.sampleRate, AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsBigEndianKey: true, AVLinearPCMIsFloatKey: false,
        ])
        let alacURL = dir.appendingPathComponent("Album-alac.m4a")
        try writeAVAudioFixture(buffer: threeTonePCM, to: alacURL, settings: [
            AVFormatIDKey: kAudioFormatAppleLossless, AVSampleRateKey: Self.sampleRate,
            AVNumberOfChannelsKey: 2, AVEncoderBitDepthHintKey: 16,
        ])
        let aacM4AURL = dir.appendingPathComponent("Album-aac.m4a")
        try writeAVAudioFixture(buffer: threeTonePCM, to: aacM4AURL, settings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: Self.sampleRate,
            AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: 128_000,
        ])
        let cafURL = dir.appendingPathComponent("Album.caf")
        try writeAVAudioFixture(buffer: threeTonePCM, to: cafURL, settings: pcmFormat.settings)
        let auURL = dir.appendingPathComponent("Album.au")
        try writeAVAudioFixture(buffer: threeTonePCM, to: auURL, settings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: Self.sampleRate, AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsBigEndianKey: true, AVLinearPCMIsFloatKey: false,
        ])
        let sfbSpecs: [(String, SFBAudioEngine.AudioEncoder.Name, [SFBAudioEngine.AudioEncodingSettingsKey: Any], AudioFormat)] = [
            ("Album.flac", .FLAC, [:], .flac),
            ("Album.opus", .oggOpus, [.opusBitrate: 128], .opus),
            ("Album.mp3", .MP3, [.mp3ConstantBitrate: 192], .mp3),
        ]
        var localCases: [(URL, AudioFormat, Double)] = [
            (wavURL, .wav, 1.5), (aiffURL, .aiff, 1.5), (cafURL, .caf, 1.5), (auURL, .au, 1.5),
            (alacURL, .alac, 1.5), (aacM4AURL, .m4a, 1.5),
        ]
        for (name, encoderName, settings, format) in sfbSpecs {
            let url = dir.appendingPathComponent(name)
            try writeSFBFixture(buffer: threeTonePCM, to: url, encoderName: encoderName, settings: settings)
            localCases.append((url, format, 1.5))
        }
        for (name, b64, format) in [
            ("Album.wv", Self.wvAlbumZlib, AudioFormat.wv),
            ("Album.ogg", Self.oggAlbumZlib, .ogg),
            ("Album.tta", Self.ttaAlbumZlib, .tta),
            ("Album.wma", Self.wmaAlbumZlib, .wma),
            ("Album.mka", Self.mkaAlbumZlib, .mka),
            ("Album.w64", Self.w64AlbumZlib, .w64),
            ("Album.mp2", Self.mp2AlbumZlib, .mp2),
        ] {
            let url = dir.appendingPathComponent(name)
            try inflateZlib(base64: b64).write(to: url)
            localCases.append((url, format, 0.6))
        }

        let nativeDecoder = NativeAudioDecoder()
        let ffmpegDecoder = FFmpegAudioDecoder()
        for (url, format, segLen) in localCases {
            let margin = min(0.10, segLen * 0.15)
            for (index, expectedHz) in Self.tones.enumerated() {
                let start = Double(index) * segLen + margin
                let duration = segLen - 2 * margin
                let raw = format.prefersFFmpegDecoder
                    ? ffmpegDecoder.decode(from: url, outputFormat: pcmFormat, startingAt: start, onResolveSourceLength: nil)
                    : nativeDecoder.decode(from: url, outputFormat: pcmFormat, startingAt: start, onResolveSourceLength: nil)
                let trimmed = AudioSegmentStream.trim(raw, startTime: 0, endTime: duration)
                let detected = try await Self.dominantTone(in: trimmed)
                XCTAssertEqual(detected, expectedHz, "Local \(format.rawValue) track \(index + 1) played wrong tone")
            }
        }

        let rangeSourceID = "range-\(UUID().uuidString)"
        let localConnector = LocalFileSource(sourceID: rangeSourceID, basePath: dir)
        defer { CloudPlaybackSource.cancelSessions(sourceID: rangeSourceID) }
        for (fileName, format, segLen) in [
            ("Album.wav", AudioFormat.wav, 1.5), ("Album.flac", .flac, 1.5), ("Album.mp3", .mp3, 1.5),
            ("Album-alac.m4a", .alac, 1.5), ("Album.wv", .wv, 0.6), ("Album.ogg", .ogg, 0.6),
        ] {
            let fileURL = dir.appendingPathComponent(fileName)
            let totalSize = Int64((try FileManager.default.attributesOfItem(atPath: fileURL.path)[.size] as? NSNumber)?.int64Value ?? 0)
            let margin = min(0.10, segLen * 0.15)
            for (index, expectedHz) in Self.tones.enumerated() {
                let start = Double(index) * segLen + margin
                let end = Double(index + 1) * segLen - margin
                let song = Song(id: "\(fileName)-\(index)", title: "Track \(index + 1)", duration: end - start,
                                fileFormat: format, filePath: "/\(fileName)", sourceID: rangeSourceID,
                                fileSize: totalSize, cueSheetPath: "/Album.cue", cueStartTime: start, cueEndTime: end)
                let input = try XCTUnwrap(CloudPlaybackSource.makeInputSource(
                    song: song, totalLength: totalSize, connector: localConnector,
                    cacheURL: dir.appendingPathComponent("cache-\(fileName)"),
                    streamEpoch: CloudPlaybackSource.streamEpochTicket(sourceID: rangeSourceID),
                    prefetchAhead: 64 * 1024, allowsTrailingFill: false
                ))
                let raw = nativeDecoder.decode(
                    from: input, outputFormat: pcmFormat, startingAt: start, onResolveSourceLength: nil
                )
                let trimmed = AudioSegmentStream.trim(raw, startTime: 0, endTime: end - start)
                let detected = try await Self.dominantTone(in: trimmed)
                XCTAssertEqual(detected, expectedHz, "Range stream \(fileName) track \(index + 1) played wrong tone")
            }
        }

        // 验证 AVAssetReader 回退解码路径按完整窗口裁剪分轨。
        let assetDecoder = AssetReaderDecoder()
        for url in [aacM4AURL, dir.appendingPathComponent("Album.mp3")] {
            for (index, expectedHz) in Self.tones.enumerated() {
                let start = Double(index) * 1.5
                let end = start + 1.5
                let trimmed = AudioSegmentStream.trim(
                    assetDecoder.decode(from: url, outputFormat: pcmFormat), startTime: start, endTime: end
                )
                let detected = try await Self.dominantTone(in: trimmed)
                XCTAssertEqual(detected, expectedHz, "AVAssetReader \(url.lastPathComponent) track \(index + 1) played wrong tone")
            }
        }
    }

    func testAllFFmpegRawAndDTSInWAVFormatsPlayDistinctSplitTracks() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("split-ffmpeg-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let pcmFormat = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: Self.sampleRate, channels: 2))
        let ac3URL = dir.appendingPathComponent("Album.ac3")
        try buildRepeatedFrameStream(framesZlib: Self.ac3FramesZlib, repeatCount: 48).write(to: ac3URL)
        let eac3URL = dir.appendingPathComponent("Album.eac3")
        try buildRepeatedFrameStream(framesZlib: Self.eac3FramesZlib, repeatCount: 48).write(to: eac3URL)
        let dtsRawData = try buildRepeatedFrameStream(framesZlib: Self.dtsFramesZlib, repeatCount: 140)
        let dtsURL = dir.appendingPathComponent("Album.dts")
        try dtsRawData.write(to: dtsURL)
        let dtsWavURL = dir.appendingPathComponent("Album-dtscd.wav")
        try wrapInRIFFWaveHeader(payload: dtsRawData, sampleRate: 44_100, channels: 2, bitsPerSample: 16).write(to: dtsWavURL)
        XCTAssertTrue(FFmpegAudioDecoder.dataContainsDTSSync(try Data(contentsOf: dtsWavURL)))
        XCTAssertTrue(WordLyricsAudioLoader.isDTSCarrier(dtsWavURL, format: .wav))
        let mlpURL = dir.appendingPathComponent("Album.mlp")
        try inflateZlib(base64: Self.mlpAlbumZlib).write(to: mlpURL)
        let thdURL = dir.appendingPathComponent("Album.thd")
        try inflateZlib(base64: Self.truehdAlbumZlib).write(to: thdURL)

        let adtsURL = dir.appendingPathComponent("Album.aac")
        let threeTonePCM = try makeThreeToneBuffer(segmentSeconds: 1.5)
        let adtsFile = try AVAudioFile(
            forWriting: adtsURL,
            settings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: Self.sampleRate,
                AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: 96_000,
            ],
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )
        try adtsFile.write(from: threeTonePCM)
        adtsFile.close()

        let ffmpeg = FFmpegAudioDecoder()
        let fixtures: [(URL, TimeInterval)] = [
            (dtsWavURL, 140.0 * 512.0 / Self.sampleRate),
            (dtsURL, 140.0 * 512.0 / Self.sampleRate),
            (ac3URL, 48.0 * 1536.0 / Self.sampleRate),
            (eac3URL, 48.0 * 1536.0 / Self.sampleRate),
            (mlpURL, 0.6),
            (thdURL, 0.6),
            (adtsURL, 1.5),
        ]
        for (url, segLen) in fixtures {
            let margin = min(0.12, segLen * 0.2)
            for (index, expectedHz) in Self.tones.enumerated() {
                let start = Double(index) * segLen + margin
                let duration = segLen - 2 * margin
                let raw = ffmpeg.decode(
                    from: url, outputFormat: pcmFormat, startingAt: start, onResolveSourceLength: nil
                )
                let trimmed = AudioSegmentStream.trim(raw, startTime: 0, endTime: duration)
                let detected = try await Self.dominantTone(in: trimmed)
                XCTAssertEqual(detected, expectedHz, "FFmpeg \(url.lastPathComponent) track \(index + 1) played wrong tone")
            }
        }
    }

    @MainActor
    func testScannersAndVideoGuardKeepDistinctSplitTracksAcrossLocalNASAndCloudDrives() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("split-scan-\(UUID().uuidString)")
        let singleDir = root.appendingPathComponent("SingleCue")
        let eacDir = root.appendingPathComponent("EACMultiFile")
        try FileManager.default.createDirectory(at: singleDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: eacDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let pcmFormat = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: Self.sampleRate, channels: 2))
        let flacURL = singleDir.appendingPathComponent("Disc.flac")
        try writeSFBFixture(buffer: try makeThreeToneBuffer(segmentSeconds: 2.0), to: flacURL, encoderName: .FLAC, settings: [:])
        try Data("video-placeholder".utf8).write(to: singleDir.appendingPathComponent("Disc.mp4"))
        let singleCueText = """
        PERFORMER "Test Artist"
        TITLE "Whole Image Cue"
        FILE "Disc.wav" WAVE
          TRACK 01 AUDIO
            TITLE "Low Tone"
            INDEX 01 00:00:00
          TRACK 02 AUDIO
            TITLE "Mid Tone"
            INDEX 01 00:02:00
          TRACK 03 AUDIO
            TITLE "High Tone"
            INDEX 01 00:04:00
        """
        try Data(singleCueText.utf8).write(to: singleDir.appendingPathComponent("Disc.cue"))

        for (index, hz) in Self.tones.enumerated() {
            let trackURL = eacDir.appendingPathComponent("0\(index + 1).wav")
            try writeAVAudioFixture(buffer: try makeSingleToneBuffer(hz: hz, seconds: 1.2), to: trackURL, settings: pcmFormat.settings)
        }
        let eacCueText = """
        PERFORMER "Test Artist"
        TITLE "EAC Split Cue"
        FILE "01.wav" WAVE
          TRACK 01 AUDIO
            TITLE "EAC One"
            INDEX 01 00:00:00
          TRACK 02 AUDIO
            TITLE "EAC Two"
            INDEX 00 00:01:00
        FILE "02.wav" WAVE
            INDEX 01 00:00:00
          TRACK 03 AUDIO
            TITLE "EAC Three"
            INDEX 00 00:01:00
        FILE "03.wav" WAVE
            INDEX 01 00:00:00
        """
        try Data(eacCueText.utf8).write(to: eacDir.appendingPathComponent("EAC.cue"))

        let local = LocalFileSource(sourceID: "local-test", basePath: root)
        var localSongs: [Song] = []
        for try await row in try await local.scanSongs(from: "/", existingSongs: []) {
            localSongs.append(row.song)
        }
        let wholeImageSongs = localSongs.filter { $0.albumTitle == "Whole Image Cue" }.sorted { ($0.trackNumber ?? 0) < ($1.trackNumber ?? 0) }
        XCTAssertEqual(wholeImageSongs.map(\.cueStartTime), [0, 2, 4])
        XCTAssertEqual(Set(wholeImageSongs.map(\.id)).count, 3)

        let eacSongs = localSongs.filter { $0.albumTitle == "EAC Split Cue" }.sorted { ($0.trackNumber ?? 0) < ($1.trackNumber ?? 0) }
        XCTAssertEqual(eacSongs.count, 3)
        XCTAssertEqual(Set(eacSongs.map(\.filePath)).count, 3)
        for (index, song) in eacSongs.enumerated() {
            let url = try await local.localURL(for: song.filePath)
            let stream = NativeAudioDecoder().decode(from: url, outputFormat: pcmFormat, startingAt: song.cueStartTime, onResolveSourceLength: nil)
            let detected = try await Self.dominantTone(in: stream)
            XCTAssertEqual(detected, Self.tones[index])
        }

        let suite = "mv-guard-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = PlaybackSettingsStore(defaults: defaults, cloudSync: CloudKVSSync(store: nil, defaults: defaults, observing: nil))
        let library = MusicLibrary(storageDirectory: root.appendingPathComponent("lib"))
        let player = AudioPlayerService(library: library, playbackSettings: settings, activateAudioSession: { _ in })
        defer { player.stop() }
        await player.setMusicVideoModeEnabled(true)
        for cueSong in wholeImageSongs {
            XCTAssertNotNil(cueSong.mvPath)
            XCTAssertFalse(player.usesVideoPipeline(for: cueSong), "CUE split track must not hijack whole-album MV from 0:00")
        }

        let flacData = try Data(contentsOf: flacURL)
        let cueData = Data(singleCueText.utf8)
        for usesProviderID in [false, true] {
            let connector: any MusicSourceConnector = usesProviderID
                ? StableIDCloudCueConnector(flacData: flacData, cueData: cueData)
                : PathBasedNASCueConnector(flacData: flacData, cueData: cueData)
            let scanner = ConnectorScanner(connector: connector, sourceID: usesProviderID ? "cloud-id" : "nas-path")
            var finalSongs: [Song] = []
            for try await update in await scanner.scan(directories: ["/Album"]) {
                finalSongs = update.songs
            }
            let ordered = finalSongs.sorted { ($0.trackNumber ?? 0) < ($1.trackNumber ?? 0) }
            XCTAssertEqual(ordered.count, 3)
            XCTAssertEqual(ordered.map(\.cueStartTime), [0, 2, 4])
            XCTAssertEqual(Set(ordered.map(\.id)).count, 3)
        }
    }

    private func makeThreeToneBuffer(segmentSeconds: Double) throws -> AVAudioPCMBuffer {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: Self.sampleRate, channels: 2))
        let framesPerSegment = Int(Self.sampleRate * segmentSeconds)
        let totalFrames = AVAudioFrameCount(framesPerSegment * Self.tones.count)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: totalFrames))
        buffer.frameLength = totalFrames
        let channels = try XCTUnwrap(buffer.floatChannelData)
        for (segIndex, hz) in Self.tones.enumerated() {
            let base = segIndex * framesPerSegment
            for i in 0..<framesPerSegment {
                let sample = Float(0.45 * sin(2.0 * .pi * hz * Double(i) / Self.sampleRate))
                channels[0][base + i] = sample
                channels[1][base + i] = sample
            }
        }
        return buffer
    }

    private func makeSingleToneBuffer(hz: Double, seconds: Double) throws -> AVAudioPCMBuffer {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: Self.sampleRate, channels: 2))
        let count = AVAudioFrameCount(Self.sampleRate * seconds)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: count))
        buffer.frameLength = count
        let ch = try XCTUnwrap(buffer.floatChannelData)
        for i in 0..<Int(count) {
            let s = Float(0.45 * sin(2.0 * .pi * hz * Double(i) / Self.sampleRate))
            ch[0][i] = s; ch[1][i] = s
        }
        return buffer
    }

    private func writeAVAudioFixture(buffer: AVAudioPCMBuffer, to url: URL, settings: [String: Any]) throws {
        let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        try file.write(from: buffer)
        file.close()
    }

    private func writeSFBFixture(
        buffer: AVAudioPCMBuffer, to url: URL,
        encoderName: SFBAudioEngine.AudioEncoder.Name, settings: [SFBAudioEngine.AudioEncodingSettingsKey: Any]
    ) throws {
        let encoder = try SFBAudioEngine.AudioEncoder(url: url, encoderName: encoderName)
        encoder.settings = settings
        let int16 = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: buffer.format.sampleRate, channels: 2, interleaved: true))
        try encoder.setSourceFormat(int16)
        encoder.estimatedFramesToEncode = AVAudioFramePosition(buffer.frameLength)
        try encoder.openReturningError()
        defer { try? encoder.close() }
        let procFormat = encoder.processingFormat
        let n = Int(buffer.frameLength)
        let input = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: procFormat, frameCapacity: buffer.frameLength))
        input.frameLength = buffer.frameLength
        let src = try XCTUnwrap(buffer.floatChannelData)[0]
        if (procFormat.streamDescription.pointee.mFormatFlags & kAudioFormatFlagIsFloat) != 0,
           let raw = input.audioBufferList.pointee.mBuffers.mData?.assumingMemoryBound(to: Float.self) {
            for i in 0..<n { raw[i * 2] = src[i]; raw[i * 2 + 1] = src[i] }
        } else if let raw = input.audioBufferList.pointee.mBuffers.mData?.assumingMemoryBound(to: Int32.self) {
            for i in 0..<n { let v = Int32(src[i] * 32_767.0) << 16; raw[i * 2] = v; raw[i * 2 + 1] = v }
        }
        try encoder.encode(from: input)
        try encoder.finish()
    }

    private func buildRepeatedFrameStream(framesZlib: [String], repeatCount: Int) throws -> Data {
        var result = Data()
        for encoded in framesZlib {
            let frame = try inflateZlib(base64: encoded)
            for _ in 0..<repeatCount { result.append(frame) }
        }
        return result
    }

    private func inflateZlib(base64: String) throws -> Data {
        let wrapped = try XCTUnwrap(Data(base64Encoded: base64))
        XCTAssertGreaterThan(wrapped.count, 6)
        let rawDeflate = Data(wrapped.dropFirst(2).dropLast(4))
        var destination = Data(count: 128 * 1024)
        let decodedCount = destination.withUnsafeMutableBytes { dstPtr -> Int in
            rawDeflate.withUnsafeBytes { srcPtr -> Int in
                guard let dst = dstPtr.bindMemory(to: UInt8.self).baseAddress,
                      let src = srcPtr.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return compression_decode_buffer(dst, 128 * 1024, src, rawDeflate.count, nil, COMPRESSION_ZLIB)
            }
        }
        XCTAssertGreaterThan(decodedCount, 0)
        destination.count = decodedCount
        return destination
    }

    private func wrapInRIFFWaveHeader(payload: Data, sampleRate: UInt32, channels: UInt16, bitsPerSample: UInt16) -> Data {
        let blockAlign = channels * (bitsPerSample / 8)
        let byteRate = sampleRate * UInt32(blockAlign)
        let dataSize = UInt32(payload.count)
        let riffSize = 36 &+ dataSize
        var out = Data()
        out.append(contentsOf: "RIFF".utf8)
        withUnsafeBytes(of: riffSize.littleEndian) { out.append(contentsOf: $0) }
        out.append(contentsOf: "WAVEfmt ".utf8)
        withUnsafeBytes(of: UInt32(16).littleEndian) { out.append(contentsOf: $0) }
        withUnsafeBytes(of: UInt16(1).littleEndian) { out.append(contentsOf: $0) }
        withUnsafeBytes(of: channels.littleEndian) { out.append(contentsOf: $0) }
        withUnsafeBytes(of: sampleRate.littleEndian) { out.append(contentsOf: $0) }
        withUnsafeBytes(of: byteRate.littleEndian) { out.append(contentsOf: $0) }
        withUnsafeBytes(of: blockAlign.littleEndian) { out.append(contentsOf: $0) }
        withUnsafeBytes(of: bitsPerSample.littleEndian) { out.append(contentsOf: $0) }
        out.append(contentsOf: "data".utf8)
        withUnsafeBytes(of: dataSize.littleEndian) { out.append(contentsOf: $0) }
        out.append(payload)
        return out
    }

    private static func dominantTone(in stream: AudioBufferStream) async throws -> Double {
        var samples: [Float] = []
        samples.reserveCapacity(96_000)
        var rate = sampleRate
        for try await buffer in stream {
            rate = buffer.format.sampleRate
            guard let ch0 = buffer.floatChannelData?[0] else { continue }
            let n = Int(buffer.frameLength)
            if samples.count + n <= 96_000 {
                samples.append(contentsOf: UnsafeBufferPointer(start: ch0, count: n))
            }
        }
        let usable = samples.count > 8_192 ? Array(samples.dropFirst(2_048).prefix(32_768)) : samples
        XCTAssertGreaterThan(usable.count, 1_024, "Decoded audio slice was unexpectedly empty")
        return tones.max { lhs, rhs in
            goertzelPower(samples: usable, targetHz: lhs, sampleRate: rate)
                < goertzelPower(samples: usable, targetHz: rhs, sampleRate: rate)
        } ?? 0
    }

    private static func goertzelPower(samples: [Float], targetHz: Double, sampleRate: Double) -> Double {
        let omega = 2.0 * .pi * targetHz / sampleRate
        let coeff = 2.0 * cos(omega)
        var s1 = 0.0
        var s2 = 0.0
        for sample in samples {
            let s0 = Double(sample) + coeff * s1 - s2
            s2 = s1
            s1 = s0
        }
        return s1 * s1 + s2 * s2 - coeff * s1 * s2
    }
}

private actor PathBasedNASCueConnector: MusicSourceConnector {
    nonisolated let sourceID = "nas-path"
    let flacData: Data, cueData: Data
    init(flacData: Data, cueData: Data) { self.flacData = flacData; self.cueData = cueData }
    func connect() async throws {}
    func disconnect() async {}
    func listFiles(at path: String) async throws -> [RemoteFileItem] {
        path == "/Album" ? [
            RemoteFileItem(name: "Disc.flac", path: "/Album/Disc.flac", isDirectory: false, size: Int64(flacData.count), modifiedDate: nil),
            RemoteFileItem(name: "Disc.cue", path: "/Album/Disc.cue", isDirectory: false, size: Int64(cueData.count), modifiedDate: nil),
            RemoteFileItem(name: "Disc.mp4", path: "/Album/Disc.mp4", isDirectory: false, size: 17, modifiedDate: nil),
        ] : []
    }
    func localURL(for path: String) async throws -> URL { throw SourceError.fileNotFound(path) }
    func streamData(for path: String) async throws -> AsyncThrowingStream<Data, Error> { .init { $0.finish() } }
    func scanAudioFiles(from path: String) async throws -> AsyncThrowingStream<RemoteFileItem, Error> { .init { $0.finish() } }
    func fetchMetadataRange(path: String, offset: Int64, length: Int64, intent: MetadataRangeReadIntent) async throws -> Data {
        try await fetchRange(path: path, offset: offset, length: length)
    }
    func fetchRange(path: String, offset: Int64, length: Int64) async throws -> Data {
        let blob = path.hasSuffix(".cue") ? cueData : flacData
        let s = max(0, min(Int(offset), blob.count))
        return blob.subdata(in: s..<max(s, min(s + Int(length), blob.count)))
    }
}

private actor StableIDCloudCueConnector: MusicSourceConnector, StableProviderSongIdentityConnector {
    nonisolated let sourceID = "cloud-id"
    let flacData: Data, cueData: Data
    init(flacData: Data, cueData: Data) { self.flacData = flacData; self.cueData = cueData }
    func connect() async throws {}
    func disconnect() async {}
    func listFiles(at path: String) async throws -> [RemoteFileItem] {
        path == "/Album" ? [
            RemoteFileItem(name: "Disc.flac", path: "/Album/Disc.flac", isDirectory: false, size: Int64(flacData.count), modifiedDate: nil, providerID: "file-id-flac"),
            RemoteFileItem(name: "Disc.cue", path: "/Album/Disc.cue", isDirectory: false, size: Int64(cueData.count), modifiedDate: nil, providerID: "file-id-cue"),
            RemoteFileItem(name: "Disc.mp4", path: "/Album/Disc.mp4", isDirectory: false, size: 17, modifiedDate: nil, providerID: "file-id-mp4"),
        ] : []
    }
    func localURL(for path: String) async throws -> URL { throw SourceError.fileNotFound(path) }
    func streamData(for path: String) async throws -> AsyncThrowingStream<Data, Error> { .init { $0.finish() } }
    func scanAudioFiles(from path: String) async throws -> AsyncThrowingStream<RemoteFileItem, Error> { .init { $0.finish() } }
    func fetchMetadataRange(path: String, offset: Int64, length: Int64, intent: MetadataRangeReadIntent) async throws -> Data {
        try await fetchRange(path: path, offset: offset, length: length)
    }
    func fetchRange(path: String, offset: Int64, length: Int64) async throws -> Data {
        let blob = path.hasSuffix(".cue") ? cueData : flacData
        let s = max(0, min(Int(offset), blob.count))
        return blob.subdata(in: s..<max(s, min(s + Int(length), blob.count)))
    }
}
