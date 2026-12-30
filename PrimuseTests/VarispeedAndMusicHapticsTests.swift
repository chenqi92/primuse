import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

@MainActor
final class VarispeedAndMusicHapticsTests: XCTestCase {
    #if os(iOS)
    func testIdleMusicHapticsDoesNotQueryAudioSessionDuringPlaybackChanges() {
        let audio = AudioEngine()
        var queries = 0
        let haptics = MusicHapticsEngine { _ in
            queries += 1
            return 0.12
        }
        haptics.attach(to: audio, playerClock: { 0 })
        haptics.setPlaybackEligible(true)
        haptics.handleAudioEngineEvent(.discontinuity)
        haptics.handleAudioEngineEvent(.graphReady)
        haptics.handleAudioEngineEvent(.started)
        haptics.handleAudioEngineEvent(.rateChanged)
        haptics.handleAudioEngineEvent(.paused)
        XCTAssertEqual(queries, 0)
    }
    #endif

    private func makeIsolatedDefaults() -> UserDefaults {
        let suite = "com.primuse.tests.varispeed-haptics.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    func testLegacyPlaybackSettingsDecodeDefaultsForVarispeedAndMusicHaptics() throws {
        // Minimal payload predating #494 and #469 must decode without error and preserve defaults.
        let legacyJSON = Data("""
        {
            "playbackRate": 1.25,
            "pitchSemitones": 2
        }
        """.utf8)
        let decoded = try JSONDecoder().decode(PlaybackSettings.self, from: legacyJSON)
        XCTAssertEqual(decoded.playbackRate, 1.25, accuracy: 0.0001)
        XCTAssertEqual(decoded.pitchSemitones, 2)
        XCTAssertEqual(decoded.speedPitchMode, .independent)
        XCTAssertEqual(decoded.varispeedRate, 1.0, accuracy: 0.0001)
        XCTAssertFalse(decoded.musicHapticsEnabled)
        XCTAssertEqual(decoded.musicHapticsIntensity, MusicHapticsConfiguration.defaultIntensity, accuracy: 0.0001)
        XCTAssertEqual(decoded.musicHapticsStyle, .balanced)
    }

    func testPlaybackSettingsStoreSynchronizesModeAndCanonicalClockRate() {
        let defaults = makeIsolatedDefaults()
        let store = PlaybackSettingsStore(defaults: defaults, cloudSync: .shared)

        // Independent mode starts at 1.0x
        XCTAssertEqual(store.speedPitchMode, .independent)
        store.playbackRate = 1.5
        XCTAssertEqual(store.playbackRate, 1.5, accuracy: 0.0001)

        // Setting Varispeed by semitones (+1 st ≈ +5.95%) switches mode and updates canonical playbackRate
        store.setVarispeed(semitones: 1)
        XCTAssertEqual(store.speedPitchMode, .varispeed)
        XCTAssertEqual(store.varispeedRate, VarispeedPolicy.rate(forSemitones: 1), accuracy: 0.0001)
        XCTAssertEqual(store.playbackRate, store.varispeedRate, accuracy: 0.0001)

        // Setting Varispeed by speed preset (Nightcore 125%) updates both rates
        store.setVarispeed(speedPercent: 125)
        XCTAssertEqual(store.varispeedRate, 1.25, accuracy: 0.0001)
        XCTAssertEqual(store.playbackRate, 1.25, accuracy: 0.0001)

        // Switching back to independent restores previous independent speed (1.5x) while retaining varispeedRate (1.25x)
        store.setSpeedPitchMode(.independent)
        XCTAssertEqual(store.playbackRate, 1.5, accuracy: 0.0001)
        XCTAssertEqual(store.varispeedRate, 1.25, accuracy: 0.0001)

        // Switching back to varispeed restores Nightcore 1.25x
        store.setSpeedPitchMode(.varispeed)
        XCTAssertEqual(store.playbackRate, 1.25, accuracy: 0.0001)

        // Reset restores 1.0x
        store.resetVarispeed()
        XCTAssertEqual(store.varispeedRate, 1.0, accuracy: 0.0001)
        XCTAssertEqual(store.playbackRate, 1.0, accuracy: 0.0001)
    }

    func testMusicHapticsEnabledIsDeviceLocalInCloudKVSMerge() {
        var local = PlaybackSettings()
        local.musicHapticsEnabled = true
        var remote = PlaybackSettings()
        remote.musicHapticsEnabled = false
        remote.speedPitchMode = .varispeed
        remote.varispeedRate = 1.25

        let merged = PlaybackSettings.deviceLocalFields.merge(remote: remote, local: local)
        // Device-local haptics toggle stays true; musical varispeed syncs from remote.
        XCTAssertTrue(merged.settings.musicHapticsEnabled)
        XCTAssertTrue(merged.keptFields.contains("musicHapticsEnabled"))
        XCTAssertEqual(merged.settings.speedPitchMode, .varispeed)
        XCTAssertEqual(merged.settings.varispeedRate, 1.25, accuracy: 0.0001)
    }

    func testIndependentSpeedSurvivesRelaunchWhileVarispeedIsOn() {
        let defaults = makeIsolatedDefaults()
        let store = PlaybackSettingsStore(defaults: defaults, cloudSync: .shared)
        store.playbackRate = 1.5
        store.setVarispeed(speedPercent: 125)

        let relaunched = PlaybackSettingsStore(defaults: defaults, cloudSync: .shared)
        XCTAssertEqual(relaunched.speedPitchMode, .varispeed)
        XCTAssertEqual(relaunched.playbackRate, 1.25, accuracy: 0.0001)
        relaunched.setSpeedPitchMode(.independent)
        XCTAssertEqual(relaunched.playbackRate, 1.5, accuracy: 0.0001)
        XCTAssertEqual(relaunched.varispeedRate, 1.25, accuracy: 0.0001)
    }

    /// A bypassed `AVAudioUnitVarispeed` still delays the signal (47 frames at 48 kHz), so the
    /// default effects graph must not carry it, nor the haptics tap mixer, until the user turns
    /// the feature on.
    func testEffectsGraphGainsVarispeedAndHapticsNodesOnlyAfterTheyAreTurnedOn() throws {
        let engine = AudioEngine()
        try engine.configure(outputMode: .effects, isDSDCarrier: false)
        defer { engine.stop() }
        let spectral = try XCTUnwrap(engine.timePitchProcessor?.spectralNode)
        let graph = try XCTUnwrap(engine.engine)
        XCTAssertNil(engine.varispeedNode)
        XCTAssertNil(engine.hapticsTapNode)
        XCTAssertTrue(graph.outputConnectionPoints(for: spectral, outputBus: 0).first?.node === graph.mainMixerNode)
        XCTAssertFalse(engine.effectsGraphExtrasNeedRebuild)

        // Varispeed requested before the graph has its unit: keep the speed by time stretching.
        engine.applyPlaybackRate(0.75, userPitchCents: 0, isSpokenWord: false, varispeedEnabled: true)
        XCTAssertFalse(engine.isVarispeedActive)
        XCTAssertEqual(spectral.rate, 0.75, accuracy: 0.0001)

        engine.graphIncludesVarispeedUnit = true
        #if os(iOS)
        engine.graphIncludesHapticsTap = true
        #endif
        XCTAssertTrue(engine.effectsGraphExtrasNeedRebuild)
        try engine.configure(outputMode: .effects, isDSDCarrier: false)
        let rebuilt = try XCTUnwrap(engine.engine)
        let varispeed = try XCTUnwrap(engine.varispeedNode)
        XCTAssertFalse(engine.effectsGraphExtrasNeedRebuild)
        XCTAssertTrue(engine.isVarispeedActive)
        XCTAssertEqual(varispeed.rate, 0.75, accuracy: 0.0001)
        XCTAssertEqual(engine.timePitchProcessor?.spectralNode.rate ?? -1, 1.0, accuracy: 0.0001)
        #if os(iOS)
        let tap = try XCTUnwrap(engine.hapticsTapNode)
        XCTAssertTrue(rebuilt.outputConnectionPoints(for: varispeed, outputBus: 0).first?.node === tap)
        XCTAssertTrue(rebuilt.outputConnectionPoints(for: tap, outputBus: 0).first?.node === rebuilt.mainMixerNode)
        #else
        XCTAssertTrue(rebuilt.outputConnectionPoints(for: varispeed, outputBus: 0).first?.node === rebuilt.mainMixerNode)
        #endif

        // Turning both off again restores the plain graph on the next build.
        engine.graphIncludesVarispeedUnit = false
        #if os(iOS)
        engine.graphIncludesHapticsTap = false
        #endif
        try engine.configure(outputMode: .effects, isDSDCarrier: false)
        XCTAssertNil(engine.varispeedNode)
        XCTAssertNil(engine.hapticsTapNode)
    }

    func testAudioEngineEnforcesMutualExclusionBetweenVarispeedAndTimePitch() throws {
        let engine = AudioEngine()
        engine.graphIncludesVarispeedUnit = true
        try engine.setUp()
        defer { engine.stop() }

        // Independent mode: varispeed must stay bypassed at 1.0x
        engine.applyPlaybackRate(1.25, userPitchCents: 200, isSpokenWord: false, varispeedEnabled: false)
        XCTAssertTrue(engine.varispeedNode?.bypass == true)
        XCTAssertEqual(engine.varispeedNode?.rate ?? -1, 1.0, accuracy: 0.0001)
        XCTAssertFalse(engine.isVarispeedActive)

        // Varispeed mode: varispeed active at 1.25x, spectral timePitch rate reset to 1.0x
        engine.applyPlaybackRate(1.25, userPitchCents: 0, isSpokenWord: false, varispeedEnabled: true)
        XCTAssertFalse(engine.varispeedNode?.bypass ?? true)
        XCTAssertEqual(engine.varispeedNode?.rate ?? -1, 1.25, accuracy: 0.0001)
        XCTAssertEqual(engine.timePitchProcessor?.spectralNode.rate ?? -1, 1.0, accuracy: 0.0001)
        XCTAssertTrue(engine.isVarispeedActive)

        // Spoken word always bypasses varispeed even if varispeedEnabled is passed as true
        engine.applyPlaybackRate(1.5, userPitchCents: 0, isSpokenWord: true, varispeedEnabled: true)
        XCTAssertTrue(engine.varispeedNode?.bypass == true)
        XCTAssertEqual(engine.varispeedNode?.rate ?? -1, 1.0, accuracy: 0.0001)
        XCTAssertFalse(engine.isVarispeedActive)
    }

    // MARK: - Audiobooks and podcasts

    /// Music Haptics only runs on iPhone; elsewhere nothing that plays is eligible.
    private var playingMusicIsEligible: Bool {
        #if os(iOS)
        true
        #else
        false
        #endif
    }

    /// A player with Music Haptics turned on in its own settings. Its audio engine is never
    /// started, so nothing reaches the audio output or the Taptic Engine.
    private func makeHapticsPlayer(
        style: MusicHapticsStyle = .balanced,
        appliesReplayGain: Bool = false
    ) -> AudioPlayerService {
        let defaults = makeIsolatedDefaults()
        var seeded = PlaybackSettings()
        seeded.musicHapticsEnabled = true
        seeded.musicHapticsStyle = style
        seeded.replayGainEnabled = appliesReplayGain
        seeded.save(defaults: defaults)
        return AudioPlayerService(
            playbackSettings: PlaybackSettingsStore(
                defaults: defaults, cloudSync: CloudKVSSync(store: nil, defaults: defaults, observing: nil)
            ),
            activateAudioSession: { _ in }
        )
    }

    private func hapticsFixture(
        _ title: String,
        genre: String,
        path: String,
        id: String? = nil,
        sourceID: String = "haptics-fixture"
    ) -> Song {
        Song(
            id: id ?? "haptics-\(UUID().uuidString)",
            title: title,
            albumTitle: "\(title) Collection",
            artistName: "Marlow Vey",
            duration: 1_800,
            fileFormat: .mp3,
            filePath: path,
            sourceID: sourceID,
            genre: genre
        )
    }

    /// Lets the player's main-actor follow-ups (notification blocks, observation hops) run.
    private func settle(until condition: () -> Bool) async throws {
        for _ in 0..<100 where !condition() {
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    /// An audiobook or a podcast, however it is filed, keeps Music Haptics off, and the music
    /// after it brings them back. The item change decides the kind before haptics sync, so the
    /// engine is told in the same turn.
    func testMusicHapticsStayOffForAudiobooksAndPodcastsAcrossItemChanges() {
        let player = makeHapticsPlayer()
        defer {
            player.isPlaying = false
            player.currentSong = nil
        }
        let music = hapticsFixture("Night Harbour", genre: "Pop", path: "/Fixtures/Music/Night Harbour.mp3")
        let book = hapticsFixture("Lantern Road", genre: "Audiobook", path: "/Fixtures/Books/Lantern Road/01.m4b")
        let libraryPodcast = hapticsFixture("Tide Notes", genre: "Podcast", path: "/Fixtures/Shows/Tide Notes/01.mp3")
        let episode = hapticsFixture(
            "Harbour Hours",
            genre: PodcastPlaybackSong.genre,
            path: "/Fixtures/Downloads/harbour-hours.mp3",
            sourceID: PodcastPlaybackSong.sourceID
        )
        // A downloaded subscription episode whose own tags say music.
        let musicTaggedEpisode = hapticsFixture(
            "Quiet Ferry",
            genre: "Pop",
            path: "/Fixtures/Downloads/quiet-ferry.mp3",
            id: PodcastIdentity.episodeIDPrefix + UUID().uuidString
        )

        player.currentSong = music
        player.isPlaying = true
        XCTAssertFalse(player.currentItemIsSpokenWord)
        XCTAssertEqual(player.canRunMusicHaptics, playingMusicIsEligible)
        XCTAssertEqual(player.musicHapticsEngine.isPlaybackEligible, playingMusicIsEligible)

        let items: [(song: Song, isSpokenWord: Bool)] = [
            (book, true), (libraryPodcast, true), (episode, true), (musicTaggedEpisode, false),
        ]
        for item in items {
            player.currentSong = item.song
            XCTAssertEqual(player.currentItemIsSpokenWord, item.isSpokenWord, item.song.title)
            XCTAssertFalse(player.canRunMusicHaptics, item.song.title)
            XCTAssertFalse(player.musicHapticsEngine.isPlaybackEligible, item.song.title)

            player.currentSong = music
            XCTAssertEqual(player.canRunMusicHaptics, playingMusicIsEligible, item.song.title)
            XCTAssertEqual(player.musicHapticsEngine.isPlaybackEligible, playingMusicIsEligible, item.song.title)
        }
        XCTAssertTrue(player.playbackSettings.musicHapticsEnabled)
    }

    /// A library classification override can change the player's resolved kind without changing
    /// the track or genre. Editing genre here would also trigger a ReplayGain decoder rebuild.
    func testMusicHapticsFollowReclassificationWhilePlaying() async throws {
        let player = makeHapticsPlayer()
        defer {
            player.isPlaying = false
            player.currentSong = nil
        }
        player.currentSong = hapticsFixture("Copper Tide", genre: "Pop", path: "/Fixtures/Music/Copper Tide.mp3")
        player.isPlaying = true
        await Task.yield()
        XCTAssertFalse(player.currentItemIsSpokenWord)
        XCTAssertEqual(player.musicHapticsEngine.isPlaybackEligible, playingMusicIsEligible)

        player.currentItemIsSpokenWord = true
        try await settle { !player.musicHapticsEngine.isPlaybackEligible }
        XCTAssertTrue(player.isPlaying)
        XCTAssertFalse(player.canRunMusicHaptics)
        XCTAssertFalse(player.musicHapticsEngine.isPlaybackEligible)

        player.currentItemIsSpokenWord = false
        try await settle { player.musicHapticsEngine.isPlaybackEligible == playingMusicIsEligible }
        XCTAssertTrue(player.isPlaying)
        XCTAssertEqual(player.canRunMusicHaptics, playingMusicIsEligible)
        XCTAssertEqual(player.musicHapticsEngine.isPlaybackEligible, playingMusicIsEligible)
        XCTAssertTrue(player.playbackSettings.musicHapticsEnabled)
    }

    // MARK: - Ambient sounds

    /// Rain or white noise has no beat to follow, so Music Haptics stay off while one plays and
    /// come back with the music after it.
    func testMusicHapticsStayOffForAmbientSoundsAcrossItemChanges() throws {
        try XCTSkipUnless(SpokenWordStore.shared.separatesAmbient, "Ambient sounds are filed with music here")
        let player = makeHapticsPlayer()
        defer {
            player.isPlaying = false
            player.currentSong = nil
        }
        let music = hapticsFixture("Willow Pier", genre: "Pop", path: "/Fixtures/Music/Willow Pier.mp3")
        let rain = hapticsFixture("Slate Roof", genre: "Rain Sounds", path: "/Fixtures/Ambient/Slate Roof.m4a")

        player.currentSong = music
        player.isPlaying = true
        XCTAssertFalse(player.currentItemIsAmbient)
        XCTAssertEqual(player.musicHapticsEngine.isPlaybackEligible, playingMusicIsEligible)

        player.currentSong = rain
        XCTAssertTrue(player.currentItemIsAmbient)
        XCTAssertFalse(player.currentItemIsSpokenWord)
        XCTAssertFalse(player.canRunMusicHaptics)
        XCTAssertFalse(player.musicHapticsEngine.isPlaybackEligible)

        player.currentSong = music
        XCTAssertFalse(player.currentItemIsAmbient)
        XCTAssertEqual(player.canRunMusicHaptics, playingMusicIsEligible)
        XCTAssertEqual(player.musicHapticsEngine.isPlaybackEligible, playingMusicIsEligible)
        XCTAssertTrue(player.playbackSettings.musicHapticsEnabled)
    }

    /// Filing the playing item as an ambient sound, or back as music, turns haptics off and on
    /// without a track change.
    func testMusicHapticsFollowAmbientReclassificationWhilePlaying() async throws {
        let player = makeHapticsPlayer()
        defer {
            player.isPlaying = false
            player.currentSong = nil
        }
        player.currentSong = hapticsFixture("Fern Valley", genre: "Pop", path: "/Fixtures/Music/Fern Valley.mp3")
        player.isPlaying = true
        await Task.yield()
        XCTAssertFalse(player.currentItemIsAmbient)
        XCTAssertEqual(player.musicHapticsEngine.isPlaybackEligible, playingMusicIsEligible)

        player.currentItemIsAmbient = true
        try await settle { !player.musicHapticsEngine.isPlaybackEligible }
        XCTAssertTrue(player.isPlaying)
        XCTAssertFalse(player.canRunMusicHaptics)
        XCTAssertFalse(player.musicHapticsEngine.isPlaybackEligible)

        player.currentItemIsAmbient = false
        try await settle { player.musicHapticsEngine.isPlaybackEligible == playingMusicIsEligible }
        XCTAssertTrue(player.isPlaying)
        XCTAssertEqual(player.canRunMusicHaptics, playingMusicIsEligible)
        XCTAssertEqual(player.musicHapticsEngine.isPlaybackEligible, playingMusicIsEligible)
        XCTAssertTrue(player.playbackSettings.musicHapticsEnabled)
    }

    // MARK: - Classic style

    /// Classic is opt-in: the default stays Balanced, and a chosen Classic survives a relaunch
    /// and reaches the haptics configuration.
    func testClassicHapticsStyleIsOptInAndPersists() {
        let defaults = makeIsolatedDefaults()
        let cloudSync = CloudKVSSync(store: nil, defaults: defaults, observing: nil)
        let store = PlaybackSettingsStore(defaults: defaults, cloudSync: cloudSync)
        XCTAssertEqual(store.musicHapticsStyle, .balanced)
        XCTAssertFalse(store.musicHapticsConfiguration.style.usesClassicMapping)

        store.musicHapticsStyle = .classic
        XCTAssertEqual(store.musicHapticsConfiguration.style, .classic)

        let relaunched = PlaybackSettingsStore(defaults: defaults, cloudSync: cloudSync)
        XCTAssertEqual(relaunched.musicHapticsStyle, .classic)
        XCTAssertTrue(relaunched.musicHapticsConfiguration.style.usesClassicMapping)
    }

    /// Picking Classic changes how music feels, not what counts as music.
    func testClassicHapticsStillStayOffForAudiobooksAndPodcasts() {
        let player = makeHapticsPlayer(style: .classic)
        defer {
            player.isPlaying = false
            player.currentSong = nil
        }
        let music = hapticsFixture("Amber Quay", genre: "Pop", path: "/Fixtures/Music/Amber Quay.mp3")
        let book = hapticsFixture("Salt Meadow", genre: "Audiobook", path: "/Fixtures/Books/Salt Meadow/01.m4b")
        let episode = hapticsFixture(
            "Low Tide Talk",
            genre: PodcastPlaybackSong.genre,
            path: "/Fixtures/Downloads/low-tide-talk.mp3",
            sourceID: PodcastPlaybackSong.sourceID
        )

        player.currentSong = music
        player.isPlaying = true
        XCTAssertEqual(player.musicHapticsEngine.isPlaybackEligible, playingMusicIsEligible)
        for item in [book, episode] {
            player.currentSong = item
            XCTAssertFalse(player.canRunMusicHaptics, item.title)
            XCTAssertFalse(player.musicHapticsEngine.isPlaybackEligible, item.title)
        }
        player.currentSong = music
        XCTAssertEqual(player.musicHapticsEngine.isPlaybackEligible, playingMusicIsEligible)
        XCTAssertEqual(player.playbackSettings.musicHapticsStyle, .classic)
    }

    // MARK: - How loud the song is

    /// Quiet passages are told by the song's own loud parts. A ReplayGain tag says how loud those are.
    /// What ReplayGain and the equalizer take off the whole song is known too, so a song that is only
    /// turned down is not taken for a quiet one.
    func testMusicHapticsKnowHowLoudTheSongIsAndHowFarItIsTurnedDown() async throws {
        let player = makeHapticsPlayer(appliesReplayGain: true)
        let equalizer = player.equalizerService
        let previousPreset = equalizer.currentPreset
        let wasEqualizing = equalizer.isEnabled
        defer {
            player.currentSong = nil
            equalizer.applyPreset(previousPreset)
            equalizer.isEnabled = wasEqualizing
        }
        equalizer.isEnabled = false
        player.currentSong = hapticsFixture("Paper Boats", genre: "Pop", path: "/Fixtures/Music/Paper Boats.mp3")
        XCTAssertEqual(player.musicHapticsEngine.track, MusicHapticsTrackInfo(genreHint: .pop))

        var tagged = hapticsFixture("Heavy Weather", genre: "Pop", path: "/Fixtures/Music/Heavy Weather.mp3")
        tagged.replayGainTrackGain = -6
        player.currentSong = tagged
        XCTAssertNotNil(player.musicHapticsEngine.track.averageLevel)

        _ = await player.targetProgramVolume(
            for: tagged,
            url: URL(fileURLWithPath: "/unused.mp3"),
            allowFileRead: false,
            isDSDCarrier: false,
            directProcessorFormatUnsupported: false
        )
        try await settle { player.musicHapticsEngine.track.programVolume < 1 }
        XCTAssertEqual(player.musicHapticsEngine.track.programVolume, 0.501, accuracy: 0.001)

        equalizer.isEnabled = true
        equalizer.applyPreset(.treble)
        XCTAssertLessThan(equalizer.songLevelChangeDB, -5)
        let expected = 0.501 * Float(pow(10, equalizer.songLevelChangeDB / 20))
        try await settle { player.musicHapticsEngine.track.programVolume < 0.4 }
        XCTAssertEqual(player.musicHapticsEngine.track.programVolume, expected, accuracy: 0.002)
    }

    /// While the song before fades out underneath, its drums must not pass for the new song's.
    func testMusicHapticsKnowWhileTwoSongsBlend() async throws {
        let player = makeHapticsPlayer()
        defer {
            player.isCrossfading = false
            player.currentSong = nil
        }
        player.currentSong = hapticsFixture("Harbour Bells", genre: "Rock", path: "/Fixtures/Music/Harbour Bells.mp3")
        XCTAssertFalse(player.musicHapticsEngine.track.isBlending)

        player.isCrossfading = true
        player.currentSong = hapticsFixture("Slow Lantern", genre: "Rock", path: "/Fixtures/Music/Slow Lantern.mp3")
        XCTAssertTrue(player.musicHapticsEngine.track.isBlending)

        player.isCrossfading = false
        try await settle { !player.musicHapticsEngine.track.isBlending }
        XCTAssertFalse(player.musicHapticsEngine.track.isBlending)
    }

    /// After a pause or a seek analysis goes on where playback does. Right after a song change the player
    /// still tells the time of the song before, which must not pass for a start deep inside the new one.
    func testMusicHapticsGoOnFromThePlaybackPosition() {
        let player = makeHapticsPlayer()
        defer { player.currentSong = nil }
        player.currentSong = hapticsFixture("Paper Boats", genre: "Pop", path: "/Fixtures/Music/Paper Boats.mp3")
        player.currentTime = 187.5
        XCTAssertEqual(player.musicHapticsEngine.songPosition, 187.5)

        player.currentSong = hapticsFixture("Heavy Weather", genre: "Pop", path: "/Fixtures/Music/Heavy Weather.mp3")
        XCTAssertEqual(player.musicHapticsEngine.songPosition, 0)
        player.currentTime = 0.4
        XCTAssertEqual(player.musicHapticsEngine.songPosition, 0.4)
    }

    #if os(iOS)
    /// Every pause, seek and return to the foreground starts a new analysis. It goes on with what was
    /// heard of the song, and only another song starts from nothing.
    func testRuntimeBoxKeepsTheSongsLoudnessUntilAnotherSongStarts() {
        let analyzer = MusicHapticsAnalyzer(fftSize: 2048)
        let step = 2 * Double.pi * 70 / 48_000
        let tone = (0..<2048).map { Float(0.6 * sin(step * Double($0))) }
        let configuration = MusicHapticsConfiguration(isEnabled: true)
        _ = analyzer.analyzeWindow(tone, sampleRate: 48_000, deltaTime: 0.01, configuration: configuration)
        let heard = analyzer.songLoudness
        XCTAssertNotEqual(heard, MusicHapticsSongLoudness())

        let box = MusicHapticsRuntimeBox()
        box.startSong(id: "paper-boats")
        let first = box.takeSnapshot()
        XCTAssertTrue(first.needsReset)
        XCTAssertEqual(first.songLoudness, MusicHapticsSongLoudness())
        box.updateSongLoudness(heard, generation: first.songGeneration)

        box.requestReset(at: 40)
        // The worker that was just stopped may still hand in what it heard before the seek.
        box.updateSongLoudness(heard, generation: first.songGeneration)
        let resumed = box.takeSnapshot()
        XCTAssertTrue(resumed.needsReset)
        XCTAssertEqual(resumed.songLoudness, heard.resumed(at: 40))
        XCTAssertNotEqual(resumed.songLoudness, heard)
        XCTAssertEqual(box.takeSnapshot().songLoudness, resumed.songLoudness)

        // The same for the previous song's loudness after the next one has started.
        box.startSong(id: "heavy-weather")
        box.updateSongLoudness(heard, generation: resumed.songGeneration)
        let next = box.takeSnapshot()
        XCTAssertTrue(next.needsReset)
        XCTAssertEqual(next.songLoudness, MusicHapticsSongLoudness())
    }

    /// Moving between Classic and the other styles restarts analysis and drops the old mapping's
    /// scheduled taps once, in the same snapshot that carries the new style. Other changes don't.
    func testRuntimeBoxRestartsAnalysisOnlyWhenTheMappingChanges() {
        let box = MusicHapticsRuntimeBox()
        _ = box.takeSnapshot()

        box.setConfiguration(MusicHapticsConfiguration(isEnabled: true, intensity: 0.8, style: .balanced))
        box.setConfiguration(MusicHapticsConfiguration(isEnabled: true, intensity: 0.6, style: .immersive))
        let otherStyle = box.takeSnapshot()
        XCTAssertFalse(otherStyle.needsReset)
        XCTAssertFalse(otherStyle.switchedMapping)

        box.setConfiguration(MusicHapticsConfiguration(isEnabled: true, intensity: 0.6, style: .classic))
        let intoClassic = box.takeSnapshot()
        XCTAssertEqual(intoClassic.configuration.style, .classic)
        XCTAssertTrue(intoClassic.needsReset)
        XCTAssertTrue(intoClassic.switchedMapping)
        let settled = box.takeSnapshot()
        XCTAssertFalse(settled.needsReset)
        XCTAssertFalse(settled.switchedMapping)

        // A track's genre hint or a new intensity keeps the current mapping running.
        box.setConfiguration(
            MusicHapticsConfiguration(isEnabled: true, intensity: 0.9, style: .classic, genreHint: .rockHipHop)
        )
        XCTAssertFalse(box.takeSnapshot().needsReset)

        box.setConfiguration(MusicHapticsConfiguration(isEnabled: true, intensity: 0.9, style: .subtle))
        let outOfClassic = box.takeSnapshot()
        XCTAssertTrue(outOfClassic.needsReset)
        XCTAssertTrue(outOfClassic.switchedMapping)

        // A seek or track change restarts analysis without counting as a mapping switch.
        box.requestReset(at: 12)
        let seek = box.takeSnapshot()
        XCTAssertTrue(seek.needsReset)
        XCTAssertFalse(seek.switchedMapping)
    }
    #endif
}
