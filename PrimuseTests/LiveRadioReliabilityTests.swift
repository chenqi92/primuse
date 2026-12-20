import AVFoundation
import Foundation
import os
import PrimuseKit
import XCTest
@testable import Primuse

@MainActor
final class LiveRadioReliabilityTests: XCTestCase {
    private var cleanups: [@MainActor () -> Void] = []

    override func tearDown() async throws {
        for cleanup in cleanups.reversed() {
            cleanup()
        }
        cleanups.removeAll()
        try await super.tearDown()
    }

    func testPerStationRadioVoiceEnhancementDefaultsOffAndRespectsHLSAndOutputMode() {
        let player = AudioPlayerService()
        let prevOutputMode = player.playbackSettings.outputMode
        let prevSpokenWordVoice = player.playbackSettings.spokenWordVoiceBoostEnabled
        cleanups.append {
            player.stopRadioTransport(clearSelection: true)
            player.playbackSettings.outputMode = prevOutputMode
            player.playbackSettings.spokenWordVoiceBoostEnabled = prevSpokenWordVoice
        }
        player.playbackSettings.outputMode = .effects
        player.playbackSettings.spokenWordVoiceBoostEnabled = true

        let stationA = RadioStation(
            id: "radio-enhance-a-\(UUID().uuidString)",
            name: "Talk FM",
            streamURL: "https://radio.example.com/talk.aac",
            streamFormat: .aac
        )
        let stationB = RadioStation(
            id: "radio-enhance-b-\(UUID().uuidString)",
            name: "Jazz FM",
            streamURL: "https://radio.example.com/jazz.mp3",
            streamFormat: .mp3
        )
        cleanups.append {
            SpokenWordAudioEffectsPreferences.shared.clear(
                forScopeIDs: [stationA.audioEffectsScopeID, stationB.audioEffectsScopeID]
            )
        }

        player.playbackKind = .liveRadio
        player.currentRadioStation = stationA
        player.currentSong = stationA.playbackSong
        player.radioStreamFormat = .aac
        player.radioResolvedStreamURL = URL(string: stationA.streamURL)

        XCTAssertTrue(player.canToggleCurrentRadioVoiceEnhancement)
        XCTAssertFalse(player.currentEffectiveVoiceBoostEnabled)
        XCTAssertFalse(player.currentRadioVoiceEnhancementActive)
        XCTAssertFalse(player.audioEffectsService.voiceBoostActive)
        XCTAssertFalse(player.equalizerService.voiceBoostActive)

        player.toggleVoiceBoostForCurrentItem()
        XCTAssertTrue(player.currentEffectiveVoiceBoostEnabled)
        XCTAssertTrue(player.currentRadioVoiceEnhancementActive)
        XCTAssertTrue(player.audioEffectsService.voiceBoostActive)
        XCTAssertTrue(player.equalizerService.voiceBoostActive)
        XCTAssertFalse(player.isRadioVoiceEnhancementEnabled(for: stationB))

        player.playbackSettings.outputMode = .highFidelity
        player.reconcileRadioTransportForAudioEffects()
        XCTAssertFalse(player.canToggleCurrentRadioVoiceEnhancement)
        XCTAssertFalse(player.currentEffectiveVoiceBoostEnabled)
        XCTAssertFalse(player.audioEffectsService.voiceBoostActive)

        player.playbackSettings.outputMode = .effects
        player.reconcileRadioTransportForAudioEffects()
        XCTAssertTrue(player.currentEffectiveVoiceBoostEnabled)
        XCTAssertTrue(player.audioEffectsService.voiceBoostActive)

        player.toggleVoiceBoostForCurrentItem()
        XCTAssertFalse(player.currentEffectiveVoiceBoostEnabled)
        XCTAssertFalse(player.audioEffectsService.voiceBoostActive)
        XCTAssertFalse(player.equalizerService.voiceBoostActive)
        XCTAssertFalse(SpokenWordAudioEffectsPreferences.shared.hasOverride(forScopeID: stationA.audioEffectsScopeID))

        let hlsStation = RadioStation(
            id: "radio-enhance-hls-\(UUID().uuidString)",
            name: "HLS FM",
            streamURL: "https://radio.example.com/live.m3u8",
            streamFormat: .hls
        )
        player.currentRadioStation = hlsStation
        player.currentSong = hlsStation.playbackSong
        player.radioStreamFormat = .hls
        player.radioResolvedStreamURL = URL(string: hlsStation.streamURL)
        XCTAssertFalse(player.canToggleCurrentRadioVoiceEnhancement)
        XCTAssertFalse(player.currentEffectiveVoiceBoostEnabled)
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

    func testRadioSceneSaveSurvivesSlowAndUnavailableStorageWithoutRevivingClearedStations() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("history.json")
        let store = RadioTitleHistoryStore(storeURL: url)
        let track = RadioLiveMetadata(
            title: RadioStreamTitle(rawText: "Artist - Track", artist: "Artist", title: "Track"),
            artworkURL: nil, homepageURL: nil
        )
        let started = OSAllocatedUnfairLock(initialState: false)
        let release = DispatchSemaphore(value: 0)
        store.localWrites.enqueue {
            started.withLock { $0 = true }
            if release.wait(timeout: .now() + 5) != .success { XCTFail("Scene waited for radio history") }
            return Data("{}".utf8)
        }
        for _ in 0..<200 where !started.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(10)) }
        let ready = started.withLock { $0 }
        XCTAssertTrue(ready)
        let start = ProcessInfo.processInfo.systemUptime
        store.record(track, stationID: "old")
        store.flush(waitForWrites: false)
        store.clear(stationID: "old")
        store.record(track, stationID: "retained")
        store.flush(waitForWrites: false)
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        release.signal()
        XCTAssertLessThan(elapsed, 1)
        await store.localWrites.finishPendingWrites()
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        store.flush()
        let restored = RadioTitleHistoryStore(storeURL: url)
        XCTAssertTrue(restored.entries(forStationID: "old").isEmpty)
        XCTAssertEqual(restored.entries(forStationID: "retained").map(\.title), ["Track"])
    }

    func testStationUpdatesAndRecentPlayTimesSurviveUnavailableStorage() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("stations.json")
        let store = RadioStationsStore(storeURL: url)
        let station = RadioStation(id: "test-fm", name: "Test FM", streamURL: "https://example.com/stream.aac", streamFormat: .aac)
        let initial = Date(timeIntervalSince1970: 1_700_000_000)
        store.upsertFromRemote(station)
        store.markPlayed(station.id, at: initial)
        store.flushPendingPersist(waitForWrites: false)
        await store.stationWrites.finishPendingWrites()
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        store.flushPendingPersist()
        XCTAssertEqual(RadioStationsStore(storeURL: url).station(id: station.id)?.lastPlayedAt, initial)
        let original = try Data(contentsOf: url)

        let playedURL = store.playedWrites.url
        try FileManager.default.createDirectory(at: playedURL, withIntermediateDirectories: false)
        let latest = initial.addingTimeInterval(20)
        store.markPlayed(station.id, at: latest)
        store.flushPendingPersist(waitForWrites: false)
        await store.playedWrites.finishPendingWrites()
        try FileManager.default.removeItem(at: playedURL)
        store.flushPendingPersist()
        XCTAssertEqual(try Data(contentsOf: url), original)
        let restored = RadioStationsStore(storeURL: url)
        XCTAssertEqual(restored.station(id: station.id)?.lastPlayedAt, latest)
        restored.markPlayed(station.id, at: latest.addingTimeInterval(10))
        restored.flushPendingPersist(waitForWrites: false)
        restored.reloadFromDisk()
        XCTAssertEqual(restored.station(id: station.id)?.lastPlayedAt, latest.addingTimeInterval(10))
    }

    func testRadioTitleHistoryStoreClearsMultipleDeletedStationIDs() {
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("radio-history-\(UUID().uuidString).json")
        cleanups.append { try? FileManager.default.removeItem(at: tempURL) }

        let store = RadioTitleHistoryStore(storeURL: tempURL)
        let trackA = RadioLiveMetadata(
            title: RadioStreamTitle(rawText: "Artist A - Track A", artist: "Artist A", title: "Track A"),
            artworkURL: nil,
            homepageURL: nil
        )
        let trackB = RadioLiveMetadata(
            title: RadioStreamTitle(rawText: "Artist B - Track B", artist: "Artist B", title: "Track B"),
            artworkURL: nil,
            homepageURL: nil
        )

        store.record(trackA, stationID: "station-1")
        store.record(trackB, stationID: "station-2")
        XCTAssertEqual(store.entries(forStationID: "station-1").count, 1)
        XCTAssertEqual(store.entries(forStationID: "station-2").count, 1)

        store.clear(stationIDs: ["station-1", "station-missing"])
        XCTAssertTrue(store.entries(forStationID: "station-1").isEmpty)
        XCTAssertEqual(store.entries(forStationID: "station-2").count, 1)
    }

    func testWatchOfflineLocalizationUsesSingleNeutralVoiceBoostKeyAcrossAllLocales() {
        let locales = ["en", "zh-Hans", "zh-Hant", "de", "fr", "ja", "ko", "es-MX", "pt-BR", "ru", "uk", "ar", "hi", "pl", "tr", "th"]
        let forbidden = ["Voice Boost", "Smart Speed", "Overcast", "ボイスブースト", "वॉइस बूस्ट"]
        for locale in locales {
            let label = WatchOfflineLocalization.string("ext.watch.voiceBoost", language: locale)
            XCTAssertNotNil(label, "Missing ext.watch.voiceBoost for \(locale)")
            XCTAssertNil(WatchOfflineLocalization.string("ext.watch.voiceEnhance", language: locale))
            XCTAssertNotNil(WatchOfflineLocalization.string("ext.watch.on", language: locale))
            XCTAssertNotNil(WatchOfflineLocalization.string("ext.watch.off", language: locale))
            if let label {
                for term in forbidden {
                    XCTAssertFalse(
                        label.localizedCaseInsensitiveContains(term),
                        "Forbidden term '\(term)' in locale \(locale): \(label)"
                    )
                }
            }
        }
        XCTAssertEqual(WatchOfflineLocalization.string("ext.watch.voiceBoost", language: "en"), "Enhance Voices")
    }

    #if os(iOS)
    func testWatchAndCarPlayFollowRadioControlLayoutAndUseUnifiedVoiceBoostCommand() throws {
        let suite = "LiveRadioControlVisibility-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        cleanups.append { defaults.removePersistentDomain(forName: suite) }

        let player = AudioPlayerService()
        let prevOutputMode = player.playbackSettings.outputMode
        cleanups.append {
            player.stopRadioTransport(clearSelection: true)
            player.playbackSettings.outputMode = prevOutputMode
        }
        player.playbackSettings.outputMode = .effects

        let station = RadioStation(
            id: "watch-radio-\(UUID().uuidString)",
            name: "Watch FM",
            streamURL: "https://radio.example.com/watch.aac",
            streamFormat: .aac
        )
        cleanups.append {
            SpokenWordAudioEffectsPreferences.shared.clear(forScopeIDs: [station.audioEffectsScopeID])
        }

        player.playbackKind = .liveRadio
        player.currentRadioStation = station
        player.currentSong = station.playbackSong
        player.radioStreamFormat = .aac
        player.radioResolvedStreamURL = URL(string: station.streamURL)

        var extras = WatchStateExtras()
        WatchSessionBridge.shared.populateSpokenWordEffectsExtras(&extras, player: player, defaults: defaults)
        XCTAssertFalse(extras.canToggleVoiceBoost)
        XCTAssertFalse(extras.voiceBoostEnabled)
        XCTAssertFalse(CarPlaySceneDelegate.shouldShowLiveRadioVoiceBoostButton(
            minimal: false,
            isLiveRadio: true,
            canToggleVoiceEnhancement: true,
            defaults: defaults
        ))
        XCTAssertTrue(WatchSessionBridge.shared.handleSpokenWordEffectsCommand("toggleVoiceBoost", player: player, defaults: defaults))
        XCTAssertFalse(player.currentEffectiveVoiceBoostEnabled)

        let enabledLayout = NowPlayingRadioControlLayout.default.settingItem(.voiceBoost, shown: true)
        defaults.set(enabledLayout.encoded(), forKey: NowPlayingRadioControlLayout.storageKey)

        extras = WatchStateExtras()
        WatchSessionBridge.shared.populateSpokenWordEffectsExtras(&extras, player: player, defaults: defaults)
        XCTAssertTrue(extras.canToggleVoiceBoost)
        XCTAssertFalse(extras.voiceBoostEnabled)
        XCTAssertTrue(CarPlaySceneDelegate.shouldShowLiveRadioVoiceBoostButton(
            minimal: false,
            isLiveRadio: true,
            canToggleVoiceEnhancement: true,
            defaults: defaults
        ))
        XCTAssertFalse(CarPlaySceneDelegate.shouldShowLiveRadioVoiceBoostButton(
            minimal: true,
            isLiveRadio: true,
            canToggleVoiceEnhancement: true,
            defaults: defaults
        ))
        XCTAssertFalse(CarPlaySceneDelegate.shouldShowLiveRadioVoiceBoostButton(
            minimal: false,
            isLiveRadio: true,
            canToggleVoiceEnhancement: false,
            defaults: defaults
        ))

        XCTAssertTrue(WatchSessionBridge.shared.handleSpokenWordEffectsCommand("toggleVoiceBoost", player: player, defaults: defaults))
        extras = WatchStateExtras()
        WatchSessionBridge.shared.populateSpokenWordEffectsExtras(&extras, player: player, defaults: defaults)
        XCTAssertTrue(extras.voiceBoostEnabled)
        XCTAssertTrue(player.currentEffectiveVoiceBoostEnabled)
        XCTAssertFalse(WatchSessionBridge.shared.handleSpokenWordEffectsCommand("toggleRadioVoiceEnhance", player: player, defaults: defaults))
    }
    #endif
}
