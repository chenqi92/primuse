import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

@MainActor
final class SpokenWordAudioEffectsTests: XCTestCase {
    private var cleanups: [@MainActor () -> Void] = []

    override func tearDown() {
        for cleanup in cleanups.reversed() {
            cleanup()
        }
        cleanups.removeAll()
        super.tearDown()
    }

    func testAirPlaySampleBufferBackendBypassesWhenVoiceEnhanceActiveGloballyOrPerItem() {
        let player = AudioPlayerService()
        let prevVoice = player.playbackSettings.spokenWordVoiceBoostEnabled
        let prevEQ = player.equalizerService.isEnabled
        let prevEffectChain = player.audioEffectsService.effectChainEnabled
        let prevComp = player.audioEffectsService.compressorEnabled
        let prevReverb = player.audioEffectsService.reverbEnabled
        let prevSpatial = player.playbackSettings.spatialAudioEnabled
        let prevCrossfade = player.playbackSettings.crossfadeEnabled
        let prevOutput = player.playbackSettings.outputMode
        cleanups.append {
            player.playbackSettings.spokenWordVoiceBoostEnabled = prevVoice
            player.equalizerService.isEnabled = prevEQ
            player.audioEffectsService.effectChainEnabled = prevEffectChain
            player.audioEffectsService.compressorEnabled = prevComp
            player.audioEffectsService.reverbEnabled = prevReverb
            player.playbackSettings.spatialAudioEnabled = prevSpatial
            player.playbackSettings.crossfadeEnabled = prevCrossfade
            player.playbackSettings.outputMode = prevOutput
        }

        player.playbackSettings.outputMode = .effects
        player.equalizerService.isEnabled = false
        player.audioEffectsService.effectChainEnabled = false
        player.audioEffectsService.compressorEnabled = false
        player.audioEffectsService.reverbEnabled = false
        player.playbackSettings.spatialAudioEnabled = false
        player.playbackSettings.crossfadeEnabled = false
        player.playbackSettings.spokenWordVoiceBoostEnabled = false

        let musicSong = Song(
            id: "airplay-music-\(UUID().uuidString)",
            title: "Music Track",
            artistName: "Band",
            duration: 210,
            fileFormat: .flac,
            filePath: "/music/track.flac",
            sourceID: "local-music",
            genre: "Rock"
        )
        let bookSong = Song(
            id: "airplay-book-\(UUID().uuidString)",
            title: "Chapter 1",
            artistName: "Narrator",
            duration: 1_800,
            fileFormat: .m4a,
            filePath: "/books/airplay-ch1.m4b",
            sourceID: "local-books",
            genre: "Audiobook"
        )
        let bookScope = player.spokenWordBookID(for: bookSong)
        cleanups.append { SpokenWordAudioEffectsPreferences.shared.clear(forScopeID: bookScope) }

        XCTAssertTrue(player.shouldUseAirPlaySampleBufferBackend(for: musicSong, isAirPlayOutput: true))
        XCTAssertTrue(player.shouldUseAirPlaySampleBufferBackend(for: bookSong, isAirPlayOutput: true))

        player.playbackSettings.spokenWordVoiceBoostEnabled = true
        XCTAssertTrue(player.shouldUseAirPlaySampleBufferBackend(for: musicSong, isAirPlayOutput: true))
        XCTAssertFalse(player.shouldUseAirPlaySampleBufferBackend(for: bookSong, isAirPlayOutput: true))

        SpokenWordAudioEffectsPreferences.shared.setVoiceBoostEnabled(false, forScopeID: bookScope)
        XCTAssertTrue(player.shouldUseAirPlaySampleBufferBackend(for: bookSong, isAirPlayOutput: true))

        player.playbackSettings.spokenWordVoiceBoostEnabled = false
        SpokenWordAudioEffectsPreferences.shared.setVoiceBoostEnabled(true, forScopeID: bookScope)
        XCTAssertFalse(player.shouldUseAirPlaySampleBufferBackend(for: bookSong, isAirPlayOutput: true))
    }

    func testExistingUserDefaultsRemainOffAndPerItemOverridesFollowGlobal() throws {
        let fresh = try JSONDecoder().decode(PlaybackSettings.self, from: Data("{}".utf8))
        XCTAssertFalse(fresh.spokenWordSmartSpeedEnabled)
        XCTAssertEqual(fresh.spokenWordSmartSpeedLevel, .standard)
        XCTAssertFalse(fresh.spokenWordVoiceBoostEnabled)

        let existingEnabled = try JSONDecoder().decode(
            PlaybackSettings.self,
            from: Data(#"{"spokenWordSmartSpeedEnabled":true}"#.utf8)
        )
        XCTAssertTrue(existingEnabled.spokenWordSmartSpeedEnabled)
        XCTAssertEqual(existingEnabled.spokenWordSmartSpeedLevel, .standard)

        let normalizedOff = try JSONDecoder().decode(
            PlaybackSettings.self,
            from: Data(#"{"spokenWordSmartSpeedLevel":"off"}"#.utf8)
        )
        XCTAssertEqual(normalizedOff.spokenWordSmartSpeedLevel, .standard)

        let player = AudioPlayerService()
        let prevSmart = player.playbackSettings.spokenWordSmartSpeedEnabled
        let prevLevel = player.playbackSettings.spokenWordSmartSpeedLevel
        let prevVoice = player.playbackSettings.spokenWordVoiceBoostEnabled
        cleanups.append {
            player.playbackSettings.spokenWordSmartSpeedEnabled = prevSmart
            player.playbackSettings.spokenWordSmartSpeedLevel = prevLevel
            player.playbackSettings.spokenWordVoiceBoostEnabled = prevVoice
        }

        player.playbackSettings.spokenWordSmartSpeedEnabled = true
        player.playbackSettings.spokenWordSmartSpeedLevel = .standard
        player.playbackSettings.spokenWordVoiceBoostEnabled = false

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
    }

    func testSpokenWordRateUpToThreeXAndPerBookSwitchingWhileMusicCapsAtTwoX() {
        let player = AudioPlayerService()
        let bookA = Song(
            id: "fast-book-a-\(UUID().uuidString)",
            title: "Book A Ch 1",
            albumTitle: "Book A",
            artistName: "Author A",
            duration: 1_200,
            fileFormat: .m4a,
            filePath: "/books/book-a/ch1.m4b",
            sourceID: "local-books",
            genre: "Audiobook"
        )
        let bookB = Song(
            id: "fast-book-b-\(UUID().uuidString)",
            title: "Book B Ch 1",
            albumTitle: "Book B",
            artistName: "Author B",
            duration: 1_200,
            fileFormat: .m4a,
            filePath: "/books/book-b/ch1.m4b",
            sourceID: "local-books",
            genre: "Audiobook"
        )
        let bookAID = player.spokenWordBookID(for: bookA)
        let bookBID = player.spokenWordBookID(for: bookB)
        cleanups.append {
            SpokenWordStore.shared.setPlaybackRate(nil, forBookID: bookAID)
            SpokenWordStore.shared.setPlaybackRate(nil, forBookID: bookBID)
        }

        player.currentSong = bookA
        player.handleSpokenWordItemChange(to: bookA)
        player.setSpokenWordRate(2.75, forBookID: bookAID)
        XCTAssertEqual(player.currentSpokenWordRate, 2.75, accuracy: 0.001)
        XCTAssertEqual(player.audioEngine.playbackRate, 2.75, accuracy: 0.001)

        player.setSpokenWordRate(1.25, forBookID: bookBID)
        player.currentSong = bookB
        player.handleSpokenWordItemChange(to: bookB)
        XCTAssertEqual(player.currentSpokenWordRate, 1.25, accuracy: 0.001)
        XCTAssertEqual(player.audioEngine.playbackRate, 1.25, accuracy: 0.001)

        player.audioEngine.applyPlaybackRate(2.75, isSpokenWord: false)
        XCTAssertEqual(player.audioEngine.playbackRate, 2.0, accuracy: 0.001)
    }

    func testToggleVoiceEnhanceAndCyclePauseShorteningForSpokenWordOnly() {
        let player = AudioPlayerService()
        let prevVoice = player.playbackSettings.spokenWordVoiceBoostEnabled
        let prevSmartEnabled = player.playbackSettings.spokenWordSmartSpeedEnabled
        let prevSmartLevel = player.playbackSettings.spokenWordSmartSpeedLevel
        cleanups.append {
            player.playbackSettings.spokenWordVoiceBoostEnabled = prevVoice
            player.playbackSettings.spokenWordSmartSpeedEnabled = prevSmartEnabled
            player.playbackSettings.spokenWordSmartSpeedLevel = prevSmartLevel
        }
        player.playbackSettings.spokenWordVoiceBoostEnabled = false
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

        let musicSong = Song(
            id: "cycle-music-\(UUID().uuidString)",
            title: "Song",
            artistName: "Artist",
            duration: 200,
            fileFormat: .flac,
            filePath: "/music/song.flac",
            sourceID: "local-music",
            genre: "Pop"
        )
        player.currentSong = musicSong
        player.handleSpokenWordItemChange(to: musicSong)
        player.toggleVoiceBoostForCurrentItem()
        XCTAssertFalse(player.currentEffectiveVoiceBoostEnabled)
        XCTAssertEqual(player.cycleSmartSpeedLevelForCurrentItem(), .off)
    }

    func testSpokenWordEffectsIntentsAndWatchNeutralLocalizationAndBridge() async throws {
        XCTAssertEqual(WatchOfflineLocalization.string("ext.watch.voiceBoost", language: "en"), "Enhance Voices")
        XCTAssertEqual(WatchOfflineLocalization.string("ext.watch.smartSpeed", language: "en"), "Shorten Pauses")
        XCTAssertEqual(WatchOfflineLocalization.string("ext.watch.smartSpeed.mild", language: "en"), "Gentle")
        XCTAssertEqual(WatchOfflineLocalization.string("ext.watch.voiceBoost", language: "ja"), "音声を強調")
        XCTAssertEqual(WatchOfflineLocalization.string("ext.watch.smartSpeed", language: "ja"), "無音を短縮")
        XCTAssertEqual(WatchOfflineLocalization.string("ext.watch.voiceBoost", language: "hi"), "आवाज़ उभारें")
        XCTAssertEqual(WatchOfflineLocalization.string("ext.watch.smartSpeed", language: "hi"), "ठहराव छोटे करें")
        XCTAssertEqual(WatchOfflineLocalization.string("ext.watch.voiceBoost", language: "zh-Hans"), "语音增强")
        XCTAssertEqual(WatchOfflineLocalization.string("ext.watch.smartSpeed", language: "zh-Hans"), "缩短停顿")

        let player = AppServices.shared.playerService
        let prevSong = player.currentSong
        let prevKind = player.playbackKind
        let prevSpoken = player.currentItemIsSpokenWord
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
            player.playbackSettings.spokenWordVoiceBoostEnabled = prevVoice
            player.playbackSettings.spokenWordSmartSpeedEnabled = prevSmartEnabled
            player.playbackSettings.spokenWordSmartSpeedLevel = prevSmartLevel
            SpokenWordAudioEffectsPreferences.shared.clear(forScopeID: bookScope)
        }

        player.playbackKind = .track
        player.currentSong = bookSong
        player.handleSpokenWordItemChange(to: bookSong)
        player.playbackSettings.spokenWordVoiceBoostEnabled = false
        player.setGlobalSmartSpeedLevel(.off)

        _ = try await PrimuseToggleVoiceBoostIntent().perform()
        XCTAssertTrue(player.currentEffectiveVoiceBoostEnabled)

        _ = try await PrimuseCycleSmartSpeedIntent().perform()
        XCTAssertEqual(player.currentEffectiveSmartSpeedLevel, .mild)

        #if os(iOS)
        var extras = WatchStateExtras()
        WatchSessionBridge.shared.populateSpokenWordEffectsExtras(&extras, player: player)
        XCTAssertTrue(extras.canToggleVoiceBoost)
        XCTAssertTrue(extras.voiceBoostEnabled)
        XCTAssertTrue(extras.canCycleSmartSpeed)
        XCTAssertTrue(extras.canCyclePlaybackRate)
        XCTAssertEqual(extras.payload["smartSpeedLevel"] as? String, SmartSpeedLevel.mild.rawValue)
        XCTAssertTrue(WatchSessionBridge.shared.handleSpokenWordEffectsCommand("toggleVoiceBoost", player: player))
        XCTAssertFalse(player.currentEffectiveVoiceBoostEnabled)
        #endif
    }
}
