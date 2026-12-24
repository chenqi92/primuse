import AVFoundation
import CryptoKit
import Foundation
import Network
import Observation
import PrimuseKit
import UIKit
import XCTest
@testable import Primuse

final class CloudPlaybackSourceConcurrencyTests: XCTestCase {
    @MainActor
    func testEmbyQueuePrefetchFailureOnlyShowsAWarningAfterAnOfflineRequest() async {
        let source = MusicSource(id: UUID().uuidString, name: "Emby fixture", type: .emby)
        // 大小不明的歌只有源能按路径报大小时才自动整份预取;这里服务端报不出来。
        let connector = SizelessConnector(sourceID: source.id)
        let manager = SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in connector })
        let song = Song(id: UUID().uuidString, title: "Next song", fileFormat: .mp3,
                        filePath: "/next.mp3", sourceID: source.id, fileSize: 0)
        defer { manager.deleteSourceCaches(sourceID: source.id) }
        await manager.ensureOfflineAudioSnapshot(for: song)
        let row = manager.offlineAudioSnapshotEntry(for: song)
        let transferStarted = expectation(description: "Unknown-size queue entry attempted a full transfer")
        withObservationTracking {
            _ = row.state
        } onChange: {
            transferStarted.fulfill()
        }

        await manager.cacheForUpcomingPlayback(song: song, queueRank: 0)
        await fulfillment(of: [transferStarted], timeout: 2)
        XCTAssertEqual(row.snapshot, .notCached)

        let offline = await manager.downloadForOfflineBatch(songs: [song])
        XCTAssertEqual(offline.failedCount, 1)
        let failure = row.snapshot
        XCTAssertEqual(failure.state, .failed)
        XCTAssertNotNil(failure.errorMessage)

        await manager.cacheForUpcomingPlayback(song: song, queueRank: 0)
        XCTAssertEqual(row.snapshot, failure)
    }

    @MainActor
    func testFailedEmbyPlaybackMaterializationLeavesSongWithoutAnOfflineWarning() async {
        let source = MusicSource(id: UUID().uuidString, name: "Emby fixture", type: .emby)
        let connector = FixtureRangeConnector(sourceID: source.id, payload: Data())
        let manager = SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in connector })
        let song = Song(id: UUID().uuidString, title: "Recovery", fileFormat: .mp3,
                        filePath: "/recovery.mp3", sourceID: source.id, fileSize: 0)
        defer { manager.deleteSourceCaches(sourceID: source.id) }

        let recovered = await manager.materializeCachedURLForSeeking(for: song)
        XCTAssertNil(recovered)
        XCTAssertEqual(manager.offlineAudioSnapshotEntry(for: song).snapshot, .notCached)
    }

    @MainActor
    func testMaterializationReturnsReadableCacheWithoutAnOfflineDownload() async throws {
        let source = MusicSource(id: UUID().uuidString, name: "Materialization fixture", type: .baiduPan)
        let payload = Data(repeating: 0x42, count: 65_536)
        let connector = FixtureRangeConnector(sourceID: source.id, payload: payload)
        let manager = SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in connector })
        let song = Song(id: UUID().uuidString, title: "Recovered download", fileFormat: .wav,
                        filePath: "/recovered.wav", sourceID: source.id, fileSize: Int64(payload.count))
        defer { manager.deleteSourceCaches(sourceID: source.id) }
        let prepared = await manager.prepareAutomaticOfflineDownload(song: song, forceRedownload: false)
        XCTAssertTrue(prepared)
        XCTAssertNil(manager.cachedURL(for: song))

        let materialized = await manager.materializeCachedURLForSeeking(for: song)
        let playback = try XCTUnwrap(materialized)
        let canonical = manager.cacheURL(for: song)
        let relativePath = source.id + "/" + canonical.lastPathComponent

        XCTAssertEqual(playback.standardizedFileURL, canonical.standardizedFileURL)
        XCTAssertEqual(try Data(contentsOf: playback), payload)
        XCTAssertNil(AudioCacheManager.shared.downloadStore.fileURL(for: relativePath, kind: .original))
        let pinned = await AudioCacheManager.shared.isPinned(path: relativePath)
        XCTAssertFalse(pinned)
        XCTAssertEqual(manager.offlineAudioSnapshot(for: song).state, .cached)
        let requests = await connector.requests()
        XCTAssertEqual(requests.count, 1)
    }

    @MainActor
    func testMaterializationPreservesExistingPinnedDownload() async throws {
        let source = MusicSource(id: UUID().uuidString, name: "Pinned fixture", type: .baiduPan)
        let payload = Data(repeating: 0x43, count: 65_536)
        let connector = FixtureRangeConnector(sourceID: source.id, payload: payload)
        let manager = SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in connector })
        let song = Song(id: UUID().uuidString, title: "Retained download", fileFormat: .wav,
                        filePath: "/retained.wav", sourceID: source.id, fileSize: Int64(payload.count))
        defer { manager.deleteSourceCaches(sourceID: source.id) }
        let result = await manager.downloadForOfflineBatch(songs: [song], compactsAfterPin: false)
        XCTAssertTrue(result.succeeded)
        let relativePath = source.id + "/" + manager.cacheURL(for: song).lastPathComponent
        let download = try XCTUnwrap(
            AudioCacheManager.shared.downloadStore.fileURL(for: relativePath, kind: .original)
        )

        let playback = await manager.materializeCachedURLForSeeking(for: song)

        XCTAssertEqual(playback, download)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(playback)), payload)
        let pinned = await AudioCacheManager.shared.isPinned(path: relativePath)
        XCTAssertTrue(pinned)
        XCTAssertEqual(manager.offlineAudioSnapshot(for: song).state, .pinned)
        let requests = await connector.requests()
        XCTAssertEqual(requests.count, 1)
    }

    @MainActor
    func testRejectedAdaptiveTranscodeRecoversOrStopsWithoutAdvancing() async throws {
        guard let path = ProcessInfo.processInfo.environment["PRIMUSE_TRANSCODE_MUSIC_FIXTURE"] else {
            throw XCTSkip("Requires an ordinary MP3 music fixture for muted playback")
        }
        let audio = try Data(contentsOf: URL(fileURLWithPath: path))
        _ = AppServices.shared
        await Task.yield()
        let modes = ListeningPlayModeStore.shared.ledger
        let historyWasSuspended = PlayHistoryStore.shared.isRecordingSuspended
        let scrobbleWasSuspended = ScrobbleService.shared.isSuspended
        PlayHistoryStore.shared.isRecordingSuspended = true
        ScrobbleService.shared.isSuspended = true
        defer {
            ListeningPlayModeStore.shared.update { $0 = modes }
            PlayHistoryStore.shared.isRecordingSuspended = historyWasSuspended
            ScrobbleService.shared.isSuspended = scrobbleWasSuspended
        }
        for rejectedFormats in [Set(["opus"]), Set(["opus", "mp3"]), Set(["opus", "mp3", "raw"])] {
            let rejectsMP3 = rejectedFormats.contains("mp3")
            let rejectsOriginal = rejectedFormats.contains("raw")
            let server = try WebDAVLifecycleHTTPServer(responseProvider: { request in
                let components = URLComponents(string: "http://localhost" + request.path)
                let format = components?.queryItems?.first(where: { $0.name == "format" })?.value
                if let format, rejectedFormats.contains(format) {
                    return ("application/json", Data(#"{"subsonic-response":{"status":"failed","error":{"code":0,"message":"Transcoding failed"}}}"#.utf8))
                }
                return ("audio/mpeg", audio)
            })
            let port = try await server.start()
            defer { server.stop() }
            let source = MusicSource(id: UUID().uuidString, name: "Transcode fixture", type: .navidrome,
                                     host: "127.0.0.1", port: Int(port))
            let connector = TranscodeFallbackConnector(sourceID: source.id, port: port)
            let manager = SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in connector })
            let suite = "transcode-fallback-\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
            defer {
                defaults.removePersistentDomain(forName: suite)
                try? FileManager.default.removeItem(at: directory)
            }
            let settings = PlaybackSettingsStore(defaults: defaults)
            settings.outputMode = .effects
            settings.prewarmQueueCount = 0
            settings.audioCacheEnabled = false
            settings.replayGainEnabled = false
            settings.gaplessEnabled = false
            settings.crossfadeEnabled = false
            let player = AudioPlayerService(sourceManager: manager, playbackSettings: settings,
                playbackSessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json")))
            let song = Song(id: UUID().uuidString, title: "Music fallback", duration: 30, fileFormat: .mp3,
                            filePath: "/music.mp3", sourceID: source.id)
            let next = Song(id: UUID().uuidString, title: "Must not advance", duration: 30, fileFormat: .mp3,
                            filePath: "/next.mp3", sourceID: source.id)
            defer {
                player.stop()
                CloudPlaybackSource.cancelSessions(sourceID: source.id)
                manager.deleteAudioCache(for: song)
                for format in StreamTranscodeFormat.allCases {
                    if let cached = manager.completedAdaptiveTranscodeURL(for: song, bitRateKbps: 128, format: format) {
                        try? FileManager.default.removeItem(at: cached)
                    }
                }
            }
            await Task.yield()
            player.audioEngine.setVolume(0, persist: false)
            player.setQueue([song, next])
            player.shuffleEnabled = false
            player.repeatMode = .off
            let url = try await manager.resolveURL(
                for: song, transcodePlanOverride: .transcode(bitRateKbps: 128, format: .opus)
            )
            await player.play(song: song, from: url, bypassSystemMediaPlayback: true, shouldRecordPlaybackStart: false)
            XCTAssertEqual(player.isPlaying, !rejectsOriginal)
            XCTAssertEqual(player.audioEngine.isActuallyPlaying, !rejectsOriginal)
            XCTAssertEqual(player.currentSong?.id, song.id)
            XCTAssertEqual(player.currentIndex, 0)
            XCTAssertEqual(player.activeTranscodePlan, rejectsMP3 ? .original : .transcode(bitRateKbps: 128))
            if rejectsOriginal { XCTAssertNotNil(player.lastPlaybackError) }
            else { XCTAssertNil(player.adaptiveTranscodeFallbackPlayID) }
            let plans = await connector.plans
            XCTAssertEqual(plans, rejectsMP3
                ? [.transcode(bitRateKbps: 128, format: .opus), .transcode(bitRateKbps: 128), .original]
                : [.transcode(bitRateKbps: 128, format: .opus), .transcode(bitRateKbps: 128)])
            XCTAssertNil(manager.completedAdaptiveTranscodeURL(for: song, bitRateKbps: 128, format: .opus))
            XCTAssertNil(manager.cachedURL(for: song), "Transcoded audio must not replace the original cache")
        }
    }

    @MainActor
    func testTranscodeFallbackCannotRestartPausedSupersededOrInvalidatedPlayback() async throws {
        for invalidation in ["pause", "new-song", "source"] {
            let sourceID = UUID().uuidString
            let suite = "transcode-ownership-\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
            defer {
                defaults.removePersistentDomain(forName: suite)
                try? FileManager.default.removeItem(at: directory)
            }
            let player = AudioPlayerService(playbackSettings: PlaybackSettingsStore(defaults: defaults),
                playbackSessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json")),
                activateAudioSession: { _ in XCTFail("An abandoned fallback must not activate audio") })
            defer { player.stop() }
            let song = Song(id: UUID().uuidString, title: "Abandoned", fileFormat: .mp3,
                            filePath: "/music.mp3", sourceID: sourceID)
            player.currentSong = song
            player.registerPlayIntent()
            player.playID = UUID()
            player.beginAutomaticAdvanceTransport(itemID: song.id, reason: "test")
            let id = try XCTUnwrap(player.playID)
            let epoch = CloudPlaybackSource.streamEpochTicket(sourceID: sourceID)
            switch invalidation {
            case "pause": player.registerPauseOrStopIntent()
            case "new-song": player.playID = UUID()
            default: CloudPlaybackSource.cancelSessions(sourceID: sourceID)
            }
            let handled = await player.retryAdaptiveTranscodeAfterStartupFailure(
                song: song, failedPlan: .transcode(bitRateKbps: 128, format: .opus),
                playID: id, sourceStreamEpoch: epoch
            )
            XCTAssertTrue(handled)
            XCTAssertNil(player.lastPlaybackError)
            XCTAssertFalse(player.isPlaying)
        }
    }

    func testLegacySourceCleanupOnlyRemovesExistingFamiliesAndPreservesScopedCaches() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let song = Song(id: "removed", title: "Cache fixture", fileFormat: .mp3,
                        filePath: "/album/song.mp3", sourceID: "removed-source")
        let name = CacheFileNamePolicy.legacySanitized(path: song.filePath)
        let family = AudioCachePathFamily.relativePaths(for: name)
        for file in family { try Data("old".utf8).write(to: root.appendingPathComponent(file)) }
        let retained = root.appendingPathComponent("another-source", isDirectory: true)
        try FileManager.default.createDirectory(at: retained, withIntermediateDirectories: true)
        let retainedFile = retained.appendingPathComponent(name)
        try Data("keep".utf8).write(to: retainedFile)
        let unrelated = root.appendingPathComponent("unrelated.mp3")
        try Data("keep".utf8).write(to: unrelated)
        let uncached = (0..<512).map {
            Song(id: "missing-\($0)", title: "Missing", fileFormat: .mp3,
                 filePath: "/missing/\($0).mp3", sourceID: song.sourceID)
        }
        await SourceManager.removeLegacyWebDAVCaches(for: uncached + [song], root: root)
        XCTAssertTrue(family.allSatisfy { !FileManager.default.fileExists(atPath: root.appendingPathComponent($0).path) })
        XCTAssertEqual(try Data(contentsOf: retainedFile), Data("keep".utf8))
        XCTAssertEqual(try Data(contentsOf: unrelated), Data("keep".utf8))
    }

    @MainActor
    func testAliasesOfOneFileCannotRunConcurrentOfflineWriters() async throws {
        let source = MusicSource(id: UUID().uuidString, name: "Range fixture", type: .baiduPan)
        let payload = Data(repeating: 0x42, count: 65_536)
        let gate = BlockingFetchGate()
        let connector = FixtureRangeConnector(sourceID: source.id, payload: payload, trailingGate: gate)
        let manager = SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in connector })
        let first = Song(id: UUID().uuidString, title: "First entry", fileFormat: .mp3,
                         filePath: "/shared.mp3", sourceID: source.id, fileSize: Int64(payload.count))
        var alias = first
        alias.id = UUID().uuidString
        await manager.ensureOfflineAudioSnapshot(for: first)
        let firstTask = Task { await manager.cacheForUpcomingPlayback(song: first, prefersCompleteFile: true) }
        defer { firstTask.cancel(); manager.deleteAudioCache(for: first) }
        let deadline = Date().addingTimeInterval(5)
        while !(await gate.hasStarted()), Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        let started = await gate.hasStarted()
        guard started else { await gate.release(); XCTFail("First transfer did not start"); return }
        let secondTask = Task { await manager.cacheForUpcomingPlayback(song: alias, prefersCompleteFile: true) }
        defer { secondTask.cancel() }
        try await Task.sleep(for: .milliseconds(250))
        let concurrentRequests = await connector.requests()
        await gate.release()
        await firstTask.value
        await secondTask.value
        XCTAssertEqual(concurrentRequests.count, 1, "Aliases must not share an active staging writer")
        let requests = await connector.requests()
        XCTAssertEqual(requests.count, 1, "The waiter should reuse the first completed download")
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(manager.cachedURL(for: alias))), payload)
    }

    func testSmallPlaybackChunksRetainAlignmentAndReuseCachedBytes() async throws {
        let sourceID = UUID().uuidString
        let directory = try makeTemporaryDirectory()
        let cacheURL = directory.appendingPathComponent("bounded.mp3")
        let payload = Data((0..<1_048_576).map { UInt8(truncatingIfNeeded: $0) })
        let connector = FixtureRangeConnector(sourceID: sourceID, payload: payload)
        defer {
            CloudPlaybackSource.cancelSessions(sourceID: sourceID)
            try? FileManager.default.removeItem(at: directory)
        }
        let song = Song(id: sourceID, title: "Bounded read", fileFormat: .mp3,
                        filePath: "/bounded.mp3", sourceID: sourceID, fileSize: Int64(payload.count))
        let input = try XCTUnwrap(CloudPlaybackSource.makeInputSource(
            song: song, totalLength: Int64(payload.count), connector: connector,
            cacheURL: cacheURL, streamEpoch: CloudPlaybackSource.streamEpochTicket(sourceID: sourceID),
            prefetchAhead: 0, allowsTrailingFill: false, chunkBytes: 256 * 1024
        ) as? CloudInputSourceObjC)
        for offset in [0, 262_140, 262_144, 262_200, 600_000] {
            let read = Self.read(input, byteCount: 4, offset: offset)
            XCTAssertTrue(read.success)
            XCTAssertEqual(read.data, payload.subdata(in: offset..<(offset + 4)))
        }
        let requests = await connector.requests()
        XCTAssertEqual(requests.map(\.offset), [0, 262_144, 524_288])
        XCTAssertEqual(requests.map(\.length), [262_144, 262_144, 262_144])
    }

    @MainActor
    func testMusicInterruptionRecoveryAcrossLocalCachedRangeAndRepeatPlayback() async throws {
        guard let path = ProcessInfo.processInfo.environment["PRIMUSE_BUFFERING_MUSIC_FIXTURE"] else {
            throw XCTSkip("Requires an ordinary music WAV fixture for muted playback recovery")
        }
        let url = URL(fileURLWithPath: path)
        let payload = try Data(contentsOf: url)
        _ = AppServices.shared
        await Task.yield()
        let audioSession = AudioSessionManager.shared
        let previousBegan = audioSession.onInterruptionBegan
        let previousEnded = audioSession.onInterruptionEnded
        let previousConfiguration = audioSession.onConfigurationChange
        let modes = ListeningPlayModeStore.shared.ledger
        let historyWasSuspended = PlayHistoryStore.shared.isRecordingSuspended
        let scrobbleWasSuspended = ScrobbleService.shared.isSuspended
        PlayHistoryStore.shared.isRecordingSuspended = true
        ScrobbleService.shared.isSuspended = true
        defer {
            audioSession.onInterruptionBegan = previousBegan
            audioSession.onInterruptionEnded = previousEnded
            audioSession.onConfigurationChange = previousConfiguration
            ListeningPlayModeStore.shared.update { $0 = modes }
            PlayHistoryStore.shared.isRecordingSuspended = historyWasSuspended
            ScrobbleService.shared.isSuspended = scrobbleWasSuspended
        }
        func waitFor(_ label: String, _ condition: () -> Bool) async throws {
            let deadline = Date().addingTimeInterval(15)
            while !condition(), Date() < deadline {
                try await Task.sleep(for: .milliseconds(50))
            }
            guard condition() else {
                XCTFail("Interruption recovery timed out: \(label)")
                throw URLError(.timedOut)
            }
        }
        for mode in ["local", "cached", "range", "repeat-gapless", "repeat-crossfade"] {
            let directory = try makeTemporaryDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            let suite = "MusicInterruptionTests.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let settings = PlaybackSettingsStore(defaults: defaults)
            settings.outputMode = .effects
            settings.prewarmQueueCount = 0
            settings.skipLeadingSilenceEnabled = false
            settings.skipTrailingSilenceEnabled = false
            settings.replayGainEnabled = false
            settings.gaplessEnabled = mode == "repeat-gapless"
            settings.crossfadeEnabled = mode == "repeat-crossfade"
            settings.audioCacheEnabled = mode == "cached"
            let repeats = mode.hasPrefix("repeat-")
            let usesSource = mode == "cached" || mode == "range"
            let source = MusicSource(id: UUID().uuidString, name: "Interruption fixture", type: .webdav)
            let connector = FixtureRangeConnector(sourceID: source.id, payload: payload)
            let sourceManager = usesSource ? SourceManager(
                sourcesProvider: { [source] }, connectorFactory: { _ in connector }
            ) : nil
            let song = Song(id: UUID().uuidString, title: "Music interruption \(mode)",
                            duration: repeats ? 6 : 30, fileFormat: .wav,
                            filePath: usesSource ? "/music.wav" : path, sourceID: source.id,
                            fileSize: Int64(payload.count), cueStartTime: 30,
                            cueEndTime: repeats ? 36 : 60)
            if mode == "cached", let sourceManager {
                let deadline = Date().addingTimeInterval(3)
                while !(await sourceManager.prepareAutomaticOfflineDownload(song: song, forceRedownload: false)) {
                    guard Date() < deadline else { throw URLError(.timedOut) }
                    try await Task.sleep(for: .milliseconds(20))
                }
                let cached = sourceManager.cacheURL(for: song)
                try FileManager.default.createDirectory(at: cached.deletingLastPathComponent(), withIntermediateDirectories: true)
                try payload.write(to: cached)
                XCTAssertNotNil(sourceManager.cachedURL(for: song))
            }
            let player = AudioPlayerService(sourceManager: sourceManager, playbackSettings: settings,
                playbackSessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json")))
            defer {
                player.stop()
                CloudPlaybackSource.cancelSessions(sourceID: source.id)
                sourceManager?.deleteAudioCache(for: song)
            }
            await Task.yield()
            player.playbackMetadataSourceType = { _ in usesSource ? .webdav : .local }
            player.audioEngine.setVolume(0, persist: false)
            player.setQueue([song])
            player.shuffleEnabled = false
            player.repeatMode = repeats ? .one : .off
            await player.play(song: song)
            try await waitFor("\(mode) initial playback") { player.audioEngine.isActuallyPlaying && player.currentTime > 1 }
            XCTAssertEqual(player.activeDecoderKind, mode == "range" ? .cloudStream : .native)
            if repeats {
                let ticket = player.playbackAdvancePolicy.activeTicket
                try await waitFor("\(mode) repeated boundary") {
                    player.playbackAdvancePolicy.activeTicket != ticket && player.currentTime > 1
                }
            } else {
                player.seek(to: 12, startPlaying: true)
                try await waitFor("\(mode) seek") { !player.isLoading && player.audioEngine.isActuallyPlaying && player.currentTime >= 12 }
            }
            for configurationFirst in [false, true] {
                player.syncPlaybackProgressFromEngine()
                player.updateNowPlayingInfo()
                let frozen = player.currentTime
                let eventTime = Date()
                player.audioEngine.stopPlayback()
                if configurationFirst { audioSession.onConfigurationChange?(eventTime, nil) }
                audioSession.onInterruptionBegan?(eventTime)
                XCTAssertTrue(player.interruptionResumePolicy.isAwaitingInterruptionEnd, mode)
                XCTAssertEqual(player.pendingRecoveryTime, frozen, accuracy: 0.1, mode)
                audioSession.onInterruptionEnded?(true)
                try await waitFor("\(mode) resumed") { !player.isLoading && player.audioEngine.isActuallyPlaying }
                player.syncPlaybackProgressFromEngine()
                XCTAssertEqual(player.currentTime, frozen, accuracy: 0.75, mode)
                let resumed = player.currentTime
                try await waitFor("\(mode) progressing") { player.currentTime > resumed + 0.25 }
                print("INTERRUPTION_RECOVERY mode=\(mode) configurationFirst=\(configurationFirst) frozen=\(frozen) resumed=\(resumed)")
            }
        }
    }

    @MainActor
    func testDeviceLargeWebDAVMusicSurvivesNetworkStalls() async throws {
        guard let address = ProcessInfo.processInfo.environment["PRIMUSE_LARGE_AUDIO_QA_URL"],
              let base = URL(string: address), let host = base.host else {
            throw XCTSkip("Requires the controlled Range server and a real music WAV larger than 1 GB")
        }
        #if targetEnvironment(simulator)
        throw XCTSkip("This opt-in regression exercises a physical iPhone")
        #else
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        func request(_ path: String, stall: Double? = nil) async throws -> [String: Any] {
            var request = URLRequest(url: base.appendingPathComponent(path))
            if let stall {
                request.httpMethod = "POST"
                request.httpBody = try JSONSerialization.data(withJSONObject: ["stall_seconds": stall])
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            }
            let (data, response) = try await session.data(for: request)
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
            return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        }
        func waitFor(_ label: String, timeout: Double, _ predicate: () -> Bool) async throws {
            let deadline = ProcessInfo.processInfo.systemUptime + timeout
            while !predicate(), ProcessInfo.processInfo.systemUptime < deadline {
                try await Task.sleep(for: .milliseconds(200))
            }
            guard predicate() else {
                XCTFail("Large WebDAV music timed out: \(label)")
                throw URLError(.timedOut)
            }
        }
        let manifest = try await request("manifest")
        let size = try XCTUnwrap(manifest["size"] as? NSNumber).int64Value
        XCTAssertGreaterThan(size, 1_000_000_000)
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let suite = "LargeWebDAVMusicTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = PlaybackSettingsStore(defaults: defaults)
        settings.prewarmQueueCount = 0
        settings.skipLeadingSilenceEnabled = false
        settings.skipTrailingSilenceEnabled = false
        settings.gaplessEnabled = false
        settings.crossfadeEnabled = false
        settings.audioCacheEnabled = true
        let source = MusicSource(id: "large-music-qa-\(UUID().uuidString)", name: "Large music QA",
                                 type: .webdav, host: host, port: base.port, useSsl: false)
        let connector = WebDAVSource(sourceID: source.id, host: host, port: base.port, useSsl: false,
                                     username: "", password: "")
        let manager = SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in connector })
        let song = Song(id: UUID().uuidString, title: "林试杰 · 某首歌（演唱会大文件测试）",
                        duration: 900, fileFormat: .wav, filePath: "/music.wav", sourceID: source.id,
                        fileSize: size, cueStartTime: 270.64, cueEndTime: 1170.64)
        let player = AudioPlayerService(sourceManager: manager, playbackSettings: settings,
                                        playbackSessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json")))
        player.playbackMetadataSourceType = { _ in .webdav }
        defer {
            player.stop()
            manager.deleteAudioCache(for: song)
        }
        player.audioEngine.setVolume(0.12, persist: false)
        player.setQueue([song])
        let url = try await manager.resolveURL(for: song)
        XCTAssertEqual(url.scheme, SourceManager.cloudStreamingScheme)
        await player.play(song: song, from: url, bypassSystemMediaPlayback: true, shouldRecordPlaybackStart: false)
        try await waitFor("initial playback", timeout: 30) { player.currentTime > 2 && player.audioEngine.isActuallyPlaying }
        XCTAssertEqual(player.activeDecoderKind, .cloudStream)
        print("LARGE_MUSIC_QA started bytes=\(size) position=\(player.currentTime)")
        try await waitFor("continuous playback past original failure position", timeout: 115) { player.currentTime > 100 }
        let originalID = player.playID
        let originalNode = try XCTUnwrap(player.audioEngine.visualizerTapNode)
        _ = try await request("control", stall: 25)
        try await waitFor("first buffering", timeout: 20) { player.isRemotePlaybackBuffering }
        let frozen = player.currentTime
        try await Task.sleep(for: .seconds(4))
        XCTAssertEqual(player.currentTime, frozen, accuracy: 0.1)
        XCTAssertTrue(player.isPlaybackActive)
        XCTAssertFalse(player.isLoading)
        XCTAssertEqual(originalNode.engine?.isRunning, true)
        try await waitFor("automatic refill", timeout: 30) { !player.isRemotePlaybackBuffering && player.currentTime > frozen + 3 }
        XCTAssertEqual(player.playID, originalID)
        XCTAssertTrue(player.audioEngine.visualizerTapNode === originalNode)
        XCTAssertEqual(player.decodedBufferRecoveryAttempts, 0)
        print("LARGE_MUSIC_QA same-stream-refill frozen=\(frozen) resumed=\(player.currentTime)")

        _ = try await request("control", stall: 25)
        try await waitFor("second buffering", timeout: 20) { player.isRemotePlaybackBuffering }
        player.togglePlayPause()
        let paused = player.currentTime
        try await Task.sleep(for: .seconds(27))
        XCTAssertFalse(player.isPlaying)
        XCTAssertFalse(player.interruptionResumePolicy.playbackIsIntended)
        XCTAssertEqual(player.currentTime, paused, accuracy: 0.1)
        player.resume()
        try await waitFor("manual resume", timeout: 15) { player.currentTime > paused + 3 }
        print("LARGE_MUSIC_QA manual-pause-resume position=\(player.currentTime)")

        _ = try await request("control", stall: 65)
        try await waitFor("timeout buffering", timeout: 20) { player.isRemotePlaybackBuffering }
        let beforeTimeout = player.currentTime
        try await waitFor("bounded timeout", timeout: 40) { !player.isPlaying && !player.isLoading }
        XCTAssertEqual(player.currentSong?.id, song.id)
        XCTAssertEqual(player.currentTime, beforeTimeout, accuracy: 0.5)
        XCTAssertTrue(player.needsPlaybackRecovery)
        _ = try await request("control", stall: 0)
        let metrics = try await request("metrics")
        XCTAssertEqual((metrics["full_requests"] as? NSNumber)?.intValue, 0)
        XCTAssertLessThan(try XCTUnwrap(metrics["bytes_sent"] as? NSNumber).int64Value, size / 4)
        print("LARGE_MUSIC_QA complete position=\(player.currentTime) metrics=\(metrics)")
        #endif
    }

    @MainActor
    func testRemoteBufferingKeepsPositionAndTransportAvailable() async throws {
        try await withBufferingPlayer { player in
            let empty = DecodedBufferGate.Snapshot(
                bufferedDuration: 0, bufferedBytes: 0, bufferCount: 0, decodingFinished: false
            )
            XCTAssertTrue(player.handleRemotePlaybackBuffering(snapshot: empty, now: 112.6))
            XCTAssertEqual(player.currentTime, 92)
            XCTAssertTrue(player.isPlaybackActive)
            XCTAssertFalse(player.isPlaybackActuallyActive)
            XCTAssertFalse(player.isLoading)
            XCTAssertEqual(player.decodedBufferRecoveryAttempts, 0)
            XCTAssertNil(player.localPlaybackClockDecision(isTransitioning: false).visibleTime)
            XCTAssertFalse(player.localPlaybackClockDecision(isTransitioning: false).shouldRunTrackEndWatchdog)
            player.resume()
            XCTAssertTrue(player.isRemotePlaybackBuffering)
            XCTAssertEqual(player.remotePlaybackBufferingStartedAt, 100)

            player.togglePlayPause()
            XCTAssertFalse(player.isPlaying)
            XCTAssertFalse(player.interruptionResumePolicy.playbackIsIntended)
            let refilled = DecodedBufferGate.Snapshot(
                bufferedDuration: 8, bufferedBytes: 2_822_400, bufferCount: 43, decodingFinished: false
            )
            XCTAssertFalse(player.handleRemotePlaybackBuffering(snapshot: refilled, now: 113))
            XCTAssertFalse(player.isPlaying)
            XCTAssertNil(player.remotePlaybackBufferingStartedAt)
        }
    }

    @MainActor
    func testRemoteBufferingResumesSameAudioNodeAfterSlowRefill() async throws {
        guard let path = ProcessInfo.processInfo.environment["PRIMUSE_BUFFERING_MUSIC_FIXTURE"] else {
            throw XCTSkip("Requires an ordinary music WAV fixture for the muted audio-node test")
        }
        let file = try AVAudioFile(forReading: URL(fileURLWithPath: path))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(
            pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.processingFormat.sampleRate * 4)
        ))
        try file.read(into: buffer)
        XCTAssertGreaterThan(buffer.frameLength, AVAudioFrameCount(file.processingFormat.sampleRate * 2))
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let suite = "RemotePlaybackBufferingAudioTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let player = AudioPlayerService(
            playbackSettings: PlaybackSettingsStore(defaults: defaults),
            playbackSessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json"))
        )
        defer { player.stop() }
        player.audioEngine.setVolume(0, persist: false)
        try AudioSessionManager.shared.requirePlaybackSession()
        try player.audioEngine.configure(outputMode: .highFidelity, directSourceFormat: file.processingFormat, isDSDCarrier: false)
        (player.audioEngine.visualizerTapNode as? AVAudioPlayerNode)?.volume = 0
        player.currentSong = Song(id: UUID().uuidString, title: "Music refill fixture", fileFormat: .wav,
                                  filePath: path, sourceID: "buffering-fixture")
        player.activeDecoderKind = .cloudStream
        player.playID = UUID()
        let originalID = player.playID
        player.registerPlayIntent()
        player.hasPreparedLocalPlayback = true
        player.audioEngine.scheduleBuffer(buffer)
        XCTAssertTrue(player.audioEngine.play())
        player.isPlaying = true
        try await Task.sleep(for: .milliseconds(250))
        let originalNode = try XCTUnwrap(player.audioEngine.visualizerTapNode)
        let empty = DecodedBufferGate.Snapshot(
            bufferedDuration: 0, bufferedBytes: 0, bufferCount: 0, decodingFinished: false
        )
        XCTAssertTrue(player.handleRemotePlaybackBuffering(snapshot: empty, now: 100))
        let frozenTime = player.currentTime
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(originalNode.engine?.isRunning, true)
        XCTAssertNil(player.audioEngine.currentTime)
        XCTAssertTrue(player.handleRemotePlaybackBuffering(snapshot: empty, now: 112.6))
        XCTAssertEqual(player.currentTime, frozenTime)
        let refilled = DecodedBufferGate.Snapshot(
            bufferedDuration: 3, bufferedBytes: 1_058_400, bufferCount: 17, decodingFinished: false
        )
        XCTAssertTrue(player.handleRemotePlaybackBuffering(snapshot: refilled, now: 113))
        XCTAssertTrue(player.audioEngine.isActuallyPlaying)
        XCTAssertTrue(player.audioEngine.visualizerTapNode === originalNode)
        XCTAssertEqual(player.playID, originalID)
        XCTAssertEqual(player.decodedBufferRecoveryAttempts, 0)
        XCTAssertFalse(player.isLoading)
        try await Task.sleep(for: .milliseconds(150))
        let resumedTime = try XCTUnwrap(player.audioEngine.currentTime)
        XCTAssertGreaterThan(resumedTime, frozenTime)
        XCTAssertLessThan(resumedTime - frozenTime, 0.5)
    }

    @MainActor
    func testRemoteBufferingTimeoutPreservesCuePositionWithoutLoadingEntireFile() async throws {
        try await withBufferingPlayer { player in
            let songID = player.currentSong?.id
            let empty = DecodedBufferGate.Snapshot(
                bufferedDuration: 0, bufferedBytes: 0, bufferCount: 0, decodingFinished: false
            )
            XCTAssertTrue(player.handleRemotePlaybackBuffering(snapshot: empty, now: 130))
            XCTAssertEqual(player.currentSong?.id, songID)
            XCTAssertEqual(player.currentTime, 92)
            XCTAssertEqual(player.pendingRecoveryTime, 92)
            XCTAssertTrue(player.needsPlaybackRecovery)
            XCTAssertFalse(player.isPlaying)
            XCTAssertFalse(player.isLoading)
            XCTAssertNil(player.remotePlaybackBufferingStartedAt)
        }
    }

    @MainActor
    func testNewDecodedGateDiscardsPreviousBufferingWait() async throws {
        try await withBufferingPlayer { player in
            let replacementID = UUID()
            player.playID = replacementID
            player.installDecodedBufferGate(
                DecodedBufferGate(maxBufferedDuration: 8, maxBufferedBytes: 32_000_000, maxBufferCount: 384),
                playID: replacementID
            )
            XCTAssertNil(player.remotePlaybackBufferingStartedAt)
            XCTAssertFalse(player.isRemotePlaybackBuffering)
        }
    }

    @MainActor
    func testInterruptionDuringRemoteBufferingRecoversAtFrozenPosition() async throws {
        try await withBufferingPlayer { player in
            let manager = AudioSessionManager.shared
            let originalPlayID = player.playID
            let position = player.duration - 0.25
            player.currentTime = position
            player.updateNowPlayingInfo()
            XCTAssertFalse(player.lastPublishedPlaybackWasActive)

            manager.onInterruptionBegan?(Date().addingTimeInterval(10))
            XCTAssertTrue(player.interruptionResumePolicy.isAwaitingInterruptionEnd)
            XCTAssertTrue(player.needsPlaybackRecovery)
            XCTAssertEqual(player.currentTime, position)
            XCTAssertEqual(player.pendingRecoveryTime, position)
            XCTAssertNil(player.remotePlaybackBufferingStartedAt)

            manager.onInterruptionBegan?(Date().addingTimeInterval(20))
            XCTAssertEqual(player.pendingRecoveryTime, position)
            manager.onInterruptionEnded?(true)
            XCTAssertFalse(player.interruptionResumePolicy.isAwaitingInterruptionEnd)
            XCTAssertNotEqual(player.playID, originalPlayID)
            XCTAssertTrue(player.isLoading)
            XCTAssertEqual(player.currentTime, position)
            XCTAssertFalse(player.isAtTrackEnd)
        }
    }

    @MainActor
    func testConfigurationChangeBeforeBufferingInterruptionRetainsRecovery() async throws {
        try await withBufferingPlayer { player in
            let manager = AudioSessionManager.shared
            let originalPlayID = player.playID
            player.updateNowPlayingInfo()
            manager.onConfigurationChange?(Date().addingTimeInterval(10), nil)
            XCTAssertEqual(player.pendingRecoveryTime, 92)
            XCTAssertTrue(player.hasConfigurationRecoveryActivityEvidence)
            XCTAssertNil(player.remotePlaybackBufferingStartedAt)

            manager.onInterruptionBegan?(Date().addingTimeInterval(20))
            XCTAssertTrue(player.interruptionResumePolicy.isAwaitingInterruptionEnd)
            manager.onInterruptionEnded?(true)
            XCTAssertNotEqual(player.playID, originalPlayID)
            XCTAssertTrue(player.isLoading)
            XCTAssertEqual(player.currentTime, 92)
        }
    }

    @MainActor
    func testDeniedBufferingInterruptionWaitsForManualSamePositionResume() async throws {
        try await withBufferingPlayer { player in
            let manager = AudioSessionManager.shared
            let originalPlayID = player.playID
            player.updateNowPlayingInfo()
            manager.onInterruptionBegan?(Date().addingTimeInterval(10))
            manager.onInterruptionEnded?(false)
            XCTAssertEqual(player.playID, originalPlayID)
            XCTAssertFalse(player.isPlaying)
            XCTAssertFalse(player.isLoading)
            XCTAssertFalse(player.interruptionResumePolicy.playbackIsIntended)
            XCTAssertEqual(player.pendingRecoveryTime, 92)

            player.resume()
            XCTAssertNotEqual(player.playID, originalPlayID)
            XCTAssertTrue(player.isLoading)
            XCTAssertEqual(player.currentTime, 92)
        }
    }

    @MainActor
    func testManualPauseDuringBufferingInterruptionPreventsAutomaticResume() async throws {
        try await withBufferingPlayer { player in
            let manager = AudioSessionManager.shared
            player.updateNowPlayingInfo()
            manager.onInterruptionBegan?(Date().addingTimeInterval(10))
            player.pause()
            let pausedPlayID = player.playID
            manager.onInterruptionEnded?(true)
            XCTAssertEqual(player.playID, pausedPlayID)
            XCTAssertFalse(player.isPlaying)
            XCTAssertFalse(player.isLoading)
            XCTAssertFalse(player.interruptionResumePolicy.playbackIsIntended)
            XCTAssertEqual(player.currentTime, 92)
            XCTAssertEqual(player.pendingRecoveryTime, 92)
        }
    }

    @MainActor
    private func withBufferingPlayer(_ body: (AudioPlayerService) throws -> Void) async throws {
        _ = AppServices.shared
        await Task.yield()
        let manager = AudioSessionManager.shared
        let previousBegan = manager.onInterruptionBegan
        let previousEnded = manager.onInterruptionEnded
        let previousConfiguration = manager.onConfigurationChange
        defer {
            manager.onInterruptionBegan = previousBegan
            manager.onInterruptionEnded = previousEnded
            manager.onConfigurationChange = previousConfiguration
        }
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let suite = "RemotePlaybackBufferingTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let player = AudioPlayerService(
            playbackSettings: PlaybackSettingsStore(defaults: defaults),
            playbackSessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json")),
            activateAudioSession: { _ in XCTFail("Buffer-health tests must not start an audio session") }
        )
        defer { player.stop() }
        await Task.yield()
        player.currentSong = Song(id: UUID().uuidString, title: "Remote CUE track", fileFormat: .wav,
                                  filePath: "album.wav", sourceID: "buffering-fixture", fileSize: 682_103_954,
                                  cueStartTime: 270.64, cueEndTime: 557.47)
        player.currentTime = 92
        player.duration = 287
        player.playID = UUID()
        player.activeDecoderKind = .cloudStream
        player.hasPreparedLocalPlayback = true
        player.registerPlayIntent()
        player.isPlaying = true
        player.remotePlaybackBufferingStartedAt = 100
        try body(player)
    }

    @MainActor
    func testSearchSelectionReusesRangeStreamingWithoutFullDownload() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let localURL = directory.appendingPathComponent("download.mp3")
        try Data(repeating: 0, count: 4096).write(to: localURL)
        let library = MusicLibrary(storageDirectory: directory.appendingPathComponent("library"))
        for sourceType in [MusicSourceType.pan123, .baiduPan] {
            let sourceID = "search-stream-\(UUID().uuidString)"
            let source = MusicSource(id: sourceID, name: "Search streaming fixture", type: sourceType)
            let connector = CompleteArtworkFixtureConnector(
                sourceID: sourceID, payloads: [:], localURLs: ["file-id": localURL]
            )
            let manager = SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in connector })
            for format in [AudioFormat.mp3, .flac] {
                let snapshot = Song(id: UUID().uuidString, title: "Search result", fileFormat: format,
                                    filePath: "file-id", sourceID: sourceID, fileSize: 0)
                var latest = snapshot
                latest.fileSize = 9_000_000
                library.addSongs([latest], affectedSourceIDs: [sourceID])
                await library.waitForPendingIndex()
                let selected = try XCTUnwrap(SearchPlaybackSelectionPolicy.currentSong(for: snapshot, in: library))
                let url = try await manager.resolveURL(for: selected, acquirePlaybackCacheLease: false)
                XCTAssertEqual(url.scheme, SourceManager.cloudStreamingScheme)
                let fullDownloads = await connector.localURLRequestCount(for: "file-id")
                XCTAssertEqual(fullDownloads, 0)
            }
        }
    }

    @MainActor
    func testFileRequestFailuresNeverImmediatelyParkOtherSongs() {
        let errors: [Error] = [
            URLError(.timedOut), URLError(.badServerResponse), URLError(.fileDoesNotExist),
            SourceError.connectionFailed("short range"), SourceError.timeout,
            MetadataBackfillService.BackfillRangeExpansionError(format: "FLAC"),
            MetadataBackfillService.BackfillRangeExpansionError(format: "ogg"),
            CloudDriveError.invalidResponse, CloudDriveError.permissionDenied(.fileRead),
            CloudDriveError.apiError(403, "file access denied"),
            CloudDriveError.apiError(503, "object temporarily unavailable"),
        ]
        for error in errors {
            XCTAssertFalse(MetadataBackfillService.isSourceUnavailableBackfillError(error))
        }
        XCTAssertTrue(MetadataBackfillService.needsSourceEndpointProbe(URLError(.timedOut)))
        XCTAssertTrue(MetadataBackfillService.needsSourceEndpointProbe(SourceError.timeout))
        XCTAssertFalse(MetadataBackfillService.needsSourceEndpointProbe(URLError(.badServerResponse)))
        let rangeError = MetadataBackfillService.BackfillRangeExpansionError(format: "FLAC")
        XCTAssertTrue(MetadataBackfillService.isTransientBackfillError(rangeError))
        XCTAssertFalse(MetadataBackfillService.needsSourceEndpointProbe(rangeError))

        // 网盘自家的业务码和 HTTP 码不共用编号空间 —— 光鸭的 101(内部错误)、
        // 116(签名无效)与文件本身无关,按 HTTP 语义判成永久失败,会让一整批
        // 标签完好的歌显示成「信息不完善」,非得用户手动重新检查才恢复。
        XCTAssertTrue(
            MetadataBackfillService.isTransientBackfillError(
                CloudDriveError.apiError(101, "internal business error")
            )
        )
        XCTAssertTrue(
            MetadataBackfillService.isTransientBackfillError(
                CloudDriveError.apiError(116, "invalid sign")
            )
        )
        // 资源本身读不到的仍然是永久失败,不该反复消耗配额。
        XCTAssertFalse(
            MetadataBackfillService.isTransientBackfillError(
                CloudDriveError.apiError(404, "not found")
            )
        )
        XCTAssertFalse(
            MetadataBackfillService.isTransientBackfillError(
                CloudDriveError.apiError(410, "gone")
            )
        )
    }

    @MainActor
    func testSourceAccountAndRateLimitFailuresStillParkTheSource() {
        let errors: [Error] = [
            SourceConnectionTerminalError(message: "Account locked"),
            SourceError.authenticationFailed, SourceError.credentialUnavailable("Unavailable"),
            CloudDriveError.notAuthenticated, CloudDriveError.tokenExpired,
            CloudDriveError.permissionDenied(.accountAccess),
            CloudDriveError.rateLimited, CloudDriveError.apiError(429, "Retry later"),
            CloudDriveError.apiError(401, "Authentication required"),
        ]
        for error in errors {
            XCTAssertTrue(MetadataBackfillService.isSourceUnavailableBackfillError(error))
        }
    }

    func testWebDAVLateReadsAfterDisconnectReturnCancellation() async throws {
        let source = WebDAVSource(
            sourceID: "webdav-disconnected-\(UUID().uuidString)",
            host: "webdav-disconnected.invalid",
            useSsl: true,
            username: "",
            password: ""
        )
        await source.disconnect()

        do {
            _ = try await source.fetchRange(path: "/song.flac", offset: 0, length: 128)
            XCTFail("A disconnected playback read must stop")
        } catch {
            XCTAssertTrue(error is CancellationError, "Unexpected error: \(error)")
        }
        for offset: Int64 in [0, -128] {
            do {
                _ = try await source.fetchMetadataRange(
                    path: "/song.flac", offset: offset, length: 128, intent: .bulkBounded
                )
                XCTFail("A disconnected metadata read must stop")
            } catch {
                XCTAssertTrue(error is CancellationError, "Unexpected error: \(error)")
            }
        }
    }

    func testWebDAVCancelledMetadataReadDoesNotStartNetworkRequest() async throws {
        let source = WebDAVSource(
            sourceID: "webdav-cancelled-\(UUID().uuidString)",
            host: "webdav-cancelled.invalid",
            useSsl: true,
            username: "",
            password: ""
        )
        let gate = AsyncStream<Void>.makeStream()
        let read = Task {
            for await _ in gate.stream { break }
            return try await source.fetchMetadataRange(
                path: "/song.flac", offset: 0, length: 128, intent: .bulkBounded
            )
        }
        read.cancel()
        gate.continuation.finish()
        do {
            _ = try await read.value
            XCTFail("A cancelled metadata read must stop")
        } catch {
            XCTAssertTrue(error is CancellationError, "Unexpected error: \(error)")
        }
        await source.disconnect()
    }

    func testWebDAVConcurrentConnectDisconnectAndReconnect() async throws {
        let server = try WebDAVLifecycleHTTPServer()
        let port = try await server.start()
        defer { server.stop() }
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<16 {
                group.addTask {
                    let sourceID = "webdav-lifecycle-\(UUID().uuidString)"
                    let source = WebDAVSource(sourceID: sourceID, host: "127.0.0.1", port: Int(port),
                                              useSsl: false, basePath: "/Music", username: "", password: "")
                    do {
                        for _ in 0..<3 {
                            try await source.connect()
                            let files = try await source.listFiles(at: "/")
                            XCTAssertEqual(files.map(\.path), ["/song.flac"])
                            await source.disconnect()
                        }
                    } catch {
                        await source.disconnect()
                        throw error
                    }
                }
            }
            try await group.waitForAll()
        }
        XCTAssertEqual(server.requests.count, 96)
        XCTAssertTrue(server.requests.allSatisfy { $0.method == "PROPFIND" && $0.authorization == nil })
    }

    func testWebDAVHTTPDownloadUsesCredentialsAndPublishesOnlySuccessfulFiles() async throws {
        let server = try WebDAVLifecycleHTTPServer()
        let port = try await server.start()
        defer { server.stop() }
        let sourceID = "webdav-download-\(UUID().uuidString)"
        let source = WebDAVSource(sourceID: sourceID, host: "127.0.0.1", port: Int(port),
                                  useSsl: false, basePath: "/Music", username: "reader", password: "fixture")
        addTeardownBlock { await source.disconnect() }
        try await source.connect()
        let url = try await source.localURL(for: "/song.flac")
        XCTAssertEqual(try Data(contentsOf: url), WebDAVLifecycleHTTPServer.audio)
        let cachedURL = try await source.localURL(for: "/song.flac")
        XCTAssertEqual(url, cachedURL)
        XCTAssertEqual(server.requests.filter { $0.method == "GET" && $0.path == "/Music/song.flac" }.count, 1)
        for _ in 0..<2 {
            do {
                _ = try await source.localURL(for: "/denied.flac")
                XCTFail("An authentication error must not publish a cache file")
            } catch {
                XCTAssertEqual(SourceFileDeletionFailureReason.classify(error), .authenticationRequired)
            }
        }
        XCTAssertEqual(server.requests.filter { $0.path == "/Music/denied.flac" }.count, 2)
        XCTAssertTrue(server.requests.allSatisfy {
            $0.authorization == "Basic \(Data("reader:fixture".utf8).base64EncodedString())"
        })
    }

    /// A server or proxy that ignores `Range` answers every chunk with the
    /// whole file. Playback chunks then come from one complete download, and
    /// a queue seed on such a source never starts a download.
    func testWebDAVIgnoringRangeServesChunksFromOneCompleteDownload() async throws {
        let payload = Data((0..<(3 * 1_048_576 + 12_345)).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) })
        let server = try WebDAVLifecycleHTTPServer(audio: payload)
        let port = try await server.start()
        defer { server.stop() }
        let source = WebDAVSource(sourceID: "webdav-ignore-range-\(UUID().uuidString)", host: "127.0.0.1",
                                  port: Int(port), useSsl: false, basePath: "/Music",
                                  username: "reader", password: "fixture")
        addTeardownBlock { await source.disconnect() }
        try await source.connect()

        let middle = try await source.fetchRange(path: "/song.flac", offset: 1_048_576, length: 1_048_576)
        XCTAssertEqual(middle, payload.subdata(in: 1_048_576..<2_097_152))
        let tail = try await source.fetchRange(path: "/song.flac", offset: Int64(payload.count) - 4_096, length: 4_096)
        XCTAssertEqual(tail, payload.subdata(in: (payload.count - 4_096)..<payload.count))
        XCTAssertEqual(server.requests.filter { $0.method == "GET" }.count, 1)

        do {
            _ = try await SpeculativeRangeRead.withBoundedResponses(requestedLength: 1_048_576) {
                try await source.fetchRange(path: "/other.flac", offset: 0, length: 1_048_576)
            }
            XCTFail("A queue seed must not download a whole file from a source that ignores Range")
        } catch {
            XCTAssertEqual(error as? SpeculativeRangeReadError, .rangeUnsupported)
        }
        XCTAssertTrue(server.requests.allSatisfy { $0.path != "/Music/other.flac" })
    }

    func testWebDAVDisconnectCancelsPendingConnectAndAllowsFreshConnection() async throws {
        let server = try WebDAVLifecycleHTTPServer(holdFirstListing: true)
        let port = try await server.start()
        defer { server.stop() }
        let source = WebDAVSource(sourceID: "webdav-reconnect-\(UUID().uuidString)", host: "127.0.0.1",
                                  port: Int(port), useSsl: false, basePath: "/Music", username: "", password: "")
        addTeardownBlock { await source.disconnect() }
        let pending = Task { try await source.connect() }
        for _ in 0..<200 where server.requests.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(server.requests.count, 1)
        await source.disconnect()
        async let replacement: Void = source.connect()
        do {
            try await pending.value
            XCTFail("The old connection must not complete after disconnect")
        } catch {
            XCTAssertTrue(OperationCancellationPolicy.isCancellation(error))
        }
        try await replacement
        let files = try await source.listFiles(at: "/")
        XCTAssertEqual(files.map(\.path), ["/song.flac"])
        XCTAssertEqual(server.requests.count, 3)
    }

    @MainActor
    func testReadingConfigurationNotificationsNeverWaitForMainThread() async {
        let center = NotificationCenter()
        let names = [UserDefaults.didChangeNotification,
                     ProcessInfo.thermalStateDidChangeNotification,
                     Notification.Name.NSProcessInfoPowerStateDidChange]
        let updated = expectation(description: "configuration updates reach the main actor")
        updated.expectedFulfillmentCount = names.count
        var received: [Notification.Name] = []
        let observers = MetadataBackfillService.observeReadingConfigurationChanges(center: center) { name in
            XCTAssertTrue(Thread.isMainThread)
            received.append(name)
            updated.fulfill()
        }
        defer { observers.forEach(center.removeObserver) }

        for name in names {
            let returned = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                center.post(name: name, object: NSObject())
                returned.signal()
            }
            // Hold the main thread as MusicKit does while waiting for its
            // identity queue. The sender must finish without a main run loop.
            XCTAssertEqual(returned.wait(timeout: .now() + 1), .success)
        }
        XCTAssertTrue(received.isEmpty)
        await fulfillment(of: [updated], timeout: 2)
        XCTAssertEqual(Set(received), Set(names))
    }

    @MainActor
    func testReadingPreferenceNotificationsApplyEveryModeAsynchronously() async throws {
        let center = NotificationCenter()
        let suite = "metadata-notification-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var mode = MetadataReadingMode.automatic
        let observers = MetadataBackfillService.observeReadingConfigurationChanges(center: center) { name in
            guard name == UserDefaults.didChangeNotification else { return }
            mode = MetadataReadingMode.resolve(
                storedValue: defaults.string(forKey: MetadataBackfillExecutionPolicy.readingModeDefaultsKey),
                legacyFastEnabled: false
            )
        }
        defer { observers.forEach(center.removeObserver) }

        for selected in [MetadataReadingMode.fast, .energySaving, .automatic] {
            defaults.set(selected.rawValue, forKey: MetadataBackfillExecutionPolicy.readingModeDefaultsKey)
            await Task.detached {
                center.post(name: UserDefaults.didChangeNotification, object: nil)
            }.value
            let deadline = ContinuousClock.now + .seconds(2)
            while mode != selected, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(1))
            }
            XCTAssertEqual(mode, selected)
        }
    }

    func testForegroundJoinsSlowPrefetchWithoutOverlappingTrailingFill() async throws {
        let sourceID = "cloud-shared-prefetch-\(UUID().uuidString)"
        let directory = try makeTemporaryDirectory()
        let cacheURL = directory.appendingPathComponent("song.bin")
        let payload = Data(repeating: 0x35, count: Int(CloudPlaybackSource.chunkSize) * 3)
        let gate = BlockingFetchGate()
        let connector = FixtureRangeConnector(sourceID: sourceID, payload: payload, trailingGate: gate)
        defer {
            CloudPlaybackSource.cancelSessions(sourceID: sourceID)
            Task { await gate.release() }
            try? FileManager.default.removeItem(at: directory)
        }
        let input = try makeInputSource(
            sourceID: sourceID, cacheURL: cacheURL, payload: payload,
            connector: connector, allowsTrailingFill: true, prefetchAhead: 2
        )
        XCTAssertTrue(Self.read(input, byteCount: 4096).success)
        let started = await Self.waitUntilAsync(timeout: 2) {
            await connector.backgroundFetchCount() == 1
        }
        XCTAssertTrue(started)
        let finished = expectation(description: "foreground received shared bytes")
        let result = LockedReadResult()
        let box = InputSourceBox(input)
        DispatchQueue.global(qos: .userInitiated).async {
            result.store(Self.read(box.input, byteCount: 4096, offset: Int(CloudPlaybackSource.chunkSize)))
            finished.fulfill()
        }
        try await Task.sleep(for: .milliseconds(350))
        let pendingRequests = await connector.requests()
        XCTAssertEqual(pendingRequests.count, 2, "A waiting read must reuse the outstanding nearest chunk")
        await gate.release()
        await fulfillment(of: [finished], timeout: 2)
        XCTAssertTrue(result.value.success, result.value.error ?? "shared read failed")
        XCTAssertEqual(result.value.data, Data(repeating: 0x35, count: 4096))
        let promoted = await waitUntil(timeout: 2) { FileManager.default.fileExists(atPath: cacheURL.path) }
        XCTAssertTrue(promoted)
        XCTAssertEqual(try Data(contentsOf: cacheURL), payload)
        let requests = await connector.requests()
        XCTAssertEqual(requests.map(\.offset).sorted(), [0, CloudPlaybackSource.chunkSize, 2 * CloudPlaybackSource.chunkSize])
        XCTAssertEqual(requests.reduce(Int64(0)) { $0 + $1.length }, Int64(payload.count))
    }

    /// Parallel chunks split the bandwidth, so on a slow link the chunk the
    /// decoder needs next would arrive only with the others. It goes alone;
    /// the farther chunks start once it is cached.
    func testNearestPrefetchChunkDownloadsAloneBeforeFartherChunks() async throws {
        let sourceID = "cloud-nearest-first-\(UUID().uuidString)"
        let directory = try makeTemporaryDirectory()
        let cacheURL = directory.appendingPathComponent("song.bin")
        let chunk = CloudPlaybackSource.chunkSize
        let payload = Data(repeating: 0x27, count: Int(chunk) * 5)
        let gate = BlockingFetchGate()
        let connector = FixtureRangeConnector(sourceID: sourceID, payload: payload, trailingGate: gate)
        defer {
            CloudPlaybackSource.cancelSessions(sourceID: sourceID)
            Task { await gate.release() }
            try? FileManager.default.removeItem(at: directory)
        }
        let input = try makeInputSource(
            sourceID: sourceID, cacheURL: cacheURL, payload: payload,
            connector: connector, allowsTrailingFill: false, prefetchAhead: 3
        )
        XCTAssertTrue(Self.read(input, byteCount: 4096).success)
        let started = await Self.waitUntilAsync(timeout: 2) { await connector.backgroundFetchCount() == 1 }
        XCTAssertTrue(started)
        try await Task.sleep(for: .milliseconds(300))
        let backgroundWhileWaiting = await connector.backgroundFetchCount()
        XCTAssertEqual(backgroundWhileWaiting, 1, "Farther chunks must wait for the nearest one")

        await gate.release()
        let fartherStarted = await Self.waitUntilAsync(timeout: 2) {
            await connector.requests().map(\.offset).sorted() == [0, chunk, 2 * chunk, 3 * chunk]
        }
        XCTAssertTrue(fartherStarted, "Farther chunks start once the nearest one is cached")
    }

    func testCancellingSessionReleasesReaderWaitingForPrefetch() async throws {
        let sourceID = "cloud-shared-cancel-\(UUID().uuidString)"
        let directory = try makeTemporaryDirectory()
        let cacheURL = directory.appendingPathComponent("song.bin")
        let payload = Data(repeating: 0x49, count: Int(CloudPlaybackSource.chunkSize) * 2)
        let gate = BlockingFetchGate()
        let connector = FixtureRangeConnector(sourceID: sourceID, payload: payload, trailingGate: gate)
        defer {
            CloudPlaybackSource.cancelSessions(sourceID: sourceID)
            Task { await gate.release() }
            try? FileManager.default.removeItem(at: directory)
        }
        let input = try makeInputSource(
            sourceID: sourceID, cacheURL: cacheURL, payload: payload,
            connector: connector, allowsTrailingFill: false, prefetchAhead: 1
        )
        XCTAssertTrue(Self.read(input, byteCount: 4096).success)
        let started = await Self.waitUntilAsync(timeout: 2) { await gate.hasStarted() }
        XCTAssertTrue(started)
        let finished = expectation(description: "cancelled shared reader returned")
        let result = LockedReadResult()
        let box = InputSourceBox(input)
        DispatchQueue.global(qos: .userInitiated).async {
            result.store(Self.read(box.input, byteCount: 4096, offset: Int(CloudPlaybackSource.chunkSize)))
            finished.fulfill()
        }
        try await Task.sleep(for: .milliseconds(350))
        CloudPlaybackSource.cancelSessions(sourceID: sourceID)
        await fulfillment(of: [finished], timeout: 2)
        XCTAssertFalse(result.value.success)
        await gate.release()
        XCTAssertFalse(FileManager.default.fileExists(atPath: cacheURL.path))
    }

    func testFailedPrefetchFallsBackToForegroundRead() async throws {
        let sourceID = "cloud-shared-failure-\(UUID().uuidString)"
        let directory = try makeTemporaryDirectory()
        let cacheURL = directory.appendingPathComponent("song.bin")
        let payload = Data(repeating: 0x62, count: Int(CloudPlaybackSource.chunkSize) * 2)
        let connector = FixtureRangeConnector(sourceID: sourceID, payload: payload, failsBackgroundFetch: true)
        defer {
            CloudPlaybackSource.cancelSessions(sourceID: sourceID)
            try? FileManager.default.removeItem(at: directory)
        }
        let input = try makeInputSource(
            sourceID: sourceID, cacheURL: cacheURL, payload: payload,
            connector: connector, allowsTrailingFill: false, prefetchAhead: 1
        )
        XCTAssertTrue(Self.read(input, byteCount: 4096).success)
        let attempted = await Self.waitUntilAsync(timeout: 2) { await connector.backgroundFetchCount() == 1 }
        XCTAssertTrue(attempted)
        let result = Self.read(input, byteCount: 4096, offset: Int(CloudPlaybackSource.chunkSize))
        XCTAssertTrue(result.success, result.error ?? "foreground fallback failed")
        XCTAssertEqual(result.data, Data(repeating: 0x62, count: 4096))
    }

    @MainActor
    func testFailedUserSeekKeepsRequestedPositionInsteadOfRestartingSong() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let audioURL = directory.appendingPathComponent("seek.wav")
        try Self.writeSilentAudio(to: audioURL)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "seek-failure-\(UUID().uuidString)"))
        let settings = PlaybackSettingsStore(defaults: defaults)
        let store = PlaybackSessionStore(url: directory.appendingPathComponent("session.json"))
        var activationCount = 0
        let player = AudioPlayerService(
            playbackSettings: settings,
            playbackSessionStore: store,
            activateAudioSession: { _ in
                activationCount += 1
                if activationCount > 1 { throw AudioDecoderError.seekUnavailable }
                try AudioSessionManager.shared.requirePlaybackSession()
            }
        )
        let song = Song(
            id: "seek-fixture",
            title: "Seek Fixture",
            duration: 10,
            fileFormat: .wav,
            filePath: audioURL.path,
            sourceID: "local"
        )
        player.setQueue([song])
        await player.play(song: song)
        XCTAssertTrue(player.isPlaying)
        XCTAssertEqual(activationCount, 1)

        for (offset, target) in [6.0, 8.0].enumerated() {
            player.seek(to: target, startPlaying: true)
            let settled = await Self.waitUntilAsync(timeout: 5) {
                await MainActor.run { !player.isLoading }
            }
            XCTAssertTrue(settled)
            XCTAssertEqual(player.currentTime, target, accuracy: 0.001)
            XCTAssertEqual(player.currentSong?.id, song.id)
            XCTAssertEqual(player.currentIndex, 0)
            XCTAssertEqual(player.queue.map(\.id), [song.id])
            XCTAssertFalse(player.isPlaying)
            XCTAssertEqual(activationCount, offset + 2, "seek failure must not issue a new play request")
        }
    }

    private static func writeSilentAudio(to url: URL) throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 441_000))
        buffer.frameLength = buffer.frameCapacity
        let samples = try XCTUnwrap(buffer.floatChannelData?[0])
        samples.initialize(repeating: 0, count: Int(buffer.frameLength))
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        try file.write(from: buffer)
    }

    func testMiddleAudioRangeIsNotMistakenForAnErrorPage() throws {
        let sampleBytes = Data([
            0x3c, 0x01, 0x8a, 0x11, 0x74, 0x01, 0x8e, 0x07,
            0xfe, 0x02, 0x48, 0x00, 0x23, 0x00, 0x1f, 0x11,
        ])
        for contentType in ["audio/wav", "application/octet-stream", ""] {
            for firstByte in [UInt8(0x3c), 0x7b] {
                var body = sampleBytes
                body[0] = firstByte
                let response = try XCTUnwrap(HTTPURLResponse(
                    url: URL(string: "https://media.invalid/song.wav")!,
                    statusCode: 206,
                    httpVersion: "HTTP/1.1",
                    headerFields: [
                        "Content-Type": contentType,
                        "Content-Range": "bytes 13631488-13631503/137674442",
                    ]
                ))
                XCTAssertFalse(httpMediaResponseLooksLikeErrorBody(response, data: body))
            }
        }
    }

    func testMediaRangesStillRejectExplicitErrorContentTypes() throws {
        for contentType in ["text/html", "application/json", "text/plain"] {
            let response = try XCTUnwrap(HTTPURLResponse(
                url: URL(string: "https://media.invalid/song.wav")!,
                statusCode: 206,
                httpVersion: "HTTP/1.1",
                headerFields: [
                    "Content-Type": contentType,
                    "Content-Range": "bytes 13631488-13631503/137674442",
                ]
            ))
            XCTAssertTrue(httpMediaResponseLooksLikeErrorBody(response, data: Data("login required".utf8)))
        }
    }

    func testWholeMediaAndFirstRangeStillRejectDisguisedLoginPages() throws {
        for status in [200, 206] {
            let response = try XCTUnwrap(HTTPURLResponse(
                url: URL(string: "https://media.invalid/song.wav")!,
                statusCode: status,
                httpVersion: "HTTP/1.1",
                headerFields: [
                    "Content-Type": "application/octet-stream",
                    "Content-Range": "bytes 0-15/137674442",
                ]
            ))
            for text in [
                " {\"error\":401}", "<html>Login</html>", "<!DOCTYPE html>",
                "<html>" + String(repeating: "需登录", count: 100),
            ] {
                XCTAssertTrue(httpMediaResponseLooksLikeErrorBody(response, data: Data(text.utf8)))
            }
            XCTAssertFalse(httpMediaResponseLooksLikeErrorBody(
                response,
                data: Data([0x3c, 0x01, 0x8a, 0x11])
            ))
        }
    }

    @MainActor
    func testUnavailableAudioSessionPreservesQueueAndAllowsSameSongRetry() async throws {
        let directory = try makeTemporaryDirectory()
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "audio-session-\(UUID().uuidString)"))
        let settings = PlaybackSettingsStore(defaults: defaults)
        let store = PlaybackSessionStore(url: directory.appendingPathComponent("session.json"))
        let seekActivation = expectation(description: "seek attempted audio activation")
        var activationCount = 0
        let player = AudioPlayerService(
            playbackSettings: settings,
            playbackSessionStore: store,
            activateAudioSession: { _ in
                activationCount += 1
                if activationCount == 3 { seekActivation.fulfill() }
                throw PlaybackAudioSessionFailure(NSError(
                    domain: NSOSStatusErrorDomain,
                    code: 560557684
                ))
            }
        )
        let songs = ["first", "second"].map {
            Song(
                id: $0,
                title: $0,
                duration: 100,
                fileFormat: .flac,
                filePath: "http://127.0.0.1/\($0).flac",
                sourceID: "audio-session-fixture"
            )
        }
        player.setQueue(songs)
        for attempt in 1...2 {
            await player.play(song: songs[0])
            XCTAssertEqual(activationCount, attempt)
            XCTAssertEqual(player.currentSong?.id, songs[0].id)
            XCTAssertEqual(player.currentIndex, 0)
            XCTAssertEqual(player.queue.map(\.id), songs.map(\.id))
            XCTAssertFalse(player.isPlaying)
            XCTAssertFalse(player.isLoading)
        }
        player.seek(to: 42, startPlaying: false)
        XCTAssertEqual(activationCount, 2)
        XCTAssertEqual(player.currentTime, 42)
        player.seek(to: 42, startPlaying: true)
        await fulfillment(of: [seekActivation], timeout: 5)
        XCTAssertEqual(player.currentTime, 42)
        XCTAssertEqual(player.currentSong?.id, songs[0].id)
        XCTAssertEqual(player.currentIndex, 0)
        XCTAssertEqual(player.queue.map(\.id), songs.map(\.id))
        XCTAssertFalse(player.isPlaying)
        XCTAssertFalse(player.isLoading)
    }

    func testFirstChunkCanRegisterTrailingFillWithoutDeadlocking() async throws {
        let sourceID = "cloud-trailing-first-chunk-\(UUID().uuidString)"
        let directory = try makeTemporaryDirectory()
        let cacheURL = directory.appendingPathComponent("song.bin")
        let payload = Data(repeating: 0x31, count: Int(CloudPlaybackSource.chunkSize))
            + Data(repeating: 0x72, count: 32)
        let connector = FixtureRangeConnector(sourceID: sourceID, payload: payload)
        defer {
            CloudPlaybackSource.cancelSessions(sourceID: sourceID)
            try? FileManager.default.removeItem(at: directory)
        }

        let input = try makeInputSource(
            sourceID: sourceID,
            cacheURL: cacheURL,
            payload: payload,
            connector: connector,
            allowsTrailingFill: true
        )
        let readFinished = expectation(description: "first chunk read returned")
        let readResult = LockedReadResult()
        let inputBox = InputSourceBox(input)
        DispatchQueue.global(qos: .userInitiated).async {
            readResult.store(Self.read(inputBox.input, byteCount: 4_096))
            readFinished.fulfill()
        }

        await fulfillment(of: [readFinished], timeout: 2)
        XCTAssertTrue(readResult.value.success, readResult.value.error ?? "read failed")
        XCTAssertEqual(readResult.value.bytesRead, 4_096)
        let promoted = await waitUntil(timeout: 2) {
            FileManager.default.fileExists(atPath: cacheURL.path)
        }
        XCTAssertTrue(
            promoted,
            "trailing fill did not promote the complete cache file"
        )
        XCTAssertEqual(try Data(contentsOf: cacheURL), payload)
        let backgroundFetchCount = await connector.backgroundFetchCount()
        XCTAssertEqual(backgroundFetchCount, 1)

        _ = CloudPlaybackSource.finalizeSession(
            partialPath: cacheURL.path + ".partial"
        )
        XCTAssertFalse(
            CloudPlaybackSource.activeSessionPaths().contains(cacheURL.path + ".partial")
        )
    }

    func testCancellationDuringTrailingFillCannotPolluteReplacementSession() async throws {
        let sourceID = "cloud-trailing-cancel-\(UUID().uuidString)"
        let directory = try makeTemporaryDirectory()
        let cacheURL = directory.appendingPathComponent("song.bin")
        let trailingGate = BlockingFetchGate()
        let oldPayload = Data(repeating: 0x11, count: Int(CloudPlaybackSource.chunkSize))
            + Data(repeating: 0x22, count: 64)
        let oldConnector = FixtureRangeConnector(
            sourceID: sourceID,
            payload: oldPayload,
            trailingGate: trailingGate
        )
        defer {
            Task { await trailingGate.release() }
            CloudPlaybackSource.cancelSessions(sourceID: sourceID)
            try? FileManager.default.removeItem(at: directory)
        }

        let oldInput = try makeInputSource(
            sourceID: sourceID,
            cacheURL: cacheURL,
            payload: oldPayload,
            connector: oldConnector,
            allowsTrailingFill: true
        )
        let oldReadFinished = expectation(description: "old first chunk read returned")
        let oldInputBox = InputSourceBox(oldInput)
        DispatchQueue.global(qos: .userInitiated).async {
            _ = Self.read(oldInputBox.input, byteCount: 4_096)
            oldReadFinished.fulfill()
        }
        await fulfillment(of: [oldReadFinished], timeout: 2)
        let trailingStarted = await Self.waitUntilAsync(timeout: 2) {
            await trailingGate.hasStarted()
        }
        XCTAssertTrue(trailingStarted, "trailing fill did not start")
        guard trailingStarted else { return }

        let oldFinalization = CloudPlaybackSource.finalizeSession(
            partialPath: cacheURL.path + ".partial"
        )
        CloudPlaybackSource.cancelSessions(sourceID: sourceID)

        let replacementPayload = Data(
            repeating: 0x7E,
            count: Int(CloudPlaybackSource.chunkSize) + 64
        )
        let replacementConnector = FixtureRangeConnector(
            sourceID: sourceID,
            payload: replacementPayload
        )
        let replacementInput = try makeInputSource(
            sourceID: sourceID,
            cacheURL: cacheURL,
            payload: replacementPayload,
            connector: replacementConnector,
            allowsTrailingFill: false
        )
        let replacementRead = Self.read(replacementInput, byteCount: 4_096)
        XCTAssertTrue(replacementRead.success, replacementRead.error ?? "replacement read failed")

        await trailingGate.release()
        if let oldFinalization {
            let finalizationFinished = expectation(description: "cancelled trailing fill finished")
            Task {
                await oldFinalization.value
                finalizationFinished.fulfill()
            }
            await fulfillment(of: [finalizationFinished], timeout: 2)
        }

        let partialURL = URL(fileURLWithPath: cacheURL.path + ".partial")
        let replacementPrefix = try Data(contentsOf: partialURL)
        XCTAssertEqual(
            replacementPrefix,
            Data(replacementPayload.prefix(replacementPrefix.count))
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: cacheURL.path))
        let oldBackgroundFetchCount = await oldConnector.backgroundFetchCount()
        XCTAssertEqual(oldBackgroundFetchCount, 1)
    }

    func testDisablingPersistenceDuringFinalizingFillCannotPromoteCache() async throws {
        let sourceID = "cloud-trailing-disable-\(UUID().uuidString)"
        let directory = try makeTemporaryDirectory()
        let cacheURL = directory.appendingPathComponent("song.bin")
        let trailingGate = BlockingFetchGate()
        let payload = Data(repeating: 0x45, count: Int(CloudPlaybackSource.chunkSize))
            + Data(repeating: 0x67, count: 48)
        let connector = FixtureRangeConnector(
            sourceID: sourceID,
            payload: payload,
            trailingGate: trailingGate
        )
        defer {
            Task { await trailingGate.release() }
            CloudPlaybackSource.cancelSessions(sourceID: sourceID)
            try? FileManager.default.removeItem(at: directory)
        }

        var input: CloudInputSourceObjC? = try makeInputSource(
            sourceID: sourceID,
            cacheURL: cacheURL,
            payload: payload,
            connector: connector,
            allowsTrailingFill: true
        )
        let firstRead = Self.read(try XCTUnwrap(input), byteCount: 4_096)
        XCTAssertTrue(firstRead.success, firstRead.error ?? "read failed")
        let trailingStarted = await Self.waitUntilAsync(timeout: 2) {
            await trailingGate.hasStarted()
        }
        XCTAssertTrue(trailingStarted, "trailing fill did not start")
        guard trailingStarted else { return }

        let finalization = CloudPlaybackSource.finalizeSession(
            partialPath: cacheURL.path + ".partial"
        )
        input = nil
        CloudPlaybackSource.disablePersistenceForActiveSessions()
        await trailingGate.release()
        if let finalization {
            let finalizationFinished = expectation(description: "disabled trailing fill finished")
            Task {
                await finalization.value
                finalizationFinished.fulfill()
            }
            await fulfillment(of: [finalizationFinished], timeout: 2)
        }

        XCTAssertFalse(FileManager.default.fileExists(atPath: cacheURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: cacheURL.path + ".partial"))
        XCTAssertFalse(
            CloudPlaybackSource.activeSessionPaths().contains(cacheURL.path + ".partial")
        )
    }

    @MainActor
    func testPrewarmSeedPreservesBytesOwnedByActiveStreamingSession() async throws {
        let sourceID = "prewarm-ownership-\(UUID().uuidString)"
        let source = MusicSource(id: sourceID, name: "Prewarm Fixture", type: .webdav)
        let manager = SourceManager(sourcesProvider: { [source] })
        manager.setAutomaticAudioCachingEnabled(true)
        let song = Song(
            id: UUID().uuidString, title: "Prewarm Fixture", fileFormat: .flac,
            filePath: "/fixtures/\(UUID().uuidString).flac", sourceID: sourceID
        )
        let cache = manager.cacheURL(for: song)
        let partial = URL(fileURLWithPath: cache.path + ".partial")
        let marker = URL(fileURLWithPath: partial.path + CloudPlaybackSource.prewarmMarkerSuffix)
        defer {
            CloudPlaybackSource.cancelSessions(sourceID: sourceID)
            try? FileManager.default.removeItem(at: cache.deletingLastPathComponent())
        }

        // Confirm the source is validated and ordinary seeds really write;
        // otherwise an unrelated scope guard could make this test pass.
        await manager.ensureOfflineAudioSnapshot(for: song)
        let initialHead = Data(repeating: 0x21, count: 4_096)
        let deadline = ContinuousClock.now + .seconds(2)
        while !FileManager.default.fileExists(atPath: marker.path), ContinuousClock.now < deadline {
            manager.seedPrewarmCache(song: song, head: initialHead)
            if !FileManager.default.fileExists(atPath: marker.path) {
                try await Task.sleep(for: .milliseconds(20))
            }
        }
        XCTAssertEqual(try Data(contentsOf: partial), initialHead)
        try FileManager.default.removeItem(at: marker)
        try FileManager.default.removeItem(at: partial)

        let payload = Data(repeating: 0x35, count: Int(CloudPlaybackSource.chunkSize) * 2)
        let connector = FixtureRangeConnector(sourceID: sourceID, payload: payload)
        let input = try makeInputSource(
            sourceID: sourceID, cacheURL: cache, payload: payload,
            connector: connector, allowsTrailingFill: false, prefetchAhead: 0
        )
        XCTAssertTrue(Self.read(input, byteCount: 4_096).success)
        XCTAssertTrue(CloudPlaybackSource.activeSessionPaths().contains(partial.path))
        XCTAssertFalse(manager.isPrewarmed(song: song))
        let before = try Data(contentsOf: partial)

        manager.seedPrewarmCache(song: song, head: Data(repeating: 0x79, count: 8_192))

        XCTAssertEqual(try Data(contentsOf: partial), before)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
        XCTAssertEqual(Self.read(input, byteCount: 4_096, offset: 0).data, Data(repeating: 0x35, count: 4_096))
    }

    /// Device log 2026-10-02: editing the title of the Baidu song playing
    /// deleted its complete cache file, and every later decoder read fetched
    /// up to the next chunk boundary without caching — 129 requests for a
    /// 4 MB song and repeated underflows. The session finishes from its own
    /// bytes now, and never recreates the deleted cache.
    @MainActor
    func testCacheRemovalDuringPlaybackFinishesFromTheCompletedSessionBytes() async throws {
        let fixture = try makeCacheRemovalFixture()
        defer { fixture.tearDown() }
        let chunk = Int(CloudPlaybackSource.chunkSize)
        let input = try makeInputSource(
            sourceID: fixture.sourceID, cacheURL: fixture.cache, payload: fixture.payload,
            connector: fixture.connector, allowsTrailingFill: false
        )
        for offset in [0, chunk, 2 * chunk] {
            XCTAssertTrue(Self.read(input, byteCount: 1_000, offset: offset).success)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.cache.path), "fixture never completed the cache")
        let fetchesBefore = await fixture.connector.requests().count
        let detachedBefore = Self.detachedStreamFiles()

        fixture.manager.deleteAudioCache(for: fixture.song)

        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.cache.path))
        for offset in [8_192, chunk + 100, 2 * chunk + 10, 300] {
            XCTAssertEqual(
                Self.read(input, byteCount: 1_000, offset: offset).data,
                fixture.payload.subdata(in: offset..<(offset + 1_000))
            )
        }
        let fetchesAfter = await fixture.connector.requests().count
        XCTAssertEqual(fetchesAfter, fetchesBefore, "bytes the session already held were fetched again")

        _ = CloudPlaybackSource.finalizeSession(partialPath: fixture.partial.path)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.cache.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.partial.path))
        XCTAssertEqual(Self.detachedStreamFiles(), detachedBefore)
    }

    @MainActor
    func testCacheRemovalDuringPlaybackFetchesMissingChunksOnceAndNeverRecreatesTheCache() async throws {
        let fixture = try makeCacheRemovalFixture()
        defer { fixture.tearDown() }
        let chunk = Int(CloudPlaybackSource.chunkSize)
        let input = try makeInputSource(
            sourceID: fixture.sourceID, cacheURL: fixture.cache, payload: fixture.payload,
            connector: fixture.connector, allowsTrailingFill: false
        )
        XCTAssertTrue(Self.read(input, byteCount: 1_000).success)
        let detachedBefore = Self.detachedStreamFiles()

        fixture.manager.deleteAudioCache(for: fixture.song)

        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.partial.path))
        for offset in [4_096, chunk + 100, chunk + 5_000, chunk + 90_000] {
            XCTAssertEqual(
                Self.read(input, byteCount: 1_000, offset: offset).data,
                fixture.payload.subdata(in: offset..<(offset + 1_000))
            )
        }
        let offsets = await fixture.connector.requests().map(\.offset)
        XCTAssertEqual(offsets, [0, Int64(chunk)], "each missing chunk is fetched once, held bytes never")
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.partial.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.cache.path))

        _ = CloudPlaybackSource.finalizeSession(partialPath: fixture.partial.path)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.partial.path))
        XCTAssertEqual(Self.detachedStreamFiles(), detachedBefore)
    }

    /// Any other path that deletes the file without detaching the session
    /// must still cost one fetch per chunk, not one per decoder read.
    func testCacheFileDeletedUnderneathPlaybackIsFetchedOncePerChunk() async throws {
        let sourceID = "cloud-vanished-cache-\(UUID().uuidString)"
        let directory = try makeTemporaryDirectory()
        let cacheURL = directory.appendingPathComponent("song.bin")
        let partial = URL(fileURLWithPath: cacheURL.path + ".partial")
        let payload = Self.patternedPayload(count: Int(CloudPlaybackSource.chunkSize) + 2_048)
        let connector = FixtureRangeConnector(sourceID: sourceID, payload: payload)
        defer {
            CloudPlaybackSource.cancelSessions(sourceID: sourceID)
            try? FileManager.default.removeItem(at: directory)
        }
        let input = try makeInputSource(
            sourceID: sourceID, cacheURL: cacheURL, payload: payload,
            connector: connector, allowsTrailingFill: false
        )
        XCTAssertTrue(Self.read(input, byteCount: 1_000).success)
        try FileManager.default.removeItem(at: partial)

        for offset in [8_192, 16_384, 500_000] {
            XCTAssertEqual(
                Self.read(input, byteCount: 1_000, offset: offset).data,
                payload.subdata(in: offset..<(offset + 1_000))
            )
        }
        let offsets = await connector.requests().map(\.offset)
        XCTAssertEqual(offsets, [0, 0])

        _ = CloudPlaybackSource.finalizeSession(partialPath: partial.path)
        XCTAssertFalse(FileManager.default.fileExists(atPath: cacheURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: partial.path))
    }

    private struct CacheRemovalFixture {
        let sourceID: String
        let manager: SourceManager
        let song: Song
        let cache: URL
        let partial: URL
        let payload: Data
        let connector: FixtureRangeConnector

        func tearDown() {
            CloudPlaybackSource.cancelSessions(sourceID: sourceID)
            try? FileManager.default.removeItem(at: cache.deletingLastPathComponent())
        }
    }

    @MainActor
    private func makeCacheRemovalFixture() throws -> CacheRemovalFixture {
        let sourceID = "cache-removal-\(UUID().uuidString)"
        let source = MusicSource(id: sourceID, name: "Cache Removal Fixture", type: .baiduPan)
        let manager = SourceManager(sourcesProvider: { [source] })
        let song = Song(
            id: UUID().uuidString, title: "Cache Removal Fixture", fileFormat: .mp3,
            filePath: "/fixtures/\(UUID().uuidString).mp3", sourceID: sourceID
        )
        let cache = manager.cacheURL(for: song)
        try FileManager.default.createDirectory(
            at: cache.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        let payload = Self.patternedPayload(count: Int(CloudPlaybackSource.chunkSize) * 2 + 4_321)
        return CacheRemovalFixture(
            sourceID: sourceID,
            manager: manager,
            song: song,
            cache: cache,
            partial: URL(fileURLWithPath: cache.path + ".partial"),
            payload: payload,
            connector: FixtureRangeConnector(sourceID: sourceID, payload: payload)
        )
    }

    private static func patternedPayload(count: Int) -> Data {
        Data((0..<count).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ $0 / 4_099) })
    }

    private static func detachedStreamFiles() -> Set<String> {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("primuse-detached-streams", isDirectory: true)
        return Set((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [])
    }

    /// Core Audio's AudioFile (AAC in M4A) takes a short read inside packet
    /// data as a decoding failure. A read that crosses a chunk boundary of
    /// the stream must still be answered in full.
    func testAACDecodesThroughReadsThatCrossChunkBoundaries() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let bytes = try Self.makeAACFixture(in: directory, seconds: 45)
        let boundary = Int(CloudPlaybackSource.chunkSize)
        XCTAssertGreaterThan(bytes.count, boundary + 64 * 1_024)
        let input = CloudInputSourceObjC(
            url: URL(string: "primuse-cloud://fixture/song.m4a"),
            totalLength: Int64(bytes.count)
        ) { offset, length, _ in
            guard offset >= 0, offset < bytes.count else { return Data() }
            // Like the stream: one answer never extends past a chunk end.
            let chunkEnd = (Int(offset) / boundary + 1) * boundary
            let end = min(Int(offset + length), chunkEnd, bytes.count)
            return bytes.subdata(in: Int(offset)..<end)
        }
        let seconds = try await Self.decodedSeconds(from: input)
        XCTAssertEqual(seconds, 45, accuracy: 0.5)
    }

    /// SFB 0.12.1 aborted a FLAC seek made before the decoder had decoded a
    /// frame, so every seek on the range stream was rejected and the whole
    /// song was downloaded first. The seek must land on the stream itself.
    func testFLACSeeksOnTheRangeStream() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let bytes = try Self.makeFLACFixture(in: directory, seconds: 30)
        let input = CloudInputSourceObjC(
            url: URL(string: "primuse-cloud://fixture/song.flac"),
            totalLength: Int64(bytes.count)
        ) { offset, length, _ in
            guard offset >= 0, offset < bytes.count else { return Data() }
            return bytes.subdata(in: Int(offset)..<min(Int(offset + length), bytes.count))
        }
        let seconds = try await Self.decodedSeconds(from: input, startingAt: 20)
        XCTAssertEqual(seconds, 10, accuracy: 0.5)
    }

    /// Core Audio learns the length of an MP3 without a Xing/VBRI header,
    /// common among audiobooks, only by reading every frame. Resuming after
    /// pause or seeking on the range stream asked for that length first and
    /// so waited for the rest of the song to download.
    func testStreamedMP3SeekDoesNotReadTheRestOfTheSongBeforePlaying() async throws {
        let fixture = Self.makeUnindexedMP3Fixture(seconds: 60)
        let untouched = Self.unindexedMP3ByteOffset(seconds: 40)..<(fixture.bytes.count - 4_096)

        let deferred = try await Self.readsBeforeFirstBuffer(
            of: fixture.bytes, startingAt: 20, lengthCanWait: true
        )
        XCTAssertFalse(
            deferred.contains { $0.overlaps(untouched) },
            "the seek read past its target before the first buffer"
        )
        let counted = try await Self.readsBeforeFirstBuffer(
            of: fixture.bytes, startingAt: 20, lengthCanWait: false
        )
        XCTAssertTrue(
            counted.contains { $0.overlaps(untouched) },
            "the fixture no longer needs a full scan for its length"
        )
    }

    func testStreamedMP3SeekReportsTheLengthOnlyAfterDecodingFrames() async throws {
        let fixture = Self.makeUnindexedMP3Fixture(seconds: 30)
        let fileSeconds = Double(fixture.frames) / 44_100

        let resumed = try await Self.decodeUnindexedMP3(fixture.bytes, startingAt: 10)
        XCTAssertEqual(resumed.seconds, fileSeconds - 10, accuracy: 0.2)
        XCTAssertEqual(resumed.reportedLengths.count, 1)
        XCTAssertEqual(resumed.reportedLengths.first ?? 0, fileSeconds, accuracy: 0.05)

        // A target past the end decodes nothing; its position is no length.
        let pastEnd = try await Self.decodeUnindexedMP3(fixture.bytes, startingAt: fileSeconds + 15)
        XCTAssertEqual(pastEnd.seconds, 0)
        XCTAssertEqual(pastEnd.reportedLengths, [])
    }

    func testLargeTaggedMP3WithFLACSuffixStreamsAndSeeksWithoutReadingToTheEnd() async throws {
        let fixture = Self.makeUnindexedMP3Fixture(seconds: 60)
        let tag = Self.largeID3Tag()
        let bytes = tag + fixture.bytes
        let reads = try await Self.readsBeforeFirstBuffer(
            of: bytes, startingAt: 20, lengthCanWait: true, fileExtension: "flac"
        )
        let laterAudio = (tag.count + Self.unindexedMP3ByteOffset(seconds: 40))..<(bytes.count - 4_096)
        XCTAssertFalse(reads.contains { $0.overlaps(laterAudio) })

        let resumed = try await Self.decodeUnindexedMP3(bytes, startingAt: 20, fileExtension: "flac")
        let duration = Double(fixture.frames) / 44_100
        XCTAssertEqual(resumed.seconds, duration - 20, accuracy: 0.2)
        XCTAssertEqual(try XCTUnwrap(resumed.reportedLengths.last), duration, accuracy: 0.05)
    }

    func testLocalDecodersPlayLargeTaggedMP3UnderItsOriginalFLACFilename() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("song.flac")
        let fixture = Self.makeUnindexedMP3Fixture(seconds: 3)
        try (Self.largeID3Tag() + fixture.bytes).write(to: url)
        let ffmpeg = FFmpegAudioDecoder()
        let info = try await ffmpeg.fileInfo(for: url)
        XCTAssertEqual(info.format, "MP3")
        for decoder: any PrimuseAudioDecoder in [NativeAudioDecoder(), ffmpeg] {
            let frames = try await Self.decodedFrames(from: url, with: decoder)
            XCTAssertEqual(frames, fixture.frames)
        }
    }

    func testMPEGProbeSkipsID3ContentsAndFooterAndPreservesRealFLAC() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let flac = try Self.makeFLACFixture(in: directory, seconds: 2)
        let mp3 = Self.makeUnindexedMP3Fixture(seconds: 1).bytes
        let tag = Self.id3TagWithFooter(containing: mp3)
        func matches(_ bytes: Data) -> Bool {
            FFmpegDecoderBridge.hasMPEGAudioFrames { offset, length in
                XCTAssertTrue(offset == 0 || offset == tag.count)
                guard offset < bytes.count else { return nil }
                return bytes.subdata(in: offset..<min(offset + length, bytes.count))
            }
        }
        XCTAssertTrue(matches(mp3))
        XCTAssertTrue(matches(tag + mp3))
        XCTAssertFalse(matches(tag + flac))
        XCTAssertFalse(matches(tag + mp3.prefix(417))) // A single MPEG frame is insufficient.
        XCTAssertFalse(matches(tag.dropLast(10))) // No payload at the declared offset.
        let input = Self.rangeInput(Self.largeID3Tag() + flac, fileExtension: "flac")
        let seconds = try await Self.decodedSeconds(from: input)
        XCTAssertEqual(seconds, 2, accuracy: 0.05)

        // libFLAC skips ID3v2 headers but cannot open a FLAC behind a v2.4
        // footer. The complete-file fallback must still select FLAC.
        let url = directory.appendingPathComponent("tagged.flac")
        try (tag + flac).write(to: url)
        let ffmpeg = FFmpegAudioDecoder()
        let info = try await ffmpeg.fileInfo(for: url)
        XCTAssertEqual(info.format, "FLAC")
        let frames = try await Self.decodedFrames(from: url, with: ffmpeg)
        XCTAssertEqual(frames, 2 * 44_100)
    }

    private static func decodedFrames(from url: URL, with decoder: any PrimuseAudioDecoder) async throws -> Int {
        let output = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2))
        var frames = 0
        for try await buffer in decoder.decode(from: url, outputFormat: output) {
            frames += Int(buffer.frameLength)
        }
        return frames
    }

    private static func largeID3Tag() -> Data {
        Data([0x49, 0x44, 0x33, 3, 0, 0, 0, 64, 0, 0]) + Data(count: 1 << 20)
    }

    private static func id3TagWithFooter(containing bytes: Data) -> Data {
        func synchsafeSize(_ size: Int) -> Data {
            Data([21, 14, 7, 0].map { UInt8((size >> $0) & 0x7f) })
        }
        let body = Data("fixture".utf8) + Data([0]) + bytes
        let frame = Data("PRIV".utf8) + synchsafeSize(body.count) + Data([0, 0]) + body
        let headerFields = Data([4, 0, 0x10]) + synchsafeSize(frame.count)
        return Data("ID3".utf8) + headerFields + frame + Data("3DI".utf8) + headerFields
    }

    /// The seek walks held bytes a packet at a time; every one of those
    /// small reads must come back byte for byte without another fetch.
    func testSmallReadsOverHeldBytesComeFromTheCache() async throws {
        let sourceID = "cloud-small-reads-\(UUID().uuidString)"
        let directory = try makeTemporaryDirectory()
        let cacheURL = directory.appendingPathComponent("song.bin")
        let chunk = Int(CloudPlaybackSource.chunkSize)
        let payload = Self.patternedPayload(count: chunk * 2 + 2_048)
        let connector = FixtureRangeConnector(sourceID: sourceID, payload: payload)
        defer {
            CloudPlaybackSource.cancelSessions(sourceID: sourceID)
            try? FileManager.default.removeItem(at: directory)
        }
        let input = try makeInputSource(
            sourceID: sourceID, cacheURL: cacheURL, payload: payload,
            connector: connector, allowsTrailingFill: false
        )
        XCTAssertTrue(Self.read(input, byteCount: 1_000).success)
        let fetchesBefore = await connector.requests().count

        var offset = 1_000
        while offset + 417 <= chunk {
            let result = Self.read(input, byteCount: 417, offset: offset)
            XCTAssertEqual(result.data, payload.subdata(in: offset..<(offset + 417)), "offset \(offset)")
            offset += 401
        }
        let fetchesAfter = await connector.requests().count
        XCTAssertEqual(fetchesAfter, fetchesBefore)

        let edge = Self.read(input, byteCount: 1_000, offset: chunk - 300)
        XCTAssertEqual(edge.data, payload.subdata(in: (chunk - 300)..<(chunk + 700)))
    }

    /// A prefetched seed of a file only a little longer than the head arrives
    /// as two adjacent ranges; it must play through without touching the
    /// network and become the complete cache file afterwards.
    func testAdjacentSeedRangesDecodeFromCacheAndPromoteTheFile() async throws {
        let sourceID = "adjacent-seed-\(UUID().uuidString)"
        let directory = try makeTemporaryDirectory()
        let cacheURL = directory.appendingPathComponent("song.m4a")
        defer {
            CloudPlaybackSource.cancelSessions(sourceID: sourceID)
            try? FileManager.default.removeItem(at: directory)
        }
        let bytes = try Self.makeAACFixture(in: directory, seconds: 45)
        let head = CloudPlaybackSource.chunkSize
        let total = Int64(bytes.count)
        let partial = URL(fileURLWithPath: cacheURL.path + ".partial")
        try bytes.write(to: partial)
        try CloudPlaybackSource.PrewarmMarker(
            v: CloudPlaybackSource.PrewarmMarker.currentVersion,
            ranges: [[0, head], [head, total]]
        ).write(to: URL(fileURLWithPath: partial.path + CloudPlaybackSource.prewarmMarkerSuffix))

        let connector = FixtureRangeConnector(sourceID: sourceID, payload: bytes)
        let song = Song(
            id: UUID().uuidString,
            title: "Adjacent Seed Fixture",
            fileFormat: .m4a,
            filePath: "/fixtures/song.m4a",
            sourceID: sourceID
        )
        let source = CloudPlaybackSource.makeInputSource(
            song: song,
            totalLength: total,
            connector: connector,
            cacheURL: cacheURL,
            streamEpoch: CloudPlaybackSource.streamEpochTicket(sourceID: sourceID),
            persistOnComplete: true,
            prefetchAhead: 0,
            allowsTrailingFill: false
        )
        let input = try XCTUnwrap(source as? CloudInputSourceObjC)
        let seconds = try await Self.decodedSeconds(from: input)
        XCTAssertEqual(seconds, 45, accuracy: 0.5)
        let requests = await connector.requests()
        XCTAssertTrue(requests.isEmpty, "a fully seeded file must not fetch: \(requests.map(\.offset))")

        _ = CloudPlaybackSource.finalizeSession(partialPath: partial.path)
        XCTAssertEqual(try Data(contentsOf: cacheURL), bytes)
    }

    /// A source whose separate range requests are each slow to start
    /// (OneDrive) plays through one continuous transfer: reading the song
    /// opens it once and makes no range requests, and a tag probe at the end
    /// of the file is a one-off range read that leaves the transfer alone.
    func testSequentialFillServesPlaybackFromOneContinuousTransfer() async throws {
        let payload = Data((0..<(5 * 1_048_576 + 4_321)).map { UInt8(truncatingIfNeeded: $0 &* 13 &+ 5) })
        let fixture = try makeSequentialFixture(payload: payload, failure: .never)
        defer { fixture.cleanup() }

        let tail = await Self.readOffMain(fixture.input, byteCount: 128, offset: payload.count - 128)
        XCTAssertEqual(tail.data, payload.subdata(in: (payload.count - 128)..<payload.count))
        try await Self.readSequentially(fixture.input, payload: payload, upTo: payload.count - 128)

        XCTAssertEqual(fixture.opens.offsets, [0])
        let requests = await fixture.connector.requests()
        XCTAssertFalse(requests.isEmpty, "the tag probe is a range read")
        XCTAssertTrue(requests.allSatisfy { $0.offset >= Int64(payload.count) - CloudPlaybackSource.chunkSize })
    }

    /// A dropped transfer resumes from where it stopped instead of failing
    /// the song.
    func testSequentialFillReopensAfterADroppedTransfer() async throws {
        let payload = Data((0..<(4 * 1_048_576)).map { UInt8(truncatingIfNeeded: $0 &* 7 &+ 3) })
        let fixture = try makeSequentialFixture(payload: payload, failure: .firstOpenAfter(1_048_576))
        defer { fixture.cleanup() }

        try await Self.readSequentially(fixture.input, payload: payload, upTo: payload.count - 1_048_576)

        let offsets = fixture.opens.offsets
        XCTAssertEqual(offsets.count, 2)
        XCTAssertEqual(offsets.first, 0)
        XCTAssertEqual(offsets.last.map { $0 >= 1_048_576 }, true)
        let requests = await fixture.connector.requests()
        XCTAssertTrue(requests.isEmpty)
    }

    /// A transfer that keeps failing hands playback back to range requests.
    func testSequentialFillFallsBackToRangeRequestsWhenTheTransferKeepsFailing() async throws {
        let payload = Data((0..<(3 * 1_048_576)).map { UInt8(truncatingIfNeeded: $0 &* 11 &+ 1) })
        let fixture = try makeSequentialFixture(payload: payload, failure: .always)
        defer { fixture.cleanup() }

        try await Self.readSequentially(fixture.input, payload: payload, upTo: payload.count - 1_048_576)

        let requests = await fixture.connector.requests()
        XCTAssertFalse(requests.isEmpty)
    }

    private enum SequentialFixtureFailure: Sendable {
        case never
        case firstOpenAfter(Int)
        case always
    }

    private struct SequentialFixture {
        let input: CloudInputSourceObjC
        let connector: FixtureRangeConnector
        let opens: SequentialOpenRecorder
        let cleanup: () -> Void
    }

    private func makeSequentialFixture(
        payload: Data,
        failure: SequentialFixtureFailure
    ) throws -> SequentialFixture {
        let sourceID = "sequential-fill-\(UUID().uuidString)"
        let directory = try makeTemporaryDirectory()
        let connector = FixtureRangeConnector(sourceID: sourceID, payload: payload)
        let opens = SequentialOpenRecorder()
        let song = Song(
            id: UUID().uuidString,
            title: "Sequential Fixture",
            fileFormat: .flac,
            filePath: "/fixtures/song.flac",
            sourceID: sourceID
        )
        let source = CloudPlaybackSource.makeInputSource(
            song: song,
            totalLength: Int64(payload.count),
            connector: connector,
            cacheURL: directory.appendingPathComponent("song.flac"),
            streamEpoch: CloudPlaybackSource.streamEpochTicket(sourceID: sourceID),
            persistOnComplete: true,
            prefetchAhead: 0,
            allowsTrailingFill: false,
            sequentialFetch: { offset in
                let openIndex = opens.record(offset)
                let failAfter: Int?
                switch failure {
                case .never: failAfter = nil
                case .firstOpenAfter(let bytes): failAfter = openIndex == 0 ? bytes : nil
                case .always: failAfter = 0
                }
                return Self.sequentialStream(payload: payload, from: Int(offset), failAfter: failAfter)
            }
        )
        let input = try XCTUnwrap(source as? CloudInputSourceObjC)
        return SequentialFixture(input: input, connector: connector, opens: opens) {
            CloudPlaybackSource.cancelSessions(sourceID: sourceID)
            try? FileManager.default.removeItem(at: directory)
        }
    }

    private static func sequentialStream(
        payload: Data,
        from start: Int,
        failAfter: Int?
    ) -> AsyncThrowingStream<Data, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                var position = start
                while position < payload.count {
                    if Task.isCancelled {
                        continuation.finish(throwing: CancellationError())
                        return
                    }
                    if let failAfter, position - start >= failAfter {
                        continuation.finish(throwing: URLError(.networkConnectionLost))
                        return
                    }
                    let end = min(position + 65_536, payload.count)
                    continuation.yield(payload.subdata(in: position..<end))
                    position = end
                    try? await Task.sleep(for: .milliseconds(1))
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private static func readSequentially(
        _ input: CloudInputSourceObjC,
        payload: Data,
        upTo limit: Int
    ) async throws {
        var offset = 0
        while offset < limit {
            let result = await readOffMain(input, byteCount: min(200_000, limit - offset), offset: offset)
            XCTAssertTrue(result.success, result.error ?? "read failed at \(offset)")
            guard result.success, result.bytesRead > 0 else { return }
            XCTAssertEqual(result.data, payload.subdata(in: offset..<(offset + result.bytesRead)))
            offset += result.bytesRead
        }
    }

    private static func readOffMain(
        _ input: CloudInputSourceObjC,
        byteCount: Int,
        offset: Int
    ) async -> ReadResult {
        let box = InputSourceBox(input)
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: Self.read(box.input, byteCount: byteCount, offset: offset))
            }
        }
    }

    private static func decodedSeconds(
        from input: CloudInputSourceObjC,
        startingAt startTime: TimeInterval? = nil
    ) async throws -> Double {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2))
        var frames = 0
        for try await buffer in NativeAudioDecoder().decode(
            from: input,
            outputFormat: format,
            startingAt: startTime
        ) {
            frames += Int(buffer.frameLength)
        }
        return Double(frames) / 44_100
    }

    /// MPEG-1 Layer III at 128 kbps, 44.1 kHz stereo, without a Xing/VBRI
    /// header: silent 417-byte frames of 1,152 samples each.
    private static func makeUnindexedMP3Fixture(seconds: Double) -> (bytes: Data, frames: Int) {
        let frameCount = Int((seconds * 44_100 / 1_152).rounded(.up))
        var frame = Data([0xFF, 0xFB, 0x90, 0x00])
        frame.append(Data(count: 413))
        var bytes = Data(capacity: frame.count * frameCount)
        for _ in 0..<frameCount { bytes.append(frame) }
        return (bytes, frameCount * 1_152)
    }

    private static func unindexedMP3ByteOffset(seconds: Double) -> Int {
        Int(seconds * 44_100 / 1_152) * 417
    }

    private static func rangeInput(
        _ bytes: Data,
        log: MP3ReadLog? = nil,
        fileExtension: String = "mp3"
    ) -> CloudInputSourceObjC {
        CloudInputSourceObjC(
            url: URL(string: "primuse-cloud://fixture/chapter.\(fileExtension)"),
            totalLength: Int64(bytes.count)
        ) { offset, length, _ in
            guard offset >= 0, offset < bytes.count else { return Data() }
            let end = min(Int(offset + length), bytes.count)
            log?.append(Int(offset)..<end)
            return bytes.subdata(in: Int(offset)..<end)
        }
    }

    private static func readsBeforeFirstBuffer(
        of bytes: Data,
        startingAt startTime: TimeInterval,
        lengthCanWait: Bool,
        fileExtension: String = "mp3"
    ) async throws -> [Range<Int>] {
        let log = MP3ReadLog()
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2))
        let stream = NativeAudioDecoder().decode(
            from: rangeInput(bytes, log: log, fileExtension: fileExtension),
            outputFormat: format,
            startingAt: startTime,
            lengthCanWait: lengthCanWait
        )
        var sawBuffer = false
        for try await _ in stream {
            sawBuffer = true
            break
        }
        XCTAssertTrue(sawBuffer)
        return log.ranges()
    }

    private static func decodeUnindexedMP3(
        _ bytes: Data,
        startingAt startTime: TimeInterval,
        fileExtension: String = "mp3"
    ) async throws -> (seconds: Double, reportedLengths: [TimeInterval]) {
        let reported = MP3ReadLog()
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2))
        var frames = 0
        for try await buffer in NativeAudioDecoder().decode(
            from: rangeInput(bytes, fileExtension: fileExtension),
            outputFormat: format,
            startingAt: startTime,
            onResolveSourceLength: { reported.appendLength($0) },
            lengthCanWait: true
        ) {
            frames += Int(buffer.frameLength)
        }
        return (Double(frames) / 44_100, reported.lengths())
    }

    /// AAC in M4A written by Core Audio: packet data first, `moov` at the end,
    /// a little over one playback chunk long.
    private static func makeAACFixture(in directory: URL, seconds: Double) throws -> Data {
        try makeToneFixture(in: directory, seconds: seconds, fileExtension: "m4a", settings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVEncoderBitRateKey: 256_000,
        ])
    }

    /// FLAC written by Core Audio, which carries no seek table.
    private static func makeFLACFixture(in directory: URL, seconds: Double) throws -> Data {
        try makeToneFixture(in: directory, seconds: seconds, fileExtension: "flac", settings: [
            AVFormatIDKey: kAudioFormatFLAC,
        ])
    }

    private static func makeToneFixture(
        in directory: URL,
        seconds: Double,
        fileExtension: String,
        settings: [String: Any]
    ) throws -> Data {
        let url = directory.appendingPathComponent("fixture-\(UUID().uuidString).\(fileExtension)")
        let sampleRate = 44_100.0
        do {
            let file = try AVAudioFile(
                forWriting: url,
                settings: settings.merging([
                    AVSampleRateKey: sampleRate,
                    AVNumberOfChannelsKey: 2,
                ]) { current, _ in current },
                commonFormat: .pcmFormatFloat32,
                interleaved: false
            )
            let format = file.processingFormat
            let totalFrames = Int(seconds * sampleRate)
            var written = 0
            var noise: UInt32 = 0x1234_5678
            while written < totalFrames {
                let count = min(4_096, totalFrames - written)
                let buffer = try XCTUnwrap(AVAudioPCMBuffer(
                    pcmFormat: format,
                    frameCapacity: AVAudioFrameCount(count)
                ))
                buffer.frameLength = AVAudioFrameCount(count)
                let channels = try XCTUnwrap(buffer.floatChannelData)
                for frame in 0..<count {
                    noise = noise &* 1_664_525 &+ 1_013_904_223
                    let hiss = Float(Int32(bitPattern: noise)) / Float(Int32.max) * 0.2
                    let tone = Float(sin(Double(written + frame) * 2 * .pi * 440 / sampleRate)) * 0.3
                    for channel in 0..<Int(format.channelCount) {
                        channels[channel][frame] = tone + hiss
                    }
                }
                try file.write(from: buffer)
                written += count
            }
        }
        return try Data(contentsOf: url)
    }

    private func makeInputSource(
        sourceID: String,
        cacheURL: URL,
        payload: Data,
        connector: FixtureRangeConnector,
        allowsTrailingFill: Bool,
        prefetchAhead: Int = 0
    ) throws -> CloudInputSourceObjC {
        let song = Song(
            id: UUID().uuidString,
            title: "Concurrency Fixture",
            fileFormat: .flac,
            filePath: "/fixtures/song.flac",
            sourceID: sourceID
        )
        let ticket = CloudPlaybackSource.streamEpochTicket(sourceID: sourceID)
        let source = CloudPlaybackSource.makeInputSource(
            song: song,
            totalLength: Int64(payload.count),
            connector: connector,
            cacheURL: cacheURL,
            streamEpoch: ticket,
            persistOnComplete: true,
            prefetchAhead: prefetchAhead,
            allowsTrailingFill: allowsTrailingFill
        )
        return try XCTUnwrap(source as? CloudInputSourceObjC)
    }

    func testDefaultSidecarVerificationRejectsPartialAndTrailingPayloads() async throws {
        let expected = Data("[00:01.000]完整歌词".utf8)
        let exact = FixtureRangeConnector(sourceID: "sidecar-exact", payload: expected)
        try await exact.verifySidecarWrite(data: expected, at: "/song.lrc")

        let partial = FixtureRangeConnector(
            sourceID: "sidecar-partial",
            payload: Data(expected.dropLast())
        )
        do {
            try await partial.verifySidecarWrite(data: expected, at: "/song.lrc")
            XCTFail("partial sidecar unexpectedly passed verification")
        } catch is EmbeddedMetadataWritebackSourceError {}

        let trailing = FixtureRangeConnector(
            sourceID: "sidecar-trailing",
            payload: expected + Data("\n旧歌词残留".utf8)
        )
        do {
            try await trailing.verifySidecarWrite(data: expected, at: "/song.lrc")
            XCTFail("sidecar with stale trailing bytes unexpectedly passed verification")
        } catch is EmbeddedMetadataWritebackSourceError {}
    }

    @MainActor
    func testAdaptiveReadingPreservesAudioMetadata() async throws {
        var wav = Data("RIFF".utf8)
        func append16(_ value: UInt16) { var value = value.littleEndian; withUnsafeBytes(of: &value) { wav.append(contentsOf: $0) } }
        func append32(_ value: UInt32) { var value = value.littleEndian; withUnsafeBytes(of: &value) { wav.append(contentsOf: $0) } }
        append32(16_036)
        wav.append(Data("WAVEfmt ".utf8))
        append32(16); append16(1); append16(1)
        append32(8_000); append32(16_000); append16(2); append16(16)
        wav.append(Data("data".utf8)); append32(16_000)
        wav.append(Data(repeating: 0, count: 16_000))
        let audio = wav
        let profiles: [(String, MetadataBackfillExecutionLimits)] = [
            ("previous-foreground", .init(workerCount: 1, snapshotLimit: 24, interRequestDelay: 0.75, flushInterval: 15)),
            ("automatic", MetadataBackfillExecutionPolicy.limits(for: .foregroundAfterSourceScan, preference: .automatic))
        ]
        for (name, limits) in profiles {
            var completed: [Int] = []
            let scheduler = MetadataReadScheduler<Int, FileMetadataReader.Metadata>()
            let start = ContinuousClock.now
            await scheduler.run(items: Array(0..<12), limits: { limits }) { _ in
                await FileMetadataReader.read(from: audio, fileExtension: "wav")
            } completed: { index, metadata in
                XCTAssertEqual(metadata.duration ?? 0, 1, accuracy: 0.02)
                XCTAssertEqual(metadata.sampleRate, 8_000)
                completed.append(index)
            }
            XCTAssertEqual(completed.sorted(), Array(0..<12))
            print("MetadataReadingBenchmark profile=\(name) files=12 elapsed=\(start.duration(to: .now))")
        }
    }

    @MainActor
    func testBaiduWaveBackfillRecoversPreviouslyMissedTagsAndLargeCover() async throws {
        let directory = try makeTemporaryDirectory()
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let jpeg = UIGraphicsImageRenderer(size: CGSize(width: 1, height: 1)).jpegData(
            withCompressionQuality: 0.9
        ) { _ in }
        // Valid JPEG comment segments bring the picture itself past the old 4 MiB ceiling.
        let comment = Data([0xff, 0xfe, 0xfd, 0xea]) + Data(repeating: 65, count: 65_000)
        var cover = Data(jpeg.prefix(2))
        for _ in 0..<65 { cover.append(comment) }
        cover.append(jpeg.dropFirst(2))
        let payload = Self.makeWaveFixture(
            middleCover: cover, mimeType: "image/jpeg",
            tags: [
                ("TIT2", "纸船"), ("TPE1", "湖畔三重奏"), ("TALB", "夜渡"),
                ("TPE2", "港湾乐团"), ("TRCK", "7/15"), ("TYER", "2024")
            ],
            info: [
                ("INAM", try XCTUnwrap("旧歌名".data(using: TextEncodingRepair.gb18030))),
                ("IART", Data("Former Artist".utf8)), ("IPRT", Data("1/15".utf8)),
                ("IGNR", Data("Jazz".utf8))
            ]
        )
        let source = MusicSource(id: UUID().uuidString, name: "Baidu fixture", type: .baiduPan)
        let path = "721009"
        let connector = CompleteArtworkFixtureConnector(sourceID: source.id, payloads: [path: payload], localURLs: [:])
        let manager = SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in connector })
        let library = closingAtTeardown(MusicLibrary(storageDirectory: directory.appendingPathComponent("library")))
        await library.whenReady()
        let song = Song(id: UUID().uuidString, title: "07 Track", duration: 266, fileFormat: .wav,
                        filePath: path, sourceID: source.id, fileSize: Int64(payload.count))
        library.addSongs([song], affectedSourceIDs: [source.id])
        await library.waitForPendingIndex()
        let state = directory.appendingPathComponent("backfill")
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        for marker in ["title-checked", "artist-checked", "album-artist-checked", "artwork-givenup"] {
            try JSONEncoder().encode([song.id]).write(to: state.appendingPathComponent("backfill-\(marker).json"))
        }
        let defaults = UserDefaults.standard
        let repair = "primuse.backfillState.v2026_11_waveTagChunks"
        let mode = MetadataBackfillExecutionPolicy.readingModeDefaultsKey
        let previousRepair = defaults.object(forKey: repair)
        let previousMode = defaults.object(forKey: mode)
        defaults.removeObject(forKey: repair)
        defaults.set(MetadataReadingMode.automatic.rawValue, forKey: mode)
        defer {
            defaults.set(previousRepair, forKey: repair)
            defaults.set(previousMode, forKey: mode)
        }
        let backfill = stoppingAtTeardown(MetadataBackfillService(
            library: library, sourceManager: manager, backfillableSourceIDs: { [source.id] },
            offlineReadableSourceIDs: { [source.id] }, storageDirectory: state
        ))
        defer { backfill.stop() }
        backfill.start()
        await backfill.waitUntilIdle()
        let recovered = try XCTUnwrap(library.song(id: song.id))
        XCTAssertEqual(recovered.title, "纸船")
        XCTAssertEqual(recovered.artistName, "湖畔三重奏")
        XCTAssertEqual(recovered.albumTitle, "夜渡")
        XCTAssertEqual(recovered.albumArtistName, "港湾乐团")
        XCTAssertEqual(recovered.trackNumber, 7)
        XCTAssertEqual(recovered.year, 2024)
        XCTAssertEqual(recovered.genre, "Jazz")
        XCTAssertGreaterThan(recovered.duration, 260)
        XCTAssertNotNil(recovered.coverArtFileName)
        let storedCover = await MetadataAssetStore.shared.cachedCoverData(forSongID: song.id)
        XCTAssertEqual(storedCover?.count, cover.count)
        XCTAssertTrue(storedCover == cover)
        let downloads = await connector.localURLRequestCount(for: path)
        XCTAssertEqual(downloads, 0)
    }

    @MainActor
    func testSynologyBackfillRecoversEmbeddedCoverForDurationCompleteChapter() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let sourceID = "synology-artwork-\(UUID().uuidString)"
        let source = MusicSource(id: sourceID, name: "Synology artwork fixture", type: .synology)
        let coverData = try XCTUnwrap(Data(base64Encoded:
            "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="
        ))
        var payload = Self.duplicatedArtistTitleFixture()
        let oldTagSize = payload[6..<10].reduce(0) { ($0 << 7) | Int($1) }
        let picture = Data([0]) + Data("image/png".utf8) + Data([0, 3, 0]) + coverData
        let frame = Data("APIC".utf8)
            + Data([24, 16, 8, 0].map { UInt8((picture.count >> $0) & 0xFF) })
            + Data([0, 0]) + picture
        payload.insert(contentsOf: frame, at: 10)
        let tagSize = oldTagSize + frame.count
        payload.replaceSubrange(6..<10, with: [21, 14, 7, 0].map { UInt8((tagSize >> $0) & 0x7F) })
        let path = "/audiobook/Book/01.mp3"
        let connector = CompleteArtworkFixtureConnector(
            sourceID: sourceID, payloads: [path: payload], localURLs: [:]
        )
        let manager = SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in connector })
        let library = MusicLibrary(storageDirectory: directory.appendingPathComponent("library"))
        await library.whenReady()
        let song = Song(
            id: sourceID + "-chapter", title: "Chapter", artistName: "Narrator", duration: 1_275,
            fileFormat: .mp3, filePath: path, sourceID: sourceID, fileSize: Int64(payload.count),
            bitRate: 128
        )
        library.addSongs([song], affectedSourceIDs: [sourceID])
        await library.waitForPendingIndex()
        let defaults = UserDefaults.standard
        let modeKey = MetadataBackfillExecutionPolicy.readingModeDefaultsKey
        let previousMode = defaults.object(forKey: modeKey)
        defaults.set(MetadataReadingMode.automatic.rawValue, forKey: modeKey)
        defer {
            if let previousMode { defaults.set(previousMode, forKey: modeKey) }
            else { defaults.removeObject(forKey: modeKey) }
        }
        let backfill = MetadataBackfillService(
            library: library, sourceManager: manager, backfillableSourceIDs: { [sourceID] },
            bareOnlySourceIDs: { [sourceID] }, offlineReadableSourceIDs: { [sourceID] },
            storageDirectory: directory.appendingPathComponent("backfill")
        )
        defer { backfill.stop() }
        backfill.refreshStatusSnapshot()
        XCTAssertEqual(backfill.remainingCount(forSource: sourceID), 1)
        XCTAssertFalse(backfill.isReadyForSyncedTagEdit(song, includesCover: false, sourceReadsTags: true))
        backfill.start()
        await backfill.waitUntilIdle()
        await library.waitForPendingIndex()
        let recovered = try XCTUnwrap(library.song(id: song.id))
        XCTAssertNotNil(recovered.coverArtFileName)
        let cachedCover = await MetadataAssetStore.shared.cachedCoverData(forSongID: song.id)
        XCTAssertEqual(cachedCover, coverData)
        XCTAssertTrue(backfill.isReadyForSyncedTagEdit(recovered, includesCover: false, sourceReadsTags: true))
        backfill.refreshStatusSnapshot()
        XCTAssertEqual(backfill.remainingCount(forSource: sourceID), 0)
        let fullDownloads = await connector.localURLRequestCount(for: path)
        XCTAssertEqual(fullDownloads, 0)
        let initialRangeRequests = await connector.rangeRequestCount(for: path)
        XCTAssertGreaterThan(initialRangeRequests, 0)
        backfill.stop()
        let restarted = MetadataBackfillService(
            library: library, sourceManager: manager, backfillableSourceIDs: { [sourceID] },
            bareOnlySourceIDs: { [sourceID] }, offlineReadableSourceIDs: { [sourceID] },
            storageDirectory: directory.appendingPathComponent("backfill")
        )
        defer { restarted.stop() }
        for _ in 0..<3 {
            restarted.refreshStatusSnapshot()
            XCTAssertEqual(restarted.remainingCount(forSource: sourceID), 0)
            restarted.start()
            await restarted.waitUntilIdle()
        }
        let finalRangeRequests = await connector.rangeRequestCount(for: path)
        XCTAssertEqual(finalRangeRequests, initialRangeRequests)
    }

    @MainActor
    func testInspectedArtworkDeferralPreservesUnfinishedTagsAndSourceEligibility() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = MusicLibrary(storageDirectory: directory.appendingPathComponent("library"))
        let stateDirectory = directory.appendingPathComponent("backfill")
        let backfill = MetadataBackfillService(
            library: library,
            sourceManager: SourceManager(sourcesProvider: { [] }),
            backfillableSourceIDs: { ["readable", "manual-disabled"] },
            manuallyReadableSourceIDs: { ["readable", "backfill-disabled"] },
            storageDirectory: stateDirectory
        )
        defer { backfill.stop() }
        func song(_ id: String, source: String = "readable", duration: Double = 120) -> Song {
            Song(id: id, title: id, albumTitle: "Fixture Album", artistName: "Fixture Artist",
                 albumArtistName: "Fixture Artist", duration: duration, fileFormat: .mp3,
                 filePath: "/\(id).mp3", sourceID: source)
        }
        let songs = [
            song("artwork-only"), song("uninspected"), song("missing-duration", duration: 0),
            song("manual-disabled", source: "manual-disabled"),
            song("backfill-disabled", source: "backfill-disabled")
        ]
        library.addSongs(songs, affectedSourceIDs: ["readable", "manual-disabled", "backfill-disabled"])
        await library.waitForPendingIndex()
        backfill.acknowledgeScannerMetadataInspection(
            songIDs: Set(songs.map(\.id)).subtracting(["uninspected"]).union(["deleted-song"])
        )
        await backfill.deferInspectedArtworkOnlyRows()?.value
        try await waitForBackfillState(
            songID: "artwork-only", files: ["backfill-artwork-givenup.json"], directory: stateDirectory, backfill: backfill
        )
        XCTAssertEqual(backfill.maintenance.members(.artworkGivenUp), ["artwork-only"])
        XCTAssertTrue(backfill.needsPlaybackTagRead(songID: "artwork-only", expectedSourceID: "readable"))
    }

    @MainActor
    func testInspectedArtworkDeferralRechecksSourcesAfterBackgroundScan() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = MusicLibrary(storageDirectory: directory.appendingPathComponent("library"))
        let stateDirectory = directory.appendingPathComponent("backfill")
        var manuallyReadable: Set<String> = ["readable"]
        let backfill = MetadataBackfillService(
            library: library, sourceManager: SourceManager(sourcesProvider: { [] }),
            backfillableSourceIDs: { ["readable"] },
            manuallyReadableSourceIDs: { manuallyReadable }, storageDirectory: stateDirectory
        )
        defer { backfill.stop() }
        let song = Song(id: "changed-source", title: "Evening Shore", albumTitle: "Fixture Album",
                        artistName: "Fixture Artist", albumArtistName: "Fixture Artist", duration: 120,
                        fileFormat: .mp3, filePath: "/changed-source.mp3", sourceID: "readable")
        library.addSongs([song], affectedSourceIDs: ["readable"])
        await library.waitForPendingIndex()
        backfill.acknowledgeScannerMetadataInspection(songIDs: [song.id])
        let pending = backfill.deferInspectedArtworkOnlyRows()
        manuallyReadable = []
        await pending?.value
        try await waitForBackfillState(
            songID: song.id, files: ["backfill-title-checked.json"], directory: stateDirectory, backfill: backfill
        )
        XCTAssertEqual(backfill.maintenance.members(.artworkGivenUp), [])
    }

    @MainActor
    func testLocalBackfillRecoversMiddleArtworkAndDoesNotRepeatACompleteMiss() async throws {
        let directory = try makeTemporaryDirectory()
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let sourceID = "local-artwork-fallback-\(UUID().uuidString)"
        let source = MusicSource(
            id: sourceID,
            name: "Local artwork fixture",
            type: .local,
            basePath: directory.path
        )
        let coverData = try XCTUnwrap(Data(base64Encoded:
            "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="
        ))
        let coveredPayload = Self.makeWaveFixture(middleCover: coverData)
        let uncoveredPayload = Self.makeWaveFixture(middleCover: nil)
        let coveredPath = "/covered.wav"
        let uncoveredPath = "/uncovered.wav"
        let coveredURL = directory.appendingPathComponent(String(coveredPath.dropFirst()))
        let uncoveredURL = directory.appendingPathComponent(String(uncoveredPath.dropFirst()))
        try coveredPayload.write(to: coveredURL)
        try uncoveredPayload.write(to: uncoveredURL)

        let connector = CompleteArtworkFixtureConnector(
            sourceID: sourceID,
            payloads: [coveredPath: coveredPayload, uncoveredPath: uncoveredPayload],
            localURLs: [coveredPath: coveredURL, uncoveredPath: uncoveredURL]
        )
        let manager = SourceManager(
            sourcesProvider: { [source] },
            connectorFactory: { _ in connector }
        )
        let library = closingAtTeardown(MusicLibrary(storageDirectory: directory.appendingPathComponent("library")))
        let coveredSong = Song(
            id: "covered-\(UUID().uuidString)",
            title: "Covered",
            artistName: "Fixture Artist",
            duration: 1,
            fileFormat: .wav,
            filePath: coveredPath,
            sourceID: sourceID,
            fileSize: Int64(coveredPayload.count)
        )
        let uncoveredSong = Song(
            id: "uncovered-\(UUID().uuidString)",
            title: "Uncovered",
            artistName: "Fixture Artist",
            duration: 1,
            fileFormat: .wav,
            filePath: uncoveredPath,
            sourceID: sourceID,
            fileSize: Int64(uncoveredPayload.count)
        )
        library.addSongs([coveredSong, uncoveredSong], affectedSourceIDs: [sourceID])
        await library.waitForPendingIndex()

        let defaults = UserDefaults.standard
        let readingModeKey = MetadataBackfillExecutionPolicy.readingModeDefaultsKey
        let previousReadingMode = defaults.object(forKey: readingModeKey)
        let repairKey = "primuse.backfillState.v2026_10_bareSourceArtwork"
        let previousRepair = defaults.object(forKey: repairKey)
        defaults.set(MetadataReadingMode.automatic.rawValue, forKey: readingModeKey)
        defer {
            if let previousReadingMode {
                defaults.set(previousReadingMode, forKey: readingModeKey)
            } else {
                defaults.removeObject(forKey: readingModeKey)
            }
            if let previousRepair { defaults.set(previousRepair, forKey: repairKey) }
            else { defaults.removeObject(forKey: repairKey) }
        }
        let backfill = stoppingAtTeardown(MetadataBackfillService(
            library: library,
            sourceManager: manager,
            backfillableSourceIDs: { [sourceID] },
            bareOnlySourceIDs: { [sourceID] },
            offlineReadableSourceIDs: { [sourceID] },
            localFileSourceIDs: { [sourceID] },
            directFileSourceIDs: { [sourceID] },
            storageDirectory: directory.appendingPathComponent("backfill")
        ))
        defer { backfill.stop() }
        backfill.refreshStatusSnapshot()
        XCTAssertEqual(backfill.remainingCount(forSource: sourceID), 2)

        backfill.start()
        await backfill.waitUntilIdle()
        await library.waitForPendingIndex()

        let recovered = try XCTUnwrap(library.song(id: coveredSong.id))
        XCTAssertNotNil(recovered.coverArtFileName)
        let cachedCover = await MetadataAssetStore.shared.cachedCoverData(forSongID: coveredSong.id)
        XCTAssertEqual(cachedCover, coverData)
        XCTAssertNil(library.song(id: uncoveredSong.id)?.coverArtFileName)
        let firstCoveredRequestCount = await connector.localURLRequestCount(for: coveredPath)
        let firstUncoveredRequestCount = await connector.localURLRequestCount(for: uncoveredPath)
        XCTAssertEqual(firstCoveredRequestCount, 1)
        XCTAssertEqual(firstUncoveredRequestCount, 1)

        backfill.refreshStatusSnapshot()
        XCTAssertEqual(backfill.remainingCount(forSource: sourceID), 0)
        XCTAssertTrue(backfill.isReadyForSyncedTagEdit(uncoveredSong, includesCover: false, sourceReadsTags: true))
        backfill.start()
        await backfill.waitUntilIdle()
        let finalCoveredRequestCount = await connector.localURLRequestCount(for: coveredPath)
        let finalUncoveredRequestCount = await connector.localURLRequestCount(for: uncoveredPath)
        XCTAssertEqual(finalCoveredRequestCount, 1)
        XCTAssertEqual(finalUncoveredRequestCount, 1, "A confirmed complete-file artwork miss must remain in artworkGivenUpIDs")
        backfill.stop()
        let stateDirectory = directory.appendingPathComponent("backfill")
        try await waitForBackfillState(songID: uncoveredSong.id,
            files: ["backfill-artwork-givenup.json", "backfill-title-checked.json"], directory: stateDirectory, backfill: backfill)
        defaults.removeObject(forKey: repairKey)
        let restarted = stoppingAtTeardown(MetadataBackfillService(
            library: library, sourceManager: manager, backfillableSourceIDs: { [sourceID] },
            bareOnlySourceIDs: { [sourceID] }, offlineReadableSourceIDs: { [sourceID] },
            localFileSourceIDs: { [sourceID] }, directFileSourceIDs: { [sourceID] },
            storageDirectory: stateDirectory
        ))
        defer { restarted.stop() }
        XCTAssertTrue(defaults.bool(forKey: repairKey))
        let rangeRequestsBeforeRestart = await connector.rangeRequestCount(for: uncoveredPath)
        for _ in 0..<3 {
            restarted.refreshStatusSnapshot()
            XCTAssertEqual(restarted.remainingCount(forSource: sourceID), 0)
            restarted.start()
            await restarted.waitUntilIdle()
        }
        let requestsAfterRestart = await connector.localURLRequestCount(for: uncoveredPath)
        let rangesAfterRestart = await connector.rangeRequestCount(for: uncoveredPath)
        XCTAssertEqual(requestsAfterRestart, 1, "The upgrade must preserve a persisted artwork miss")
        XCTAssertEqual(rangesAfterRestart, rangeRequestsBeforeRestart)
    }

    @MainActor
    func testRemoteAPEWithoutDurationOrArtworkDoesNotRepeatAfterRestart() async throws {
        let defaults = UserDefaults.standard
        let modeKey = MetadataBackfillExecutionPolicy.readingModeDefaultsKey
        let previousMode = defaults.object(forKey: modeKey)
        defaults.set(MetadataReadingMode.automatic.rawValue, forKey: modeKey)
        defer {
            if let previousMode { defaults.set(previousMode, forKey: modeKey) }
            else { defaults.removeObject(forKey: modeKey) }
        }
        for sourceType in [MusicSourceType.webdav, .synology] {
            let directory = try makeTemporaryDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            let sourceID = "ape-no-artwork-\(UUID().uuidString)"
            let source = MusicSource(id: sourceID, name: "APE fixture", type: sourceType)
            let path = "/Album/Track.ape"
            func le16(_ value: Int) -> [UInt8] {
                (0..<2).map { UInt8((value >> (8 * $0)) & 0xFF) }
            }
            func le32(_ value: Int) -> [UInt8] {
                (0..<4).map { UInt8((value >> (8 * $0)) & 0xFF) }
            }
            var descriptor = Array("MAC ".utf8) + le16(3990) + le16(0)
            descriptor += le32(52) + le32(24) + le32(0) + le32(44)
            descriptor += le32(1_000_000) + le32(0) + le32(0)
            descriptor += [UInt8](repeating: 0xAB, count: 16)
            var header = le16(2000) + le16(0) + le32(294_912) + le32(0) + le32(0)
            header += le16(16) + le16(2) + le32(44_100)
            let payload = Data(descriptor + header + [UInt8](repeating: 0, count: 64))
            let connector = CompleteArtworkFixtureConnector(
                sourceID: sourceID, payloads: [path: payload], localURLs: [:]
            )
            let manager = SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in connector })
            let library = MusicLibrary(storageDirectory: directory.appendingPathComponent("library"))
            await library.whenReady()
            let song = Song(
                id: sourceID + "-track", title: "Track", artistName: "Artist", duration: 0,
                fileFormat: .ape, filePath: path, sourceID: sourceID, fileSize: Int64(payload.count)
            )
            library.addSongs([song], affectedSourceIDs: [sourceID])
            await library.waitForPendingIndex()
            let stateDirectory = directory.appendingPathComponent("backfill")
            let bareIDs: Set<String> = sourceType == .synology ? [sourceID] : []
            let backfill = MetadataBackfillService(
                library: library, sourceManager: manager, backfillableSourceIDs: { [sourceID] },
                bareOnlySourceIDs: { bareIDs }, offlineReadableSourceIDs: { [sourceID] },
                storageDirectory: stateDirectory
            )
            defer { backfill.stop() }
            backfill.start()
            await backfill.waitUntilIdle()
            await library.waitForPendingIndex()
            XCTAssertEqual(library.song(id: song.id)?.duration, 0)
            XCTAssertNil(library.song(id: song.id)?.coverArtFileName)
            backfill.refreshStatusSnapshot()
            XCTAssertEqual(backfill.remainingCount(forSource: sourceID), 0)
            let initialRequests = await connector.rangeRequestCount(for: path)
            XCTAssertGreaterThan(initialRequests, 0)
            backfill.stop()
            try await waitForBackfillState(songID: song.id,
                files: ["backfill-artwork-givenup.json", "backfill-incomplete.json", "backfill-title-checked.json"],
                directory: stateDirectory, backfill: backfill)
            let restarted = MetadataBackfillService(
                library: library, sourceManager: manager, backfillableSourceIDs: { [sourceID] },
                bareOnlySourceIDs: { bareIDs }, offlineReadableSourceIDs: { [sourceID] },
                storageDirectory: stateDirectory
            )
            defer { restarted.stop() }
            for _ in 0..<3 {
                restarted.refreshStatusSnapshot()
                XCTAssertEqual(restarted.remainingCount(forSource: sourceID), 0)
                restarted.start()
                await restarted.waitUntilIdle()
            }
            let finalRequests = await connector.rangeRequestCount(for: path)
            XCTAssertEqual(finalRequests, initialRequests, "An incomplete APE must stay inspected after restart")
        }
    }

    @MainActor
    private func waitForBackfillState(songID: String, files: [String], directory: URL, backfill: MetadataBackfillService) async throws {
        if backfill.maintenance.usesCatalog {
            let map: [String: MetadataBackfillMaintenanceFlags] = [
                "backfill-artwork-givenup.json": .artworkGivenUp, "backfill-incomplete.json": .incomplete,
                "backfill-title-checked.json": .titleChecked,
            ]
            await backfill.maintenance.flushNow(); backfill.maintenance.invalidateCache()
            let expected = files.reduce(into: MetadataBackfillMaintenanceFlags()) { if let f = map[$1] { $0.insert(f) } }
            let row = backfill.maintenance.row(songID)
            return XCTAssertTrue(row.flags.isSuperset(of: expected), "Expected \(expected) in \(row.flags)")
        }
        for _ in 0..<200 {
            let saved = files.allSatisfy { name in
                guard let data = try? Data(contentsOf: directory.appendingPathComponent(name)),
                      let ids = try? JSONDecoder().decode([String].self, from: data) else { return false }
                return ids.contains(songID)
            }
            if saved { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTFail("Backfill inspection state was not persisted: \(files)")
    }

    @MainActor
    func testPeerCoverAdoptionReopensAnEarlierArtworkMissAndReadsOnlyOneMember() async throws {
        try await assertPeerCoverRecovery(restoringLegacyState: false)
    }

    @MainActor
    func testRestoredPeerCoverGroupReopensItsSuppressedRepresentative() async throws {
        try await assertPeerCoverRecovery(restoringLegacyState: true)
    }

    @MainActor
    private func assertPeerCoverRecovery(restoringLegacyState: Bool) async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let sourceID = "peer-cover-\(UUID().uuidString)"
        let source = MusicSource(id: sourceID, name: "Peer cover fixture", type: .local, basePath: directory.path)
        let coverData = try XCTUnwrap(Data(base64Encoded:
            "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="
        ))
        let uncovered = Self.makeWaveFixture(middleCover: nil)
        let covered = Self.makeWaveFixture(middleCover: coverData)
        let paths = ["/chapter-1.wav", "/chapter-2.wav"]
        let urls = paths.map { directory.appendingPathComponent(String($0.dropFirst())) }
        for url in urls { try uncovered.write(to: url) }
        let connector = CompleteArtworkFixtureConnector(
            sourceID: sourceID,
            payloads: Dictionary(uniqueKeysWithValues: paths.map { ($0, uncovered) }),
            localURLs: Dictionary(uniqueKeysWithValues: zip(paths, urls))
        )
        let manager = SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in connector })
        let library = MusicLibrary(storageDirectory: directory.appendingPathComponent("library"))
        await library.whenReady()
        let songs = paths.enumerated().map { index, path in
            Song(id: "\(sourceID)-\(index)", title: "Chapter \(index + 1)", artistName: "Narrator",
                 duration: 1, fileFormat: .wav, filePath: path, sourceID: sourceID,
                 fileSize: Int64(uncovered.count))
        }
        library.addSongs(songs, affectedSourceIDs: [sourceID])
        await library.waitForPendingIndex()
        let defaults = UserDefaults.standard
        let modeKey = MetadataBackfillExecutionPolicy.readingModeDefaultsKey
        let previousMode = defaults.object(forKey: modeKey)
        defaults.set(MetadataReadingMode.automatic.rawValue, forKey: modeKey)
        defer {
            if let previousMode { defaults.set(previousMode, forKey: modeKey) }
            else { defaults.removeObject(forKey: modeKey) }
        }
        var backfill = MetadataBackfillService(
            library: library, sourceManager: manager, backfillableSourceIDs: { [sourceID] },
            offlineReadableSourceIDs: { [sourceID] }, localFileSourceIDs: { [sourceID] },
            directFileSourceIDs: { [sourceID] }, storageDirectory: directory.appendingPathComponent("state")
        )
        defer { backfill.stop() }
        backfill.refreshStatusSnapshot()
        backfill.start()
        await backfill.waitUntilIdle()
        backfill.refreshStatusSnapshot()
        XCTAssertEqual(backfill.remainingCount(forSource: sourceID), 0)
        for song in songs { XCTAssertNil(library.song(id: song.id)?.coverArtFileName) }

        // A peer's positive cover result must supersede an older local miss.
        for url in urls { try covered.write(to: url) }
        let peerContentKey = String(repeating: "ab", count: 32)
        if restoringLegacyState {
            backfill.stop()
            // 先落掉这一份延后一秒才落库的账,否则它盖在恢复那份刚迁进目录的行上,把代表章清掉的「封面读不到」写回去。
            await backfill.maintenance.flushNow()
            let restoredDirectory = directory.appendingPathComponent("restored-state")
            try FileManager.default.createDirectory(at: restoredDirectory, withIntermediateDirectories: true)
            let ids = songs.map(\.id)
            for name in ["artwork-givenup", "title-checked", "album-artist-checked", "album-artist-rechecked", "artist-checked"] {
                try JSONEncoder().encode(ids).write(to: restoredDirectory.appendingPathComponent("backfill-\(name).json"))
            }
            let legacyState: [String: Any] = ["lyricsPending": [String](),
                "coverGroups": [peerContentKey: ["representative": songs[0].id, "waiting": [songs[1].id]]]]
            try JSONSerialization.data(withJSONObject: legacyState)
                .write(to: restoredDirectory.appendingPathComponent("backfill-peer-seeds.json"))
            backfill = MetadataBackfillService(
                library: library, sourceManager: manager, backfillableSourceIDs: { [sourceID] },
                offlineReadableSourceIDs: { [sourceID] }, localFileSourceIDs: { [sourceID] },
                directFileSourceIDs: { [sourceID] }, storageDirectory: restoredDirectory
            )
        } else {
            let adoptions = songs.map {
                PeerScanSeedAdoption(songID: $0.id, cover: .pending(peerContentKey), cachedLyrics: false)
            }
            backfill.acknowledgePeerSeedAdoptions(adoptions)
            backfill.acknowledgePeerSeedAdoptions(adoptions)
        }
        backfill.refreshStatusSnapshot()
        XCTAssertEqual(backfill.remainingCount(forSource: sourceID), 1)
        backfill.start()
        await backfill.waitUntilIdle()
        await library.waitForAssetPatchesAndPendingIndex()

        for song in songs {
            let reference = try XCTUnwrap(library.song(id: song.id)?.coverArtFileName)
            let result = await MetadataAssetStore.shared.coverData(named: reference)
            XCTAssertEqual(result, coverData)
        }
        XCTAssertEqual(library.song(id: songs[0].id)?.coverArtFileName,
                       library.song(id: songs[1].id)?.coverArtFileName)
        let firstReads = await connector.localURLRequestCount(for: paths[0])
        let secondReads = await connector.localURLRequestCount(for: paths[1])
        XCTAssertEqual(firstReads, 2)
        XCTAssertEqual(secondReads, 1, "Waiting chapters reuse the representative's cover without another file read")
    }

    @MainActor
    func testOpaqueCloudFileTitleSurvivesFirstReadAndRepeatedTagReads() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let sourceID = "cloud-title-\(UUID().uuidString)"
        let source = MusicSource(id: sourceID, name: "Cloud title fixture", type: .pan123)
        let fileName = "晚风里的纸船 (Live) - 苏样晴.mp3"
        let payload = Self.duplicatedArtistTitleFixture()
        let localURL = directory.appendingPathComponent("cached.mp3")
        try payload.write(to: localURL)
        let connector = CompleteArtworkFixtureConnector(
            sourceID: sourceID, payloads: ["12345678": payload], localURLs: ["12345678": localURL]
        )
        let manager = SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in connector })
        let library = MusicLibrary(storageDirectory: directory.appendingPathComponent("library"))
        await library.whenReady()
        let song = Song(
            id: "title-\(UUID().uuidString)", title: "晚风里的纸船 (Live) - 苏样晴",
            fileFormat: .mp3, filePath: "12345678", sourceID: sourceID, fileSize: Int64(payload.count)
        )
        library.addSongs([song], affectedSourceIDs: [sourceID])
        await library.waitForPendingIndex()
        var indexedFileName: String?
        let defaults = UserDefaults.standard
        let readingModeKey = MetadataBackfillExecutionPolicy.readingModeDefaultsKey
        let previousReadingMode = defaults.object(forKey: readingModeKey)
        defaults.set(MetadataReadingMode.automatic.rawValue, forKey: readingModeKey)
        defer {
            if let previousReadingMode {
                defaults.set(previousReadingMode, forKey: readingModeKey)
            } else {
                defaults.removeObject(forKey: readingModeKey)
            }
        }
        let backfill = MetadataBackfillService(
            library: library, sourceManager: manager, backfillableSourceIDs: { [sourceID] },
            offlineReadableSourceIDs: { [sourceID] }, sourceFileName: { _ in indexedFileName }
        )
        defer { backfill.stop() }
        // The initial inventory row can be read before its directory index is committed.
        backfill.refreshStatusSnapshot()
        backfill.start()
        await backfill.waitUntilIdle()
        await library.waitForPendingIndex()
        XCTAssertEqual(library.song(id: song.id)?.title, "晚风里的纸船 (Live)")
        XCTAssertEqual(library.song(id: song.id)?.artistName, "苏样晴")

        indexedFileName = fileName
        var previouslyMisread = try XCTUnwrap(library.song(id: song.id))
        previouslyMisread.title = "苏样晴"
        library.addSongs([previouslyMisread], affectedSourceIDs: [sourceID])
        await library.waitForPendingIndex()
        for _ in 0..<2 {
            let result = await backfill.rereadTags(songID: song.id, expectedSourceID: sourceID)
            guard case .completed = result else { return XCTFail("Tag read did not complete: \(result)") }
            XCTAssertEqual(library.song(id: song.id)?.title, "晚风里的纸船 (Live)")
            XCTAssertEqual(library.song(id: song.id)?.filePath, "12345678")
        }
        XCTAssertEqual(try Data(contentsOf: localURL), payload)
        await library.waitForPendingIndex()
        guard case .success = await library.persistNowAndWait() else {
            return XCTFail("Title corrections must finish persistence")
        }
    }

    @MainActor
    func testRestoreFileTagsReplacesScrapedValuesWithFileTags() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let sourceID = "restore-tags-\(UUID().uuidString)"
        let source = MusicSource(id: sourceID, name: "Restore fixture", type: .pan123)
        let payload = Self.duplicatedArtistTitleFixture()
        let localURL = directory.appendingPathComponent("cached.mp3")
        try payload.write(to: localURL)
        let connector = CompleteArtworkFixtureConnector(
            sourceID: sourceID, payloads: ["12345678": payload], localURLs: ["12345678": localURL]
        )
        let manager = SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in connector })
        let library = MusicLibrary(storageDirectory: directory.appendingPathComponent("library"))
        await library.whenReady()
        let song = Song(
            id: "restore-\(UUID().uuidString)", title: "placeholder",
            fileFormat: .mp3, filePath: "12345678", sourceID: sourceID, fileSize: Int64(payload.count)
        )
        library.addSongs([song], affectedSourceIDs: [sourceID])
        await library.waitForPendingIndex()
        let backfill = MetadataBackfillService(
            library: library, sourceManager: manager, backfillableSourceIDs: { [sourceID] },
            offlineReadableSourceIDs: { [sourceID] }, sourceFileName: { _ in nil }
        )
        defer { backfill.stop() }
        guard case .completed = await backfill.rereadTags(songID: song.id, expectedSourceID: sourceID) else {
            return XCTFail("Initial tag read did not complete")
        }
        let fileTitle = try XCTUnwrap(library.song(id: song.id)?.title)

        // A scrape changed the title and stamped it as the user's own value.
        var scraped = try XCTUnwrap(library.song(id: song.id))
        scraped.title = "Scraped Title"
        scraped.year = 1999
        library.replaceSong(SongUserMetadataPolicy.stampingUserEdit(original: song, updated: scraped))
        guard case .completed = await backfill.rereadTags(songID: song.id, expectedSourceID: sourceID) else {
            return XCTFail("Tag reread did not complete")
        }
        XCTAssertEqual(library.song(id: song.id)?.title, "Scraped Title")

        let result = await backfill.restoreFileTags(songIDs: [song.id])
        XCTAssertEqual(result.completed, 1)
        XCTAssertEqual(library.song(id: song.id)?.title, fileTitle)
        XCTAssertNil(library.song(id: song.id)?.userMetadataEditedAt)
        await library.waitForPendingIndex()
        _ = await library.persistNowAndWait()
    }

    @MainActor
    func testScrapingKeepsCorrectedTitleAcrossLocalAndRemoteReads() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileName = "晚风里的纸船 (Live) - 苏样晴.mp3"
        let expectedTitle = "晚风里的纸船 (Live)"
        let payload = Self.duplicatedArtistTitleFixture()
        let localURL = directory.appendingPathComponent("cached.mp3")
        try payload.write(to: localURL)

        let defaults = UserDefaults.standard
        let previousSettings = defaults.object(forKey: ScraperSettings.defaultsKey)
        defer {
            if let previousSettings {
                defaults.set(previousSettings, forKey: ScraperSettings.defaultsKey)
            } else {
                defaults.removeObject(forKey: ScraperSettings.defaultsKey)
            }
        }
        var settings = ScraperSettings.load()
        for index in settings.sources.indices { settings.sources[index].isEnabled = false }
        settings.save()
        XCTAssertTrue(ScraperSettings.load().enabledSources.isEmpty)

        let metadataService = MetadataService()
        let local = await metadataService.loadMetadata(
            for: localURL, allowOnlineFetch: false, trustedSource: false,
            fallbackTitle: (fileName as NSString).deletingPathExtension, discoverSidecars: false
        )
        let remote = await metadataService.loadEmbeddedMetadata(
            from: payload, fileExtension: "mp3", fallbackTitle: (fileName as NSString).deletingPathExtension
        )
        for metadata in [local, remote] {
            XCTAssertEqual(metadata.title, expectedTitle)
            XCTAssertEqual(metadata.artist, "苏样晴")
            XCTAssertEqual(metadata.embeddedTitle, "苏样晴", "Filename inference must not become an embedded tag")
        }

        // Local and streaming URLs enter the same branches used by cached and uncached cloud songs.
        for sourceType in [MusicSourceType.local, .pan123] {
            let sourceID = "scrape-title-\(UUID().uuidString)"
            let source = MusicSource(id: sourceID, name: "Title fixture", type: sourceType)
            let connector = CompleteArtworkFixtureConnector(
                sourceID: sourceID, payloads: ["12345678": payload], localURLs: ["12345678": localURL]
            )
            let manager = SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in connector })
            let scraper = MusicScraperService(sourceManager: manager, sourceFileName: { _ in fileName })
            var song = Song(
                id: "title-\(UUID().uuidString)", title: expectedTitle, artistName: "苏样晴",
                fileFormat: .mp3, filePath: "12345678", sourceID: sourceID, fileSize: Int64(payload.count)
            )
            let fallback = await scraper.suggestedScrapeTitle(for: song)
            let query = await scraper.suggestedSearchQuery(for: song)
            XCTAssertEqual(fallback, "晚风里的纸船 (Live) - 苏样晴")
            XCTAssertEqual(query, "晚风里的纸船 (Live) 苏样晴")

            for onlyFillMissing in [true, false] {
                settings.onlyFillMissingFields = onlyFillMissing
                settings.save()
                for forceRescrape in [false, true] {
                    song.title = expectedTitle
                    let result = try await scraper.processedSongWithAssets(
                        song, forceRescrape: forceRescrape, storeAssets: false
                    )
                    XCTAssertEqual(result?.song.title, expectedTitle)
                    XCTAssertEqual(result?.song.artistName, "苏样晴")
                    if forceRescrape || !onlyFillMissing {
                        song.title = "苏样晴"
                        let repaired = try await scraper.processedSongWithAssets(
                            song, forceRescrape: forceRescrape, storeAssets: false
                        )
                        XCTAssertEqual(repaired?.song.title, expectedTitle)
                        XCTAssertEqual(repaired?.song.filePath, song.filePath)
                        let manualQuery = await scraper.suggestedSearchQuery(for: song)
                        XCTAssertEqual(manualQuery, "晚风里的纸船 (Live) 苏样晴")
                    }
                }
            }
            let localReads = await connector.localURLRequestCount(for: song.filePath)
            if sourceType == .pan123 {
                XCTAssertEqual(localReads, 0, "Remote scraping must not download audio to repair its title")
            } else {
                XCTAssertGreaterThan(localReads, 0)
            }
        }
        XCTAssertEqual(try Data(contentsOf: localURL), payload)
    }

    fileprivate static func duplicatedArtistTitleFixture() -> Data {
        var body = Data()
        for (key, value) in [("TIT2", "苏样晴"), ("TPE1", "苏样晴"), ("TALB", "某张专辑")] {
            let text = Data([1]) + value.data(using: .utf16)!
            body += Data(key.utf8)
            body += Data([24, 16, 8, 0].map { UInt8((text.count >> $0) & 0xFF) })
            body += Data([0, 0]) + text
        }
        let size = Data([21, 14, 7, 0].map { UInt8((body.count >> $0) & 0x7F) })
        var payload = Data([0x49, 0x44, 0x33, 3, 0, 0]) + size + body
        for _ in 0..<100 {
            payload += Data([0xFF, 0xFB, 0x90, 0x64]) + Data(repeating: 0, count: 413)
        }
        return payload
    }

    func testLocalLyricsCreateAndReplaceThroughCanonicalRoot() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let root = directory.appendingPathComponent("music", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let alias = directory.appendingPathComponent("alias", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: root)
        let source = LocalFileSource(sourceID: UUID().uuidString, basePath: alias)
        let path = "/2031 - Nora-Sample.lrc"
        let original = Data("[00:01]original lyrics with a longer ending".utf8)
        let replacement = Data("[00:01]updated".utf8)
        try await source.writeFile(data: original, to: path)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(String(path.dropFirst()))), original)
        try await source.writeFile(data: replacement, to: path)
        let readback = try await source.fetchRange(path: path, offset: 0, length: 1024)
        XCTAssertEqual(readback, replacement)
    }

    func testLocalLyricsRejectTraversalAndEscapingDirectorySymlink() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let root = directory.appendingPathComponent("music", isDirectory: true)
        let outside = directory.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: root.appendingPathComponent("escape"), withDestinationURL: outside
        )
        let source = LocalFileSource(sourceID: UUID().uuidString, basePath: root)
        let sentinel = outside.appendingPathComponent("existing.lrc")
        let original = Data("original".utf8)
        try original.write(to: sentinel)
        for path in ["/../outside/new.lrc", "/escape/new.lrc", "/escape/existing.lrc"] {
            do {
                try await source.writeFile(data: Data("wrong".utf8), to: path)
                XCTFail("Unexpected write outside the selected music directory")
            } catch is SourceError {}
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: outside.appendingPathComponent("new.lrc").path))
        XCTAssertEqual(try Data(contentsOf: sentinel), original)
    }

    func testLocalLyricsUseMatchingBookmarkRoot() async throws {
        struct Reference: Encodable {
            let virtualPathComponent: String
            let bookmarkData: Data
            let isDirectory: Bool
        }
        let directory = try makeTemporaryDirectory()
        let sourceID = UUID().uuidString
        defer {
            LocalBookmarkStore.remove(sourceID: sourceID)
            try? FileManager.default.removeItem(at: directory)
        }
        let first = directory.appendingPathComponent("first", isDirectory: true)
        let second = directory.appendingPathComponent("second", isDirectory: true)
        for root in [first, second] {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        }
        let references = try [first, second].map { root in
            Reference(
                virtualPathComponent: root.lastPathComponent,
                bookmarkData: try root.bookmarkData(options: .minimalBookmark),
                isDirectory: true
            )
        }
        UserDefaults.standard.set(
            try JSONEncoder().encode(references), forKey: "primuse.localBookmarks.v1." + sourceID
        )
        let source = LocalFileSource(sourceID: sourceID, basePath: first)
        let bytes = Data("[00:01]second folder".utf8)
        try await source.writeFile(data: bytes, to: "/second/song.lrc")
        XCTAssertEqual(try Data(contentsOf: second.appendingPathComponent("song.lrc")), bytes)
        XCTAssertFalse(FileManager.default.fileExists(atPath: first.appendingPathComponent("song.lrc").path))
    }

    /// Listing and scanning map ordinary entries straight from the canonical
    /// root; symlinked entries keep the full walk. Paths must stay exactly
    /// what they were for an aliased root, a nested folder, a link to a file
    /// inside the source and a link that leaves it.
    func testLocalListingAndScanKeepSourcePathsThroughAliasedRoot() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let root = directory.appendingPathComponent("music", isDirectory: true)
        let album = root.appendingPathComponent("Album", isDirectory: true)
        let outside = directory.appendingPathComponent("outside", isDirectory: true)
        for folder in [album, outside] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let audio = Data(repeating: 1, count: 4_096)
        try audio.write(to: root.appendingPathComponent("一 Single.flac"))
        try audio.write(to: album.appendingPathComponent("02 Track.flac"))
        try Data("[00:01]words".utf8).write(to: album.appendingPathComponent("02 Track.lrc"))
        try audio.write(to: outside.appendingPathComponent("Outside.flac"))
        try FileManager.default.createSymbolicLink(
            at: root.appendingPathComponent("Linked.flac"),
            withDestinationURL: album.appendingPathComponent("02 Track.flac")
        )
        try FileManager.default.createSymbolicLink(
            at: root.appendingPathComponent("Escape"), withDestinationURL: outside
        )
        let alias = directory.appendingPathComponent("alias", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: root)
        let source = LocalFileSource(sourceID: UUID().uuidString, basePath: alias)

        let rootListing = try await source.listFiles(at: "/")
        XCTAssertEqual(
            Dictionary(uniqueKeysWithValues: rootListing.map { ($0.name, $0.path) }),
            [
                "Album": "/Album",
                "Escape": "/Escape",
                "Linked.flac": "/Album/02 Track.flac",
                "一 Single.flac": "/一 Single.flac",
            ]
        )
        let albumListing = try await source.listFiles(at: "/Album")
        XCTAssertEqual(
            albumListing.map(\.path).sorted(),
            ["/Album/02 Track.flac", "/Album/02 Track.lrc"]
        )

        var scanned: [Song] = []
        for try await item in try await source.scanSongs(from: "/") {
            scanned.append(item.song)
        }
        XCTAssertEqual(
            scanned.map(\.filePath).sorted(),
            ["/Album/02 Track.flac", "/一 Single.flac"]
        )
        let track = try XCTUnwrap(scanned.first { $0.filePath == "/Album/02 Track.flac" })
        XCTAssertEqual(track.lyricsFileName, "/Album/02 Track.lrc")

        // The writeback conflict fingerprint folds the same sidecars in, so an
        // untouched file must read back exactly the scanned revision.
        let state = try await source.metadataWritebackState(for: "/Album/02 Track.flac")
        XCTAssertEqual(state.revision, track.revision)
        XCTAssertEqual(state.fileSize, Int64(audio.count))
    }

    func testLocalScanMapsEveryBookmarkRootToItsVirtualFolder() async throws {
        struct Reference: Encodable {
            let virtualPathComponent: String
            let bookmarkData: Data
            let isDirectory: Bool
        }
        let directory = try makeTemporaryDirectory()
        let sourceID = UUID().uuidString
        defer {
            LocalBookmarkStore.remove(sourceID: sourceID)
            try? FileManager.default.removeItem(at: directory)
        }
        let first = directory.appendingPathComponent("first", isDirectory: true)
        let second = directory.appendingPathComponent("second", isDirectory: true)
        let nested = second.appendingPathComponent("Disc 2", isDirectory: true)
        for folder in [first, nested] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let audio = Data(repeating: 2, count: 4_096)
        try audio.write(to: first.appendingPathComponent("a.flac"))
        try audio.write(to: nested.appendingPathComponent("b.flac"))
        let references = try [first, second].map { root in
            Reference(
                virtualPathComponent: root.lastPathComponent,
                bookmarkData: try root.bookmarkData(options: .minimalBookmark),
                isDirectory: true
            )
        }
        UserDefaults.standard.set(
            try JSONEncoder().encode(references), forKey: "primuse.localBookmarks.v1." + sourceID
        )
        let source = LocalFileSource(sourceID: sourceID, basePath: first)

        var scanned: [String] = []
        for try await item in try await source.scanSongs(from: "/") {
            scanned.append(item.song.filePath)
        }
        XCTAssertEqual(scanned.sorted(), ["/first/a.flac", "/second/Disc 2/b.flac"])
        let listing = try await source.listFiles(at: "/second/Disc 2")
        XCTAssertEqual(listing.map(\.path), ["/second/Disc 2/b.flac"])
    }

    /// 「清缓存」的跳过判定必须挂在 session 是否还活着上, 而不是文件名后缀:
    /// 正在播放的 `.partial` 与正在下载的 `.offline` 要留下, 早就中断的
    /// `.partial` 照删; session 结束之后同一个文件立刻恢复可删。
    @MainActor
    func testClearSkipsOnlyLiveSessionPartialsAndRunningOfflineStaging() async throws {
        let sourceID = "cloud-clear-skip-\(UUID().uuidString)"
        let directory = try makeTemporaryDirectory()
        let cacheURL = directory.appendingPathComponent("song.bin")
        let payload = Data(repeating: 0x42, count: Int(CloudPlaybackSource.chunkSize) * 2)
        let connector = FixtureRangeConnector(sourceID: sourceID, payload: payload)
        defer {
            CloudPlaybackSource.cancelSessions(sourceID: sourceID)
            try? FileManager.default.removeItem(at: directory)
        }

        let input = try makeInputSource(
            sourceID: sourceID,
            cacheURL: cacheURL,
            payload: payload,
            connector: connector,
            allowsTrailingFill: false
        )
        XCTAssertTrue(Self.read(input, byteCount: 4_096).success)
        let livePartial = cacheURL.path + ".partial"
        XCTAssertTrue(CloudPlaybackSource.activeSessionPaths().contains(livePartial))

        let stalePartial = directory.appendingPathComponent("other.bin.partial")
        let runningOffline = directory.appendingPathComponent("pinning.bin.offline")
        try Data(repeating: 9, count: 128).write(to: stalePartial)
        try Data(repeating: 9, count: 128).write(to: runningOffline)

        var protectedPaths = CloudPlaybackSource.activeSessionPaths()
        protectedPaths.insert(runningOffline.path)

        func shouldSkip(_ url: URL) -> Bool {
            SourceManager.audioCacheClearShouldSkip(
                fileURL: url,
                basePath: directory,
                pinnedRelativePaths: [],
                protectedAbsolutePaths: protectedPaths
            )
        }

        XCTAssertTrue(shouldSkip(URL(fileURLWithPath: livePartial)))
        XCTAssertTrue(shouldSkip(runningOffline))
        XCTAssertFalse(shouldSkip(stalePartial))

        // session 结束后同一个 `.partial` 不再受保护。
        CloudPlaybackSource.cancelSessions(sourceID: sourceID)
        XCTAssertFalse(
            SourceManager.audioCacheClearShouldSkip(
                fileURL: URL(fileURLWithPath: livePartial),
                basePath: directory,
                pinnedRelativePaths: [],
                protectedAbsolutePaths: CloudPlaybackSource.activeSessionPaths()
            )
        )
    }

    private func makeTemporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(
            "PrimuseCloudPlaybackConcurrency-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: url,
            withIntermediateDirectories: true
        )
        return url
    }

    private static func read(
        _ input: CloudInputSourceObjC,
        byteCount: Int,
        offset: Int? = nil
    ) -> ReadResult {
        do {
            try input.open()
            if let offset { try input.seek(toOffset: offset) }
            var buffer = [UInt8](repeating: 0, count: byteCount)
            let bytesRead = try buffer.withUnsafeMutableBytes { bytes in
                try input.read(bytes.baseAddress!, length: byteCount)
            }
            return ReadResult(
                success: true,
                bytesRead: bytesRead,
                error: nil,
                data: Data(buffer.prefix(bytesRead))
            )
        } catch {
            return ReadResult(
                success: false,
                bytesRead: 0,
                error: error.localizedDescription
            )
        }
    }

    private func waitUntil(
        timeout: TimeInterval,
        condition: @escaping @Sendable () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return condition()
    }

    private static func waitUntilAsync(
        timeout: TimeInterval,
        condition: @escaping @Sendable () async -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return await condition()
    }

    // MARK: - Stream epoch registry

    /// 4MB 分块写入放在 `withCurrentStreamEpoch` 的闭包里。闭包执行期间, 解码
    /// 线程的 `isStreamEpochTicketCurrent` 与主 actor 的 `streamEpochTicket`/
    /// `activeSessionPaths` 不能再被全局 registryLock 挡在磁盘 I/O 后面。
    func testStreamEpochOperationDoesNotHoldTheRegistryDuringIO() async throws {
        let sourceID = "cloud-epoch-io-\(UUID().uuidString)"
        let otherSourceID = "cloud-epoch-other-\(UUID().uuidString)"
        let ticket = CloudPlaybackSource.streamEpochTicket(sourceID: sourceID)
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let operationFinished = expectation(description: "epoch operation returned")
        DispatchQueue.global(qos: .userInitiated).async {
            let performed = CloudPlaybackSource.withCurrentStreamEpoch(
                sourceID: sourceID,
                epoch: ticket
            ) {
                entered.signal()
                release.wait()
                return true
            }
            XCTAssertTrue(performed == true)
            operationFinished.fulfill()
        }
        XCTAssertEqual(entered.wait(timeout: .now() + 5), .success)

        let registryReadsFinished = expectation(description: "registry reads returned")
        DispatchQueue.global(qos: .userInitiated).async {
            XCTAssertTrue(
                CloudPlaybackSource.isStreamEpochTicketCurrent(sourceID: sourceID, ticket: ticket)
            )
            _ = CloudPlaybackSource.streamEpochTicket(sourceID: otherSourceID)
            _ = CloudPlaybackSource.activeSessionPaths()
            registryReadsFinished.fulfill()
        }
        await fulfillment(of: [registryReadsFinished], timeout: 1)

        release.signal()
        await fulfillment(of: [operationFinished], timeout: 5)
        CloudPlaybackSource.cancelSessions(sourceID: sourceID)
        CloudPlaybackSource.cancelSessions(sourceID: otherSourceID)
    }

    /// 排干语义不变: bump epoch 之后 `cancelSessions` 仍然要等已经通过校验的
    /// 那次写入结束才返回, 返回后旧 ticket 再也拿不到写入许可。
    func testCancelSessionsStillDrainsAnInFlightEpochOperation() async throws {
        let sourceID = "cloud-epoch-drain-\(UUID().uuidString)"
        let ticket = CloudPlaybackSource.streamEpochTicket(sourceID: sourceID)
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let cancelReturned = DispatchSemaphore(value: 0)
        let operationFinished = expectation(description: "epoch operation returned")
        DispatchQueue.global(qos: .userInitiated).async {
            _ = CloudPlaybackSource.withCurrentStreamEpoch(
                sourceID: sourceID,
                epoch: ticket
            ) {
                entered.signal()
                release.wait()
                return true
            }
            operationFinished.fulfill()
        }
        XCTAssertEqual(entered.wait(timeout: .now() + 5), .success)

        let cancelFinished = expectation(description: "cancelSessions returned")
        DispatchQueue.global(qos: .userInitiated).async {
            CloudPlaybackSource.cancelSessions(sourceID: sourceID)
            cancelReturned.signal()
            cancelFinished.fulfill()
        }
        XCTAssertEqual(
            cancelReturned.wait(timeout: .now() + 0.3),
            .timedOut,
            "cancelSessions returned while an old-epoch write was still in flight"
        )

        release.signal()
        await fulfillment(of: [operationFinished, cancelFinished], timeout: 5)
        let afterCancel = CloudPlaybackSource.withCurrentStreamEpoch(
            sourceID: sourceID,
            epoch: ticket
        ) { true }
        XCTAssertNil(afterCancel)
    }

    // MARK: - Backfill batch selection

    /// 选取仍然从 index 0 开始按资料库顺序取到 limit 为止 —— runWorker 的
    /// 「同一批 ID 反复出现就停摆」保护依赖这个顺序; 同时它必须能在主 actor
    /// 之外跑出同样的结果。
    func testBackfillBatchSelectionKeepsLibraryOrderAndStopsAtTheLimit() async {
        let songs = Self.makeSelectionFixtureSongs()
        let input = Self.makeSelectionInput(songs: songs, limit: 8)
        let selection = MetadataBackfillService.selectBatch(input)
        XCTAssertEqual(selection.map(\.id), (0..<8).map { "bare-\($0)" })

        let offMain = await Task.detached { MetadataBackfillService.selectBatch(input) }.value
        XCTAssertEqual(offMain.map(\.id), selection.map(\.id))
    }

    func testBackfillBatchSelectionHonoursSourceGatesAndLimitFloor() {
        let songs = Self.makeSelectionFixtureSongs()
        XCTAssertEqual(
            MetadataBackfillService.selectBatch(
                Self.makeSelectionInput(songs: songs, limit: 0)
            ).map(\.id),
            ["bare-0"]
        )
        XCTAssertTrue(
            MetadataBackfillService.selectBatch(
                Self.makeSelectionInput(songs: songs, limit: 8, allowedSourceIDs: ["other"])
            ).isEmpty
        )
        XCTAssertTrue(
            MetadataBackfillService.selectBatch(
                Self.makeSelectionInput(songs: songs, limit: 8, disabledSourceIDs: ["remote"])
            ).isEmpty
        )
    }

    /// 只差专辑艺术家复查的行必须让位给刚扫进来的裸行。资料库按发现顺序
    /// 追加, 新行永远在数组末尾, 所以没有这一层分级, 一整轮全库复查就会把
    /// 用户刚加的那几首歌饿死在队尾。
    func testBackfillBatchSelectionDefersAlbumArtistRecheckBehindRealWork() {
        var songs: [Song] = []
        for index in 0..<30 {
            songs.append(
                Song(
                    id: "recheck-\(index)",
                    title: "Recheck \(index)",
                    albumTitle: "Compilation",
                    artistName: "Artist \(index)",
                    albumArtistName: "Artist \(index)",
                    duration: 200,
                    fileFormat: .flac,
                    filePath: "/recheck-\(index).flac",
                    sourceID: "remote",
                    coverArtFileName: "/covers/compilation.jpg"
                )
            )
        }
        // 扫描刚提交的新行: 没时长, 排在资料库数组的最后。
        songs.append(
            Song(
                id: "fresh-0",
                title: "Fresh",
                duration: 0,
                fileFormat: .flac,
                filePath: "/fresh-0.flac",
                sourceID: "remote"
            )
        )
        let input = Self.makeSelectionInput(
            songs: songs,
            limit: 4,
            bareOnlySourceIDs: ["remote"],
            failedSongIDs: [],
            titleCheckedIDs: Set((0..<30).map { "recheck-\($0)" }),
            albumArtistCheckedIDs: Set((0..<30).map { "recheck-\($0)" }),
            albumArtistUnconfirmedIDs: Set((0..<30).map { "recheck-\($0)" })
        )

        let selection = MetadataBackfillService.selectBatch(input)
        XCTAssertEqual(selection.first?.id, "fresh-0")
        XCTAssertEqual(
            selection.map(\.id),
            ["fresh-0", "recheck-0", "recheck-1", "recheck-2"]
        )
    }

    /// 队列里只剩复查行时仍然按资料库顺序取满一批 —— runWorker 的停摆保护
    /// 依赖这个顺序。
    func testBackfillBatchSelectionStillDrainsAlbumArtistRechecksWhenAlone() {
        var songs: [Song] = []
        for index in 0..<10 {
            songs.append(
                Song(
                    id: "recheck-\(index)",
                    title: "Recheck \(index)",
                    albumTitle: "Compilation",
                    artistName: "Artist \(index)",
                    albumArtistName: "Artist \(index)",
                    duration: 200,
                    fileFormat: .flac,
                    filePath: "/recheck-\(index).flac",
                    sourceID: "remote",
                    coverArtFileName: "/covers/compilation.jpg"
                )
            )
        }
        let input = Self.makeSelectionInput(
            songs: songs,
            limit: 3,
            bareOnlySourceIDs: ["remote"],
            failedSongIDs: [],
            titleCheckedIDs: Set((0..<10).map { "recheck-\($0)" }),
            albumArtistCheckedIDs: Set((0..<10).map { "recheck-\($0)" }),
            albumArtistUnconfirmedIDs: Set((0..<10).map { "recheck-\($0)" })
        )
        XCTAssertEqual(
            MetadataBackfillService.selectBatch(input).map(\.id),
            ["recheck-0", "recheck-1", "recheck-2"]
        )
    }

    /// 已经归到有声的条目(m4b、「有声」目录、手动标的)排在音乐后面读, 但仍在只差
    /// 复查的行前面; 队列里只剩它们时照样按资料库顺序取满一批 —— 停摆保护依赖这个顺序。
    func testBackfillBatchSelectionReadsKnownSpokenWordAfterMusic() {
        var songs: [Song] = []
        // 有声书先扫进来, 排在资料库数组前面。
        for index in 0..<4 {
            songs.append(
                Song(
                    id: "book-\(index)",
                    title: "Chapter \(index)",
                    duration: 0,
                    fileFormat: .mp3,
                    filePath: "/Books/\(index).mp3",
                    sourceID: "remote"
                )
            )
        }
        songs.append(
            Song(
                id: "recheck-0",
                title: "Recheck",
                albumTitle: "Compilation",
                artistName: "Artist",
                albumArtistName: "Artist",
                duration: 200,
                fileFormat: .flac,
                filePath: "/recheck-0.flac",
                sourceID: "remote",
                coverArtFileName: "/covers/compilation.jpg"
            )
        )
        for index in 0..<3 {
            songs.append(
                Song(
                    id: "song-\(index)",
                    title: "Song \(index)",
                    duration: 0,
                    fileFormat: .flac,
                    filePath: "/Music/\(index).flac",
                    sourceID: "remote"
                )
            )
        }
        let books = Set((0..<4).map { "book-\($0)" })
        func input(_ songs: [Song], limit: Int, spokenWord: Set<String>) -> MetadataBackfillService.BatchSelectionInput {
            Self.makeSelectionInput(
                songs: songs,
                limit: limit,
                bareOnlySourceIDs: ["remote"],
                failedSongIDs: [],
                titleCheckedIDs: ["recheck-0"],
                albumArtistCheckedIDs: ["recheck-0"],
                albumArtistUnconfirmedIDs: ["recheck-0"],
                spokenWordSongIDs: spokenWord
            )
        }

        XCTAssertEqual(
            MetadataBackfillService.selectBatch(input(songs, limit: 5, spokenWord: books)).map(\.id),
            ["song-0", "song-1", "song-2", "book-0", "book-1"]
        )
        XCTAssertEqual(
            MetadataBackfillService.selectBatch(input(songs, limit: 8, spokenWord: books)).map(\.id),
            ["song-0", "song-1", "song-2", "book-0", "book-1", "book-2", "book-3", "recheck-0"]
        )
        XCTAssertEqual(
            MetadataBackfillService.selectBatch(input(Array(songs.prefix(4)), limit: 3, spokenWord: books)).map(\.id),
            ["book-0", "book-1", "book-2"]
        )
        // 没归到有声的(要读了标签才知道)照旧按资料库顺序。
        XCTAssertEqual(
            MetadataBackfillService.selectBatch(input(songs, limit: 5, spokenWord: [])).map(\.id),
            ["book-0", "book-1", "book-2", "book-3", "song-0"]
        )
    }

    /// 前 40 行被 failedSongIDs 排除, 后 10 行是可处理的空元数据行。
    private static func makeSelectionFixtureSongs() -> [Song] {
        var songs: [Song] = []
        for index in 0..<40 {
            songs.append(
                Song(
                    id: "skip-\(index)",
                    title: "Skip \(index)",
                    duration: 0,
                    fileFormat: .mp3,
                    filePath: "/skip-\(index).mp3",
                    sourceID: "remote"
                )
            )
        }
        for index in 0..<10 {
            songs.append(
                Song(
                    id: "bare-\(index)",
                    title: "Bare \(index)",
                    duration: 0,
                    fileFormat: .mp3,
                    filePath: "/bare-\(index).mp3",
                    sourceID: "remote"
                )
            )
        }
        return songs
    }

    private static func makeSelectionInput(
        songs: [Song],
        limit: Int,
        allowedSourceIDs: Set<String>? = nil,
        disabledSourceIDs: Set<String> = [],
        bareOnlySourceIDs: Set<String> = [],
        failedSongIDs: Set<String> = Set((0..<40).map { "skip-\($0)" }),
        titleCheckedIDs: Set<String> = [],
        albumArtistCheckedIDs: Set<String> = [],
        albumArtistUnconfirmedIDs: Set<String> = [],
        spokenWordSongIDs: Set<String> = []
    ) -> MetadataBackfillService.BatchSelectionInput {
        MetadataBackfillService.BatchSelectionInput(
            songs: songs,
            limit: limit,
            scopedSourceID: nil,
            allowedSourceIDs: allowedSourceIDs,
            sourceIDs: ["remote"],
            bareOnlySourceIDs: bareOnlySourceIDs,
            disabledSourceIDs: disabledSourceIDs,
            manuallyReadingSongIDs: [],
            pendingFlushSongIDs: [],
            failedSongIDs: failedSongIDs,
            sourceIssueSongIDs: [],
            sessionGivenUpIDs: [],
            transientFailureCounts: [:],
            sourceTransientFailureCounts: [:],
            artworkGivenUpIDs: [],
            titleCheckedIDs: titleCheckedIDs,
            albumArtistCheckedIDs: albumArtistCheckedIDs,
            albumArtistUnconfirmedIDs: albumArtistUnconfirmedIDs,
            artistCheckedIDs: [],
            incompleteSongIDs: [],
            spokenWordSongIDs: spokenWordSongIDs
        )
    }

    private static func makeWaveFixture(
        middleCover: Data?, mimeType: String = "image/png", tags: [(String, String)] = [],
        info: [(String, Data)] = []
    ) -> Data {
        func appendUInt16LE(_ value: UInt16, to data: inout Data) {
            var little = value.littleEndian
            withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
        }
        func appendUInt32LE(_ value: UInt32, to data: inout Data) {
            var little = value.littleEndian
            withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
        }
        func appendUInt32BE(_ value: UInt32, to data: inout Data) {
            var big = value.bigEndian
            withUnsafeBytes(of: &big) { data.append(contentsOf: $0) }
        }
        func syncSafe(_ value: Int) -> [UInt8] {
            [
                UInt8((value >> 21) & 0x7f),
                UInt8((value >> 14) & 0x7f),
                UInt8((value >> 7) & 0x7f),
                UInt8(value & 0x7f)
            ]
        }

        var wave = Data("RIFF".utf8)
        appendUInt32LE(0, to: &wave)
        wave.append(Data("WAVEfmt ".utf8))
        appendUInt32LE(16, to: &wave)
        appendUInt16LE(1, to: &wave)
        appendUInt16LE(1, to: &wave)
        appendUInt32LE(8_000, to: &wave)
        appendUInt32LE(16_000, to: &wave)
        appendUInt16LE(2, to: &wave)
        appendUInt16LE(16, to: &wave)
        let audioByteCount = 4 * 1_024 * 1_024 + 64 * 1_024
        wave.append(Data("data".utf8))
        appendUInt32LE(UInt32(audioByteCount), to: &wave)
        wave.append(Data(repeating: 0, count: audioByteCount))

        if let middleCover {
            var picturePayload = Data([0])
            picturePayload.append(Data(mimeType.utf8))
            picturePayload.append(contentsOf: [0, 3, 0])
            picturePayload.append(middleCover)
            var pictureFrame = Data("APIC".utf8)
            appendUInt32BE(UInt32(picturePayload.count), to: &pictureFrame)
            pictureFrame.append(contentsOf: [0, 0])
            pictureFrame.append(picturePayload)
            for (key, value) in tags {
                var text = Data([1, 0xff, 0xfe])
                for unit in value.utf16 { appendUInt16LE(unit, to: &text) }
                pictureFrame.append(contentsOf: key.utf8)
                appendUInt32BE(UInt32(text.count), to: &pictureFrame)
                pictureFrame.append(contentsOf: [0, 0])
                pictureFrame.append(text)
            }
            var id3 = Data([0x49, 0x44, 0x33, 3, 0, 0])
            id3.append(contentsOf: syncSafe(pictureFrame.count))
            id3.append(pictureFrame)
            wave.append(Data("id3 ".utf8))
            appendUInt32LE(UInt32(id3.count), to: &wave)
            wave.append(id3)
            if id3.count % 2 != 0 { wave.append(0) }
            let trailingByteCount = 512 * 1_024
            wave.append(Data("JUNK".utf8))
            appendUInt32LE(UInt32(trailingByteCount), to: &wave)
            wave.append(Data(repeating: 0, count: trailingByteCount))
        }

        if !info.isEmpty {
            var list = Data("INFO".utf8)
            for (key, value) in info {
                list.append(contentsOf: key.utf8)
                appendUInt32LE(UInt32(value.count + 1), to: &list)
                list.append(value)
                list.append(0)
                if value.count.isMultiple(of: 2) { list.append(0) }
            }
            wave.append(contentsOf: "LIST".utf8)
            appendUInt32LE(UInt32(list.count), to: &wave)
            wave.append(list)
        }

        var riffSize = UInt32(wave.count - 8).littleEndian
        withUnsafeBytes(of: &riffSize) { bytes in
            wave.replaceSubrange(4..<8, with: bytes)
        }
        return wave
    }
}

private struct ReadResult: Sendable {
    let success: Bool
    let bytesRead: Int
    let error: String?
    var data: Data = Data()
}

/// Byte ranges an MP3 decode asked for, and the lengths it reported; both
/// are written from the decoder's lane.
private final class MP3ReadLog: @unchecked Sendable {
    private let lock = NSLock()
    private var storedRanges: [Range<Int>] = []
    private var storedLengths: [TimeInterval] = []

    func append(_ range: Range<Int>) {
        lock.lock()
        storedRanges.append(range)
        lock.unlock()
    }

    func appendLength(_ length: TimeInterval) {
        lock.lock()
        storedLengths.append(length)
        lock.unlock()
    }

    func ranges() -> [Range<Int>] {
        lock.lock()
        defer { lock.unlock() }
        return storedRanges
    }

    func lengths() -> [TimeInterval] {
        lock.lock()
        defer { lock.unlock() }
        return storedLengths
    }
}

private final class LockedReadResult: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = ReadResult(success: false, bytesRead: 0, error: nil)

    var value: ReadResult {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }

    func store(_ value: ReadResult) {
        lock.lock()
        stored = value
        lock.unlock()
    }
}

private final class SequentialOpenRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [Int64] = []

    /// Records an open and returns its index.
    func record(_ offset: Int64) -> Int {
        lock.lock()
        defer { lock.unlock() }
        recorded.append(offset)
        return recorded.count - 1
    }

    var offsets: [Int64] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }
}

private final class InputSourceBox: @unchecked Sendable {
    let input: CloudInputSourceObjC

    init(_ input: CloudInputSourceObjC) {
        self.input = input
    }
}

private actor BlockingFetchGate {
    private var started = false
    private var released = false
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func waitAtGate() async {
        started = true
        guard !released else { return }
        await withCheckedContinuation { continuation in
            releaseWaiters.append(continuation)
        }
    }

    func hasStarted() -> Bool {
        started
    }

    func release() {
        released = true
        releaseWaiters.forEach { $0.resume() }
        releaseWaiters.removeAll()
    }
}

private actor FetchRequestRecorder {
    private var backgroundCount = 0
    private var recordedRequests: [FixtureRangeRequest] = []

    func record(offset: Int64, length: Int64, priority: RangeFetchPriority) {
        recordedRequests.append(FixtureRangeRequest(offset: offset, length: length))
        if case .background = priority {
            backgroundCount += 1
        }
    }

    func backgroundFetchCount() -> Int {
        backgroundCount
    }

    func requests() -> [FixtureRangeRequest] { recordedRequests }
}

private struct FixtureRangeRequest: Sendable {
    let offset: Int64
    let length: Int64
}

private actor CompleteArtworkFixtureConnector: MusicSourceConnector {
    let sourceID: String
    private let payloads: [String: Data]
    private let localURLs: [String: URL]
    private var localURLRequests: [String: Int] = [:]
    private var rangeRequests: [String: Int] = [:]

    init(sourceID: String, payloads: [String: Data], localURLs: [String: URL]) {
        self.sourceID = sourceID
        self.payloads = payloads
        self.localURLs = localURLs
    }

    func connect() async throws {}
    func disconnect() async {}

    func listFiles(at path: String) async throws -> [RemoteFileItem] { [] }

    func localURL(for path: String) async throws -> URL {
        localURLRequests[path, default: 0] += 1
        guard let url = localURLs[path] else { throw SourceError.fileNotFound(path) }
        return url
    }

    func streamData(for path: String) async throws -> AsyncThrowingStream<Data, Error> {
        let payload = payloads[path]
        return AsyncThrowingStream { continuation in
            if let payload { continuation.yield(payload) }
            continuation.finish()
        }
    }

    func scanAudioFiles(from path: String) async throws -> AsyncThrowingStream<RemoteFileItem, Error> {
        AsyncThrowingStream { $0.finish() }
    }

    func fetchRange(
        path: String,
        offset: Int64,
        length: Int64,
        priority _: RangeFetchPriority
    ) async throws -> Data {
        rangeRequests[path, default: 0] += 1
        guard let payload = payloads[path] else { throw SourceError.fileNotFound(path) }
        let start = offset >= 0 ? offset : Int64(payload.count) + offset
        guard start >= 0,
              length > 0,
              start < Int64(payload.count),
              let requestedEnd = SafeByteRange.exclusiveEnd(offset: start, length: length) else {
            return Data()
        }
        let end = min(requestedEnd, Int64(payload.count))
        return payload.subdata(in: Int(start)..<Int(end))
    }

    func localURLRequestCount(for path: String) -> Int {
        localURLRequests[path, default: 0]
    }

    func rangeRequestCount(for path: String) -> Int {
        rangeRequests[path, default: 0]
    }
}

/// 目录里不带大小、问了也报不出大小,文件也取不到的源。
private final class SizelessConnector: RemoteFileSizeProvidingConnector, @unchecked Sendable {
    let sourceID: String

    init(sourceID: String) { self.sourceID = sourceID }

    func connect() async throws {}
    func disconnect() async {}
    func listFiles(at path: String) async throws -> [RemoteFileItem] { [] }
    func localURL(for path: String) async throws -> URL { throw SourceError.fileNotFound(path) }
    func streamData(for path: String) async throws -> AsyncThrowingStream<Data, Error> { AsyncThrowingStream { $0.finish() } }
    func scanAudioFiles(from path: String) async throws -> AsyncThrowingStream<RemoteFileItem, Error> { AsyncThrowingStream { $0.finish() } }
    func remoteFileSize(forPath path: String) async throws -> Int64? { nil }
}

private final class FixtureRangeConnector: MusicSourceConnector, @unchecked Sendable {
    let sourceID: String
    private let payload: Data
    private let trailingGate: BlockingFetchGate?
    private let failsBackgroundFetch: Bool
    private let recorder = FetchRequestRecorder()

    init(
        sourceID: String,
        payload: Data,
        trailingGate: BlockingFetchGate? = nil,
        failsBackgroundFetch: Bool = false
    ) {
        self.sourceID = sourceID
        self.payload = payload
        self.trailingGate = trailingGate
        self.failsBackgroundFetch = failsBackgroundFetch
    }

    func connect() async throws {}
    func disconnect() async {}

    func listFiles(at path: String) async throws -> [RemoteFileItem] {
        []
    }

    func localURL(for path: String) async throws -> URL {
        throw SourceError.fileNotFound(path)
    }

    func streamData(
        for path: String
    ) async throws -> AsyncThrowingStream<Data, Error> {
        AsyncThrowingStream { $0.finish() }
    }

    func scanAudioFiles(
        from path: String
    ) async throws -> AsyncThrowingStream<RemoteFileItem, Error> {
        AsyncThrowingStream { $0.finish() }
    }

    func fetchRange(
        path: String,
        offset: Int64,
        length: Int64,
        priority: RangeFetchPriority
    ) async throws -> Data {
        await recorder.record(offset: offset, length: length, priority: priority)
        if case .background = priority, let trailingGate {
            await trailingGate.waitAtGate()
        }
        if case .background = priority, failsBackgroundFetch { throw URLError(.networkConnectionLost) }
        guard offset >= 0,
              length > 0,
              offset < Int64(payload.count),
              let end = SafeByteRange.exclusiveEnd(offset: offset, length: length) else {
            return Data()
        }
        let upper = min(end, Int64(payload.count))
        return payload.subdata(in: Int(offset)..<Int(upper))
    }

    func backgroundFetchCount() async -> Int {
        await recorder.backgroundFetchCount()
    }

    func requests() async -> [FixtureRangeRequest] { await recorder.requests() }
}

private actor TranscodeFallbackConnector: NetworkAdaptiveTranscodingConnector {
    let sourceID: String
    let port: UInt16
    private(set) var plans: [SourceTranscodePlan] = []

    init(sourceID: String, port: UInt16) { self.sourceID = sourceID; self.port = port }
    func connect() async throws {}
    func disconnect() async {}
    func listFiles(at path: String) async throws -> [RemoteFileItem] { [] }
    func localURL(for path: String) async throws -> URL { throw URLError(.unsupportedURL) }
    func streamData(for path: String) async throws -> AsyncThrowingStream<Data, Error> { .init { $0.finish() } }
    func scanAudioFiles(from path: String) async throws -> AsyncThrowingStream<RemoteFileItem, Error> { .init { $0.finish() } }
    func streamingURL(for path: String) async throws -> URL? {
        try await streamingURL(for: path, transcode: .original)
    }
    func streamingURL(for path: String, transcode plan: SourceTranscodePlan) async throws -> URL? {
        plans.append(plan)
        var url = URLComponents(string: "http://127.0.0.1:\(port)/rest/stream.view")!
        url.queryItems = [.init(name: "id", value: path), .init(name: "format", value: plan.transcodedFormat?.rawValue ?? "raw")]
        if let bitrate = plan.transcodedBitRateKbps {
            url.queryItems? += [.init(name: "maxBitRate", value: String(bitrate)),
                               .init(name: SourceStreamQuery.adaptive, value: "1")]
        }
        return url.url
    }
}

private final class WebDAVLifecycleHTTPServer: @unchecked Sendable {
    struct Request: Sendable {
        let method: String
        let path: String
        let authorization: String?
    }

    static let audio = Data("fLaC-webdav-lifecycle-fixture".utf8)
    private let listener: NWListener
    private let queue = DispatchQueue(label: "WebDAVLifecycleHTTPServer")
    private let lock = NSLock()
    private let holdFirstListing: Bool
    /// Served whole for every GET: like a proxy that ignores `Range`.
    private let audioPayload: Data
    private let responseProvider: (@Sendable (Request) -> (contentType: String, body: Data))?
    private var recorded: [Request] = []
    private var connections: [NWConnection] = []
    private var didFinishStarting = false

    var requests: [Request] { lock.withLock { recorded } }

    init(holdFirstListing: Bool = false, audio: Data = WebDAVLifecycleHTTPServer.audio,
         responseProvider: (@Sendable (Request) -> (contentType: String, body: Data))? = nil) throws {
        self.holdFirstListing = holdFirstListing
        self.audioPayload = audio
        self.responseProvider = responseProvider
        listener = try NWListener(using: .tcp, on: .any)
    }

    func start() async throws -> UInt16 {
        try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                let result: Result<UInt16, Error>
                switch state {
                case .ready:
                    guard let port = self.listener.port else { return }
                    result = .success(port.rawValue)
                case .failed(let error): result = .failure(error)
                default: return
                }
                let shouldResume = self.lock.withLock {
                    guard !self.didFinishStarting else { return false }
                    self.didFinishStarting = true
                    return true
                }
                if shouldResume { continuation.resume(with: result) }
            }
            listener.newConnectionHandler = { [weak self] connection in
                guard let self else { connection.cancel(); return }
                self.lock.withLock { self.connections.append(connection) }
                connection.start(queue: self.queue)
                self.receive(on: connection, accumulated: Data())
            }
            listener.start(queue: queue)
        }
    }

    func stop() {
        listener.cancel()
        let active = lock.withLock { connections }
        active.forEach { $0.cancel() }
    }

    private func receive(on connection: NWConnection, accumulated: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, complete, error in
            guard let self else { connection.cancel(); return }
            var bytes = accumulated
            bytes.append(data ?? Data())
            if let headerEnd = bytes.range(of: Data("\r\n\r\n".utf8)),
               let header = String(data: bytes[..<headerEnd.lowerBound], encoding: .utf8) {
                let lines = header.components(separatedBy: "\r\n")
                let requestLine = lines[0].split(separator: " ")
                let headers = Dictionary(lines.dropFirst().compactMap { line -> (String, String)? in
                    guard let separator = line.firstIndex(of: ":") else { return nil }
                    return (line[..<separator].lowercased(),
                            line[line.index(after: separator)...].trimmingCharacters(in: .whitespaces))
                }, uniquingKeysWith: { _, last in last })
                let bodyLength = Int(headers["content-length"] ?? "0") ?? 0
                if requestLine.count >= 2, bytes.count >= headerEnd.upperBound + bodyLength {
                    self.respond(on: connection, request: Request(
                        method: String(requestLine[0]), path: String(requestLine[1]),
                        authorization: headers["authorization"]
                    ))
                    return
                }
            }
            guard !complete, error == nil, bytes.count < 1_048_576 else { connection.cancel(); return }
            self.receive(on: connection, accumulated: bytes)
        }
    }

    private func respond(on connection: NWConnection, request: Request) {
        let shouldHold = lock.withLock {
            recorded.append(request)
            return holdFirstListing && recorded.count == 1 && request.method == "PROPFIND"
        }
        if shouldHold { return }

        let status: String
        let contentType: String
        let body: Data
        if let responseProvider {
            status = "200 OK"
            (contentType, body) = responseProvider(request)
        } else if request.method == "PROPFIND", request.path == "/Music/" {
            status = "207 Multi-Status"
            contentType = "application/xml"
            body = Data("""
            <?xml version="1.0" encoding="utf-8"?>
            <D:multistatus xmlns:D="DAV:">
              <D:response><D:href>/Music/</D:href><D:propstat><D:prop>
                <D:resourcetype><D:collection/></D:resourcetype>
              </D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>
              <D:response><D:href>/Music/song.flac</D:href><D:propstat><D:prop>
                <D:displayname>song.flac</D:displayname><D:resourcetype/>
                <D:getcontentlength>\(audioPayload.count)</D:getcontentlength>
              </D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>
            </D:multistatus>
            """.utf8)
        } else if request.method == "GET", request.path == "/Music/song.flac" {
            status = "200 OK"
            contentType = "audio/flac"
            body = audioPayload
        } else {
            status = "401 Unauthorized"
            contentType = "text/plain"
            body = Data()
        }
        var response = Data("HTTP/1.1 \(status)\r\nContent-Type: \(contentType)\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n".utf8)
        response.append(body)
        connection.send(content: response, completion: .contentProcessed { _ in connection.cancel() })
    }
}


final class Pan123MetadataWritebackTests: XCTestCase {
    func testChunkedAndReusedUploadsPreserveNameAndReturnCommittedIdentity() async throws {
        for mode in [Pan123MetadataHTTPFixture.Mode.chunked, .reuse, .sameID, .lostComplete] {
            let fixture = Pan123MetadataHTTPFixture(mode: mode)
            let (connector, session) = fixture.connector()
            defer { session.invalidateAndCancel(); fixture.remove() }
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: url) }
            try fixture.payload.write(to: url)
            let expected = try await connector.metadataWritebackState(for: "42")
            let path = try await connector.replaceMetadataFileReturningPath(at: "42", with: url, expected: expected)
            XCTAssertEqual(path, mode == .sameID ? "42" : "99")
            XCTAssertEqual(fixture.createCount, 1)
            XCTAssertEqual(fixture.completeCount, mode == .reuse ? 0 : 1)
            if mode != .reuse { XCTAssertEqual(fixture.receivedSlices, fixture.payload) }
        }
    }

    func testPendingMergeIsPolledOrRecoveredFromListing() async throws {
        for mode in [Pan123MetadataHTTPFixture.Mode.deferredComplete, .completeNeverConfirms] {
            let fixture = Pan123MetadataHTTPFixture(mode: mode)
            let (connector, session) = fixture.connector(pollLimit: 3, pollInterval: .milliseconds(1))
            defer { session.invalidateAndCancel(); fixture.remove() }
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: url) }
            try fixture.payload.write(to: url)
            let expected = try await connector.metadataWritebackState(for: "42")
            let path = try await connector.replaceMetadataFileReturningPath(at: "42", with: url, expected: expected)
            XCTAssertEqual(path, "99")
            XCTAssertEqual(fixture.createCount, 1)
            XCTAssertEqual(fixture.completeCount, 3)
            XCTAssertEqual(fixture.receivedSlices, fixture.payload)
        }
    }

    func testConflictingAndAmbiguousFilesAreNeverCommitted() async throws {
        for mode in [Pan123MetadataHTTPFixture.Mode.changedDuringUpload, .ambiguousName] {
            let fixture = Pan123MetadataHTTPFixture(mode: mode)
            let (connector, session) = fixture.connector()
            defer { session.invalidateAndCancel(); fixture.remove() }
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: url) }
            try fixture.payload.write(to: url)
            let expected = try await connector.metadataWritebackState(for: "42")
            do {
                _ = try await connector.replaceMetadataFileReturningPath(at: "42", with: url, expected: expected)
                XCTFail("A conflicting source must not be replaced")
            } catch EmbeddedMetadataWritebackSourceError.conflict { }
            XCTAssertEqual(fixture.completeCount, 0)
            if mode == .ambiguousName { XCTAssertEqual(fixture.createCount, 0) }
        }
    }

    func testCommittedIDSurvivesFailedProviderVerification() async throws {
        let fixture = Pan123MetadataHTTPFixture(mode: .wrongReadback)
        let (connector, session) = fixture.connector()
        defer { session.invalidateAndCancel(); fixture.remove() }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        try fixture.payload.write(to: url)
        let expected = try await connector.metadataWritebackState(for: "42")
        do {
            _ = try await connector.replaceMetadataFileReturningPath(at: "42", with: url, expected: expected)
            XCTFail("A mismatched remote file must fail verification")
        } catch let error as EmbeddedMetadataReplacementReadbackError {
            XCTAssertEqual(error.filePath, "99")
        }
    }

    @MainActor
    func testTagAndLyricsWritebackRetargetExistingSongEvenWhenReadbackFails() async throws {
        for failReadback in [false, true] {
            for lyricsOnly in [false, true] {
                let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                defer { try? FileManager.default.removeItem(at: directory) }
                let url = directory.appendingPathComponent("original.mp3")
                let payload = CloudPlaybackSourceConcurrencyTests.duplicatedArtistTitleFixture()
                try payload.write(to: url)
                let connector = RelocatingMetadataFixture(sourceURL: url, failReadback: failReadback)
                let source = MusicSource(id: connector.sourceID, name: "123 fixture", type: .pan123)
                let manager = SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in connector })
                let library = MusicLibrary(storageDirectory: directory.appendingPathComponent("library"))
                let scan = ScanService(fileManager: MetadataWritebackTestFileManager(root: directory))
                let song = Song(id: "kept-song", title: "Original", artistName: "Artist", fileFormat: .mp3,
                                filePath: "42", sourceID: source.id, fileSize: Int64(payload.count), revision: "before")
                var requested = song
                requested.title = "Corrected"
                library.addSongs([song], affectedSourceIDs: [source.id])
                await library.waitForPendingIndex()
                manager.metadataFileReplacementHandler = { original, updated, keys in
                    try await scan.recordMetadataFileReplacement(original: original, updated: updated, in: library, providerKeys: keys)
                }
                if lyricsOnly {
                    do {
                        let updated = try await manager.writeEmbeddedLyrics(.keep, for: song)
                        XCTAssertFalse(failReadback)
                        XCTAssertEqual(updated.filePath, "99")
                    } catch {
                        XCTAssertTrue(failReadback, "Unexpected error: \(error)")
                    }
                } else {
                    let report = try await manager.writeTagMetadata(original: song, updated: requested, coverData: nil)
                    XCTAssertEqual(report.hasFailures, failReadback)
                    XCTAssertEqual(report.embeddedWriteFailed, failReadback)
                    if !failReadback { XCTAssertEqual(report.updatedSong.filePath, "99") }
                }
                XCTAssertEqual(library.song(id: song.id)?.filePath, "99")
                // Location persistence must not prematurely apply requested tags.
                XCTAssertEqual(library.song(id: song.id)?.title, "Original")
                XCTAssertEqual(library.songs.count, 1)
                let reads = await connector.readPaths
                XCTAssertEqual(reads, ["42", "99"])
                try await library.persistIncrementalNowAndWait().get()
            }
        }
    }
}

private final class MetadataWritebackTestFileManager: FileManager, @unchecked Sendable {
    let root: URL
    init(root: URL) { self.root = root; super.init() }
    override func urls(for directory: FileManager.SearchPathDirectory, in domainMask: FileManager.SearchPathDomainMask) -> [URL] { [root] }
}

private actor RelocatingMetadataFixture: EmbeddedMetadataWritebackAdapter {
    nonisolated let sourceID = "relocating-fixture"
    let sourceURL: URL
    let failReadback: Bool
    var replacedURL: URL?
    private(set) var readPaths: [String] = []
    init(sourceURL: URL, failReadback: Bool) { self.sourceURL = sourceURL; self.failReadback = failReadback }
    func connect() async throws { }
    func disconnect() async { }
    func listFiles(at path: String) async throws -> [RemoteFileItem] { [] }
    func streamData(for path: String) async throws -> AsyncThrowingStream<Data, Error> { .init { $0.finish() } }
    func scanAudioFiles(from path: String) async throws -> AsyncThrowingStream<RemoteFileItem, Error> { .init { $0.finish() } }
    func localURL(for path: String) async throws -> URL {
        readPaths.append(path)
        if path == "99", failReadback { throw URLError(.networkConnectionLost) }
        return path == "42" ? sourceURL : replacedURL!
    }
    func metadataWritebackState(for path: String) async throws -> EmbeddedMetadataRemoteFileState {
        let url = path == "42" ? sourceURL : replacedURL!
        return .init(fileSize: Int64(try Data(contentsOf: url).count), modifiedDate: nil, revision: path == "42" ? "before" : "after")
    }
    func replaceMetadataFile(at path: String, with localURL: URL, expected: EmbeddedMetadataRemoteFileState) async throws {
        XCTFail("Coordinator must use the returned location")
    }
    func replaceMetadataFileReturningPath(at path: String, with localURL: URL, expected: EmbeddedMetadataRemoteFileState) async throws -> String {
        let destination = sourceURL.deletingLastPathComponent().appendingPathComponent("replaced.mp3")
        try FileManager.default.copyItem(at: localURL, to: destination)
        replacedURL = destination
        return "99"
    }
}

private final class Pan123MetadataHTTPFixture: @unchecked Sendable {
    enum Mode {
        case chunked, reuse, sameID, lostComplete, changedDuringUpload, ambiguousName, wrongReadback
        /// upload_complete 前两次报合并中,第三次才完成。
        case deferredComplete
        /// upload_complete 始终报合并中,但服务端其实已合并完成(列目录可见)。
        case completeNeverConfirms
    }
    let mode: Mode
    let token = UUID().uuidString
    let payload = Data("audio-tag-replacement-contents".utf8)
    var createCount = 0
    var completeCount = 0
    var receivedSlices = Data()
    private var committed = false
    private var editedMD5 = ""
    private var editedSize = 0
    private let lock = NSLock()
    init(mode: Mode) { self.mode = mode }
    func connector(pollLimit: Int? = nil, pollInterval: Duration = .milliseconds(1)) -> (Pan123Source, URLSession) {
        Pan123MetadataURLProtocol.register(self)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [Pan123MetadataURLProtocol.self]
        let session = URLSession(configuration: configuration)
        guard let pollLimit else {
            return (Pan123Source(sourceID: token, session: session, tokenProvider: { [token] in token }), session)
        }
        let source = Pan123Source(
            sourceID: token, session: session, tokenProvider: { [token] in token },
            uploadCompletionPollLimit: pollLimit, uploadCompletionPollInterval: pollInterval
        )
        return (source, session)
    }
    func remove() { Pan123MetadataURLProtocol.remove(token) }
    func response(_ request: URLRequest) throws -> Data {
        try lock.withLock {
            let url = try XCTUnwrap(request.url)
            XCTAssertEqual(request.value(forHTTPHeaderField: "Platform"), "open_platform")
            let oldMD5 = String(repeating: mode == .changedDuringUpload && !receivedSlices.isEmpty ? "b" : "a", count: 32)
            let id = committed && mode != .sameID ? 99 : 42
            let md5 = committed ? (mode == .wrongReadback ? String(repeating: "c", count: 32) : editedMD5) : oldMD5
            let size = committed ? editedSize : 123
            func file() -> [String: Any] {
                ["fileID": id, "fileId": id, "filename": "Song - Artist.mp3", "parentFileID": 7,
                 "type": 0, "trashed": 0, "size": size, "etag": md5]
            }
            let data: [String: Any]
            switch url.path {
            case "/api/v1/file/detail": data = file()
            case "/api/v2/file/list":
                data = ["fileList": mode == .ambiguousName ? [file(), file()] : [file()], "lastFileId": -1]
            case "/upload/v2/file/create":
                createCount += 1
                let body = try XCTUnwrap(try JSONSerialization.jsonObject(with: Self.body(request)) as? [String: Any])
                XCTAssertEqual(body["filename"] as? String, "Song - Artist.mp3")
                XCTAssertEqual(body["parentFileID"] as? Int, 7)
                XCTAssertEqual(body["duplicate"] as? Int, 2)
                editedMD5 = try XCTUnwrap(body["etag"] as? String)
                editedSize = try XCTUnwrap(body["size"] as? Int)
                XCTAssertEqual(editedMD5, Insecure.MD5.hash(data: payload).map { String(format: "%02x", $0) }.joined())
                if mode == .reuse { committed = true; data = ["reuse": true, "fileID": 99] }
                else { data = ["reuse": false, "preuploadID": "fixture-upload", "sliceSize": 7, "servers": ["https://upload.example.test"]] }
            case "/upload/v2/file/slice":
                let body = try Self.body(request)
                let marker = Data("Content-Type: application/octet-stream\r\n\r\n".utf8)
                let start = try XCTUnwrap(body.range(of: marker)).upperBound
                let end = try XCTUnwrap(body.range(of: Data("\r\n--".utf8), in: start..<body.endIndex)).lowerBound
                let slice = body.subdata(in: start..<end)
                let hash = Insecure.MD5.hash(data: slice).map { String(format: "%02x", $0) }.joined()
                XCTAssertTrue(String(decoding: body, as: UTF8.self).contains("name=\"sliceMD5\"\r\n\r\n\(hash)\r\n"))
                XCTAssertLessThanOrEqual(slice.count, 7)
                receivedSlices.append(slice)
                data = [:]
            case "/upload/v2/file/upload_complete":
                completeCount += 1
                XCTAssertEqual(receivedSlices, payload)
                if mode == .deferredComplete && completeCount < 3 {
                    data = ["completed": false]
                } else if mode == .completeNeverConfirms {
                    committed = true
                    data = ["completed": false]
                } else {
                    committed = true
                    if mode == .lostComplete { throw URLError(.networkConnectionLost) }
                    data = ["completed": true, "fileID": mode == .sameID ? 42 : 99]
                }
            default: throw URLError(.unsupportedURL)
            }
            return try JSONSerialization.data(withJSONObject: ["code": 0, "data": data])
        }
    }
    fileprivate static func body(_ request: URLRequest) throws -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count < 0 { throw stream.streamError ?? URLError(.unknown) }
            if count == 0 { return data }
            data.append(contentsOf: buffer.prefix(count))
        }
    }
}

private final class Pan123MetadataURLProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var fixtures: [String: Pan123MetadataHTTPFixture] = [:]
    static func register(_ fixture: Pan123MetadataHTTPFixture) { lock.withLock { fixtures[fixture.token] = fixture } }
    static func remove(_ token: String) { _ = lock.withLock { fixtures.removeValue(forKey: token) } }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            let token = String((request.value(forHTTPHeaderField: "Authorization") ?? "").dropFirst(7))
            let fixture = try XCTUnwrap(Self.lock.withLock { Self.fixtures[token] })
            let data = try fixture.response(request)
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() { }
}


final class DrimeMetadataWritebackTests: XCTestCase {
    func testReplacementStreamsChunksAndVerifiesBeforeRetiringOriginal() async throws {
        for size in [37, DrimeAPIProtocol.multipartPartSize + 17] {
            let fixture = DrimeMetadataHTTPFixture(mode: .success, size: size)
            try await exercise(fixture) { connector, url, expected in
                let path = try await connector.replaceMetadataFileReturningPath(at: "42", with: url, expected: expected)
                XCTAssertEqual(path, "99")
                XCTAssertTrue(fixture.oldTrashed)
                XCTAssertFalse(fixture.stagedTrashed)
                XCTAssertEqual(fixture.stageName, "Song - Artist.mp3")
                XCTAssertEqual(fixture.uploaded, fixture.payload)
                XCTAssertEqual(fixture.parts.count, size > DrimeAPIProtocol.multipartPartSize ? 2 : 1)
                XCTAssertLessThanOrEqual(fixture.parts.map(\.count).max() ?? 0, DrimeAPIProtocol.multipartPartSize)
            }
        }
    }

    func testConflictOrBadUploadNeverRemovesOriginal() async throws {
        for mode in [DrimeMetadataHTTPFixture.Mode.conflict, .badUpload] {
            let fixture = DrimeMetadataHTTPFixture(mode: mode)
            try await exercise(fixture) { connector, url, expected in
                do {
                    _ = try await connector.replaceMetadataFileReturningPath(at: "42", with: url, expected: expected)
                    XCTFail("Conflicting or corrupt replacement must fail")
                } catch {
                    XCTAssertFalse(error is EmbeddedMetadataReplacementReadbackError)
                }
                XCTAssertFalse(fixture.oldTrashed)
                XCTAssertTrue(fixture.stagedTrashed)
                XCTAssertEqual(fixture.originalDeleteAttempts, 0)
            }
        }
    }

    func testFailedRenameRestoresOriginalAndLostResponseResolvesCommittedFile() async throws {
        for mode in [DrimeMetadataHTTPFixture.Mode.renameFailure, .lostRename, .trashFailure] {
            let fixture = DrimeMetadataHTTPFixture(mode: mode)
            try await exercise(fixture) { connector, url, expected in
                do {
                    let path = try await connector.replaceMetadataFileReturningPath(at: "42", with: url, expected: expected)
                    XCTAssertEqual(mode, .lostRename)
                    XCTAssertEqual(path, "99")
                    XCTAssertEqual(fixture.stageName, "Song - Artist.mp3")
                } catch { XCTAssertNotEqual(mode, .lostRename) }
                if mode != .lostRename {
                    XCTAssertFalse(fixture.oldTrashed)
                    XCTAssertTrue(fixture.stagedTrashed)
                }
            }
        }
    }

    func testFailedRestoreRetainsVerifiedReplacementAndReturnsItsLocation() async throws {
        let fixture = DrimeMetadataHTTPFixture(mode: .restoreFailure)
        try await exercise(fixture) { connector, url, expected in
            do {
                _ = try await connector.replaceMetadataFileReturningPath(at: "42", with: url, expected: expected)
                XCTFail("A failed restoration must be reported")
            } catch let error as EmbeddedMetadataReplacementReadbackError {
                XCTAssertEqual(error.filePath, "99")
                XCTAssertEqual(error.fileSize, Int64(fixture.payload.count))
            }
            XCTAssertTrue(fixture.verified)
            XCTAssertTrue(fixture.oldTrashed)
            XCTAssertFalse(fixture.stagedTrashed, "Keep the verified copy reachable if restoration fails")
        }
    }

    private func exercise(
        _ fixture: DrimeMetadataHTTPFixture,
        operation: (DrimeSource, URL, EmbeddedMetadataRemoteFileState) async throws -> Void
    ) async throws {
        let (connector, session) = fixture.connector()
        defer { session.invalidateAndCancel(); fixture.remove() }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        try fixture.payload.write(to: url)
        let expected = try await connector.metadataWritebackState(for: "42")
        try await operation(connector, url, expected)
    }
}

private final class DrimeMetadataHTTPFixture: @unchecked Sendable {
    enum Mode { case success, conflict, badUpload, renameFailure, lostRename, trashFailure, restoreFailure }
    let mode: Mode
    let token = UUID().uuidString.lowercased()
    let payload: Data
    private let lock = NSLock()
    var oldTrashed = false
    var stagedTrashed = false
    var stageName = ""
    var parts: [Data] = []
    var uploaded = Data()
    var verified = false
    var originalDeleteAttempts = 0
    private var registered = false
    private var originalChanged = false
    init(mode: Mode, size: Int = 37) { self.mode = mode; payload = Data(repeating: 0x57, count: size) }
    func connector() -> (DrimeSource, URLSession) {
        DrimeMetadataURLProtocol.register(self)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [DrimeMetadataURLProtocol.self]
        let session = URLSession(configuration: configuration)
        return (DrimeSource(sourceID: token, session: session, tokenProvider: { [token] in token }), session)
    }
    func remove() { DrimeMetadataURLProtocol.remove(token) }
    func response(_ request: URLRequest) throws -> Data {
        try lock.withLock {
            let url = try XCTUnwrap(request.url)
            if url.host?.hasSuffix(".uploads.example.test") != true {
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer \(token)")
            } else {
                XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"), "S3 presigned PUT must not receive the account token")
            }
            func entry(_ id: Int, _ name: String, _ size: Int) -> [String: Any] {
                ["id": id, "name": name, "file_size": size, "parent_id": 7, "type": "audio",
                 "file_hash": String(repeating: id == 42 ? (originalChanged ? "b" : "a") : "c", count: 64),
                 "updated_at": "2026-09-22T00:00:00.000Z", "url": "/api/v1/file-entries/\(id)"]
            }
            let body = try Pan123MetadataHTTPFixture.body(request)
            let json = body.isEmpty ? [:] : (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
            var result: [String: Any] = ["status": "success"]
            switch url.path {
            case "/api/v1/drive/file-entries":
                let parent = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "parentIds" }?.value
                var entries: [[String: Any]] = []
                if parent == nil { entries = [["id": 7, "name": "Music", "type": "folder"]] }
                else {
                    if !oldTrashed { entries.append(entry(42, "Song - Artist.mp3", 123)) }
                    if registered && !stagedTrashed { entries.append(entry(99, stageName, payload.count)) }
                }
                result = ["data": entries, "current_page": 1, "last_page": 1]
            case "/api/v1/s3/multipart/create":
                stageName = try XCTUnwrap(json["filename"] as? String)
                XCTAssertTrue(stageName.hasSuffix(".tmp"))
                XCTAssertEqual(json["mime"] as? String, "audio/mpeg")
                XCTAssertEqual(json["extension"] as? String, "mp3")
                result.merge(["key": "uploads/object-storage-name", "uploadId": "upload-fixture"]) { _, new in new }
            case "/api/v1/s3/multipart/batch-sign-part-urls":
                let numbers = try XCTUnwrap(json["partNumbers"] as? [Int])
                result["urls"] = numbers.map { ["partNumber": $0, "url": "https://\(token).uploads.example.test/part/\($0)"] as [String: Any] }
            case let path where path.hasPrefix("/part/"):
                parts.append(body)
                uploaded.append(body)
            case "/api/v1/s3/multipart/complete":
                XCTAssertEqual(uploaded, payload)
            case "/api/v1/s3/entries":
                registered = true
                XCTAssertEqual(json["clientName"] as? String, stageName)
                XCTAssertEqual(json["clientExtension"] as? String, "mp3")
                XCTAssertEqual(json["parentId"] as? String, "7")
                result["fileEntry"] = entry(99, stageName, payload.count)
            case "/api/v1/file-entries/99/verify-integrity":
                let hash = SHA256.hash(data: uploaded).map { String(format: "%02x", $0) }.joined()
                XCTAssertEqual(json["sha256"] as? String, hash)
                verified = mode != .badUpload
                result["verified"] = verified
                result["serverHash"] = hash
                if mode == .conflict { originalChanged = true }
            case "/api/v1/file-entries/delete":
                let ids = try XCTUnwrap(json["entryIds"] as? [String])
                XCTAssertEqual(json["deleteForever"] as? Bool, false)
                if ids.contains("42") {
                    originalDeleteAttempts += 1
                    XCTAssertTrue(verified, "Never remove the original before verifying replacement bytes")
                    if mode == .trashFailure { throw URLError(.cannotConnectToHost) }
                    oldTrashed = true
                }
                if ids.contains("99") { stagedTrashed = true }
            case "/api/v1/file-entries/restore":
                if mode == .restoreFailure { throw URLError(.cannotConnectToHost) }
                oldTrashed = false
            case "/api/v1/file-entries/99":
                XCTAssertEqual(request.httpMethod, "PUT")
                if mode == .renameFailure || mode == .restoreFailure { throw URLError(.cannotConnectToHost) }
                stageName = try XCTUnwrap(json["name"] as? String)
                if mode == .lostRename { throw URLError(.networkConnectionLost) }
                result["fileEntry"] = entry(99, stageName, payload.count)
            case "/api/v1/s3/multipart/abort": break
            default: throw URLError(.unsupportedURL)
            }
            return try JSONSerialization.data(withJSONObject: result)
        }
    }
}

private final class DrimeMetadataURLProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var fixtures: [String: DrimeMetadataHTTPFixture] = [:]
    static func register(_ fixture: DrimeMetadataHTTPFixture) { lock.withLock { fixtures[fixture.token] = fixture } }
    static func remove(_ token: String) { _ = lock.withLock { fixtures.removeValue(forKey: token) } }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            let token = String((request.value(forHTTPHeaderField: "Authorization") ?? "").dropFirst(7))
            let fixture = try XCTUnwrap(Self.lock.withLock {
                Self.fixtures[token] ?? request.url?.host.flatMap { host in
                    guard host.hasSuffix(".uploads.example.test") else { return nil }
                    return Self.fixtures[String(host.dropLast(".uploads.example.test".count))]
                }
            })
            let data = try fixture.response(request)
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["ETag": "fixture-part-hash"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() { }
}

// MARK: - Sessions opened ahead of playback (#209)

extension CloudPlaybackSourceConcurrencyTests {
    private func makeSeededSession(
        sourceID: String,
        cacheURL: URL,
        payload: Data,
        seedBytes: Int64,
        connector: FixtureRangeConnector,
        prefetchAhead: Int,
        readAheadSuspended: Bool
    ) throws -> CloudInputSourceObjC? {
        let partial = URL(fileURLWithPath: cacheURL.path + ".partial")
        if !FileManager.default.fileExists(atPath: partial.path) {
            try payload.prefix(Int(seedBytes)).write(to: partial)
            try CloudPlaybackSource.PrewarmMarker(
                v: CloudPlaybackSource.PrewarmMarker.currentVersion,
                ranges: [[0, seedBytes]]
            ).write(to: URL(fileURLWithPath: partial.path + CloudPlaybackSource.prewarmMarkerSuffix))
        }
        let song = Song(
            id: UUID().uuidString,
            title: "Prepared Start Fixture",
            fileFormat: .flac,
            filePath: "/fixtures/prepared.flac",
            sourceID: sourceID
        )
        return CloudPlaybackSource.makeInputSource(
            song: song,
            totalLength: Int64(payload.count),
            connector: connector,
            cacheURL: cacheURL,
            streamEpoch: CloudPlaybackSource.streamEpochTicket(sourceID: sourceID),
            persistOnComplete: true,
            prefetchAhead: prefetchAhead,
            allowsTrailingFill: false,
            readAheadSuspended: readAheadSuspended
        ) as? CloudInputSourceObjC
    }

    /// The next song is opened while the current one plays. It must read only
    /// what its decoder asks for, and read ahead once playback takes it over.
    func testStandbySessionReadsAheadOnlyAfterPlaybackTakesItOver() async throws {
        let sourceID = "standby-read-ahead-\(UUID().uuidString)"
        let directory = try makeTemporaryDirectory()
        let cacheURL = directory.appendingPathComponent("song.flac")
        let chunk = CloudPlaybackSource.chunkSize
        let payload = Data((0..<(Int(chunk) * 4)).map { UInt8(truncatingIfNeeded: $0) })
        let connector = FixtureRangeConnector(sourceID: sourceID, payload: payload)
        defer {
            CloudPlaybackSource.cancelSessions(sourceID: sourceID)
            try? FileManager.default.removeItem(at: directory)
        }
        let input = try XCTUnwrap(try makeSeededSession(
            sourceID: sourceID, cacheURL: cacheURL, payload: payload, seedBytes: chunk,
            connector: connector, prefetchAhead: 2, readAheadSuspended: true
        ))
        let partial = cacheURL.path + ".partial"
        XCTAssertTrue(CloudPlaybackSource.isStandbySession(partialPath: partial))
        XCTAssertEqual(Self.read(input, byteCount: 4_096).data, payload.prefix(4_096))
        try await Task.sleep(for: .milliseconds(300))
        let waitingRequests = await connector.requests()
        XCTAssertTrue(waitingRequests.isEmpty, "a waiting session fetched \(waitingRequests.map(\.offset))")

        CloudPlaybackSource.resumeReadAhead(partialPath: partial)
        XCTAssertFalse(CloudPlaybackSource.isStandbySession(partialPath: partial))
        XCTAssertTrue(Self.read(input, byteCount: 4_096, offset: 8_192).success)
        let readAhead = await Self.waitUntilAsync(timeout: 2) {
            await connector.backgroundFetchCount() >= 1
        }
        XCTAssertTrue(readAhead, "playback did not read ahead after taking the session over")
    }

    /// A prepared song that is not played gives its bytes back as a seed, so
    /// the next attempt to play it (or prefetch it) starts from them.
    func testReleasedStandbySessionLeavesItsBytesAsASeed() async throws {
        let sourceID = "standby-release-\(UUID().uuidString)"
        let directory = try makeTemporaryDirectory()
        let cacheURL = directory.appendingPathComponent("song.flac")
        let chunk = CloudPlaybackSource.chunkSize
        let payload = Data((0..<(Int(chunk) * 3)).map { UInt8(truncatingIfNeeded: $0 &* 7) })
        let connector = FixtureRangeConnector(sourceID: sourceID, payload: payload)
        defer {
            CloudPlaybackSource.cancelSessions(sourceID: sourceID)
            try? FileManager.default.removeItem(at: directory)
        }
        let standby = try XCTUnwrap(try makeSeededSession(
            sourceID: sourceID, cacheURL: cacheURL, payload: payload, seedBytes: chunk,
            connector: connector, prefetchAhead: 2, readAheadSuspended: true
        ))
        let offset = Int(chunk) + 10
        XCTAssertEqual(
            Self.read(standby, byteCount: 1_000, offset: offset).data,
            payload.subdata(in: offset..<(offset + 1_000))
        )
        let partial = cacheURL.path + ".partial"
        XCTAssertTrue(CloudPlaybackSource.releaseStandbySession(partialPath: partial))
        XCTAssertFalse(CloudPlaybackSource.activeSessionPaths().contains(partial))
        let marker = try XCTUnwrap(CloudPlaybackSource.PrewarmMarker.read(
            from: URL(fileURLWithPath: partial + CloudPlaybackSource.prewarmMarkerSuffix)
        ))
        XCTAssertEqual(marker.swiftRanges, [0..<(2 * chunk)])

        let fetchesBefore = await connector.requests().count
        let replay = try XCTUnwrap(try makeSeededSession(
            sourceID: sourceID, cacheURL: cacheURL, payload: payload, seedBytes: chunk,
            connector: connector, prefetchAhead: 0, readAheadSuspended: false
        ))
        let second = Int(chunk) + 500_000
        XCTAssertEqual(
            Self.read(replay, byteCount: 1_000, offset: second).data,
            payload.subdata(in: second..<(second + 1_000))
        )
        let fetchesAfter = await connector.requests().count
        XCTAssertEqual(fetchesAfter, fetchesBefore, "bytes the waiting session fetched were fetched again")
    }

    /// Opening the next song ahead of time must never take the sparse file
    /// from a session that is already playing it, and releasing a waiting
    /// session never ends a playing one.
    func testStandbySessionNeverReplacesAPlayingSession() async throws {
        let sourceID = "standby-live-\(UUID().uuidString)"
        let directory = try makeTemporaryDirectory()
        let cacheURL = directory.appendingPathComponent("song.flac")
        let chunk = CloudPlaybackSource.chunkSize
        let payload = Data(repeating: 0x5A, count: Int(chunk) * 2)
        let connector = FixtureRangeConnector(sourceID: sourceID, payload: payload)
        defer {
            CloudPlaybackSource.cancelSessions(sourceID: sourceID)
            try? FileManager.default.removeItem(at: directory)
        }
        let playing = try XCTUnwrap(try makeSeededSession(
            sourceID: sourceID, cacheURL: cacheURL, payload: payload, seedBytes: chunk,
            connector: connector, prefetchAhead: 0, readAheadSuspended: false
        ))
        XCTAssertTrue(Self.read(playing, byteCount: 4_096).success)
        let refused = try makeSeededSession(
            sourceID: sourceID, cacheURL: cacheURL, payload: payload, seedBytes: chunk,
            connector: connector, prefetchAhead: 0, readAheadSuspended: true
        )
        XCTAssertNil(refused)
        let partial = cacheURL.path + ".partial"
        XCTAssertFalse(CloudPlaybackSource.releaseStandbySession(partialPath: partial))
        XCTAssertTrue(CloudPlaybackSource.activeSessionPaths().contains(partial))
        XCTAssertTrue(Self.read(playing, byteCount: 4_096, offset: Int(chunk) + 4).success)
    }

    /// A song left before its end keeps what it fetched: going back to it
    /// (Previous) reads those bytes instead of downloading them again.
    func testFinishedSessionKeepsItsBytesForTheNextPlay() async throws {
        let sourceID = "finished-keeps-\(UUID().uuidString)"
        let directory = try makeTemporaryDirectory()
        let cacheURL = directory.appendingPathComponent("song.flac")
        let chunk = CloudPlaybackSource.chunkSize
        let payload = Data((0..<(Int(chunk) * 3)).map { UInt8(truncatingIfNeeded: $0 &* 3) })
        let connector = FixtureRangeConnector(sourceID: sourceID, payload: payload)
        defer {
            CloudPlaybackSource.cancelSessions(sourceID: sourceID)
            try? FileManager.default.removeItem(at: directory)
        }
        let first = try makeInputSource(
            sourceID: sourceID, cacheURL: cacheURL, payload: payload,
            connector: connector, allowsTrailingFill: false
        )
        XCTAssertTrue(Self.read(first, byteCount: 4_096, offset: 0).success)
        XCTAssertTrue(Self.read(first, byteCount: 4_096, offset: Int(chunk) + 100).success)
        let partial = cacheURL.path + ".partial"
        _ = CloudPlaybackSource.finalizeSession(partialPath: partial)
        let marker = try XCTUnwrap(CloudPlaybackSource.PrewarmMarker.read(
            from: URL(fileURLWithPath: partial + CloudPlaybackSource.prewarmMarkerSuffix)
        ))
        XCTAssertEqual(marker.swiftRanges, [0..<(2 * chunk)])

        let fetchesBefore = await connector.requests().count
        let again = try makeInputSource(
            sourceID: sourceID, cacheURL: cacheURL, payload: payload,
            connector: connector, allowsTrailingFill: false
        )
        XCTAssertEqual(
            Self.read(again, byteCount: 4_096, offset: 1_000).data,
            payload.subdata(in: 1_000..<5_096)
        )
        let fetchesAfter = await connector.requests().count
        XCTAssertEqual(fetchesAfter, fetchesBefore)
    }
}
