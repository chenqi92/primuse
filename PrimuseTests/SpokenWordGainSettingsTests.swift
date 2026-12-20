import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// 有声内容音量增益:默认关(旧版本存下的整包里没有这个键也解出 0);越界的值落回最近的一档;在设置 › 播放里搜得到;
/// 随播放设置整包经 iCloud 同步、设置备份与扫码直传带走,不是本机字段。
@MainActor
final class SpokenWordGainSettingsTests: XCTestCase {
    func testGainDefaultsOffAndOldPayloadsDecode() throws {
        let decoded = try JSONDecoder().decode(PlaybackSettings.self, from: Data("{}".utf8))
        XCTAssertEqual(decoded.spokenWordGainDB, 0)
        let outOfRange = try JSONDecoder().decode(PlaybackSettings.self, from: Data(#"{"spokenWordGainDB":40}"#.utf8))
        XCTAssertEqual(outOfRange.spokenWordGainDB, SpokenWordGainPolicy.maximumGainDB)
        let wrongType = try JSONDecoder().decode(PlaybackSettings.self, from: Data(#"{"spokenWordGainDB":"loud"}"#.utf8))
        XCTAssertEqual(wrongType.spokenWordGainDB, 0)
    }

    func testGainPersistsSnapsToALevelAndTravelsWithTheSettings() throws {
        let name = "SpokenWordGainSettingsTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }

        let store = PlaybackSettingsStore(defaults: defaults)
        XCTAssertEqual(store.spokenWordGainDB, 0)
        store.spokenWordGainDB = 9
        XCTAssertEqual(PlaybackSettings.load(defaults: defaults).spokenWordGainDB, 9)
        XCTAssertEqual(PlaybackSettingsStore(defaults: defaults).spokenWordGainDB, 9)
        store.spokenWordGainDB = 7
        XCTAssertEqual(store.spokenWordGainDB, 6)
        XCTAssertEqual(PlaybackSettings.load(defaults: defaults).spokenWordGainDB, 6)

        XCTAssertFalse(PlaybackSettings.deviceLocalFields.names.contains("spokenWordGainDB"))
        #if os(iOS) || os(macOS)
        XCTAssertTrue(OfflineSettingsCatalog.standardKeys.contains(PlaybackSettings.defaultsKey))
        #endif
    }

    func testGainIsFoundNextToVoiceBoost() {
        let id = "playback.spokenWordGain"
        XCTAssertEqual(SettingsCatalog.byID[id]?.page, SettingsCatalog.byID["playback.spokenWordVoiceBoost"]?.page)
        for query in ["音量增益", "volume boost", "声音太小"] {
            XCTAssertTrue(SettingsCatalog.search(query).contains { $0.id == id }, query)
        }
    }

    func testLevelTitles() {
        XCTAssertEqual(SpokenWordGainPolicy.title(forGainDB: 0), String(localized: "spoken_word_gain_off"))
        XCTAssertEqual(SpokenWordGainPolicy.title(forGainDB: 6), String(format: String(localized: "spoken_word_gain_level_format"), 6))
        XCTAssertTrue(SpokenWordGainPolicy.title(forGainDB: 12).contains("12"))
    }
}

/// 播放服务按当前条目把增益交给压缩器:只给有声内容,节目或书单独设的优先;开着增益时 AirPlay 不走跳过效果链的那条路。
@MainActor
final class SpokenWordGainPlaybackTests: XCTestCase {
    private var cleanups: [@MainActor () -> Void] = []

    override func tearDown() async throws {
        for cleanup in cleanups.reversed() { cleanup() }
        cleanups.removeAll()
        try await super.tearDown()
    }

    private func makePlayer() -> AudioPlayerService {
        let player = AudioPlayerService()
        let previous = (
            gain: player.playbackSettings.spokenWordGainDB, voice: player.playbackSettings.spokenWordVoiceBoostEnabled,
            eq: player.equalizerService.isEnabled, chain: player.audioEffectsService.effectChainEnabled,
            compressor: player.audioEffectsService.compressorEnabled, reverb: player.audioEffectsService.reverbEnabled,
            spatial: player.playbackSettings.spatialAudioEnabled, crossfade: player.playbackSettings.crossfadeEnabled,
            output: player.playbackSettings.outputMode
        )
        cleanups.append {
            player.playbackSettings.spokenWordGainDB = previous.gain
            player.playbackSettings.spokenWordVoiceBoostEnabled = previous.voice
            player.equalizerService.isEnabled = previous.eq
            player.audioEffectsService.effectChainEnabled = previous.chain
            player.audioEffectsService.compressorEnabled = previous.compressor
            player.audioEffectsService.reverbEnabled = previous.reverb
            player.playbackSettings.spatialAudioEnabled = previous.spatial
            player.playbackSettings.crossfadeEnabled = previous.crossfade
            player.playbackSettings.outputMode = previous.output
        }
        player.playbackSettings.outputMode = .effects
        player.playbackSettings.spokenWordGainDB = 0
        player.playbackSettings.spokenWordVoiceBoostEnabled = false
        player.equalizerService.isEnabled = false
        player.audioEffectsService.effectChainEnabled = false
        player.audioEffectsService.compressorEnabled = false
        player.audioEffectsService.reverbEnabled = false
        player.playbackSettings.spatialAudioEnabled = false
        player.playbackSettings.crossfadeEnabled = false
        return player
    }

    private func book() -> Song {
        Song(id: "gain-book-\(UUID().uuidString)", title: "Chapter 1", artistName: "Narrator", duration: 1_800,
             fileFormat: .m4a, filePath: "/books/gain-\(UUID().uuidString).m4b", sourceID: "local-books", genre: "Audiobook")
    }

    private func music() -> Song {
        Song(id: "gain-music-\(UUID().uuidString)", title: "Track", artistName: "Band", duration: 210,
             fileFormat: .flac, filePath: "/music/track.flac", sourceID: "local-music", genre: "Rock")
    }

    func testGainIsForSpokenWordOnlyAndPerBookSettingsWin() {
        let player = makePlayer()
        let bookSong = book(), musicSong = music()
        let scope = player.spokenWordBookID(for: bookSong)
        cleanups.append { SpokenWordAudioEffectsPreferences.shared.clear(forScopeID: scope) }

        player.playbackSettings.spokenWordGainDB = 6
        XCTAssertEqual(player.effectiveSpokenWordGainDB(for: bookSong), 6)
        XCTAssertEqual(player.effectiveSpokenWordGainDB(for: musicSong), 0)
        XCTAssertEqual(player.effectiveSpokenWordGainDB(for: nil), 0)

        SpokenWordAudioEffectsPreferences.shared.setGainDB(12, forScopeID: scope)
        XCTAssertEqual(player.effectiveSpokenWordGainDB(for: bookSong), 12)
        SpokenWordAudioEffectsPreferences.shared.setGainDB(0, forScopeID: scope)
        XCTAssertEqual(player.effectiveSpokenWordGainDB(for: bookSong), 0)
        XCTAssertEqual(player.spokenWordGainAvailability, .available)
    }

    func testTheCurrentItemHandsItsGainToTheCompressorAndMusicTakesItBack() {
        let player = makePlayer()
        let bookSong = book(), musicSong = music()
        player.playbackSettings.spokenWordGainDB = 9

        player.currentSong = bookSong
        player.handleSpokenWordItemChange(to: bookSong)
        XCTAssertEqual(player.audioEffectsService.spokenWordGainDB, 9)

        player.playbackSettings.spokenWordGainDB = 3
        player.applySpokenWordVoiceBoost()
        XCTAssertEqual(player.audioEffectsService.spokenWordGainDB, 3)

        player.currentSong = musicSong
        player.handleSpokenWordItemChange(to: musicSong)
        XCTAssertEqual(player.audioEffectsService.spokenWordGainDB, 0)
    }

    func testAirPlaySampleBufferBackendIsBypassedWhileTheGainIsOn() {
        let player = makePlayer()
        let bookSong = book(), musicSong = music()
        let scope = player.spokenWordBookID(for: bookSong)
        cleanups.append { SpokenWordAudioEffectsPreferences.shared.clear(forScopeID: scope) }

        XCTAssertTrue(player.shouldUseAirPlaySampleBufferBackend(for: bookSong, isAirPlayOutput: true))
        player.playbackSettings.spokenWordGainDB = 6
        XCTAssertFalse(player.shouldUseAirPlaySampleBufferBackend(for: bookSong, isAirPlayOutput: true))
        XCTAssertTrue(player.shouldUseAirPlaySampleBufferBackend(for: musicSong, isAirPlayOutput: true))

        SpokenWordAudioEffectsPreferences.shared.setGainDB(0, forScopeID: scope)
        XCTAssertTrue(player.shouldUseAirPlaySampleBufferBackend(for: bookSong, isAirPlayOutput: true))
    }
}
