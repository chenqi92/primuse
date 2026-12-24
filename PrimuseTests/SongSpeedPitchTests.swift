@preconcurrency import AVFoundation
import MediaPlayer
import PrimuseKit
import SwiftUI
import XCTest
@testable import Primuse

/// 「只用于这首歌」(REQ-495):打开了开关的歌按自己的速度与升降调放,别的歌还是通用的那一档;
/// 前后两首不一样时,前一首放完才换,不能连着放也不能叠着放。按歌名认出来的值中途变了,引擎、锁屏和界面一起变。
@MainActor
final class SongSpeedPitchTests: XCTestCase {
    private var cleanups: [() -> Void] = []

    override func tearDown() async throws {
        for cleanup in cleanups.reversed() { cleanup() }
        cleanups.removeAll()
        try await super.tearDown()
    }

    // MARK: - Fixtures

    private func song(
        _ id: String,
        title: String? = nil,
        duration: TimeInterval = 240,
        genre: String? = nil,
        sourceID: String = "local-source"
    ) -> Song {
        Song(
            id: id, title: title ?? "Song \(id)", albumTitle: "Night Harbour", artistName: "Quiet Band",
            duration: duration, fileFormat: .flac, filePath: "/music/\(id).flac", sourceID: sourceID, genre: genre
        )
    }

    /// A file no one has read the tags of yet: named after the file, without an artist; its length may be unknown.
    private func unread(_ id: String, named name: String = "01", duration: TimeInterval = 0) -> Song {
        Song(
            id: id, title: name, duration: duration,
            fileFormat: .flac, filePath: "/\(id)/\(name).flac", sourceID: "local-source"
        )
    }

    private func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("song-speed-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        cleanups.append { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    private func makeSettings() throws -> PlaybackSettingsStore {
        let suite = "song-speed-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        cleanups.append { defaults.removePersistentDomain(forName: suite) }
        let settings = PlaybackSettingsStore(
            defaults: defaults, cloudSync: CloudKVSSync(store: nil, defaults: defaults, observing: nil)
        )
        settings.outputMode = .effects
        settings.gaplessEnabled = true
        settings.crossfadeEnabled = false
        settings.replayGainEnabled = false
        settings.skipLeadingSilenceEnabled = false
        settings.skipTrailingSilenceEnabled = false
        settings.prewarmQueueCount = 0
        settings.audioCacheEnabled = false
        return settings
    }

    private func makeStore(in directory: URL) -> SongSpeedPitchStore {
        let store = SongSpeedPitchStore(storeURL: directory.appendingPathComponent("song_speed_pitch.json"))
        // Writes now instead of half a second later, when the folder is gone.
        cleanups.append { store.saveNow() }
        return store
    }

    private func makeLibrary(_ songs: [Song]) async throws -> MusicLibrary {
        let library = closingAtTeardown(MusicLibrary(storageDirectory: try makeDirectory().appendingPathComponent("library")))
        await library.addSongsAndWaitForCatalog(songs)
        for song in songs { XCTAssertNotNil(library.storedSong(id: song.id), "The fixture library is not ready.") }
        return library
    }

    /// A player with `songs` queued and the first one selected; it never starts audio.
    private func makePlayer(
        _ songs: [Song], library: MusicLibrary? = nil
    ) throws -> (player: AudioPlayerService, store: SongSpeedPitchStore) {
        let directory = try makeDirectory()
        let store = makeStore(in: directory)
        let modes = ListeningPlayModeStore.shared.ledger
        let player = AudioPlayerService(
            library: library,
            playbackSettings: try makeSettings(),
            playbackSessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json")),
            mediaRemote: TestMediaRemoteClient(),
            activateAudioSession: { _ in XCTFail("These tests must not start audio") }
        )
        player.transitionBoundary.songSpeedPitch.storeOverride = store
        let persistence = player.playbackSessionPersistence
        cleanups.append {
            player.persistPlaybackSession(flushImmediately: true)
            XCTAssertNil(persistence.drain().failureDescription)
            ListeningPlayModeStore.shared.update { $0 = modes }
        }
        player.setQueue(songs, startAt: 0)
        player.isApplyingListeningPlayMode = true
        player.shuffleEnabled = false
        player.repeatMode = .off
        player.isApplyingListeningPlayMode = false
        player.currentSong = songs.first
        return (player, store)
    }

    /// What the controls show, what the lock screen is told and what the engine does are one and the same.
    private func assertPlays(
        _ player: AudioPlayerService, at rate: Float, cents: Float = 0, _ message: String = "",
        file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertEqual(player.speedPitch.playbackRate, rate, "Shown. \(message)", file: file, line: line)
        XCTAssertEqual(player.requestedPlaybackRate, rate, "Published. \(message)", file: file, line: line)
        XCTAssertEqual(player.audioEngine.playbackRate, rate, "Heard. \(message)", file: file, line: line)
        XCTAssertEqual(player.audioEngine.userPitchCents, cents, "Heard. \(message)", file: file, line: line)
    }

    private func settle(within seconds: Double = 2, until condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition(), Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    // MARK: - Which numbers a song plays with

    func testOnlyTheChosenSongPlaysAtItsOwnSpeedAndKey() async throws {
        let plain = song("plain"), chosen = song("chosen")
        let (player, store) = try makePlayer([plain, chosen])
        player.playbackSettings.playbackRate = 1.1
        try await settle { player.audioEngine.playbackRate == 1.1 }
        store.set(MusicSpeedPitch(independentRate: 1.25, pitchSemitones: 2), for: chosen)

        XCTAssertEqual(player.requestedPlaybackRate(for: plain), 1.1)
        XCTAssertEqual(player.requestedPitchSemitones(for: plain), 0)
        XCTAssertEqual(player.requestedPlaybackRate(for: chosen), 1.25)
        XCTAssertEqual(player.requestedPitchSemitones(for: chosen), 2)
        XCTAssertEqual(player.audioEngine.playbackRate, 1.1, "The song playing now is not touched.")

        player.currentSong = chosen
        XCTAssertEqual(player.audioEngine.playbackRate, 1.25)
        XCTAssertEqual(player.audioEngine.userPitchCents, 200)
        player.playbackSettings.playbackRate = 0.75
        XCTAssertEqual(player.requestedPlaybackRate, 1.25, "The general speed does not reach this song.")

        player.currentSong = plain
        XCTAssertEqual(player.audioEngine.playbackRate, 0.75, "The next song is back at the general speed by itself.")
        XCTAssertEqual(player.audioEngine.userPitchCents, 0)
    }

    func testSpeedLinkedToKeyStaysWithTheSongToo() async throws {
        let chosen = song("chosen"), plain = song("plain")
        let (player, _) = try makePlayer([chosen, plain])
        player.speedPitch.isOnlyForThisSong = true
        player.speedPitch.setVarispeed(speedPercent: 75)
        try await settle { player.audioEngine.varispeedEnabled }

        XCTAssertEqual(player.speedPitch.speedPitchMode, .varispeed)
        XCTAssertEqual(player.speedPitch.varispeedRate, 0.75)
        XCTAssertTrue(player.isVarispeedEffective)
        XCTAssertTrue(player.audioEngine.varispeedEnabled)
        XCTAssertTrue(player.audioEngine.graphIncludesVarispeedUnit)
        XCTAssertEqual(player.playbackSettings.speedPitchMode, .independent, "The general setting keeps its own way.")
        XCTAssertFalse(player.isVarispeedEffective(for: plain))

        player.currentSong = plain
        XCTAssertFalse(player.audioEngine.varispeedEnabled)
        XCTAssertFalse(player.audioEngine.graphIncludesVarispeedUnit)
        XCTAssertEqual(player.audioEngine.playbackRate, 1)
    }

    func testBooksPodcastsRadioAndAppleMusicKeepTheirOwnRules() throws {
        let book = song("book", genre: "Audiobook")
        let (player, store) = try makePlayer([song("a")])
        for (label, item) in [
            ("audiobook", book),
            ("podcast", song("episode", sourceID: PodcastPlaybackSong.sourceID)),
            ("radio", song(RadioStation.playbackSongIDPrefix + "fixture")),
            ("Apple Music", song("catalogue", sourceID: AppleMusicLibraryService.systemSourceID)),
        ] {
            XCTAssertFalse(SongSpeedPitchAvailability.supports(item), label)
        }
        XCTAssertTrue(SongSpeedPitchAvailability.supports(song("a")))

        // Another device may file the same title as music and send its numbers along.
        store.set(MusicSpeedPitch(independentRate: 2), for: book)
        XCTAssertNil(player.ownSpeedPitch(for: book))
        XCTAssertEqual(player.requestedPlaybackRate(for: book), player.playbackSettings.spokenWordPlaybackRate)
    }

    func testWhileCastingTheNumbersWaitForThisDevice() throws {
        let chosen = song("chosen")
        let (player, store) = try makePlayer([chosen])
        store.set(MusicSpeedPitch(independentRate: 1.5, pitchSemitones: 2), for: chosen)
        XCTAssertEqual(player.requestedPlaybackRate, 1.5)

        player.castingRenderer = RemoteRenderer(
            udn: "speaker", friendlyName: "Speaker", host: "localhost",
            location: try XCTUnwrap(URL(string: "http://localhost/renderer")), lastSeen: Date()
        )
        defer { player.castingRenderer = nil }
        XCTAssertEqual(player.requestedPlaybackRate, 1)
        XCTAssertEqual(player.requestedPitchSemitones, 0)
        XCTAssertTrue(player.speedPitch.isOnlyForThisSong, "The switch still shows what was chosen.")
        XCTAssertEqual(SongSpeedPitchText.note(player), String(localized: "song_speed_pitch_unavailable_casting"))
        XCTAssertNotNil(SongSpeedPitchText.unavailableMessage(.casting))

        player.castingRenderer = nil
        XCTAssertEqual(player.requestedPlaybackRate, 1.5)
        XCTAssertEqual(player.requestedPitchSemitones, 2)
    }

    /// 串烧里每首只放一段,手上那份的长度是那一段的:整首多长问曲库,照样认得出是哪首,也不会认成同名的另一个录音。
    func testAMedleySliceIsKnownByTheLengthOfItsWholeSong() async throws {
        let whole = song("here", title: "Paper Lanterns"), stranger = song("stranger", title: "Harbour Light", duration: 200)
        let (player, store) = try makePlayer([song("a")], library: try await makeLibrary([whole, stranger]))
        // Saved on another device, under that device's ids.
        store.set(MusicSpeedPitch(independentRate: 1.25), for: song("elsewhere", title: "Paper Lanterns"))
        store.set(MusicSpeedPitch(independentRate: 1.5), for: song("live", title: "Harbour Light", duration: 320))
        func slice(of song: Song) -> Song {
            var slice = song
            slice.cueStartTime = 79
            slice.cueEndTime = 124
            slice.duration = 45
            return slice
        }
        player.medleySongIDs = [whole.id, stranger.id]
        defer { player.medleySongIDs = [] }

        player.currentSong = slice(of: whole)
        assertPlays(player, at: 1.25)
        player.currentSong = slice(of: stranger)
        assertPlays(player, at: 1, "Another recording with the same name stays out of it.")
    }

    // MARK: - Found by name

    /// 没读过标签的歌,歌名就是文件名、没有艺人:各个文件夹里的「01」不是同一首。
    func testUnreadFilesThatShareANameDoNotShareASpeed() throws {
        let other = unread("second")
        let (player, store) = try makePlayer([other, song("plain")])
        store.set(MusicSpeedPitch(independentRate: 1.25), for: unread("first", duration: 240))
        assertPlays(player, at: 1)
        player.applyResolvedDuration(187, toSongID: other.id)
        assertPlays(player, at: 1, "Its length only confirms that it is another song.")
    }

    func testSwitchingOffASongOfUnknownLengthLeavesItsNamesakeAlone() throws {
        let pinned = unread("first", duration: 240), other = unread("second")
        let (player, store) = try makePlayer([other])
        store.set(MusicSpeedPitch(independentRate: 1.25), for: pinned)
        player.speedPitch.isOnlyForThisSong = true
        player.speedPitch.playbackRate = 1.5
        XCTAssertEqual(store.value(for: other)?.rate, 1.5)

        player.speedPitch.isOnlyForThisSong = false
        XCTAssertNil(store.value(for: other))
        XCTAssertEqual(store.value(for: pinned)?.rate, 1.25)
        XCTAssertEqual(store.listed.map(\.id), [pinned.id])
    }

    /// 长度放着放着才知道,或者原来是估的、解出来不一样:认不认得出跟着变,引擎不能还停在原来的速度上。
    func testTheEngineFollowsWhenTheDecodersLengthDecidesWhichSongItIs() throws {
        let playing = unread("here")
        let (player, store) = try makePlayer([playing, song("plain")])
        store.set(MusicSpeedPitch(independentRate: 1.25, pitchSemitones: 2), for: unread("elsewhere", duration: 240))
        assertPlays(player, at: 1)

        player.applyResolvedDuration(240.4, toSongID: playing.id)
        assertPlays(player, at: 1.25, cents: 200)
        XCTAssertTrue(player.speedPitch.isOnlyForThisSong)

        player.applyResolvedDuration(187, toSongID: playing.id)
        assertPlays(player, at: 1)
        XCTAssertFalse(player.speedPitch.isOnlyForThisSong)
    }

    func testTheEngineFollowsWhenTagsAreReadWhileTheSongPlays() throws {
        let playing = unread("here", named: "paper-lanterns")
        let (player, store) = try makePlayer([playing, song("plain")])
        store.set(MusicSpeedPitch(mode: .varispeed, varispeedRate: 0.75), for: song("elsewhere", title: "Paper Lanterns"))
        assertPlays(player, at: 1)

        player.syncSongMetadata(song("here", title: "Paper Lanterns"))
        assertPlays(player, at: 0.75)
        XCTAssertTrue(player.audioEngine.varispeedEnabled)

        player.syncSongMetadata(song("here", title: "Harbour Light"))
        assertPlays(player, at: 1)
        XCTAssertFalse(player.audioEngine.varispeedEnabled)
    }

    /// 队列里的那份可能是标签还没读到时排进去的,曲库后来才知道它是哪首歌。
    func testASongQueuedBeforeItsTagsWereReadIsKnownByWhatTheLibraryLearned() async throws {
        let first = song("first"), stale = unread("here", named: "paper-lanterns")
        let library = try await makeLibrary([first, song("here", title: "Paper Lanterns")])
        let (player, store) = try makePlayer([first, stale], library: library)
        let settings = player.playbackSettings.snapshot()
        XCTAssertEqual(player.continuousTransitionPlan(settings: settings), .seamless)

        store.set(MusicSpeedPitch(independentRate: 1.25), for: song("elsewhere", title: "Paper Lanterns"))
        XCTAssertEqual(player.continuousTransitionPlan(settings: settings), .restart)
        XCTAssertFalse(player.crossfadeSuitsBoundary(into: stale))
        assertPlays(player, at: 1)
        player.currentSong = stale
        assertPlays(player, at: 1.25)
    }

    func testTheNextSongsLengthSettlesHowTheTwoAreJoined() throws {
        let next = unread("next")
        let (player, store) = try makePlayer([song("first"), next])
        let settings = player.playbackSettings.snapshot()
        store.set(MusicSpeedPitch(independentRate: 1.25), for: unread("elsewhere", duration: 240))
        XCTAssertEqual(player.continuousTransitionPlan(settings: settings), .seamless)
        player.applyResolvedDuration(240, toSongID: next.id)
        XCTAssertEqual(player.continuousTransitionPlan(settings: settings), .restart)
        assertPlays(player, at: 1, "The song playing now is not touched.")
    }

    /// 淡入淡出时两首共用一个变速单元:上一首还听得见,就先都不变。
    func testNothingChangesWhileThePreviousSongIsStillFadingOut() async throws {
        let playing = unread("here", named: "paper-lanterns")
        let (player, store) = try makePlayer([playing, song("plain")])
        store.set(MusicSpeedPitch(independentRate: 1.25), for: song("elsewhere", title: "Paper Lanterns"))
        player.committedCrossfade = .init(
            attemptID: UUID(), playID: UUID(), song: playing, url: URL(fileURLWithPath: playing.filePath),
            decoderKind: .native, outgoingPlayID: UUID(), programVolume: 1
        )
        player.syncSongMetadata(song("here", title: "Paper Lanterns"))
        assertPlays(player, at: 1, "The song fading out would change with it.")

        player.committedCrossfade = nil
        try await settle { player.audioEngine.playbackRate == 1.25 }
        assertPlays(player, at: 1.25)
    }

    /// 标签读到之前打开开关的歌,那时只知道文件名:读到以后别的设备也要认得出它。
    func testASongPinnedBeforeItsTagsWereReadIsKnownElsewhereOnceTheyAre() async throws {
        let (player, store) = try makePlayer([unread("here", named: "paper-lanterns")])
        player.speedPitch.isOnlyForThisSong = true
        player.speedPitch.playbackRate = 1.25
        let there = song("there", title: "Paper Lanterns")
        XCTAssertNil(store.value(for: there))

        player.syncSongMetadata(song("here", title: "Paper Lanterns"))
        XCTAssertEqual(store.value(for: there)?.rate, 1.25)
        XCTAssertEqual(store.listed.map(\.record.title), ["Paper Lanterns"])
        try await settle { player.audioEngine.playbackRate == 1.25 }
        assertPlays(player, at: 1.25)
    }

    // MARK: - The switch

    func testTheSwitchKeepsWhatIsShownForThisSongAndGivesTheOthersTheirSpeedBack() async throws {
        let first = song("first"), second = song("second")
        let (player, store) = try makePlayer([first, second])
        // Speed first, switch second: the general setting has already moved along.
        player.speedPitch.playbackRate = 1.25
        player.speedPitch.pitchSemitones = -2
        XCTAssertEqual(player.playbackSettings.playbackRate, 1.25)
        XCTAssertTrue(store.isEmpty, "Without the switch nothing is remembered for the song.")
        XCTAssertFalse(player.speedPitch.isOnlyForThisSong)

        player.speedPitch.isOnlyForThisSong = true
        XCTAssertEqual(store.value(for: first), MusicSpeedPitch(independentRate: 1.25, pitchSemitones: -2))
        XCTAssertEqual(player.playbackSettings.playbackRate, 1)
        XCTAssertEqual(player.playbackSettings.pitchSemitones, 0)
        XCTAssertEqual(player.requestedPlaybackRate, 1.25)
        XCTAssertEqual(player.requestedPlaybackRate(for: second), 1)

        // From here on the same controls move the song's own numbers.
        player.speedPitch.playbackRate = 1.5
        player.speedPitch.pitchSemitones = 1
        XCTAssertEqual(store.value(for: first), MusicSpeedPitch(independentRate: 1.5, pitchSemitones: 1))
        XCTAssertEqual(player.playbackSettings.playbackRate, 1)
        try await settle { player.audioEngine.playbackRate == 1.5 }
        XCTAssertEqual(player.audioEngine.playbackRate, 1.5)

        player.speedPitch.isOnlyForThisSong = false
        XCTAssertNil(store.value(for: first))
        XCTAssertEqual(player.requestedPlaybackRate, 1)
        try await settle { player.audioEngine.playbackRate == 1 }
        XCTAssertEqual(player.audioEngine.playbackRate, 1)
        XCTAssertEqual(player.audioEngine.userPitchCents, 0)

        player.speedPitch.isOnlyForThisSong = true
        XCTAssertEqual(player.speedPitch.playbackRate, 1.5, "Back on, the song has its numbers again.")
        XCTAssertEqual(player.playbackSettings.playbackRate, 1)
    }

    /// 在设置里改的是给所有歌的:之后给一首打开开关,不能把它退回去。
    func testASpeedSetInSettingsStaysWhenASongGetsItsOwn() throws {
        let chosen = song("chosen")
        let (player, store) = try makePlayer([chosen, song("other")])
        player.playbackSettings.playbackRate = 1.5
        player.speedPitch.isOnlyForThisSong = true
        XCTAssertEqual(store.value(for: chosen)?.rate, 1.5)
        XCTAssertEqual(player.playbackSettings.playbackRate, 1.5)
        player.speedPitch.playbackRate = 1
        XCTAssertEqual(player.requestedPlaybackRate, 1)
        XCTAssertEqual(player.playbackSettings.playbackRate, 1.5)
    }

    func testResetClearsOnlyTheSongsOwnNumbers() throws {
        let chosen = song("chosen")
        let (player, store) = try makePlayer([chosen])
        player.playbackSettings.playbackRate = 1.1
        store.set(MusicSpeedPitch(independentRate: 1.5, pitchSemitones: 3), for: chosen)
        player.speedPitch.resetActiveSpeedAndPitch()
        XCTAssertEqual(store.value(for: chosen), MusicSpeedPitch(), "Normal speed, still only for this song.")
        XCTAssertTrue(player.speedPitch.isOnlyForThisSong)
        XCTAssertEqual(player.playbackSettings.playbackRate, 1.1)
    }

    // MARK: - A speed asked for by name

    /// 「用 1.5 倍速播放这首」:它有自己的值就记给它自己,不去动通用的那一档。
    func testASpeedAskedForWithOneSongGoesToThatSong() throws {
        let chosen = song("chosen"), plain = song("plain")
        let (player, store) = try makePlayer([song("now")])
        store.set(MusicSpeedPitch(independentRate: 1.25, pitchSemitones: 2), for: chosen)

        player.setSpeed(1.5, requestedFor: [chosen])
        XCTAssertEqual(store.value(for: chosen), MusicSpeedPitch(independentRate: 1.5, pitchSemitones: 2))
        XCTAssertEqual(player.playbackSettings.playbackRate, 1, "The other songs were not asked about.")

        player.setSpeed(0.75, requestedFor: [plain])
        XCTAssertEqual(player.playbackSettings.playbackRate, 0.75, "This one follows the general speed.")
        XCTAssertNil(store.value(for: plain))
        XCTAssertEqual(store.value(for: chosen)?.rate, 1.5)
    }

    func testASpeedAskedForWithSeveralSongsIsTheGeneralOne() throws {
        let chosen = song("chosen"), plain = song("plain")
        let (player, store) = try makePlayer([song("now")])
        store.set(MusicSpeedPitch(independentRate: 1.25), for: chosen)

        player.setSpeed(1.5, requestedFor: [chosen, plain])
        XCTAssertEqual(player.requestedPlaybackRate(for: plain), 1.5)
        XCTAssertEqual(player.requestedPlaybackRate(for: chosen), 1.25, "An album does not undo what was set for one of its songs.")
        player.setSpeed(1.1, requestedFor: [])
        XCTAssertEqual(player.playbackSettings.playbackRate, 1.1, "A playlist or the whole library.")
    }

    func testASpeedAskedForWhileCarryingOnIsTheOneOnTheSpeedKey() throws {
        let chosen = song("chosen")
        let (player, store) = try makePlayer([chosen, song("other")])
        player.setSpeed(1.5, requestedFor: [chosen])
        XCTAssertEqual(player.playbackSettings.playbackRate, 1.5)
        XCTAssertTrue(store.isEmpty)

        player.speedPitch.isOnlyForThisSong = true
        XCTAssertEqual(player.playbackSettings.playbackRate, 1, "As after moving the speed in the player.")
        player.setSpeed(0.75, requestedFor: [chosen])
        XCTAssertEqual(store.value(for: chosen)?.rate, 0.75)
        XCTAssertEqual(player.playbackSettings.playbackRate, 1)
    }

    // MARK: - Between two songs

    func testSongsHeardAtDifferentSpeedsAreNeitherJoinedNorBlended() throws {
        let first = song("first"), second = song("second")
        let (player, store) = try makePlayer([first, second])
        let settings = player.playbackSettings.snapshot()
        XCTAssertEqual(player.continuousTransitionPlan(settings: settings), .seamless)
        XCTAssertTrue(player.crossfadeSuitsBoundary(into: second))

        store.set(MusicSpeedPitch(independentRate: 1.25), for: second)
        XCTAssertEqual(player.continuousTransitionPlan(settings: settings), .restart)
        XCTAssertFalse(player.crossfadeSuitsBoundary(into: second))

        // Heard the same, they are joined as before, whether both carry the numbers or one of them is general.
        store.set(MusicSpeedPitch(independentRate: 1.25), for: first)
        XCTAssertEqual(player.continuousTransitionPlan(settings: settings), .seamless)
        XCTAssertTrue(player.crossfadeSuitsBoundary(into: second))
        store.remove(for: first)
        player.playbackSettings.playbackRate = 1.25
        XCTAssertEqual(player.continuousTransitionPlan(settings: settings), .seamless)

        store.set(MusicSpeedPitch(independentRate: 1.25, pitchSemitones: 1), for: second)
        XCTAssertEqual(player.continuousTransitionPlan(settings: settings), .restart, "Another key counts as well.")

        // High Fidelity Direct changes neither, so nothing stands between the songs there.
        player.playbackSettings.outputMode = .highFidelity
        XCTAssertTrue(player.speedAndPitchCarryOver(into: second))
    }

    func testRepeatingOneSongWithItsOwnSpeedStillLoopsWithoutAGap() throws {
        let chosen = song("chosen")
        let (player, store) = try makePlayer([chosen, song("other")])
        store.set(MusicSpeedPitch(independentRate: 0.75), for: chosen)
        player.repeatMode = .one
        XCTAssertEqual(player.continuousTransitionPlan(settings: player.playbackSettings.snapshot()), .seamless)
    }

    func testASavedTransitionWaitsUntilBothSongsAreHeardAlike() throws {
        let first = song("first"), second = song("second")
        let (player, store) = try makePlayer([first, second])
        let transitions = SavedSongTransitionStore(storeURL: try makeDirectory().appendingPathComponent("saved.json"))
        cleanups.append { transitions.saveNow() }
        transitions.save(SavedSongTransition(blendStart: 220, blendLength: 8), from: first, to: second)
        player.transitionBoundary.savedTransitionStoreOverride = transitions
        player.playbackSettings.crossfadeEnabled = true
        let settings = player.playbackSettings.snapshot()
        XCTAssertNotNil(player.savedTransition(from: first, to: second, settings: settings))

        store.set(MusicSpeedPitch(independentRate: 1.25), for: second)
        XCTAssertNil(player.savedTransition(from: first, to: second, settings: settings))
        store.remove(for: second)
        XCTAssertNotNil(player.savedTransition(from: first, to: second, settings: settings), "It was kept, not deleted.")
    }

    // MARK: - Real playback

    /// Starts `songs` on a player of its own, silently, and waits until the first one is heard.
    private func startPlaying(
        _ songs: [Song], store: SongSpeedPitchStore, in directory: URL
    ) async throws -> (player: AudioPlayerService, remote: TestMediaRemoteClient) {
        _ = AppServices.shared
        await Task.yield()
        let historyWasSuspended = PlayHistoryStore.shared.isRecordingSuspended
        let scrobbleWasSuspended = ScrobbleService.shared.isSuspended
        let modes = ListeningPlayModeStore.shared.ledger
        PlayHistoryStore.shared.isRecordingSuspended = true
        ScrobbleService.shared.isSuspended = true
        cleanups.append {
            PlayHistoryStore.shared.isRecordingSuspended = historyWasSuspended
            ScrobbleService.shared.isSuspended = scrobbleWasSuspended
            ListeningPlayModeStore.shared.update { $0 = modes }
        }
        let opening = try XCTUnwrap(songs.first)
        let remote = TestMediaRemoteClient()
        let player = AudioPlayerService(
            playbackSettings: try makeSettings(),
            playbackSessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json")),
            mediaRemote: remote
        )
        cleanups.append { player.stop() }
        await Task.yield()
        player.transitionBoundary.songSpeedPitch.storeOverride = store
        player.playbackMetadataSourceType = { _ in .local }
        player.audioEngine.setVolume(0, persist: false)
        player.setQueue(songs)
        player.shuffleEnabled = false
        player.repeatMode = .off
        await player.play(song: opening)
        try await settle(within: 20) { player.audioEngine.isActuallyPlaying && !player.isLoading }
        XCTAssertTrue(player.audioEngine.isActuallyPlaying, "The first song never started.")
        return (player, remote)
    }

    private func tone(_ name: String, seconds: Double, in directory: URL) throws -> Song {
        let url = directory.appendingPathComponent(name).appendingPathExtension("wav")
        let sampleRate = 44_100.0
        let file = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
        ])
        let frames = Int(seconds * sampleRate)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(
            pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(frames)
        ))
        buffer.frameLength = AVAudioFrameCount(frames)
        let samples = try XCTUnwrap(buffer.floatChannelData)
        let step = 2 * Double.pi * 440 / sampleRate
        for frame in 0..<frames { samples[0][frame] = Float(sin(step * Double(frame)) * 0.2) }
        try file.write(from: buffer)
        return Song(
            id: name, title: "Song \(name)", artistName: "Quiet Band", duration: seconds,
            fileFormat: .wav, filePath: url.path, sourceID: "song-speed-fixture"
        )
    }

    /// Follows the first song to its end and returns every speed the engine had while it was the current one.
    private func speedsUntilTheNextSong(_ player: AudioPlayerService, from first: Song, to second: Song) async throws -> Set<Float> {
        var speeds = Set<Float>()
        try await settle(within: 30) {
            if player.currentSong?.id == first.id { speeds.insert(player.audioEngine.playbackRate) }
            return player.currentSong?.id == second.id
        }
        XCTAssertEqual(player.currentSong?.id, second.id, "The next song never took over.")
        return speeds
    }

    func testTheNewSpeedStartsWithTheNextSongAndIsPublishedWithIt() async throws {
        #if targetEnvironment(simulator)
        let directory = try makeDirectory()
        let store = makeStore(in: directory)
        let first = try tone("outgoing", seconds: 4, in: directory)
        let second = try tone("incoming", seconds: 12, in: directory)
        store.set(MusicSpeedPitch(independentRate: 1.5, pitchSemitones: 2), for: second)
        let (player, remote) = try await startPlaying([first, second], store: store, in: directory)
        let firstPlayID = player.playID

        let speeds = try await speedsUntilTheNextSong(player, from: first, to: second)
        XCTAssertEqual(speeds, [1], "The outgoing song keeps its own speed to its last note.")
        XCTAssertNotEqual(player.playID, firstPlayID, "The next song starts afresh, not queued behind the old one.")
        XCTAssertNil(player.committedCrossfade)

        try await settle(within: 20) { player.audioEngine.isActuallyPlaying && !player.isLoading }
        XCTAssertEqual(player.audioEngine.playbackRate, 1.5)
        XCTAssertEqual(player.audioEngine.timePitchProcessor?.spectralNode.rate ?? 0, 1.5, accuracy: 0.0001)
        XCTAssertEqual(player.audioEngine.userPitchCents, 200)
        func publishedRate() -> Double {
            remote.nowPlayingInfo?[MPNowPlayingInfoPropertyPlaybackRate] as? Double ?? 0
        }
        try await settle(within: 5) { publishedRate() > 0 }
        XCTAssertEqual(publishedRate(), 1.5, accuracy: 0.001, "The lock screen runs its clock at this song's speed.")
        #else
        throw XCTSkip("Plays real audio; runs on the simulator.")
        #endif
    }

    func testAChangeMadeAfterTheNextSongWasQueuedStillWaitsForIt() async throws {
        #if targetEnvironment(simulator)
        let directory = try makeDirectory()
        let store = makeStore(in: directory)
        let first = try tone("outgoing", seconds: 7, in: directory)
        let second = try tone("incoming", seconds: 12, in: directory)
        let (player, _) = try await startPlaying([first, second], store: store, in: directory)
        func nextIsQueued() -> Bool { player.gaplessPreparationTransition?.prepared?.hasScheduledBuffers == true }
        try await settle(within: 5) { nextIsQueued() && player.currentTime > 1 }
        XCTAssertTrue(nextIsQueued(), "Nothing differs yet, so the next song waits right behind this one.")

        store.set(MusicSpeedPitch(independentRate: 1.5), for: second)
        try await settle(within: 10) { !nextIsQueued() && player.audioEngine.isActuallyPlaying && !player.isLoading }
        XCTAssertFalse(nextIsQueued(), "Its opening must not come out at this song's speed.")
        XCTAssertEqual(player.currentSong?.id, first.id, "This song plays on from where it was.")
        XCTAssertGreaterThan(player.currentTime, 0.9)

        let speeds = try await speedsUntilTheNextSong(player, from: first, to: second)
        XCTAssertEqual(speeds, [1])
        XCTAssertEqual(player.audioEngine.playbackRate, 1.5)
        #else
        throw XCTSkip("Plays real audio; runs on the simulator.")
        #endif
    }

    /// 下一首正往这首后面排时才解出长度、才知道它有自己的速度:要放掉重来,不能让它的开头先用这首的速度响一下。
    func testALengthFoundWhileTheNextSongIsBeingQueuedKeepsItFromBeingJoined() async throws {
        #if targetEnvironment(simulator)
        let directory = try makeDirectory()
        let store = makeStore(in: directory)
        let first = try tone("outgoing", seconds: 6, in: directory)
        var second = try tone("incoming", seconds: 12, in: directory)
        second.artistName = nil
        second.duration = 0
        store.set(MusicSpeedPitch(independentRate: 1.5), for: unread("elsewhere", named: second.title, duration: 12))
        let (player, _) = try await startPlaying([first, second], store: store, in: directory)
        let firstPlayID = player.playID

        let speeds = try await speedsUntilTheNextSong(player, from: first, to: second)
        XCTAssertEqual(speeds, [1])
        XCTAssertNotEqual(player.playID, firstPlayID, "The next song starts afresh, not queued behind the old one.")
        XCTAssertEqual(player.audioEngine.playbackRate, 1.5)
        #else
        throw XCTSkip("Plays real audio; runs on the simulator.")
        #endif
    }

    // MARK: - What is remembered

    func testRememberedSongsSurviveARelaunchAndAreFoundUnderAnotherID() throws {
        let url = try makeDirectory().appendingPathComponent("song_speed_pitch.json")
        let store = SongSpeedPitchStore(storeURL: url)
        let value = MusicSpeedPitch(mode: .varispeed, varispeedRate: 0.75)
        store.set(value, for: song("phone", title: "Paper Lanterns"))
        store.saveNow()

        let reopened = SongSpeedPitchStore(storeURL: url)
        XCTAssertEqual(reopened.value(for: song("phone", title: "Paper Lanterns")), value)
        XCTAssertEqual(reopened.value(for: song("mac", title: "paper  lanterns", duration: 241)), value)
        XCTAssertNil(reopened.value(for: song("live", title: "Paper Lanterns", duration: 320)), "Another recording")
        XCTAssertNil(reopened.value(for: song("mac", title: "Harbour Light")), "The same id after its title was changed")

        // The song may have left the library: the list still names it and can put it back.
        XCTAssertEqual(reopened.listed.map(\.record.title), ["Paper Lanterns"])
        reopened.remove(try XCTUnwrap(reopened.listed.first))
        XCTAssertTrue(reopened.listed.isEmpty)
        XCTAssertNil(reopened.value(for: song("phone", title: "Paper Lanterns")))
        XCTAssertNil(reopened.value(for: song("mac", title: "paper  lanterns", duration: 241)))
        reopened.saveNow()
        XCTAssertTrue(SongSpeedPitchStore(storeURL: url).listed.isEmpty)
    }

    func testAnUnreadableFileStartsEmpty() throws {
        let url = try makeDirectory().appendingPathComponent("song_speed_pitch.json")
        try Data("not json".utf8).write(to: url)
        let store = SongSpeedPitchStore(storeURL: url)
        XCTAssertTrue(store.isEmpty)
        XCTAssertNil(store.value(for: song("a")))
    }

    func testTheGeneralSettingCanBeReadAndPutBackWhole() throws {
        let settings = try makeSettings()
        settings.playbackRate = 1.25
        settings.pitchSemitones = 3
        settings.setVarispeed(speedPercent: 75)
        let linked = settings.musicSpeedPitch
        XCTAssertEqual(linked, MusicSpeedPitch(mode: .varispeed, independentRate: 1.25, pitchSemitones: 3, varispeedRate: 0.75))

        settings.musicSpeedPitch = MusicSpeedPitch()
        XCTAssertEqual(settings.speedPitchMode, .independent)
        XCTAssertEqual(settings.playbackRate, 1)
        XCTAssertEqual(settings.pitchSemitones, 0)

        settings.musicSpeedPitch = linked
        XCTAssertEqual(settings.playbackRate, 0.75)
        settings.setSpeedPitchMode(.independent)
        XCTAssertEqual(settings.playbackRate, 1.25, "The separate speed came back with it.")
        XCTAssertEqual(settings.pitchSemitones, 3)
    }

    // MARK: - What is shown

    func testAChosenSongSaysSoNextToItsSpeed() throws {
        let chosen = song("chosen"), plain = song("plain")
        let (player, store) = try makePlayer([plain, chosen])
        XCTAssertEqual(SongSpeedPitchText.rowValue("1×", player), "1×")
        store.set(MusicSpeedPitch(independentRate: 1.25, pitchSemitones: 2), for: chosen)
        player.currentSong = chosen
        let shown = SongSpeedPitchText.rowValue("1.25×", player)
        XCTAssertTrue(shown.hasPrefix("1.25×"))
        XCTAssertGreaterThan(shown.count, "1.25×".count)

        let summary = SongSpeedPitchText.summary(MusicSpeedPitch(independentRate: 1.25, pitchSemitones: 2))
        XCTAssertTrue(summary.contains("1.25×") && summary.contains("+2"), summary)
        let linked = SongSpeedPitchText.summary(MusicSpeedPitch(mode: .varispeed, varispeedRate: 1.25))
        XCTAssertTrue(linked.contains("+25%"), linked)
    }

    func testTheSpeedRowInTheMenuSaysWhenTheSpeedIsOnlyThisSongs() {
        let name = String(localized: "playback_rate"), badge = String(localized: "song_speed_pitch_badge")
        XCTAssertEqual(SongSpeedPitchText.speedRowTitle(rate: 1, isOnlyForThisSong: false), name)
        let general = SongSpeedPitchText.speedRowTitle(rate: 1.25, isOnlyForThisSong: false)
        XCTAssertTrue(general.contains("1.25") && !general.contains(badge), general)
        let own = SongSpeedPitchText.speedRowTitle(rate: 1.25, isOnlyForThisSong: true)
        XCTAssertTrue(own.contains("1.25") && own.hasSuffix(badge), own)
        let atNormalSpeed = SongSpeedPitchText.speedRowTitle(rate: 1, isOnlyForThisSong: true)
        XCTAssertTrue(atNormalSpeed.contains("1.00") && atNormalSpeed.hasSuffix(badge), atNormalSpeed)
    }

    /// 钉在原速的歌,速度键和平常一样不亮,靠旁边的小图钉看得出来。
    func testTheSpeedKeyWearsAPinForASongWithItsOwnNumbers() throws {
        let plain = song("plain"), pinned = song("pinned")
        let (player, store) = try makePlayer([plain, pinned])
        store.set(MusicSpeedPitch(), for: pinned)
        func showsPin() throws -> Bool {
            let side = 44
            let renderer = ImageRenderer(content: ZStack {
                Color.clear
                SongSpeedPitchKeyMark(
                    player: player, style: .bar,
                    appearance: NowPlayingAppearance(colorScheme: .dark, contrast: .standard), accent: .white
                )
            }.frame(width: CGFloat(side), height: CGFloat(side)))
            renderer.scale = 1
            let image = try XCTUnwrap(renderer.cgImage)
            var pixels = [UInt8](repeating: 0, count: side * side * 4)
            try pixels.withUnsafeMutableBytes { buffer in
                let context = try XCTUnwrap(CGContext(
                    data: buffer.baseAddress, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                ))
                context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
            }
            return stride(from: 3, to: pixels.count, by: 4).contains { pixels[$0] > 0 }
        }
        XCTAssertFalse(try showsPin())
        player.currentSong = pinned
        XCTAssertTrue(try showsPin())
    }

    func testTheListOfRememberedSongsIsFoundInSettings() {
        let id = "playback.songSpeedPitch"
        XCTAssertEqual(SettingsCatalog.byID[id]?.page, .playback)
        for term in ["固定倍速", "speed"] {
            XCTAssertTrue(SettingsCatalog.search(term).contains { $0.id == id }, term)
        }
    }
}
