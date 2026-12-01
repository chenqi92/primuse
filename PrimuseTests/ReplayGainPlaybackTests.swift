import AVFoundation
import PrimuseKit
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
        let volume = await player.targetProgramVolume(for: book, url: url, allowFileRead: true)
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
        let opening = await player.targetProgramVolume(for: song, url: url, allowFileRead: true)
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
        let replay = await player.targetProgramVolume(for: song, url: url, allowFileRead: true)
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
        _ = await player.targetProgramVolume(for: song, url: URL(fileURLWithPath: "/unused.flac"), allowFileRead: false)
        XCTAssertEqual(player.replayGainPlaybackInfo.snapshot?.mode, .track)
        XCTAssertEqual(player.replayGainPlaybackInfo.snapshot?.origin, .tags)
        XCTAssertEqual(try XCTUnwrap(player.replayGainPlaybackInfo.appliedGainDB), -6, accuracy: 0.001)
        settings.outputMode = .highFidelity
        XCTAssertFalse(player.replayGainPlaybackInfo.isActive)
        XCTAssertFalse(player.replayGainPlaybackInfo.showsBadge)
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
        let volume = await player.targetProgramVolume(for: song, url: URL(fileURLWithPath: "/unused.wav"), allowFileRead: false)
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

@MainActor
final class SmartShufflePlayerTests: XCTestCase {
    private func makeFixtureSongs() -> [Song] {
        var songs: [Song] = []
        for i in 0..<12 {
            songs.append(Song(
                id: "faye-\(i)", title: "Faye \(i)", albumTitle: i < 6 ? "Blue" : "Green",
                artistName: "Faye", trackNumber: (i % 6) + 1, duration: 200,
                fileFormat: .flac, filePath: "/faye/\(i).flac", sourceID: "local-smart",
                genre: "Jazz", year: 2001
            ))
        }
        for i in 0..<24 {
            songs.append(Song(
                id: "band-\(i)", title: "Band \(i)", albumTitle: "Album \(i % 6)",
                artistName: "Band \(i % 6)", trackNumber: (i / 6) + 1, duration: 210,
                fileFormat: .flac, filePath: "/band/\(i).flac", sourceID: "local-smart",
                genre: i.isMultiple(of: 2) ? "Rock" : "Pop", year: 2005 + (i % 6)
            ))
        }
        return songs
    }

    func testSmartShuffleSpreadsArtistsAndManualEarlySkipSteersQueue() async throws {
        let suite = "smart-shuffle-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }

        let fixture = makeFixtureSongs()
        let library = MusicLibrary(storageDirectory: directory.appendingPathComponent("lib", isDirectory: true))
        library.addSongs(fixture, affectedSourceIDs: ["local-smart"])
        await library.waitForPendingIndex()

        let settings = PlaybackSettingsStore(
            defaults: defaults,
            cloudSync: CloudKVSSync(store: nil, defaults: defaults, observing: nil)
        )
        let player = AudioPlayerService(
            library: library,
            playbackSettings: settings,
            playbackSessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json")),
            activateAudioSession: { _ in XCTFail("Smart shuffle tests must not start audio") }
        )
        player.shuffleEnabled = false
        player.repeatMode = .off

        let indexed = fixture.compactMap { library.unobservedVisibleSong(id: $0.id) }
        XCTAssertEqual(indexed.count, fixture.count)

        // 0. Uniform preference stays strictly unweighted even when smart signals are warmed.
        library.setLiked(songID: "faye-0", isLiked: true, propagatesServerMutation: false)
        let history = PlayHistoryStore(storeURL: directory.appendingPathComponent("history.json"))
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        history.record(song: indexed[0], startedAt: t0, listenedSec: 120)
        history.record(song: indexed[1], startedAt: t0.addingTimeInterval(300), listenedSec: 120)
        history.record(song: indexed[2], startedAt: t0.addingTimeInterval(600), listenedSec: 120)
        // Pin PlayHistoryStore newest-first ordering relied on by recency early-exit.
        XCTAssertEqual(history.entries.map(\.songID), [indexed[2].id, indexed[1].id, indexed[0].id])
        for i in 0..<(history.entries.count - 1) {
            XCTAssertGreaterThanOrEqual(history.entries[i].playedAt, history.entries[i + 1].playedAt)
        }
        let signals = await ShufflePlayCountStore.shared.prepareSmartSignals(
            for: library, history: history, now: t0.addingTimeInterval(900)
        )
        XCTAssertTrue(signals.isLiked("faye-0"))
        XCTAssertLessThan(signals.recency.songMultiplier(songID: indexed[2].id), 0.1)
        settings.shufflePreference = .uniform
        XCTAssertNil(ShufflePlayCountStore.shared.weighting(for: .uniform, library: library))
        XCTAssertNotNil(ShufflePlayCountStore.shared.weighting(for: .frequentSongs, library: library))

        // 1. Weighted shufflePlayOrder spreads Faye's 12 songs instead of clumping them back-to-back.
        settings.shufflePreference = .frequentSongs
        var maxStreak = 0
        for _ in 0..<5 {
            let ordered = player.shufflePlayOrder(indexed)
            XCTAssertEqual(Set(ordered.map(\.id)), Set(indexed.map(\.id)))
            var streak = 0
            for song in ordered {
                if song.artistName == "Faye" {
                    streak += 1
                    maxStreak = max(maxStreak, streak)
                } else {
                    streak = 0
                }
            }
        }
        XCTAssertLessThanOrEqual(maxStreak, 2)

        // 2. Manual early skip steers upcoming shuffle order away from the skipped artist/album,
        //    preserving 0...shufflePosition, while a late skip (or .uniform) does nothing.
        let faye0 = try XCTUnwrap(library.unobservedVisibleSong(id: "faye-0"))
        let faye1 = try XCTUnwrap(library.unobservedVisibleSong(id: "faye-1"))
        let faye2 = try XCTUnwrap(library.unobservedVisibleSong(id: "faye-2"))
        let band0 = try XCTUnwrap(library.unobservedVisibleSong(id: "band-0"))
        let band1 = try XCTUnwrap(library.unobservedVisibleSong(id: "band-1"))
        let queue = [faye0, faye1, faye2, band0, band1]
        player.setQueue(queue, startAt: 0)
        player.currentSong = faye0
        player.shuffleEnabled = true
        player.shuffledIndices = [0, 1, 2, 3, 4]
        player.shufflePosition = 0

        settings.shufflePreference = .uniform
        player.noteManualShuffleSkipIfNeeded(of: faye0, listenedSeconds: 5, duration: 200)
        XCTAssertEqual(player.shuffledIndices, [0, 1, 2, 3, 4])

        settings.shufflePreference = .frequentSongs
        player.noteManualShuffleSkipIfNeeded(of: faye0, listenedSeconds: 45, duration: 200)
        XCTAssertEqual(player.shuffledIndices, [0, 1, 2, 3, 4])

        player.noteManualShuffleSkipIfNeeded(of: faye0, listenedSeconds: 5, duration: 200)
        XCTAssertEqual(player.shuffledIndices.first, 0)
        let steeredNext = player.queueEntries[player.shuffledIndices[1]].song
        XCTAssertNotEqual(steeredNext.artistName, "Faye")
        XCTAssertEqual(Set(player.shuffledIndices), Set(0..<queue.count))
        XCTAssertFalse(player.currentShuffleSessionFeedback().isEmpty)

        // 3. New queue automatically resets ephemeral session skip feedback.
        player.setQueue([band0, band1], startAt: 0)
        XCTAssertTrue(player.currentShuffleSessionFeedback().isEmpty)
        await library.stopCatalogMirror()
    }
}
