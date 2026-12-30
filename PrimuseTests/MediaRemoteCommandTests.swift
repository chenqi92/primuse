import CoreGraphics
import Foundation
import ImageIO
import MediaPlayer
import Observation
import os
import PrimuseKit
import UniformTypeIdentifiers
import XCTest
@testable import Primuse

@MainActor
final class TestMediaRemoteClient: MediaRemoteControlling {
    var nowPlayingInfo: [String: Any]? {
        didSet {
            if nowPlayingInfo != nil {
                nowPlayingInfoPublishCount += 1
            }
        }
    }
    var playbackState: MPNowPlayingPlaybackState = .unknown
    private(set) var nowPlayingInfoPublishCount = 0
    private(set) var availability: AudioPlayerService.RemoteCommandAvailability?
    private(set) var availabilityApplyCount = 0
    private(set) var supportedPlaybackRates: [Float] = []
    private(set) var skipForwardInterval: Int?
    private(set) var skipBackwardInterval: Int?
    private(set) var registeredTargetCount = 0
    private(set) var removeAllTargetsCallCount = 0

    var pauseHandler: (@MainActor () -> MPRemoteCommandHandlerStatus)?
    var skipBackwardHandler: (@MainActor (TimeInterval?) -> MPRemoteCommandHandlerStatus)?
    var skipForwardHandler: (@MainActor (TimeInterval?) -> MPRemoteCommandHandlerStatus)?
    var shuffleHandler: (@MainActor (MPShuffleType) -> MPRemoteCommandHandlerStatus)?
    var repeatHandler: (@MainActor (MPRepeatType) -> MPRemoteCommandHandlerStatus)?
    var playbackRateHandler: (@MainActor (Float) -> MPRemoteCommandHandlerStatus)?
    var likeHandler: (@MainActor (Bool) -> MPRemoteCommandHandlerStatus)?

    func setSupportedPlaybackRates(_ rates: [Float]) {
        supportedPlaybackRates = rates
    }

    func setSkipIntervals(forward: Int, backward: Int) {
        skipForwardInterval = forward
        skipBackwardInterval = backward
    }

    func applyCommandAvailability(_ availability: AudioPlayerService.RemoteCommandAvailability) {
        self.availability = availability
        availabilityApplyCount += 1
        if availability.changePlaybackRate, supportedPlaybackRates.isEmpty {
            supportedPlaybackRates = RemoteCommandTransportPolicy.supportedPlaybackRates
        }
    }

    func registerPlayTarget(_ handler: @escaping @MainActor () -> MPRemoteCommandHandlerStatus) {
        registeredTargetCount += 1
    }

    func registerPauseTarget(_ handler: @escaping @MainActor () -> MPRemoteCommandHandlerStatus) {
        pauseHandler = handler
        registeredTargetCount += 1
    }

    func registerTogglePlayPauseTarget(_ handler: @escaping @MainActor () -> MPRemoteCommandHandlerStatus) {
        registeredTargetCount += 1
    }

    func registerNextTrackTarget(_ handler: @escaping @MainActor () -> MPRemoteCommandHandlerStatus) {
        registeredTargetCount += 1
    }

    func registerPreviousTrackTarget(_ handler: @escaping @MainActor () -> MPRemoteCommandHandlerStatus) {
        registeredTargetCount += 1
    }

    func registerChangePlaybackPositionTarget(_ handler: @escaping @MainActor (TimeInterval) -> MPRemoteCommandHandlerStatus) {
        registeredTargetCount += 1
    }

    func registerLikeTarget(_ handler: @escaping @MainActor (Bool) -> MPRemoteCommandHandlerStatus) {
        likeHandler = handler
        registeredTargetCount += 1
    }

    func registerChangeShuffleModeTarget(_ handler: @escaping @MainActor (MPShuffleType) -> MPRemoteCommandHandlerStatus) {
        shuffleHandler = handler
        registeredTargetCount += 1
    }

    func registerChangeRepeatModeTarget(_ handler: @escaping @MainActor (MPRepeatType) -> MPRemoteCommandHandlerStatus) {
        repeatHandler = handler
        registeredTargetCount += 1
    }

    func registerChangePlaybackRateTarget(_ handler: @escaping @MainActor (Float) -> MPRemoteCommandHandlerStatus) {
        playbackRateHandler = handler
        registeredTargetCount += 1
    }

    func registerSkipForwardTarget(_ handler: @escaping @MainActor (TimeInterval?) -> MPRemoteCommandHandlerStatus) {
        skipForwardHandler = handler
        registeredTargetCount += 1
    }

    func registerSkipBackwardTarget(_ handler: @escaping @MainActor (TimeInterval?) -> MPRemoteCommandHandlerStatus) {
        skipBackwardHandler = handler
        registeredTargetCount += 1
    }

    func removeAllTargets() {
        removeAllTargetsCallCount += 1
        registeredTargetCount = 0
        pauseHandler = nil
        skipForwardHandler = nil
        skipBackwardHandler = nil
        shuffleHandler = nil
        repeatHandler = nil
        playbackRateHandler = nil
        likeHandler = nil
    }
}

@MainActor
final class MediaRemoteCommandTests: XCTestCase {
    private var cleanups: [() -> Void] = []

    override func tearDown() async throws {
        for cleanup in cleanups.reversed() { cleanup() }
        cleanups.removeAll()
        try await super.tearDown()
    }

    private func makeDefaults() throws -> UserDefaults {
        let suite = "mediaremote-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        cleanups.append { defaults.removePersistentDomain(forName: suite) }
        return defaults
    }

    private func makeDirectory() -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("mediaremote-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        cleanups.append { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    private func makePlayer(
        library: MusicLibrary? = nil
    ) throws -> (player: AudioPlayerService, mediaRemote: TestMediaRemoteClient) {
        let directory = makeDirectory()
        let defaults = try makeDefaults()
        let settings = PlaybackSettingsStore(
            defaults: defaults,
            cloudSync: CloudKVSSync(store: nil, defaults: defaults, observing: nil)
        )
        let mediaRemote = TestMediaRemoteClient()
        let player = AudioPlayerService(
            library: library,
            playbackSettings: settings,
            playbackSessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json")),
            mediaRemote: mediaRemote,
            activateAudioSession: { _ in XCTFail("MediaRemote tests must not activate audio") }
        )
        let modes = ListeningPlayModeStore.shared.ledger
        let persistence = player.playbackSessionPersistence
        cleanups.append {
            player.currentSong = nil
            player.stop()
            player.mediaRemote.removeAllTargets()
            player.persistPlaybackSession(flushImmediately: true)
            XCTAssertNil(persistence.drain().failureDescription)
            ListeningPlayModeStore.shared.update { $0 = modes }
        }
        return (player, mediaRemote)
    }

    private func makeSong(_ id: String = UUID().uuidString, genre: String? = nil) -> Song {
        Song(
            id: id,
            title: "Track \(id)",
            albumTitle: "Album",
            artistName: "Artist",
            duration: 240,
            fileFormat: .flac,
            filePath: "/music/\(id).flac",
            sourceID: "local-source",
            genre: genre
        )
    }

    func testResumingLocalSeekKeepsCurrentSongAndDurationWithoutRepublishingThem() throws {
        let (player, _) = try makePlayer()
        let song = makeSong()
        player.currentSong = song
        player.duration = 241
        let changed = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking {
            _ = player.currentSong
            _ = player.duration
        } onChange: {
            changed.withLock { $0 = true }
        }

        player.seek(to: 83, startPlaying: true, isRecovery: true)
        player.seekTask?.cancel()
        XCTAssertFalse(changed.withLock { $0 })
        XCTAssertEqual(player.currentSong?.id, song.id)
        XCTAssertEqual(player.duration, 241)
        XCTAssertEqual(player.currentTime, 83)
        XCTAssertEqual(player.pendingLocalSeek?.startsPlayback, true)
    }

    func testPlayPauseIntentsRespectPlaybackThatStartedDuringColdRestore() async throws {
        let bridge = PrimuseIntentBridge.shared
        let original = (bridge.hasLoadedPlayback, bridge.restorePlaybackSession, bridge.playIfStopped, bridge.togglePlayPause)
        defer {
            (bridge.hasLoadedPlayback, bridge.restorePlaybackSession, bridge.playIfStopped, bridge.togglePlayPause) = original
        }

        enum State { case empty, paused, loading, playing }
        let commands: [@MainActor () async throws -> Void] = [
            { _ = try await PrimusePlayPauseIntent().perform() },
            { _ = try await PrimusePlaybackControlIntent(action: .toggle).perform() },
        ]
        for toggle in commands {
            for result in [State.playing, .loading, .paused, .empty] {
                var state = State.empty
                bridge.hasLoadedPlayback = { state != .empty }
                bridge.restorePlaybackSession = {
                    if state == .empty { state = result }
                    return state != .empty
                }
                bridge.playIfStopped = { if state == .paused { state = .playing } }
                bridge.togglePlayPause = {
                    switch state {
                    case .playing: state = .paused
                    case .paused: state = .playing
                    case .empty, .loading: XCTFail("Unexpected toggle during \(state)")
                    }
                }

                try await toggle()
                XCTAssertEqual(state, result == .paused ? .playing : result, "After restoring \(result)")
                if result == .playing {
                    try await toggle()
                    XCTAssertEqual(state, .paused, "A new press during playback must still pause immediately")
                }
            }
        }
    }

    func testPlayPlaylistAndArtistIntentsPassTheShuffleSwitchWhichIsOffByDefault() async throws {
        let bridge = PrimuseIntentBridge.shared
        let original = (bridge.playPlaylist, bridge.playArtist)
        defer { (bridge.playPlaylist, bridge.playArtist) = original }
        var requests: [String] = []
        bridge.playPlaylist = { name, shuffled in
            requests.append("playlist \(name) \(shuffled)")
            return name
        }
        bridge.playArtist = { name, shuffled in
            requests.append("artist \(name) \(shuffled)")
            return name
        }

        let playlist = PrimusePlayPlaylistIntent()
        playlist.name = " Evening Drive "
        _ = try await playlist.perform()
        playlist.shuffle = true
        _ = try await playlist.perform()
        let artist = PrimusePlayArtistIntent()
        artist.name = "Ada"
        _ = try await artist.perform()
        artist.shuffle = true
        _ = try await artist.perform()

        XCTAssertEqual(requests, [
            "playlist Evening Drive false", "playlist Evening Drive true", "artist Ada false", "artist Ada true",
        ])
    }

    func testPauseLogIdentifiesTheCallingControlAfterAutoplay() async throws {
        let (player, _) = try makePlayer()
        player.currentSong = makeSong()
        player.playbackSessionRestoreLifecycle.didPersistCurrentSession()
        XCTAssertTrue(player.takeRestoredSessionAutoplayDecision(enabled: true, isForeground: true))
        player.isSystemAudioPlaybackActive = true
        player.isPlaying = true

        let marker = UUID().uuidString
        plog(marker)
        let line = #line + 1
        player.togglePlayPause()
        XCTAssertFalse(player.isPlaying)
        let log = String(decoding: await FileLogger.shared.tailData(maxBytes: 32_768), as: UTF8.self)
        let start = try XCTUnwrap(log.range(of: marker)?.upperBound)
        XCTAssertTrue(log[start...].contains("pause() FROM=MediaRemoteCommandTests.swift:\(line) "))
    }

    #if os(iOS)
    func testCarPlayMusicKitClockTracksNativePlaybackAndStopsOnPause() throws {
        let (player, remote) = try makePlayer()
        let request = UUID(), entry = UUID()
        var song = makeSong()
        song.sourceID = AppleMusicLibraryService.systemSourceID
        player.currentSong = song
        player.duration = song.duration
        player.activeAppleMusicRequestID = request
        defer { player.activeAppleMusicRequestID = nil }
        func sample(_ time: Double, at uptime: Double, published: Bool = false, entryID: UUID? = nil) {
            player.currentTime = time
            if published { player.updateNowPlayingInfo() }
            player.synchronizeCarPlayMusicClock(
                requestID: request, entryID: entryID ?? entry, snapshotPublished: published, uptime: uptime
            )
        }
        func elapsed() -> Double? {
            (remote.nowPlayingInfo?[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? NSNumber)?.doubleValue
        }
        func progress() -> Float? {
            remote.nowPlayingInfo?[MPNowPlayingInfoPropertyPlaybackProgress] as? Float
        }
        NotificationCenter.default.post(name: .primuseCarPlaySceneDidConnect, object: nil)
        defer { NotificationCenter.default.post(name: .primuseCarPlaySceneDidDisconnect, object: nil) }
        sample(31, at: 0, published: true)
        sample(46, at: 1)
        XCTAssertEqual(elapsed(), 46)
        XCTAssertEqual(remote.nowPlayingInfo?[MPNowPlayingInfoPropertyPlaybackRate] as? Double, 0)
        XCTAssertEqual(progress(), Float(46.0 / 240.0))

        player.isPlaying = true
        sample(46, at: 2, published: true)
        // 原生播放器接管时最后送到车机的仍是暂停快照。
        remote.nowPlayingInfo?[MPNowPlayingInfoPropertyPlaybackRate] = 0.0
        remote.playbackState = .paused
        sample(46.5, at: 2.5)
        XCTAssertEqual(elapsed(), 46.5)
        XCTAssertEqual(remote.nowPlayingInfo?[MPNowPlayingInfoPropertyPlaybackRate] as? Double, 1)
        XCTAssertEqual(progress(), Float(46.5 / 240.0))
        XCTAssertEqual(remote.availability?.togglePlayPause, true)
        let count = remote.nowPlayingInfoPublishCount
        let commands = remote.availabilityApplyCount
        for tick in 1...40 {
            sample(46.5 + Double(tick) / 2, at: 2.5 + Double(tick) / 2)
        }
        XCTAssertEqual(elapsed(), 66.5)
        XCTAssertEqual(progress(), Float(66.5 / 240.0))
        XCTAssertEqual(remote.nowPlayingInfoPublishCount, count + 20)
        XCTAssertEqual(remote.availabilityApplyCount, commands)
        sample(36.5, at: 23)
        XCTAssertEqual(elapsed(), 36.5)
        player.isPlaying = false
        sample(36.7, at: 23.2, published: true)
        XCTAssertEqual(progress(), Float(36.7 / 240.0))
        XCTAssertEqual(remote.nowPlayingInfo?[MPNowPlayingInfoPropertyPlaybackRate] as? Double, 0)
        let paused = remote.nowPlayingInfoPublishCount
        sample(36.7, at: 43.2)
        player.synchronizeCarPlayMusicClock(requestID: UUID(), entryID: UUID(), snapshotPublished: false, uptime: 44)
        XCTAssertEqual(remote.nowPlayingInfoPublishCount, paused)
        XCTAssertEqual(elapsed(), 36.7)
        sample(0, at: 45, entryID: UUID())
        XCTAssertEqual(elapsed(), 0)
        XCTAssertEqual(progress(), 0)

        NotificationCenter.default.post(name: .primuseCarPlaySceneDidDisconnect, object: nil)
        XCTAssertNil(progress())
        XCTAssertEqual(remote.availability?.play, true)
        XCTAssertEqual(remote.availability?.pause, true)
        let detachedCount = remote.nowPlayingInfoPublishCount
        sample(44, at: 50)
        XCTAssertEqual(remote.nowPlayingInfoPublishCount, detachedCount)
    }

    func testCarPlayFirstSnapshotUsesVehicleCommandsAndRestoredClockBeforeReturningToTheScene() async throws {
        let (player, remote) = try makePlayer()
        let settings = CarPlaySettingsStore.shared
        let original = settings.configuration
        defer {
            NotificationCenter.default.post(name: .primuseCarPlaySceneDidDisconnect, object: nil)
            settings.configuration = original
        }
        player.playbackSettings.musicLockScreenUsesSkip = false
        settings.configuration.musicTransport.backward = .track
        settings.configuration.musicTransport.forward = .skip(15)
        player.stagePausedHandoff(song: makeSong(), at: 56)
        XCTAssertEqual(remote.availability?.nextTrack, true)
        NotificationCenter.default.post(name: .primuseCarPlaySceneDidConnect, object: nil)
        XCTAssertTrue(player.isCarPlayConnected)
        XCTAssertEqual(remote.registeredTargetCount, 12)
        let initialRegistrations = remote.removeAllTargetsCallCount
        XCTAssertEqual(remote.availability?.previousTrack, true)
        XCTAssertEqual(remote.availability?.nextTrack, false)
        XCTAssertEqual(remote.availability?.skipForward, true)
        XCTAssertEqual(remote.skipForwardInterval, 15)
        XCTAssertEqual(remote.nowPlayingInfo?[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? Double, 56)
        XCTAssertEqual(remote.nowPlayingInfo?[MPNowPlayingInfoPropertyPlaybackRate] as? Double, 0)
        await Task.yield()
        XCTAssertEqual(remote.removeAllTargetsCallCount, initialRegistrations)
        XCTAssertEqual(remote.availability?.skipForward, true)
        NotificationCenter.default.post(name: .primuseCarPlaySceneDidDisconnect, object: nil)
        XCTAssertFalse(player.isCarPlayConnected)
        XCTAssertEqual(remote.availability?.nextTrack, true)
        XCTAssertEqual(remote.availability?.skipForward, false)
    }

    func testCarPlaySideButtonsUpdateWhilePausedAndRestorePhoneCommandsOnDisconnect() async throws {
        let (player, remote) = try makePlayer()
        let settings = CarPlaySettingsStore.shared
        let original = settings.configuration
        let book = makeSong(genre: "Audiobook")
        defer {
            player.seekTask?.cancel()
            settings.configuration = original
            if player.isCarPlayConnected {
                NotificationCenter.default.post(name: .primuseCarPlaySceneDidDisconnect, object: nil)
            }
            SpokenWordStore.shared.clearPosition(forSongID: book.id)
        }
        func waitForUpdate(_ condition: () -> Bool) async throws {
            for _ in 0..<100 {
                if condition() { return }
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTFail("Timed out waiting for remote controls")
        }

        var layout = CarPlayLayoutConfiguration()
        layout.musicTransport.forward = .skip(45)
        layout.audiobookTransport.backward = .skip(15)
        layout.audiobookTransport.forward = .chapter
        settings.configuration = layout
        player.playbackSettings.musicLockScreenUsesSkip = false
        player.playbackSettings.spokenWordLockScreenUsesChapters = false
        player.playbackSettings.spokenWordSkipBackwardSeconds = 10
        player.playbackSettings.spokenWordSkipForwardSeconds = 15
        player.currentSong = makeSong()
        player.duration = 240
        player.updateNowPlayingInfo()
        try await waitForUpdate { remote.registeredTargetCount > 0 }
        XCTAssertEqual(remote.availability?.nextTrack, true)
        XCTAssertEqual(remote.availability?.skipForward, false)

        NotificationCenter.default.post(name: .primuseCarPlaySceneDidConnect, object: nil)
        try await waitForUpdate { remote.skipForwardInterval == 45 }
        XCTAssertEqual(remote.availability?.previousTrack, true)
        XCTAssertEqual(remote.availability?.skipBackward, false)
        XCTAssertEqual(remote.availability?.nextTrack, false)
        XCTAssertEqual(remote.availability?.skipForward, true)
        XCTAssertEqual(remote.availability?.togglePlayPause, true)
        player.currentTime = 20
        XCTAssertEqual(remote.skipForwardHandler?(nil), .success)
        player.seekTask?.cancel()
        XCTAssertEqual(player.currentTime, 65)

        let applied = remote.availabilityApplyCount
        player.refreshCarPlayNowPlayingInfo()
        XCTAssertEqual(remote.availabilityApplyCount, applied + 1)
        XCTAssertEqual(player.handleRemoteNextTrackCommand(), .success)
        player.seekTask?.cancel()
        XCTAssertEqual(player.currentTime, 110)

        player.currentSong = book
        player.duration = 240
        player.spokenWordChapters = [MediaChapter(startTime: 0, title: "A"), MediaChapter(startTime: 120, title: "B")]
        player.currentTime = 90
        player.refreshCurrentChapter()
        player.updateNowPlayingInfo()
        XCTAssertEqual(remote.availability?.previousTrack, false)
        XCTAssertEqual(remote.availability?.skipBackward, true)
        XCTAssertEqual(remote.availability?.nextTrack, true)
        XCTAssertEqual(remote.availability?.skipForward, false)
        XCTAssertEqual(remote.skipBackwardInterval, 15)
        settings.configuration.audiobookTransport.backward = .skip(30)
        try await waitForUpdate { remote.skipBackwardInterval == 30 }
        XCTAssertEqual(remote.skipBackwardHandler?(15), .success)
        player.seekTask?.cancel()
        XCTAssertEqual(player.currentTime, 60)
        XCTAssertEqual(player.handleRemotePreviousTrackCommand(), .success)
        player.seekTask?.cancel()
        XCTAssertEqual(player.currentTime, 30)
        XCTAssertFalse(player.isPlaying)
        XCTAssertEqual(player.handleRemoteNextTrackCommand(), .success)
        player.seekTask?.cancel()
        XCTAssertEqual(player.currentTime, 120)
        XCTAssertEqual(remote.availability?.nextTrack, false)

        // 同一文件里还有上一章，但没有上一集。
        settings.configuration.audiobookTransport.backward = .track
        try await waitForUpdate { remote.availability?.skipBackward == false }
        XCTAssertEqual(remote.availability?.previousTrack, false)
        XCTAssertEqual(player.handleRemotePreviousTrackCommand(), .noSuchContent)
        settings.configuration.audiobookTransport.backward = .chapter
        try await waitForUpdate { remote.availability?.previousTrack == true }
        XCTAssertEqual(player.handleRemotePreviousTrackCommand(), .success)
        player.seekTask?.cancel()
        XCTAssertEqual(player.currentTime, 0)

        NotificationCenter.default.post(name: .primuseCarPlaySceneDidDisconnect, object: nil)
        try await waitForUpdate { !player.isCarPlayConnected }
        XCTAssertEqual(remote.availability?.skipForward, true)
        XCTAssertEqual(remote.availability?.skipBackward, true)
        XCTAssertEqual(remote.availability?.previousTrack, false)
        XCTAssertEqual(remote.availability?.nextTrack, false)
        XCTAssertEqual(remote.skipBackwardInterval, 10)
        XCTAssertEqual(remote.skipForwardInterval, 15)
    }

    func testCarPlayPodcastControlsRespectQueueBoundariesAndRestorePhoneIntervals() async throws {
        let (player, remote) = try makePlayer()
        let settings = CarPlaySettingsStore.shared
        let old = settings.configuration
        defer {
            settings.configuration = old
            NotificationCenter.default.post(name: .primuseCarPlaySceneDidDisconnect, object: nil)
        }
        var layout = CarPlayLayoutConfiguration()
        layout.podcastTransport.backward = .track
        layout.podcastTransport.forward = .skip(45)
        settings.configuration = layout
        let episodes = [makeSong(genre: "Podcast"), makeSong(genre: "Podcast"), makeSong()]
        player.setQueue(episodes, startAt: 0)
        player.currentSong = episodes[0]
        player.currentItemIsSpokenWord = true
        player.playbackSettings.spokenWordSkipBackwardSeconds = 10
        player.playbackSettings.spokenWordSkipForwardSeconds = 15
        player.updateNowPlayingInfo()
        NotificationCenter.default.post(name: .primuseCarPlaySceneDidConnect, object: nil)
        for _ in 0..<100 where remote.skipForwardInterval != 45 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(remote.skipForwardInterval, 45)
        XCTAssertEqual(remote.availability?.skipBackward, false)
        XCTAssertEqual(remote.availability?.previousTrack, false)
        XCTAssertEqual(player.handleRemotePreviousTrackCommand(), .noSuchContent)
        player.currentIndex = 1
        player.currentSong = episodes[1]
        settings.configuration.podcastTransport.forward = .track
        player.updateNowPlayingInfo()
        XCTAssertEqual(remote.availability?.previousTrack, true)
        XCTAssertEqual(remote.availability?.nextTrack, false)
        XCTAssertEqual(player.handleRemoteNextTrackCommand(), .noSuchContent)
        NotificationCenter.default.post(name: .primuseCarPlaySceneDidDisconnect, object: nil)
        for _ in 0..<100 where player.isCarPlayConnected { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(remote.skipBackwardInterval, 10)
        XCTAssertEqual(remote.skipForwardInterval, 15)
    }

    func testSceneChangesReplaceTrackMetadataAndKeepRadioFreeOfSeekTimes() async throws {
        let (player, remote) = try makePlayer()
        let tracks = [makeSong("first"), makeSong("second")]
        player.setQueue(tracks, startAt: 0)
        player.currentSong = tracks[0]
        player.updateNowPlayingInfo()
        player.handleAppWillResignActive()
        player.currentIndex = 1
        player.currentSong = tracks[1]
        player.handleAppDidBecomeActive()
        XCTAssertEqual(remote.nowPlayingInfo?[MPNowPlayingInfoPropertyPlaybackQueueIndex] as? Int, 1)
        XCTAssertEqual(remote.nowPlayingInfo?[MPMediaItemPropertyTitle] as? String, tracks[1].title)
        XCTAssertNotNil(remote.nowPlayingInfo?[MPNowPlayingInfoPropertyElapsedPlaybackTime])

        let station = RadioStation(id: "station", name: "Talk FM", streamURL: "https://radio.example.com/talk.aac", streamFormat: .aac)
        player.playbackKind = .liveRadio
        player.currentRadioStation = station
        player.currentSong = station.playbackSong
        player.updateNowPlayingInfo()
        player.handleAppWillResignActive()
        player.handleAppDidBecomeActive()
        XCTAssertEqual(remote.nowPlayingInfo?[MPNowPlayingInfoPropertyIsLiveStream] as? Bool, true)
        XCTAssertNil(remote.nowPlayingInfo?[MPMediaItemPropertyPlaybackDuration])
        XCTAssertNil(remote.nowPlayingInfo?[MPNowPlayingInfoPropertyElapsedPlaybackTime])
        let persistence = player.playbackSessionPersistence
        _ = await Task.detached { persistence.drain() }.value
    }
    #endif

    func testShuffleAndRepeatCommandsSyncAvailabilityWithoutRepublishingNowPlayingInfo() async throws {
        let (player, mediaRemote) = try makePlayer()
        try await Task.sleep(for: .milliseconds(30))
        let tracks = [makeSong("a"), makeSong("b")]
        player.setQueue(tracks, startAt: 0)
        player.currentSong = tracks[0]
        player.currentItemIsSpokenWord = false
        player.updateNowPlayingInfo()

        XCTAssertEqual(mediaRemote.availability?.changeShuffleMode, true)
        XCTAssertEqual(mediaRemote.availability?.changeRepeatMode, true)
        let publishCountBefore = mediaRemote.nowPlayingInfoPublishCount

        XCTAssertEqual(player.handleRemoteChangeShuffleModeCommand(.items), .success)
        XCTAssertTrue(player.shuffleEnabled)
        XCTAssertEqual(mediaRemote.availability?.shuffleType, .items)

        XCTAssertEqual(player.handleRemoteChangeShuffleModeCommand(.off), .success)
        XCTAssertFalse(player.shuffleEnabled)
        XCTAssertEqual(mediaRemote.availability?.shuffleType, .off)

        XCTAssertEqual(player.handleRemoteChangeRepeatModeCommand(.one), .success)
        XCTAssertEqual(player.repeatMode, .one)
        XCTAssertEqual(mediaRemote.availability?.repeatType, .one)

        XCTAssertEqual(player.handleRemoteChangeRepeatModeCommand(.all), .success)
        XCTAssertEqual(player.repeatMode, .all)
        XCTAssertEqual(mediaRemote.availability?.repeatType, .all)

        XCTAssertEqual(player.handleRemoteChangeRepeatModeCommand(.off), .success)
        XCTAssertEqual(player.repeatMode, .off)
        XCTAssertEqual(mediaRemote.availability?.repeatType, .off)

        XCTAssertEqual(mediaRemote.nowPlayingInfoPublishCount, publishCountBefore)
    }

    func testSetQueueModeSwitchUpdatesAvailabilityWithoutPublishingStaleSongAndIndex() async throws {
        let (player, mediaRemote) = try makePlayer()
        try await Task.sleep(for: .milliseconds(30))
        let music = makeSong("music-old")
        player.setQueue([music], startAt: 0)
        player.currentSong = music
        player.shuffleEnabled = true
        player.updateNowPlayingInfo()

        XCTAssertEqual(mediaRemote.nowPlayingInfo?[MPMediaItemPropertyTitle] as? String, music.title)
        XCTAssertEqual(mediaRemote.nowPlayingInfo?[MPNowPlayingInfoPropertyPlaybackQueueIndex] as? Int, 0)
        let publishCountBefore = mediaRemote.nowPlayingInfoPublishCount

        let chapter1 = makeSong("book-1", genre: "Audiobook")
        let chapter2 = makeSong("book-2", genre: "Audiobook")
        player.setQueue([chapter1, chapter2], startAt: 1)

        XCTAssertFalse(player.shuffleEnabled)
        XCTAssertEqual(mediaRemote.availability?.shuffleType, .off)
        XCTAssertEqual(mediaRemote.nowPlayingInfoPublishCount, publishCountBefore)
        XCTAssertEqual(mediaRemote.nowPlayingInfo?[MPNowPlayingInfoPropertyPlaybackQueueIndex] as? Int, 0)
    }

    func testNoOpRemoteShuffleAndRepeatLeaveEachTrackStopAndLedgerUntouched() async throws {
        let (player, mediaRemote) = try makePlayer()
        try await Task.sleep(for: .milliseconds(30))
        let tracks = [makeSong("car-a"), makeSong("car-b")]
        player.setQueue(tracks, startAt: 0)
        player.currentSong = tracks[0]
        player.shuffleEnabled = false
        player.repeatMode = .off
        player.eachTrackStop = .stay
        player.updateNowPlayingInfo()

        let ledgerBefore = ListeningPlayModeStore.shared.ledger
        let publishCountBefore = mediaRemote.nowPlayingInfoPublishCount

        XCTAssertEqual(player.handleRemoteChangeShuffleModeCommand(.off), .success)
        XCTAssertEqual(player.eachTrackStop, .stay)
        XCTAssertEqual(ListeningPlayModeStore.shared.ledger, ledgerBefore)
        XCTAssertEqual(mediaRemote.nowPlayingInfoPublishCount, publishCountBefore)

        XCTAssertEqual(player.handleRemoteChangeRepeatModeCommand(.off), .success)
        XCTAssertEqual(player.eachTrackStop, .stay)
        XCTAssertEqual(ListeningPlayModeStore.shared.ledger, ledgerBefore)
        XCTAssertEqual(mediaRemote.nowPlayingInfoPublishCount, publishCountBefore)

        XCTAssertEqual(player.handleRemoteChangeRepeatModeCommand(.all), .success)
        XCTAssertNil(player.eachTrackStop)
        XCTAssertEqual(player.repeatMode, .all)
        XCTAssertEqual(mediaRemote.availability?.repeatType, .all)
    }

    func testPlaybackRateCommandIsSpokenWordOnlyAndExcludesSystemAudio() async throws {
        let (player, mediaRemote) = try makePlayer()
        try await Task.sleep(for: .milliseconds(30))
        let song = makeSong("rate-music")
        player.setQueue([song], startAt: 0)
        player.currentSong = song
        player.currentItemIsSpokenWord = false

        player.playbackSettings.outputMode = .effects
        player.updateNowPlayingInfo()
        XCTAssertEqual(mediaRemote.availability?.changePlaybackRate, false)
        XCTAssertEqual(player.handleRemoteChangePlaybackRateCommand(1.25), .commandFailed)
        XCTAssertEqual(player.playbackSettings.playbackRate, 1.0, accuracy: 0.001)

        player.playbackSettings.outputMode = .highFidelity
        player.updateNowPlayingInfo()
        XCTAssertEqual(mediaRemote.availability?.changePlaybackRate, false)
        XCTAssertEqual(player.handleRemoteChangePlaybackRateCommand(1.25), .commandFailed)

        let chapter = makeSong("rate-book", genre: "Audiobook")
        player.setQueue([chapter], startAt: 0)
        player.currentSong = chapter
        player.currentItemIsSpokenWord = true
        if let bookID = player.currentBookID {
            cleanups.append { SpokenWordStore.shared.setPlaybackRate(nil, forBookID: bookID) }
        }
        player.playbackSettings.outputMode = .highFidelity
        player.isSystemAudioPlaybackActive = false
        player.updateNowPlayingInfo()
        XCTAssertEqual(mediaRemote.availability?.changePlaybackRate, true)
        XCTAssertEqual(mediaRemote.supportedPlaybackRates, RemoteCommandTransportPolicy.supportedPlaybackRates)
        XCTAssertEqual(mediaRemote.availability?.changeShuffleMode, false)
        XCTAssertEqual(player.handleRemoteChangeShuffleModeCommand(.items), .commandFailed)
        XCTAssertEqual(player.handleRemoteChangePlaybackRateCommand(0), .commandFailed)
        XCTAssertEqual(player.handleRemoteChangePlaybackRateCommand(1.5), .success)
        XCTAssertEqual(player.currentSpokenWordRate, 1.5, accuracy: 0.001)

        player.isSystemAudioPlaybackActive = true
        player.updateNowPlayingInfo()
        XCTAssertEqual(mediaRemote.availability?.changePlaybackRate, false)
        XCTAssertEqual(player.handleRemoteChangePlaybackRateCommand(1.25), .commandFailed)
        XCTAssertEqual(player.currentSpokenWordRate, 1.5, accuracy: 0.001)
    }

    func testRemotePlaybackRateAppliesOnceWithoutDoublePublish() async throws {
        let (player, mediaRemote) = try makePlayer()
        try await Task.sleep(for: .milliseconds(30))
        let chapter = makeSong("rate-once-book", genre: "Audiobook")
        player.setQueue([chapter], startAt: 0)
        player.currentSong = chapter
        player.currentItemIsSpokenWord = true
        if let bookID = player.currentBookID {
            cleanups.append { SpokenWordStore.shared.setPlaybackRate(nil, forBookID: bookID) }
        }
        player.updateNowPlayingInfo()
        try await Task.sleep(for: .milliseconds(30))

        var rateChangeEventCount = 0
        player.audioEngine.onMusicHapticsLifecycleEvent = { event in
            if case .rateChanged = event { rateChangeEventCount += 1 }
        }
        let publishCountBefore = mediaRemote.nowPlayingInfoPublishCount

        XCTAssertEqual(player.handleRemoteChangePlaybackRateCommand(1.5), .success)
        try await Task.sleep(for: .milliseconds(50))

        XCTAssertEqual(player.audioEngine.playbackRate, 1.5, accuracy: 0.001)
        XCTAssertEqual(rateChangeEventCount, 1)
        XCTAssertEqual(mediaRemote.nowPlayingInfoPublishCount, publishCountBefore + 1)
    }

    func testLikeCommandIndependenceOnMacOSAndLiveSyncFromLibrary() async throws {
        let libraryDir = makeDirectory()
        let library = MusicLibrary(storageDirectory: libraryDir)
        await library.whenReady()
        let track = makeSong("like-track")
        library.addSongs([track])

        let (player, mediaRemote) = try makePlayer(library: library)
        try await Task.sleep(for: .milliseconds(30))
        player.setQueue([track], startAt: 0)
        player.currentSong = track
        player.playbackSettings.lockScreenShowsLike = true
        player.updateNowPlayingInfo()

        XCTAssertEqual(mediaRemote.availability?.like, true)
        XCTAssertEqual(mediaRemote.availability?.likeIsActive, false)

        XCTAssertEqual(player.handleRemoteLikeCommand(isNegative: false), .success)
        XCTAssertTrue(library.isLiked(songID: track.id))
        XCTAssertEqual(mediaRemote.availability?.likeIsActive, true)

        XCTAssertEqual(player.handleRemoteLikeCommand(isNegative: true), .success)
        XCTAssertFalse(library.isLiked(songID: track.id))
        XCTAssertEqual(mediaRemote.availability?.likeIsActive, false)

        library.toggleLiked(songID: track.id)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(library.isLiked(songID: track.id))
        XCTAssertEqual(mediaRemote.availability?.likeIsActive, true)

        library.toggleLiked(songID: track.id)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertFalse(library.isLiked(songID: track.id))
        XCTAssertEqual(mediaRemote.availability?.likeIsActive, false)

        player.playbackSettings.lockScreenShowsLike = false
        player.updateNowPlayingInfo()
        #if os(macOS)
        XCTAssertEqual(mediaRemote.availability?.like, true)
        #else
        XCTAssertEqual(mediaRemote.availability?.like, false)
        #endif
    }

    #if os(iOS)
    /// 打开小组件要读的共享设置，测完连同封面文件一起放回原样。先于 `makePlayer` 调用，收尾时才最后还原。
    private func prepareSharedWidgetSettings() throws -> UserDefaults {
        let shared = try XCTUnwrap(UserDefaults(suiteName: PrimuseConstants.appGroupIdentifier))
        let keys = [PrimuseConstants.widgetSyncEnabledKey, PrimuseConstants.widgetNowPlayingEnabledKey,
                    PrimuseConstants.widgetLyricsEnabledKey, PrimuseConstants.widgetRecentAlbumsEnabledKey,
                    PrimuseConstants.widgetSharedDataScopeKey, PrimuseConstants.playbackStateKey,
                    PrimuseConstants.lyricsSnapshotKey, "primuse.widget.playerArtworkFullBleed", "recentAlbums"]
        let previous = keys.map { ($0, shared.object(forKey: $0)) }
        let cover = try XCTUnwrap(FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: PrimuseConstants.appGroupIdentifier
        )).appendingPathComponent("widget_cover.png")
        let previousCover = try? Data(contentsOf: cover)
        cleanups.append {
            for (key, value) in previous { shared.set(value, forKey: key) }
            if let previousCover { try? previousCover.write(to: cover, options: .atomic) }
        }
        shared.set(true, forKey: PrimuseConstants.widgetSyncEnabledKey)
        shared.set(true, forKey: PrimuseConstants.widgetNowPlayingEnabledKey)
        shared.set(true, forKey: PrimuseConstants.widgetRecentAlbumsEnabledKey)
        shared.set(false, forKey: PrimuseConstants.widgetLyricsEnabledKey)
        shared.set(WidgetSharedDataScope.titleArtistCoverProgress.rawValue, forKey: PrimuseConstants.widgetSharedDataScopeKey)
        return shared
    }

    /// 换歌以后封面还在后台写：等写完（或确认没有封面）再让小组件重画一次，不先闪一下占位图。
    func testWidgetRedrawWaitsForTheNewCover() async throws {
        _ = try prepareSharedWidgetSettings()
        let (player, _) = try makePlayer()
        player.lastWidgetCoverKey = "cover-of-the-previous-song"
        player.currentSong = makeSong("harbor-lights")
        player.updatePlaybackState()
        XCTAssertEqual(PlaybackState.load()?.currentSongID, "harbor-lights")
        XCTAssertNil(player.lastWidgetTimelineSignature, "One redraw is still owed")
        XCTAssertNil(player.lastWidgetCoverKey, "Going back to the previous song must write its cover again")

        for _ in 0..<250 where player.lastWidgetTimelineSignature == nil { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(player.lastWidgetTimelineSignature, PlaybackState.load().map(AudioPlayerService.widgetTimelineSignature(for:)))
    }

    /// 从在放的歌换到在放的电台，开关一直开着，图标却要从暂停换成停止。
    func testPlayPauseControlRefreshesWhenAPlayingSongGivesWayToAStation() throws {
        _ = try prepareSharedWidgetSettings()
        let (player, _) = try makePlayer()
        player.currentSong = makeSong("harbor-lights")
        var symbols: [String] = []
        // 开关打开时系统先按上次读到的值画,那一刻画的是停止还是暂停。
        var symbolsWhenTurnedOn: [String] = []
        player.reloadWidgetControl = { _ in
            let state = PlaybackState.load()
            let isLive = state?.isLiveStream ?? false
            symbols.append(PlaybackGlyph.button(isPlaying: state?.isPlaying ?? false, isLive: isLive))
            symbolsWhenTurnedOn.append(PlaybackGlyph.button(isPlaying: true, isLive: isLive))
        }
        // 用系统音频路径模拟已经起播，不在测试中启动音频硬件。
        player.isSystemAudioPlaybackActive = true
        player.isPlaying = true
        player.updatePlaybackState()
        XCTAssertEqual(symbols, ["pause.fill"])

        for name in ["Harbor FM", "Lantern FM"] {
            let station = RadioStation(id: name, name: name, streamURL: "https://radio.example.com/live.aac", streamFormat: .aac)
            player.playbackKind = .liveRadio
            player.currentRadioStation = station
            player.currentSong = station.playbackSong
            player.updatePlaybackState()
        }
        XCTAssertEqual(symbols, ["pause.fill", "stop.fill"], "Switching stations keeps the stop symbol")

        player.isPlaying = false
        player.updatePlaybackState()
        XCTAssertEqual(symbols, ["pause.fill", "stop.fill", "play.fill"])
        player.playbackKind = .track
        player.currentRadioStation = nil
        player.currentSong = makeSong("paper-boats")
        player.updatePlaybackState()
        XCTAssertEqual(symbols, ["pause.fill", "stop.fill", "play.fill", "play.fill"],
                       "A stopped station and a paused song look the same until the toggle is turned on")
        XCTAssertEqual(symbolsWhenTurnedOn, ["pause.fill", "stop.fill", "stop.fill", "pause.fill"])
        player.updatePlaybackState()
        XCTAssertEqual(symbols.count, 4, "An unchanged state does not reload the control")
    }

    func testPlayPauseControlReadsNewSnapshotAfterAppAndRemoteChanges() throws {
        let shared = try prepareSharedWidgetSettings()
        let (player, remote) = try makePlayer()
        player.setupRemoteCommands()
        player.currentSong = Song(id: "control", title: "Track", fileFormat: .flac,
                                  filePath: "/music/control.flac", sourceID: "local-source")
        PlaybackState(currentSongID: "previous", isPlaying: true).save()
        var snapshots: [Bool?] = []
        player.reloadWidgetControl = { kind in
            XCTAssertEqual(kind, "com.welape.yuanyin.control.playpause")
            snapshots.append(PlaybackState.load()?.isPlaying)
        }
        player.updatePlaybackState()
        XCTAssertEqual(snapshots, [false])

        // 用系统音频路径模拟已经起播，不在测试中启动音频硬件。
        player.isSystemAudioPlaybackActive = true
        player.isPlaying = true
        player.isRestoringPlaybackSession = true
        player.duration = .nan
        player.updatePlaybackState()
        XCTAssertEqual(snapshots, [false], "An unencodable snapshot must not consume the next play notification")
        player.duration = 240
        player.isRestoringPlaybackSession = false
        player.republishNowPlayingSurfaces()
        player.currentTime = 23
        player.updatePlaybackState()
        XCTAssertEqual(snapshots, [false, true])
        XCTAssertEqual(remote.pauseHandler?(), .success)
        XCTAssertEqual(snapshots, [false, true, false])

        player.isPlaying = true
        player.updatePlaybackState()
        shared.set(false, forKey: PrimuseConstants.widgetNowPlayingEnabledKey)
        player.updatePlaybackState()
        player.updatePlaybackState()
        shared.set(true, forKey: PrimuseConstants.widgetNowPlayingEnabledKey)
        player.updatePlaybackState()
        player.togglePlayPause()
        XCTAssertEqual(snapshots, [false, true, false, true, nil, true, false])
    }
    #endif

    func testSetupRemoteCommandsReplacesTargetsWithoutLeaking() async throws {
        let (player, mediaRemote) = try makePlayer()
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(mediaRemote.registeredTargetCount, 12)
        XCTAssertNotNil(mediaRemote.shuffleHandler)
        XCTAssertNotNil(mediaRemote.repeatHandler)
        XCTAssertNotNil(mediaRemote.playbackRateHandler)
        XCTAssertNotNil(mediaRemote.likeHandler)
        let removesBefore = mediaRemote.removeAllTargetsCallCount

        player.setupRemoteCommands()
        XCTAssertEqual(mediaRemote.removeAllTargetsCallCount, removesBefore + 1)
        XCTAssertEqual(mediaRemote.registeredTargetCount, 12)

        let track = makeSong("wired-track")
        player.setQueue([track], startAt: 0)
        player.currentSong = track
        XCTAssertEqual(mediaRemote.shuffleHandler?(.items), .success)
        XCTAssertTrue(player.shuffleEnabled)
        XCTAssertEqual(mediaRemote.repeatHandler?(.one), .success)
        XCTAssertEqual(player.repeatMode, .one)
        XCTAssertEqual(mediaRemote.playbackRateHandler?(1.5), .commandFailed)

        mediaRemote.removeAllTargets()
        XCTAssertEqual(mediaRemote.registeredTargetCount, 0)
        XCTAssertNil(mediaRemote.shuffleHandler)
        XCTAssertNil(mediaRemote.repeatHandler)
        XCTAssertNil(mediaRemote.playbackRateHandler)
        XCTAssertNil(mediaRemote.likeHandler)
    }

    func testNowPlayingPublishesArtworkWhenArtworkCacheImmediatelyEvicts() async throws {
        let (player, mediaRemote) = try makePlayer()
        let song = makeSong("evicted-artwork-\(UUID().uuidString)")
        let coverData = try makeSolidPNGData(width: 32, height: 32)
        cleanups.append { MetadataAssetStore.shared.invalidateCoverCacheSync(forSongID: song.id) }
        let cached = await MetadataAssetStore.shared.cacheCover(coverData, forSongID: song.id)
        XCTAssertTrue(cached)
        // Drain the async `.primuseArtworkDidCache` notification queued by cacheCover
        // before assigning currentSong so retryNowPlayingArtwork does not cancel our load.
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }

        // Setting totalCostLimit below the decoded bitmap cost forces NSCache to drop the
        // entry during setObject, reproducing macOS memory-pressure immediate eviction.
        player.nowPlayingArtworkCache.totalCostLimit = 1
        player.currentSong = song
        player.updateNowPlayingInfo()
        player.updateNowPlayingArtworkIfNeeded()
        while let task = player.nowPlayingArtworkLoadTask {
            await task.value
        }

        XCTAssertEqual(player.publishedArtworkSongID, song.id)
        let published = try XCTUnwrap(
            mediaRemote.nowPlayingInfo?[MPMediaItemPropertyArtwork] as? MPMediaItemArtwork,
            "Decoded artwork must still publish to Now Playing when NSCache immediately evicts it"
        )
        XCTAssertGreaterThan(published.bounds.width, 0)

        player.updateNowPlayingInfo()
        XCTAssertTrue(
            mediaRemote.nowPlayingInfo?[MPMediaItemPropertyArtwork] as? MPMediaItemArtwork === published,
            "Subsequent Now Playing refreshes for the same song must keep the published artwork"
        )
    }

    private func makeSolidPNGData(width: Int, height: Int) throws -> Data {
        let context = try XCTUnwrap(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(red: 0.2, green: 0.5, blue: 0.8, alpha: 1.0)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let cgImage = try XCTUnwrap(context.makeImage())
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(
            data, UTType.png.identifier as CFString, 1, nil
        ))
        CGImageDestinationAddImage(destination, cgImage, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return data as Data
    }
}
