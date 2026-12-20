import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

final class PlaybackSourceAvailabilityTests: XCTestCase {
    private struct OfflineConnector: MusicSourceConnector {
        let sourceID: String
        func connect() async throws { throw URLError(.notConnectedToInternet) }
        func disconnect() async {}
        func listFiles(at path: String) async throws -> [RemoteFileItem] { throw URLError(.notConnectedToInternet) }
        func localURL(for path: String) async throws -> URL { throw URLError(.notConnectedToInternet) }
        func streamData(for path: String) async throws -> AsyncThrowingStream<Data, Error> {
            throw URLError(.notConnectedToInternet)
        }
        func scanAudioFiles(from path: String) async throws -> AsyncThrowingStream<RemoteFileItem, Error> {
            throw URLError(.notConnectedToInternet)
        }
    }

    private actor ColdCacheSourceGate {
        var calls = 0
        var continuation: CheckedContinuation<Void, Never>?
        let entered: XCTestExpectation
        init(entered: XCTestExpectation) { self.entered = entered }
        func load(_ source: MusicSource) async -> [MusicSource] {
            calls += 1
            if calls == 2 {
                await withCheckedContinuation { continuation in
                    self.continuation = continuation
                    entered.fulfill()
                }
            }
            return [source]
        }
        func release() { continuation?.resume(); continuation = nil }
    }

    @MainActor
    func testColdCachedPlaybackJoinsScopeValidationAndNeverConnects() async throws {
        let source = MusicSource(id: "cached-start-\(UUID().uuidString)", name: "Offline", type: .navidrome,
                                 host: "offline.invalid", port: 4533)
        let song = Song(id: UUID().uuidString, title: "Cached audio", duration: 90, fileFormat: .flac,
                        filePath: "/ASMR/track.flac", sourceID: source.id, fileSize: 128)
        let previous = SourceManager(sourcesProvider: { [source] })
        let trusted = await previous.prepareAutomaticOfflineDownload(song: song, forceRedownload: false)
        XCTAssertTrue(trusted)
        let cached = previous.cacheURL(for: song)
        try FileManager.default.createDirectory(at: cached.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 7, count: 128).write(to: cached)
        defer { previous.deleteSourceCaches(sourceID: source.id) }

        let entered = expectation(description: "Cold-start scope validation is reading the source")
        let gate = ColdCacheSourceGate(entered: entered)
        let relaunched = SourceManager(sourcesProvider: { await gate.load(source) }, connectorFactory: { _ in
            XCTFail("A complete cached file must not create a network connector")
            return LocalFileSource(sourceID: source.id, basePath: cached.deletingLastPathComponent())
        })
        await fulfillment(of: [entered], timeout: 3)
        let returnedEarly = expectation(description: "Playback must wait for the existing local scope check")
        returnedEarly.isInverted = true
        @MainActor final class ReleaseState { var didRelease = false }
        let state = ReleaseState()
        let preparation = Task { @MainActor in
            let result = await relaunched.prepareAutomaticOfflineDownload(song: song, forceRedownload: false)
            if !state.didRelease { returnedEarly.fulfill() }
            return result
        }
        await fulfillment(of: [returnedEarly], timeout: 0.1)
        state.didRelease = true
        await gate.release()
        let prepared = await preparation.value
        XCTAssertTrue(prepared)
        let busy = expectation(description: "Cache inventory is busy")
        let releaseMaintenance = DispatchSemaphore(value: 0)
        let maintenance = Task.detached {
            await AudioCacheManager.shared.holdCacheActorForPlaybackTest(entered: busy, release: releaseMaintenance)
        }
        defer { releaseMaintenance.signal() }
        await fulfillment(of: [busy], timeout: 3)
        let started = ContinuousClock.now
        let url = try await relaunched.resolveURL(for: song)
        XCTAssertLessThan(started.duration(to: .now), .milliseconds(200))
        XCTAssertEqual(url, cached)
        XCTAssertTrue(url.isFileURL)
        relaunched.finalizeStreamingSession(for: song)
        releaseMaintenance.signal()
        await maintenance.value
    }

    @MainActor
    func testCachedASMRStartsAndSeeksWithoutNetworkWithUnknownDuration() async throws {
        let suite = "CachedASMRPlayback-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let source = MusicSource(id: suite, name: "Offline", type: .navidrome, host: "offline.invalid")
        let fixture = try OfflineAudioFixture.writeWAV(to: directory.appendingPathComponent("rain.wav"),
            seconds: 12, sampleRate: 44_100, channels: 2)
        let song = Song(id: suite, title: "Rain", duration: 0, fileFormat: .wav,
            filePath: "/ASMR/rain.wav", sourceID: source.id,
            fileSize: try OfflineAudioFixture.byteCount(of: fixture), genre: "Audiobook ASMR")
        let manager = SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in
            OfflineConnector(sourceID: source.id)
        })
        let trusted = await manager.prepareAutomaticOfflineDownload(song: song, forceRedownload: false)
        XCTAssertTrue(trusted)
        let cached = manager.cacheURL(for: song)
        try FileManager.default.createDirectory(at: cached.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: fixture, to: cached)
        defer { manager.deleteSourceCaches(sourceID: source.id) }

        let settings = PlaybackSettingsStore(defaults: defaults,
            cloudSync: CloudKVSSync(store: nil, defaults: defaults, observing: nil))
        settings.prewarmQueueCount = 0
        settings.skipLeadingSilenceEnabled = false
        settings.skipTrailingSilenceEnabled = false
        settings.replayGainEnabled = false
        let player = AudioPlayerService(sourceManager: manager, playbackSettings: settings,
            playbackSessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json")))
        let historyWasSuspended = PlayHistoryStore.shared.isRecordingSuspended
        let scrobbleWasSuspended = ScrobbleService.shared.isSuspended
        let playModes = ListeningPlayModeStore.shared.ledger
        PlayHistoryStore.shared.isRecordingSuspended = true
        ScrobbleService.shared.isSuspended = true
        defer {
            player.stop()
            ListeningPlayModeStore.shared.update { $0 = playModes }
            PlayHistoryStore.shared.isRecordingSuspended = historyWasSuspended
            ScrobbleService.shared.isSuspended = scrobbleWasSuspended
        }
        player.playbackMetadataSourceType = { _ in .navidrome }
        player.audioEngine.setVolume(0, persist: false)
        player.setQueue([song])
        player.repeatMode = .off
        let busy = expectation(description: "Background cache inventory is busy during playback")
        let release = DispatchSemaphore(value: 0)
        let maintenance = Task.detached {
            await AudioCacheManager.shared.holdCacheActorForPlaybackTest(entered: busy, release: release)
        }
        defer { release.signal() }
        await fulfillment(of: [busy], timeout: 3)
        let started = ContinuousClock.now
        await player.play(song: song)
        while (!player.audioEngine.isActuallyPlaying || player.currentTime < 0.05),
              started.duration(to: .now) < .seconds(3) {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertLessThan(started.duration(to: .now), .seconds(3))
        XCTAssertTrue(player.isPlaying)
        XCTAssertTrue(player.audioEngine.isActuallyPlaying)
        XCTAssertEqual(player.duration, 12, accuracy: 0.1)
        player.seek(to: 7, startPlaying: true)
        await player.seekTask?.value
        XCTAssertEqual(player.currentTime, 7, accuracy: 0.5)
        XCTAssertTrue(player.isPlaying)

        player.pause()
        for position in [9.0, 3.0] {
            player.seek(to: position)
            XCTAssertEqual(player.currentTime, position)
            XCTAssertFalse(player.isPlaying)
            XCTAssertFalse(player.isLoading)
        }
        player.togglePlayPause()
        await player.seekTask?.value
        XCTAssertTrue(player.audioEngine.isActuallyPlaying)
        XCTAssertEqual(player.currentTime, 3, accuracy: 0.5)
        release.signal()
        await maintenance.value
    }

    @MainActor
    func testBookChapterAndBookmarkPlayAtTheirSelectedPositions() async throws {
        let suite = "chapter-offset-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let url = try OfflineAudioFixture.writeWAV(to: directory.appendingPathComponent("book.wav"),
                                                   seconds: 90, sampleRate: 22_050, channels: 1)
        let source = MusicSource(id: suite, name: "Local book", type: .local)
        let manager = SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in
            LocalFileSource(sourceID: source.id, basePath: directory)
        })
        let song = Song(id: suite, title: "Book", duration: 90, fileFormat: .wav,
                        filePath: url.lastPathComponent, sourceID: source.id, genre: "Audiobook")
        let book = try XCTUnwrap(SpokenWordBookGrouping.books(from: [SpokenWordBookItem(song: song)]).first)
        let settings = PlaybackSettingsStore(defaults: defaults, cloudSync: CloudKVSSync(store: nil, defaults: defaults, observing: nil))
        settings.prewarmQueueCount = 0
        let player = AudioPlayerService(sourceManager: manager, playbackSettings: settings,
                                        playbackSessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json")))
        player.audioEngine.setVolume(0, persist: false)
        let historyWasSuspended = PlayHistoryStore.shared.isRecordingSuspended
        let scrobbleWasSuspended = ScrobbleService.shared.isSuspended
        PlayHistoryStore.shared.isRecordingSuspended = true
        ScrobbleService.shared.isSuspended = true
        let playModes = ListeningPlayModeStore.shared.ledger
        defer {
            player.stop()
            SpokenWordStore.shared.clearPosition(forSongID: song.id)
            ListeningPlayModeStore.shared.update { $0 = playModes }
            PlayHistoryStore.shared.isRecordingSuspended = historyWasSuspended
            ScrobbleService.shared.isSuspended = scrobbleWasSuspended
        }
        SpokenWordBookSupport.play(book, songs: [song], from: song.id, at: 25, player: player)
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while (!player.audioEngine.isActuallyPlaying || player.currentTime < 25.1), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(player.audioEngine.isActuallyPlaying)
        XCTAssertEqual(player.currentSong?.id, song.id)
        XCTAssertEqual(player.currentTime, 25, accuracy: 0.75)

        let originalEntry = try XCTUnwrap(player.queueEntries.first?.id)
        player.pause()
        SpokenWordBookSupport.play(book, songs: [song], from: song.id, at: 45, player: player)
        await player.seekTask?.value
        XCTAssertEqual(player.queueEntries.first?.id, originalEntry)
        XCTAssertTrue(player.audioEngine.isActuallyPlaying)
        XCTAssertEqual(player.currentTime, 45, accuracy: 0.75)
        XCTAssertEqual(SpokenWordStore.shared.position(forSongID: song.id)?.position ?? -1, 45, accuracy: 0.75)
    }

    @MainActor
    func testShuffleQuickActionInstallsEveryPlayableCandidateAndAnchorsTheSelectedEntry() throws {
        let suite = "shuffle-quick-action-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { try? FileManager.default.removeItem(at: directory) }
        let player = AudioPlayerService(
            playbackSettings: PlaybackSettingsStore(defaults: defaults),
            playbackSessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json")),
            activateAudioSession: { _ in XCTFail("Queue construction must not activate audio") }
        )
        let playable = (0..<4).map {
            Song(
                id: "playable-\($0)",
                title: "Playable \($0)",
                duration: 180,
                fileFormat: .flac,
                filePath: "/playable-\($0).flac",
                sourceID: "source"
            )
        }
        let unplayable = Song(
            id: "unplayable",
            title: "Unplayable",
            duration: 0,
            fileFormat: .flac,
            filePath: "",
            sourceID: "source"
        )
        let candidates = (playable + [unplayable]).filteredPlayable()
        let shuffledQueue = candidates.shuffled()
        let selectedID = try XCTUnwrap(shuffledQueue.first?.id)

        player.shuffleEnabled = true
        player.setQueue(shuffledQueue, startAt: 0)

        XCTAssertEqual(Set(player.queue.map(\.id)), Set(playable.map(\.id)))
        XCTAssertEqual(player.queue.count, playable.count)
        XCTAssertEqual(player.currentIndex, 0)
        XCTAssertEqual(player.queuedSong(at: player.currentIndex)?.id, selectedID)
        XCTAssertEqual(player.shuffledIndices.first, player.currentIndex)
        XCTAssertEqual(Set(player.shuffledIndices), Set(player.queue.indices))
    }

    @MainActor
    func testQueueShuffleTraversalSkipsDisabledSourcesAndReturnsToRawOrderWhenDisabled() throws {
        let suite = "shuffle-source-availability-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { try? FileManager.default.removeItem(at: directory) }
        let disabledSourceID = "disabled-source"
        let library = MusicLibrary(
            disabledSourceIDs: [disabledSourceID],
            storageDirectory: directory.appendingPathComponent("library")
        )
        let player = AudioPlayerService(
            library: library,
            playbackSettings: PlaybackSettingsStore(defaults: defaults),
            playbackSessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json")),
            activateAudioSession: { _ in XCTFail("Queue traversal must not activate audio") }
        )
        let songs = [
            Song(id: "current", title: "Current", duration: 180, fileFormat: .flac,
                 filePath: "/current.flac", sourceID: "enabled-source"),
            Song(id: "disabled", title: "Disabled", duration: 180, fileFormat: .flac,
                 filePath: "/disabled.flac", sourceID: disabledSourceID),
            Song(id: "next", title: "Next", duration: 180, fileFormat: .flac,
                 filePath: "/next.flac", sourceID: "enabled-source"),
            Song(id: "after", title: "After", duration: 180, fileFormat: .flac,
                 filePath: "/after.flac", sourceID: "enabled-source")
        ]
        player.setQueue(songs, startAt: 0)
        player.shuffleEnabled = true
        player.shuffledIndices = [0, 1, 2, 3]
        player.shufflePosition = 0

        XCTAssertEqual(player.nextQueueTraversalTarget()?.queueIndex, 2)
        XCTAssertTrue(player.advanceToNextIndex())
        XCTAssertEqual(player.currentIndex, 2)

        player.shuffleEnabled = false
        XCTAssertEqual(player.nextQueueTraversalTarget()?.queueIndex, 3)
    }

    @MainActor
    func testQueueTraversalSkipsAppleMusicSongsThatNeedASubscriptionUntilOneIsActive() throws {
        let suite = "apple-music-subscription-only-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = MusicLibrary(storageDirectory: directory.appendingPathComponent("library"))
        let player = AudioPlayerService(
            library: library,
            playbackSettings: PlaybackSettingsStore(defaults: defaults),
            playbackSessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json")),
            activateAudioSession: { _ in XCTFail("Queue traversal must not activate audio") }
        )
        let appleMusic = AppleMusicLibraryService.systemSourceID
        let songs = [
            Song(id: "current", title: "Current", duration: 180, fileFormat: .flac,
                 filePath: "/current.flac", sourceID: "local-source"),
            Song(id: "cloud", title: "Cloud", duration: 180, fileFormat: .aac,
                 filePath: "1001", sourceID: appleMusic),
            Song(id: "next", title: "Next", duration: 180, fileFormat: .flac,
                 filePath: "/next.flac", sourceID: "local-source"),
            Song(id: "imported", title: "Imported", duration: 180, fileFormat: .aac,
                 filePath: "1002", sourceID: appleMusic)
        ]
        var restrictedIDs: Set<String> = ["cloud", "next"]
        player.appleMusicPlaybackRestrictionProvider = { song in
            restrictedIDs.contains(song.id) ? .cloudOnly : nil
        }
        player.setQueue(songs, startAt: 0)

        XCTAssertEqual(player.appleMusicPlaybackRestriction(for: songs[1]), .cloudOnly)
        XCTAssertFalse(player.isSongAvailableForNewPlayback(songs[1]))
        // Only system-library rows are asked: another source's song is never restricted.
        XCTAssertNil(player.appleMusicPlaybackRestriction(for: songs[2]))
        XCTAssertTrue(player.isSongAvailableForNewPlayback(songs[2]))
        XCTAssertEqual(player.nextQueueTraversalTarget()?.queueIndex, 2)
        XCTAssertEqual(player.queueEntries.map(\.song.id), songs.map(\.id))

        // A subscription makes the row playable again in place.
        restrictedIDs = []
        XCTAssertTrue(player.isSongAvailableForNewPlayback(songs[1]))
        XCTAssertEqual(player.nextQueueTraversalTarget()?.queueIndex, 1)
    }

    @MainActor
    func testUnavailableSourceCountsDownOnlyWhenAnotherSourceCanPlay() async throws {
        let suite = "unavailable-source-skip-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { try? FileManager.default.removeItem(at: directory) }
        let player = AudioPlayerService(
            playbackSettings: PlaybackSettingsStore(defaults: defaults),
            playbackSessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json")),
            activateAudioSession: { _ in XCTFail("A source-skip prompt must not activate audio") }
        )
        func song(_ id: String, source: String) -> Song {
            Song(id: id, title: id, duration: 180, fileFormat: .mp3, filePath: "/\(id).mp3", sourceID: source)
        }
        let reason = "quota used up"

        player.setQueue([song("a", source: "pan123"), song("b", source: "pan123"), song("c", source: "nas")], startAt: 0)
        player.currentSong = player.queue.first
        await player.handleUnavailableSourceFailure(song: player.queue[0], reason: reason)
        let skip = try XCTUnwrap(player.pendingSourceSkip)
        XCTAssertEqual(skip.sourceID, "pan123")
        XCTAssertEqual(skip.secondsRemaining, PendingSourceSkip.countdownSeconds)
        XCTAssertEqual(player.lastPlaybackError, skip.message)
        XCTAssertTrue(skip.message.contains(reason))
        player.cancelPendingSourceSkip()
        XCTAssertNil(player.pendingSourceSkip)
        XCTAssertEqual(player.lastPlaybackError, reason)

        player.setQueue([song("d", source: "pan123"), song("e", source: "pan123")], startAt: 0)
        player.currentSong = player.queue.first
        await player.handleUnavailableSourceFailure(song: player.queue[0], reason: reason)
        XCTAssertNil(player.pendingSourceSkip, "Nothing else can play, so there is nothing to count down to")
        XCTAssertEqual(player.lastPlaybackError, reason)
    }

    @MainActor
    func testFNConnectionFailureSkipsTheSourceWithoutAFileLevelNetworkProbe() async throws {
        let suite = "fn-source-failure-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { try? FileManager.default.removeItem(at: directory) }
        let player = AudioPlayerService(
            playbackSettings: PlaybackSettingsStore(defaults: defaults),
            playbackSessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json")),
            activateAudioSession: { _ in XCTFail("Failure classification must not activate audio") }
        )
        for error in [FnConnectError.unreachable, .discoveryUnavailable, .musicServiceUnavailable,
                      .accessCodeRequired, .accessCodeRejected] {
            let sourceWide = await player.isSourceWideResolutionFailure(error, sourceID: "fn-test")
            XCTAssertTrue(sourceWide)
        }
        let loginTimeoutIsSourceWide = await player.isSourceWideResolutionFailure(
            FnMusicSource.LoginTimeoutError(), sourceID: "fn-test"
        )
        XCTAssertTrue(loginTimeoutIsSourceWide)
        for error: Error in [SourceError.fileNotFound("one-track"),
                             SourceError.connectionFailed("媒体端点：resource not found"),
                             URLError(.timedOut)] {
            let sourceWide = await player.isSourceWideResolutionFailure(error, sourceID: "fn-test")
            XCTAssertFalse(sourceWide, "A single media request cannot establish a source outage")
        }
    }

    private actor ProbeLog {
        var hosts: [String] = []
        func record(_ host: String) { hosts.append(host) }
    }

    @MainActor
    func testSourceOutageIsCachedAndAnExplicitRetryCanRecover() async {
        let source = MusicSource(
            id: "playback-outage-\(UUID().uuidString)",
            name: "Playback Test",
            type: .navidrome,
            host: "nas.invalid",
            port: 4533
        )
        let manager = SourceManager(sourcesProvider: { [source] })
        let calls = ProbeLog()
        let unavailable = await manager.playbackSourceEndpointsAreUnavailable(
            sourceID: source.id,
            probe: { endpoint in
                await calls.record(endpoint.host)
                throw URLError(.cannotConnectToHost)
            }
        )
        XCTAssertTrue(unavailable)
        XCTAssertTrue(manager.isSourceKnownUnavailableForPlayback(source.id))
        let repeated = await manager.playbackSourceEndpointsAreUnavailable(
            sourceID: source.id,
            probe: { endpoint in await calls.record(endpoint.host) }
        )
        XCTAssertTrue(repeated)
        let beforeRetry = await calls.hosts
        XCTAssertEqual(beforeRetry.count, 1)

        let afterRetry = await manager.playbackSourceEndpointsAreUnavailable(
            sourceID: source.id,
            refresh: true,
            probe: { endpoint in await calls.record(endpoint.host) }
        )
        XCTAssertFalse(afterRetry)
        XCTAssertFalse(manager.isSourceKnownUnavailableForPlayback(source.id))
        let afterRetryCalls = await calls.hosts
        XCTAssertEqual(afterRetryCalls.count, 2)
    }

    @MainActor
    func testOutageIsPublishedForViewsAndWithdrawnOnRecovery() async {
        let source = MusicSource(
            id: "playback-published-\(UUID().uuidString)",
            name: "Playback Test",
            type: .navidrome,
            host: "nas.invalid",
            port: 4533
        )
        let manager = SourceManager(sourcesProvider: { [source] })
        var changes = 0
        manager.onPlaybackSourceAvailabilityChange = { changes += 1 }

        _ = await manager.playbackSourceEndpointsAreUnavailable(
            sourceID: source.id,
            probe: { _ in throw URLError(.cannotConnectToHost) }
        )
        XCTAssertEqual(manager.unreachablePlaybackSourceIDs, [source.id])
        XCTAssertEqual(manager.playbackSourceStanding(source.id), .unreachable)
        XCTAssertEqual(changes, 1)

        _ = await manager.playbackSourceEndpointsAreUnavailable(
            sourceID: source.id,
            refresh: true,
            probe: { _ in }
        )
        XCTAssertTrue(manager.unreachablePlaybackSourceIDs.isEmpty)
        XCTAssertEqual(manager.playbackSourceStanding(source.id), .reachable)
        XCTAssertEqual(changes, 2)
    }

    @MainActor @Observable
    fileprivate final class ConnectServices {
        var online: [String: Set<String>] = ["node-1": ["navidrome", "video"]]
    }

    @MainActor
    func testRevocationAndRegrantUpdateSourceCardDespiteCachedPlaybackVerdicts() async {
        let source = MusicSource(
            id: UUID().uuidString, name: "WebDAV", type: .webdav, connectionConfiguration: .init(),
            palveniConnect: makePalveniConnectDiagnosticSource().palveniConnect
        )
        let manager = SourceManager(sourcesProvider: { [source] })
        let services = ConnectServices()
        manager.connectAvailability = {
            .init(signedInServer: "https://connect.palveni.com", onlineServices: services.online)
        }
        manager.observePalveniConnectAvailability()
        let initiallyUnavailable = await manager.playbackSourceEndpointsAreUnavailable(sourceID: source.id)
        XCTAssertFalse(initiallyUnavailable)
        manager.notePlaybackTransferSucceeded(sourceID: source.id)

        let offline = expectation(description: "Music service revoked while node is still online")
        manager.onPlaybackSourceAvailabilityChange = { offline.fulfill() }
        services.online["node-1"] = ["video"]
        await fulfillment(of: [offline], timeout: 3)
        XCTAssertTrue(manager.isSourceOfflineOrUnreachable(source.id))
        XCTAssertTrue(manager.isSourceKnownUnavailableForPlayback(source.id))

        let online = expectation(description: "Service restored before outage timer expires")
        manager.onPlaybackSourceAvailabilityChange = { online.fulfill() }
        services.online["node-1"] = ["navidrome"]
        await fulfillment(of: [online], timeout: 3)
        XCTAssertFalse(manager.isSourceOfflineOrUnreachable(source.id))
        XCTAssertFalse(manager.isSourceKnownUnavailableForPlayback(source.id))
    }

    @MainActor
    func testWorkingPublicRouteKeepsSongsEligibleWhenLANIsUnreachable() async {
        var source = MusicSource(
            id: "playback-routes-\(UUID().uuidString)",
            name: "Playback Test",
            type: .navidrome
        )
        source.connectionConfiguration = SourceConnectionConfiguration(
            localEndpoint: SourceConnectionEndpoint(host: "192.168.40.5", port: 4533, useSsl: false),
            publicEndpoint: SourceConnectionEndpoint(host: "public.invalid", port: 443, useSsl: true)
        )
        let fixture = source
        let manager = SourceManager(sourcesProvider: { [fixture] })
        let unavailable = await manager.playbackSourceEndpointsAreUnavailable(
            sourceID: source.id,
            probe: { endpoint in
                if endpoint.host == "192.168.40.5" { throw URLError(.timedOut) }
            }
        )
        XCTAssertFalse(unavailable)
        XCTAssertFalse(manager.isSourceKnownUnavailableForPlayback(source.id))
    }

    @MainActor
    func testCancelledProbeDoesNotQuarantineSongs() async {
        let source = MusicSource(
            id: "playback-cancel-\(UUID().uuidString)",
            name: "Playback Test",
            type: .smb,
            host: "nas.invalid",
            port: 445
        )
        let manager = SourceManager(sourcesProvider: { [source] })
        let unavailable = await manager.playbackSourceEndpointsAreUnavailable(
            sourceID: source.id,
            probe: { _ in throw CancellationError() }
        )
        XCTAssertFalse(unavailable)
        XCTAssertFalse(manager.isSourceKnownUnavailableForPlayback(source.id))
    }

    /// 点了一首离线源里没下载的歌:不改放队列里别的歌,说明是哪个源、队列不动;
    /// 「播放全部」那样没点具体哪一首的,照旧从后面第一首能放的开始。
    @MainActor
    func testChosenSongOnAnOfflineSourceIsRefusedInsteadOfReplacedByAnotherSong() async throws {
        let suite = "chosen-offline-start-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { try? FileManager.default.removeItem(at: directory) }
        let offline = MusicSource(id: "offline-\(UUID().uuidString)", name: "Offline NAS", type: .navidrome, host: "offline.invalid")
        let online = MusicSource(id: "online-\(UUID().uuidString)", name: "Online NAS", type: .navidrome, host: "online.invalid")
        let manager = SourceManager(sourcesProvider: { [offline, online] })
        manager.syncOfflineModeSources([offline, online])
        manager.setSourceManuallyOffline(true, sourceID: offline.id)
        defer { manager.setSourceManuallyOffline(false, sourceID: offline.id) }
        let player = AudioPlayerService(
            sourceManager: manager,
            playbackSettings: PlaybackSettingsStore(defaults: defaults),
            playbackSessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json")),
            activateAudioSession: { _ in XCTFail("A refused start must not activate audio") }
        )
        func song(_ id: String, _ source: MusicSource) -> Song {
            Song(id: id, title: id, duration: 180, fileFormat: .mp3, filePath: "/\(id).mp3", sourceID: source.id)
        }
        let songs = [song("picked", offline), song("other", online), song("later", offline)]

        await player.play(queue: songs, startingAt: 0, startsAtChosenSong: true)
        XCTAssertTrue(player.queue.isEmpty, "The tapped song cannot play; no other song may start in its place")
        XCTAssertNil(player.currentSong)
        XCTAssertEqual(player.lastPlaybackError.map { $0.contains(offline.name) }, true)

        await player.play(queue: [songs[2]], startingAt: 0)
        XCTAssertTrue(player.queue.isEmpty, "A one-song queue is always the chosen song")

        let chosen = await player.resolveQueueStart(in: songs, requestedIndex: 0, startsAtChosenSong: true)
        XCTAssertNil(chosen)
        let playAll = await player.resolveQueueStart(in: songs, requestedIndex: 0, startsAtChosenSong: false)
        XCTAssertEqual(playAll?.index, 1)
        XCTAssertEqual(playAll?.skippedSourceID, offline.id)
    }

    @MainActor
    func testPalveniConnectDiagnosticsExplainServiceDropWithoutBlamingLocalNetwork() async throws {
        let source = makePalveniConnectDiagnosticSource()
        let tunnelPorts = StubPalveniDiagnosticPorts(result: .success(51234), status: .direct)
        let tunnelConnector = PalveniLoopbackStubConnector(sourceID: source.id, connectError: URLError(.networkConnectionLost))
        var projectedHosts: [String?] = []
        let manager = SourceManager(sourcesProvider: { [source] }, connectorFactory: { projected in
            projectedHosts.append(projected.host)
            return tunnelConnector
        })
        let report = await manager.diagnoseAllConnections(
            source: source,
            endpointProbe: { _ in throw URLError(.timedOut) },
            palveniConnectPorts: tunnelPorts
        ) { _ in }

        let retried = await tunnelPorts.retryingFlags
        XCTAssertEqual(retried, [true])
        XCTAssertEqual(projectedHosts, ["127.0.0.1"])
        XCTAssertEqual(report.connections.map(\.isAvailable), [false, false, false])
        let checks = report.checks
        XCTAssertEqual(checks.filter { $0.status == .passed }.count, 3)
        let failed = checks.filter { $0.status == .failed }
        XCTAssertEqual(failed.count, 3)
        XCTAssertEqual(failed[1].message, String(localized: "source_diag_advice_timeout_message"))
        XCTAssertEqual(failed[2].message, String(localized: "palveni_connect_diag_service_unreachable"))
        XCTAssertEqual(failed[2].suggestion, String(localized: "palveni_connect_diag_service_suggestion"))
        XCTAssertNotEqual(failed[2].message, String(localized: "source_diag_advice_network_message"))
        XCTAssertNotEqual(failed[2].suggestion, String(localized: "source_diag_advice_network_suggestion"))
    }

    @MainActor
    func testPalveniConnectDiagnosticsSurfaceTargetUnreachableAndKeepAuthErrors() async throws {
        let source = makePalveniConnectDiagnosticSource()
        let targetFailure = URLError(.cannotConnectToHost, userInfo: [
            NSLocalizedDescriptionKey: String(localized: "palveni_connect_error_target_unreachable"),
            PalveniConnectFailure.refusalCodeUserInfoKey: PalveniConnectFailure.targetUnreachableCode,
        ])
        let failingPorts = StubPalveniDiagnosticPorts(result: .failure(targetFailure), status: .direct)
        let manager = SourceManager(sourcesProvider: { [source] }, connectorFactory: {
            PalveniLoopbackStubConnector(sourceID: $0.id)
        })
        let tunnelFailed = await manager.diagnoseAllConnections(
            source: source,
            endpointProbe: { _ in throw URLError(.cannotConnectToHost) },
            palveniConnectPorts: failingPorts
        ) { _ in }
        let lastFailure = try XCTUnwrap(tunnelFailed.checks.last { $0.status == .failed })
        XCTAssertEqual(lastFailure.message, String(localized: "palveni_connect_error_target_unreachable"))
        XCTAssertEqual(lastFailure.suggestion, String(localized: "palveni_connect_diag_service_suggestion"))

        let authConnector = PalveniLoopbackStubConnector(sourceID: source.id, connectError: SourceError.authenticationFailed)
        let authManager = SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in authConnector })
        let authReport = await authManager.diagnoseAllConnections(
            source: source,
            endpointProbe: { _ in throw URLError(.cannotConnectToHost) },
            palveniConnectPorts: StubPalveniDiagnosticPorts(result: .success(51234), status: .direct)
        ) { _ in }
        let authFailure = try XCTUnwrap(authReport.checks.last { $0.status == .failed })
        XCTAssertEqual(authFailure.message, String(localized: "source_diag_advice_auth_message"))
    }

    @MainActor
    func testPalveniConnectRecoversFromSuspendedLoopbackSocketInRouterAndDiagnostics() async throws {
        let source = makePalveniConnectDiagnosticSource()
        let dead53538 = NSError(
            domain: NSURLErrorDomain,
            code: URLError.Code.cannotConnectToHost.rawValue,
            userInfo: [
                "_kCFStreamErrorDomainKey": 1,
                "_kCFStreamErrorCodeKey": Int(ECONNREFUSED),
                NSURLErrorFailingURLErrorKey: URL(string: "http://127.0.0.1:53538/rest/ping.view")!,
            ]
        )
        let ports = RebindingPalveniDiagnosticPorts(ports: [53538, 54123, 54999, 55001, 55002])
        let manager = SourceManager(sourcesProvider: { [source] }, connectorFactory: { projected in
            let port = projected.port ?? 0
            return PalveniLoopbackStubConnector(
                sourceID: "port-\(port)",
                connectError: (port == 53538 || port == 55001) ? dead53538 : nil
            )
        })

        // 1) Router recovers when initial handshake hits dead 53538, and refreshes when background closeTunnels() retires 54123.
        let routedCandidate = manager.routedConnectorCandidate(
            for: source,
            candidate: SourceConnectionCandidate(kind: .palveniConnect),
            ports: ports
        )
        let router = SourceConnectionRouter(
            sourceID: source.id,
            candidates: [routedCandidate],
            runtime: SourceConnectionRuntime(),
            endpointProbe: { _ in },
            routeDidChange: { _ in }
        )
        let firstRead = try await router.withRead { try await ($0 as! PalveniLoopbackStubConnector).readID() }
        XCTAssertEqual(firstRead, "port-54123")
        let firstInvalidated = await ports.invalidatedPorts
        XCTAssertEqual(firstInvalidated, [53538])

        await ports.simulateBackgroundCloseTunnels()
        let secondRead = try await router.withRead { try await ($0 as! PalveniLoopbackStubConnector).readID() }
        XCTAssertEqual(secondRead, "port-54999")

        // 2) Interactive connection check also self-heals when login hits a reclaimed loopback port (55001 -> 55002).
        await ports.advanceTo(index: 3)
        let report = await manager.diagnoseAllConnections(
            source: source,
            endpointProbe: { _ in throw URLError(.timedOut) },
            palveniConnectPorts: ports
        ) { _ in }
        XCTAssertEqual(report.connections.map(\.isAvailable), [false, false, true])
        let allInvalidated = await ports.invalidatedPorts
        XCTAssertEqual(allInvalidated, [53538, 55001])
    }

    private func makePalveniConnectDiagnosticSource() -> MusicSource {
        var source = MusicSource(id: UUID().uuidString, name: "Navidrome", type: .navidrome, authType: .none)
        source.connectionConfiguration = SourceConnectionConfiguration(
            localEndpoint: .init(host: "192.168.1.10", port: 4533, useSsl: false),
            publicEndpoint: .init(host: "music.example.com", port: 4533, useSsl: true)
        )
        source.palveniConnect = PalveniConnectBinding(
            controlURL: "https://connect.palveni.com", nodeID: "node-1", nodeName: "家里 NAS",
            serviceID: "navidrome", serviceName: "Navidrome", scheme: "http"
        )
        return source
    }
}

private actor PalveniLoopbackStubConnector: MusicSourceConnector {
    nonisolated let sourceID: String
    private var connectError: (any Error)?

    init(sourceID: String, connectError: (any Error)? = nil) {
        self.sourceID = sourceID
        self.connectError = connectError
    }

    func connect() async throws {
        if let error = connectError {
            connectError = nil
            throw error
        }
    }

    func disconnect() async {}
    func readID() -> String { sourceID }
    func listFiles(at path: String) async throws -> [RemoteFileItem] { [] }
    func localURL(for path: String) async throws -> URL { URL(fileURLWithPath: path) }
    func streamData(for path: String) async throws -> AsyncThrowingStream<Data, Error> { .init { $0.finish() } }
    func scanAudioFiles(from path: String) async throws -> AsyncThrowingStream<RemoteFileItem, Error> { .init { $0.finish() } }
}

private actor StubPalveniDiagnosticPorts: PalveniConnectDiagnosticEndpointOpening {
    let result: Result<UInt16, any Error>
    let status: PalveniConnectPathStatus?
    private(set) var retryingFlags: [Bool] = []

    init(result: Result<UInt16, any Error>, status: PalveniConnectPathStatus?) {
        self.result = result
        self.status = status
    }

    func loopbackPort(for binding: PalveniConnectBinding, retryingDirectPath: Bool) async throws -> UInt16 {
        retryingFlags.append(retryingDirectPath)
        return try result.get()
    }

    func pathStatus(for binding: PalveniConnectBinding) async -> PalveniConnectPathStatus? { status }
}

private actor RebindingPalveniDiagnosticPorts: PalveniConnectDiagnosticEndpointOpening {
    private var ports: [UInt16]
    private var index = 0
    private var retired = false
    private(set) var invalidatedPorts: [UInt16] = []

    init(ports: [UInt16]) {
        self.ports = ports
    }

    func loopbackPort(for binding: PalveniConnectBinding, retryingDirectPath: Bool) async throws -> UInt16 {
        retired = false
        return ports[min(index, ports.count - 1)]
    }

    func activeLoopbackPort(for binding: PalveniConnectBinding) async -> UInt16? {
        retired ? nil : ports[min(index, ports.count - 1)]
    }

    func invalidateLoopbackPort(_ port: UInt16, for binding: PalveniConnectBinding) async {
        invalidatedPorts.append(port)
        if ports[min(index, ports.count - 1)] == port, index + 1 < ports.count {
            index += 1
        }
    }

    func simulateBackgroundCloseTunnels() {
        retired = true
        if index + 1 < ports.count { index += 1 }
    }

    func advanceTo(index newIndex: Int) {
        retired = false
        index = newIndex
    }

    func pathStatus(for binding: PalveniConnectBinding) async -> PalveniConnectPathStatus? { .direct }
}
