import PrimuseKit
import SwiftUI
import XCTest
@testable import Primuse

/// 播放页音质标签的设置:默认值、自己关过的不受新默认值影响、随 iCloud / 备份 / 扫码直传走、设置搜索里找得到,
/// 以及标签上用到的系统符号在这台系统上真的有。
@MainActor
final class NowPlayingAudioTagSettingsTests: XCTestCase {
    func testDefaultsShowTheIconAndTierTextWithoutTierColors() {
        XCTAssertTrue(PlayerAppearancePreferences.audioInfoShowsSymbolByDefault)
        XCTAssertTrue(PlayerAppearancePreferences.audioInfoShowsTierByDefault)
        XCTAssertFalse(PlayerAppearancePreferences.audioInfoTierColorsByDefault)
    }

    /// 新默认值只给没动过这一项的人:存过 false 的(自己关过)读出来仍是 false。
    func testStoredChoiceWinsOverTheNewIconDefault() throws {
        let name = "NowPlayingAudioTagSettingsTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let key = PlayerAppearancePreferences.audioInfoShowsSymbolKey

        let untouched = AppStorage(
            wrappedValue: PlayerAppearancePreferences.audioInfoShowsSymbolByDefault, key, store: defaults
        )
        XCTAssertTrue(untouched.wrappedValue)

        defaults.set(false, forKey: key)
        let turnedOff = AppStorage(
            wrappedValue: PlayerAppearancePreferences.audioInfoShowsSymbolByDefault, key, store: defaults
        )
        XCTAssertFalse(turnedOff.wrappedValue)
    }

    func testBadgeSettingsTravelWithICloudBackupAndShare() {
        let keys = [
            PlayerAppearancePreferences.audioInfoTagStyleKey,
            PlayerAppearancePreferences.audioInfoShowsSymbolKey,
            PlayerAppearancePreferences.audioInfoShowsTierKey,
            PlayerAppearancePreferences.audioInfoTierColorsKey,
            PlayerAppearancePreferences.audioInfoDetailModeKey,
        ]
        for key in keys {
            XCTAssertTrue(InterfaceLayoutSync.keys.contains(key), key)
            XCTAssertTrue(OfflineSettingsCatalog.standardKeys.contains(key), key)
            XCTAssertTrue(ListeningShareSettingsPolicy.allowedKeys.contains(key), key)
        }
        for style in NowPlayingAudioTagStyle.allCases {
            XCTAssertNoThrow(try ListeningShareSettingsPolicy.validate(
                ListeningShareSettingsPolicy.encode(style.rawValue),
                key: PlayerAppearancePreferences.audioInfoTagStyleKey
            ))
        }
    }

    func testNewBadgeSettingsAreSearchable() throws {
        let expectations: [String: [String]] = [
            "appearance.audioInfoStyle": ["胶囊", "渐变", "capsule", "gradient"],
            "appearance.audioInfoTierColors": ["按档位着色", "tier color"],
            "appearance.audioInfoShowsTier": ["档位文字", "quality label"],
            "appearance.audioInfoShowsSymbol": ["波形", "杜比", "waveform", "Dolby Atmos"],
        ]
        for (id, queries) in expectations {
            let definition = try XCTUnwrap(SettingsCatalog.byID[id], id)
            XCTAssertEqual(definition.iosPage, .player, id)
            XCTAssertNil(definition.macPage, id)
            // 这几行只在音频信息打开时出现,搜索落到总是在的那一行。
            XCTAssertEqual(definition.anchorID, "appearance.audioInfo", id)
            for query in queries {
                XCTAssertTrue(SettingsCatalog.search(query).contains { $0.id == id }, "\(id) \(query)")
            }
        }
    }

    /// 标签上用到的系统符号(档位一族和杜比全景声那一枚)在这台系统上都画得出来。
    func testEveryBadgeSymbolExistsOnThisSystem() {
        var names = AudioQuality.allCases.flatMap { quality in
            [false, true].map { NowPlayingAudioTagBadgePolicy.symbolName(for: quality, isTranscoded: $0) }
        }
        names.append(NowPlayingAudioTagBadgePolicy.spatialAudioSymbolName)
        for name in Set(names) {
            #if canImport(UIKit)
            XCTAssertNotNil(UIImage(systemName: name), name)
            #elseif canImport(AppKit)
            XCTAssertNotNil(NSImage(systemSymbolName: name, accessibilityDescription: nil), name)
            #endif
        }
    }

    func testEveryStyleHasALocalizedTitle() {
        for style in NowPlayingAudioTagStyle.allCases {
            let title = Bundle.main.localizedString(forKey: style.titleKey, value: nil, table: nil)
            XCTAssertNotEqual(title, style.titleKey, style.rawValue)
        }
    }

    private func qualityPlayer(port: UInt16) throws -> (AudioPlayerService, SourceManager, Song) {
        let name = "QualitySwitch." + UUID().uuidString
        let source = MusicSource(id: name, name: "Music", type: .navidrome, host: "127.0.0.1", port: Int(port))
        let connector = TranscodeFallbackConnector(sourceID: source.id, port: port)
        let manager = SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in connector })
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        let settings = PlaybackSettingsStore(defaults: defaults)
        settings.streamTranscodeFormat = .aac
        settings.outputMode = .effects
        settings.prewarmQueueCount = 0
        settings.replayGainEnabled = false
        let player = AudioPlayerService(
            sourceManager: manager, playbackSettings: settings,
            playbackSessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json"))
        )
        let song = Song(id: name, title: "River", duration: 24, fileFormat: .flac,
                        filePath: "/river.flac", sourceID: name, fileSize: 3_000_000, bitRate: 1_000)
        player.currentSong = song
        player.duration = song.duration
        player.currentTime = 7
        addTeardownBlock { @MainActor in
            player.stop()
            CloudPlaybackSource.cancelSessions(sourceID: name)
            for rate in [128, 192, 320] {
                if let file = manager.completedAdaptiveTranscodeURL(for: song, bitRateKbps: rate, format: .aac) {
                    try? FileManager.default.removeItem(at: file)
                }
            }
            UserDefaults(suiteName: name)?.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: directory)
        }
        return (player, manager, song)
    }

    func testPausedQualityChangeKeepsPositionAndUsesTheDownloadedContainer() async throws {
        let (player, manager, song) = try qualityPlayer(port: 1)
        await player.applyStreamQualityPreference(.kbps192)
        XCTAssertFalse(player.isPlaying)
        XCTAssertFalse(player.isLoading)
        XCTAssertTrue(player.needsPlaybackRecovery)
        XCTAssertEqual(player.pendingRecoveryTime, 7)
        XCTAssertEqual(player.activeTranscodePlan, .transcode(bitRateKbps: 192, format: .aac))
        let aac = manager.adaptiveTranscodeFileURL(for: song, bitRateKbps: 192, format: .aac)
        let usesFFmpeg = await player.usesFFmpegDecoder(for: song, url: aac)
        XCTAssertTrue(usesFFmpeg)
        let original = await player.usesFFmpegDecoder(for: song, url: URL(fileURLWithPath: song.filePath))
        XCTAssertFalse(original)
    }

    func testRapidChangesAndPauseRetireThePendingTranscodeWithoutRestarting() async throws {
        let server = try ScriptedHTTPServer(script: [], otherwise: .hold(Data()))
        defer { server.stop() }
        let endpoint = try await server.start()
        let (player, manager, song) = try qualityPlayer(port: UInt16(try XCTUnwrap(endpoint.port)))
        player.registerPlayIntent()
        player.isPlaying = true
        for (index, quality) in [StreamQualityPreference.kbps320, .kbps128, .kbps320].enumerated() {
            await player.applyStreamQualityPreference(quality)
            for _ in 0..<200 where server.requestCount <= index { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertEqual(server.requestCount, index + 1)
            XCTAssertTrue(player.isLoading)
            XCTAssertEqual(player.currentTime, 7, accuracy: 0.1)
            XCTAssertEqual(player.activeTranscodePlan.transcodedBitRateKbps, quality.targetBitRateKbps)
        }
        player.pause()
        for _ in 0..<200 where manager.adaptiveTranscodeMaterialization != nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNil(manager.adaptiveTranscodeMaterialization)
        XCTAssertNil(player.completedFullDownloadURL(for: song))
        XCTAssertFalse(player.isPlaying)
        XCTAssertFalse(player.isLoading)
        XCTAssertTrue(player.needsPlaybackRecovery)
        XCTAssertEqual(player.pendingRecoveryTime, 7)
        XCTAssertNil(player.lastPlaybackError)
    }

    func testExplicitTranscodeDoesNotReplaceOrReuseTheOriginalCache() async throws {
        let server = try ScriptedHTTPServer(script: [], otherwise: .closeWithoutReply)
        defer { server.stop() }
        let endpoint = try await server.start()
        let (_, manager, song) = try qualityPlayer(port: UInt16(try XCTUnwrap(endpoint.port)))
        _ = await manager.ensureAudioCacheScopeValidated(for: song.sourceID)
        let cached = manager.cacheURL(for: song)
        try FileManager.default.createDirectory(at: cached.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(count: Int(song.fileSize)).write(to: cached, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: cached) }
        let selection = SourceTranscodePlan.transcode(bitRateKbps: 128, format: .aac)
        let url = try await manager.resolveURL(for: song, acquirePlaybackCacheLease: false, transcodePlanOverride: selection)
        XCTAssertEqual(AdaptiveStreamQualityPolicy.plan(fromResolvedURL: url), selection)
        let ordinary = try await manager.resolveURL(for: song, acquirePlaybackCacheLease: false)
        XCTAssertEqual(ordinary, cached)
        XCTAssertEqual(server.requestCount, 0)
    }

    private static func makeMinimalMP3Payload(frames: Int = 20) -> Data {
        var frame = Data([0xFF, 0xFB, 0x90, 0x00])
        frame.append(Data(count: 413))
        var payload = Data()
        payload.reserveCapacity(frame.count * frames)
        for _ in 0..<frames { payload.append(frame) }
        return payload
    }

    func testSpeculativeTranscodePrefetchYieldsToActiveForegroundMaterialization() async throws {
        let mp3 = Self.makeMinimalMP3Payload()
        let reply = Data(
            "HTTP/1.1 200 OK\r\nContent-Type: audio/mpeg\r\nContent-Length: \(mp3.count)\r\nConnection: close\r\n\r\n".utf8
        ) + mp3
        for joinPrefetch in [false, true] {
            let server = try ScriptedHTTPServer(script: [.hold(reply)], otherwise: .closeWithoutReply)
            defer { server.stop() }
            let endpoint = try await server.start()
            let port = try XCTUnwrap(endpoint.port)
            let (_, manager, song) = try qualityPlayer(port: UInt16(port))
            let next = Song(id: song.id + "-next", title: "Next", duration: 24, fileFormat: .flac,
                            filePath: "/next.flac", sourceID: song.sourceID, fileSize: 3_000_000, bitRate: 1_000)
            let source = MusicSource(id: song.sourceID, name: "Music", type: .navidrome, host: "127.0.0.1", port: port)
            let epoch = CloudPlaybackSource.streamEpochTicket(sourceID: song.sourceID)
            let plan = SourceTranscodePlan.transcode(bitRateKbps: 128, format: .mp3)
            let url = try await manager.resolveURL(for: song, transcodePlanOverride: plan)
            defer {
                for item in [song, next] {
                    if let file = manager.completedAdaptiveTranscodeURL(for: item, bitRateKbps: 128, format: .mp3) {
                        try? FileManager.default.removeItem(at: file)
                    }
                }
            }
            let prefetch = joinPrefetch ? Task { @MainActor in
                await manager.prefetchAdaptiveTranscode(song: song, source: source, bitRateKbps: 128, format: .mp3)
            } : nil
            if joinPrefetch {
                for _ in 0..<200 where server.requestCount == 0 { try await Task.sleep(for: .milliseconds(10)) }
                XCTAssertEqual(server.requestCount, 1)
            }
            let foreground = Task { @MainActor in
                await manager.materializeAdaptiveTranscode(
                    song: song, bitRateKbps: 128, streamURL: url, sourceStreamEpoch: epoch, cancelWithCaller: true
                )
            }
            for _ in 0..<200 where server.requestCount == 0 || manager.adaptiveTranscodeMaterialization?.control.isForeground != true {
                try await Task.sleep(for: .milliseconds(10))
            }
            await manager.prefetchAdaptiveTranscode(song: next, source: source, bitRateKbps: 128, format: .mp3)
            let displaced = await manager.materializeAdaptiveTranscode(
                song: next, bitRateKbps: 128, streamURL: url, sourceStreamEpoch: epoch, isForeground: false
            )
            XCTAssertNil(displaced)
            server.releaseHeld()
            let file = await foreground.value
            await prefetch?.value
            XCTAssertEqual(try Data(contentsOf: XCTUnwrap(file)), mp3)
            XCTAssertEqual(server.requestCount, 1)
        }
    }

    func testProgressiveAdaptiveTranscodeRecoveryResumesBeforeCompletionWithSingleRequestAndRespectsPause() async throws {
        guard let path = ProcessInfo.processInfo.environment["PRIMUSE_AAC_MUSIC_FIXTURE"] else {
            throw XCTSkip("Requires 24 seconds of ordinary ADTS AAC music for muted playback")
        }
        let music = try Data(contentsOf: URL(fileURLWithPath: path))
        let split = max(1, (music.count * 4) / 5)
        let server = try ProgressiveOpusHTTPServer(
            status: 200, headers: ["Content-Type": "audio/aac"],
            head: music.prefix(split), tail: music.dropFirst(split)
        )
        defer { server.stop() }
        let endpoint = try await server.start()
        let (player, manager, song) = try qualityPlayer(port: UInt16(try XCTUnwrap(endpoint.port)))
        player.playbackSettings.wifiStreamQuality = .kbps128
        player.playbackSettings.cellularStreamQuality = .kbps128
        let savedHistory = PlayHistoryStore.shared.isRecordingSuspended
        let savedScrobble = ScrobbleService.shared.isSuspended
        PlayHistoryStore.shared.isRecordingSuspended = true
        ScrobbleService.shared.isSuspended = true
        defer {
            player.stop()
            PlayHistoryStore.shared.isRecordingSuspended = savedHistory
            ScrobbleService.shared.isSuspended = savedScrobble
        }
        player.audioEngine.setVolume(0, persist: false)
        let url = try await manager.resolveURL(for: song, transcodePlanOverride: .transcode(bitRateKbps: 128, format: .aac))
        await player.play(song: song, from: url, bypassSystemMediaPlayback: true, shouldRecordPlaybackStart: false)

        XCTAssertEqual(server.requestCount, 1)
        XCTAssertEqual(player.activeDecoderKind, .streaming)
        XCTAssertEqual(player.activeTranscodePlan, .transcode(bitRateKbps: 128, format: .aac))
        XCTAssertTrue(player.isPlaying)
        XCTAssertTrue(player.audioEngine.isActuallyPlaying)
        XCTAssertFalse(player.isLoading)
        XCTAssertNil(player.completedFullDownloadURL(for: song))

        player.seek(to: 16.2, startPlaying: true, isRecovery: true)
        for _ in 0..<150 where player.isLoading { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(player.isPlaying)
        XCTAssertTrue(player.audioEngine.isActuallyPlaying)
        XCTAssertFalse(player.isLoading)
        XCTAssertEqual(player.currentTime, 16.2, accuracy: 0.5)
        XCTAssertFalse(player.needsPlaybackRecovery)
        XCTAssertNil(player.lastPlaybackError)
        XCTAssertNil(player.completedFullDownloadURL(for: song))
        XCTAssertEqual(server.requestCount, 1)

        try await Task.sleep(for: .milliseconds(500))
        XCTAssertTrue(player.isPlaying)
        XCTAssertTrue(player.audioEngine.isActuallyPlaying)
        XCTAssertGreaterThan(player.interpolatedTime(), 16.3)
        XCTAssertNil(player.completedFullDownloadURL(for: song))
        XCTAssertEqual(server.requestCount, 1)

        let beforeScrub = player.interpolatedTime()
        player.seek(to: 2)
        XCTAssertNil(player.seekTask)
        XCTAssertTrue(player.isPlaying)
        XCTAssertGreaterThanOrEqual(player.interpolatedTime(), beforeScrub - 0.5)
        XCTAssertEqual(server.requestCount, 1)

        player.pause()
        for _ in 0..<50 where player.audioEngine.isActuallyPlaying {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(player.isPlaying)
        XCTAssertFalse(player.audioEngine.isActuallyPlaying)
        XCTAssertFalse(player.isLoading)

        server.releaseTail()
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertFalse(player.isPlaying)
        XCTAssertFalse(player.audioEngine.isActuallyPlaying)
        XCTAssertEqual(server.requestCount, 1)

        player.resume()
        for _ in 0..<150 where player.isLoading { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(player.isPlaying)
        XCTAssertTrue(player.audioEngine.isActuallyPlaying)
        XCTAssertEqual(server.requestCount, 1)

        for _ in 0..<200 where player.completedFullDownloadURL(for: song) == nil {
            try await Task.sleep(for: .milliseconds(20))
        }
        let cached = try XCTUnwrap(player.completedFullDownloadURL(for: song))
        XCTAssertEqual(cached, manager.adaptiveTranscodeFileURL(for: song, bitRateKbps: 128, format: .aac))
        XCTAssertEqual(try Data(contentsOf: cached), music)
        XCTAssertNil(manager.cachedURL(for: song))
        XCTAssertEqual(server.requestCount, 1)
    }

    func testInterruptionAfterAACTransferFinishesBeforeDecoderDrainsDoesNotRefetch() async throws {
        guard let path = ProcessInfo.processInfo.environment["PRIMUSE_AAC_MUSIC_FIXTURE"] else {
            throw XCTSkip("Requires 24 seconds of ordinary ADTS AAC music for muted playback")
        }
        let music = try Data(contentsOf: URL(fileURLWithPath: path))
        let split = music.count / 2
        let server = try ProgressiveOpusHTTPServer(
            status: 200, headers: ["Content-Type": "audio/aac"],
            head: music.prefix(split), tail: music.dropFirst(split)
        )
        defer { server.stop() }
        let endpoint = try await server.start()
        _ = AppServices.shared
        await Task.yield()
        let session = AudioSessionManager.shared
        let activation = session.onPlaybackSessionActivated
        let exclusive = session.onExclusivePlaybackRestored
        let began = session.onInterruptionBegan
        let ended = session.onInterruptionEnded
        let configuration = session.onConfigurationChange
        let callEnded = session.onLastPhoneCallEnded
        let history = PlayHistoryStore.shared.isRecordingSuspended
        let scrobble = ScrobbleService.shared.isSuspended
        PlayHistoryStore.shared.isRecordingSuspended = true
        ScrobbleService.shared.isSuspended = true
        defer {
            session.onPlaybackSessionActivated = activation
            session.onExclusivePlaybackRestored = exclusive
            session.onInterruptionBegan = began
            session.onInterruptionEnded = ended
            session.onConfigurationChange = configuration
            session.onLastPhoneCallEnded = callEnded
            PlayHistoryStore.shared.isRecordingSuspended = history
            ScrobbleService.shared.isSuspended = scrobble
        }
        let (player, manager, song) = try qualityPlayer(port: UInt16(try XCTUnwrap(endpoint.port)))
        defer { player.stop() }
        await Task.yield()
        player.audioEngine.setVolume(0, persist: false)
        let plan = SourceTranscodePlan.transcode(bitRateKbps: 128, format: .aac)
        let url = try await manager.resolveURL(for: song, transcodePlanOverride: plan)
        await player.play(song: song, from: url, bypassSystemMediaPlayback: true, shouldRecordPlaybackStart: false)
        XCTAssertTrue(player.audioEngine.isActuallyPlaying)
        XCTAssertFalse(server.tailSent)
        server.releaseTail()
        for _ in 0..<150 where !server.tailSent || player.currentTime < 1 {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(server.tailSent)
        XCTAssertNil(player.completedFullDownloadURL(for: song))
        player.syncPlaybackProgressFromEngine()
        player.updateNowPlayingInfo()
        let frozen = player.currentTime
        XCTAssertGreaterThan(frozen, 0.5)
        let eventTime = Date()
        player.audioEngine.stopPlayback()
        session.onInterruptionBegan?(eventTime)
        XCTAssertTrue(player.interruptionResumePolicy.isAwaitingInterruptionEnd)
        session.onInterruptionEnded?(true)
        for _ in 0..<150 where player.isLoading || player.currentTime <= frozen + 0.25 {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(player.isPlaying && player.audioEngine.isActuallyPlaying)
        XCTAssertGreaterThan(player.currentTime, frozen + 0.25)
        XCTAssertEqual(player.activeTranscodePlan, plan)
        XCTAssertEqual(server.requestCount, 1)
        XCTAssertNil(player.lastPlaybackError)
    }

    func testSwitchAndInterruptedResumeSeekInTheSameAACWithoutFetchingOriginal() async throws {
        guard let path = ProcessInfo.processInfo.environment["PRIMUSE_AAC_MUSIC_FIXTURE"] else {
            throw XCTSkip("Requires 24 seconds of ordinary ADTS AAC music for muted playback")
        }
        let music = try Data(contentsOf: URL(fileURLWithPath: path))
        var response = Data("HTTP/1.1 200 OK\r\nContent-Type: audio/aac\r\nContent-Length: \(music.count)\r\nConnection: close\r\n\r\n".utf8)
        response.append(music)
        let server = try ScriptedHTTPServer(script: [.hold(response)], otherwise: .closeWithoutReply)
        defer { server.stop() }
        let endpoint = try await server.start()
        let (player, manager, song) = try qualityPlayer(port: UInt16(try XCTUnwrap(endpoint.port)))
        let savedHistory = PlayHistoryStore.shared.isRecordingSuspended
        let savedScrobble = ScrobbleService.shared.isSuspended
        PlayHistoryStore.shared.isRecordingSuspended = true
        ScrobbleService.shared.isSuspended = true
        defer {
            player.stop()
            PlayHistoryStore.shared.isRecordingSuspended = savedHistory
            ScrobbleService.shared.isSuspended = savedScrobble
        }
        player.audioEngine.setVolume(0, persist: false)
        player.registerPlayIntent()
        player.isPlaying = true
        await player.applyStreamQualityPreference(.kbps128)
        for _ in 0..<250 where server.requestCount == 0 { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(server.requestCount, 1)
        XCTAssertEqual(player.currentTime, 7, accuracy: 0.1)
        XCTAssertTrue(player.isLoading)
        XCTAssertNil(player.completedFullDownloadURL(for: song))
        server.releaseHeld()
        await player.seekTask?.value
        XCTAssertTrue(player.isPlaying)
        XCTAssertTrue(player.audioEngine.isActuallyPlaying)
        XCTAssertEqual(player.currentTime, 7, accuracy: 0.5)
        let cached = try XCTUnwrap(player.completedFullDownloadURL(for: song))
        XCTAssertEqual(cached, manager.adaptiveTranscodeFileURL(for: song, bitRateKbps: 128, format: .aac))
        XCTAssertEqual(try Data(contentsOf: cached), music)
        player.seek(to: 13, startPlaying: true, isRecovery: true)
        await player.seekTask?.value
        XCTAssertTrue(player.isPlaying)
        XCTAssertTrue(player.audioEngine.isActuallyPlaying)
        XCTAssertEqual(player.currentTime, 13, accuracy: 0.5)
        XCTAssertFalse(player.needsPlaybackRecovery)
        XCTAssertNil(player.lastPlaybackError)
        XCTAssertNil(manager.cachedURL(for: song))
        XCTAssertEqual(server.requestCount, 1)
    }

    #if os(iOS)
    private func actions(
        format: AudioFormat = .flac, bitRate: Int = 1_411,
        openAlbum: @escaping (Album) -> Void = { _ in }, openArtist: @escaping (Artist) -> Void = { _ in }
    ) throws -> NowPlayingAudioActions {
        let name = "AudioTagActions." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock {
            UserDefaults(suiteName: name)?.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: directory)
        }
        let settings = PlaybackSettingsStore(defaults: defaults)
        settings.wifiStreamQuality = .original
        settings.cellularStreamQuality = .original
        let player = AudioPlayerService(playbackSettings: settings, activateAudioSession: { _ in })
        let sources = SourcesStore(storageDirectoryURL: directory)
        let source = MusicSource(id: name, name: "Navidrome", type: .navidrome,
                                 host: "music.example.com", port: 443, useSsl: true, username: "tester")
        sources.add(source)
        let song = Song(id: name, title: "晨间公路", duration: 240, fileFormat: format,
                        filePath: "/songs/test", sourceID: source.id, bitRate: bitRate)
        player.currentSong = song
        return NowPlayingAudioActions(
            song: song, player: player, sources: sources, manager: AppServices.shared.sourceManager,
            album: Album(id: "record", title: "晨间公路"),
            artists: [Artist(id: "first", name: "纸船"), Artist(id: "second", name: "潮声")],
            openAlbum: openAlbum, openArtist: openArtist
        )
    }

    func testPopoverOnlyOffersBitratesThatCanChangeTheStream() throws {
        let lossless = try actions()
        XCTAssertEqual(lossless.qualities, [.original, .kbps320, .kbps256, .kbps192, .kbps128])
        lossless.player.isSystemAudioPlaybackActive = true
        XCTAssertTrue(lossless.qualities.isEmpty)
        lossless.player.isSystemAudioPlaybackActive = false
        lossless.sources.update(lossless.song.sourceID) { $0.isEnabled = false }
        XCTAssertTrue(lossless.qualities.isEmpty)
        XCTAssertEqual(try actions(format: .mp3, bitRate: 256).qualities, [.original, .kbps192, .kbps128])
        XCTAssertTrue(try actions(format: .mp3, bitRate: 128).qualities.isEmpty)
    }

    func testPopoverChangesOnlyCurrentNetworkAndRejectsStaleSelections() async throws {
        let menu = try actions()
        let cellular = SourceManager.isCellularStreamQualityActive()
        await menu.select(.kbps256, cellular: !cellular)
        XCTAssertEqual(menu.player.activeStreamQualityPreference, .original)
        await menu.select(.kbps192, cellular: cellular)
        XCTAssertEqual(menu.player.playbackSettings.wifiStreamQuality, cellular ? .original : .kbps192)
        XCTAssertEqual(menu.player.playbackSettings.cellularStreamQuality, cellular ? .kbps192 : .original)
        XCTAssertEqual(menu.player.currentSong?.id, menu.song.id)
        menu.player.currentSong = nil
        await menu.select(.original, cellular: cellular)
        XCTAssertEqual(menu.player.activeStreamQualityPreference, .kbps192)
    }

    func testDeferredAlbumAndArtistNavigationBelongsToTheDisplayedTrack() throws {
        var opened: [String] = []
        let menu = try actions(openAlbum: { opened.append($0.id) }, openArtist: { opened.append($0.id) })
        let album = try XCTUnwrap(menu.albumDestination)
        let artist = menu.artistDestination(menu.artists[1])
        XCTAssertTrue(opened.isEmpty)
        artist()
        album()
        XCTAssertEqual(opened, ["second", "record"])
        var next = menu.song
        next.sourceID = "another-library"
        menu.player.currentSong = next
        album()
        artist()
        XCTAssertEqual(opened, ["second", "record"])
    }

    func testBadgeOpensInPlaceAndClosesAfterSelection() async throws {
        var opened: [String] = []
        let menu = try actions(openAlbum: { opened.append($0.id) }, openArtist: { opened.append($0.id) })
        let badge = NowPlayingAudioTagRow(
            song: menu.song, showsAudio: true, isDownloadingFromICloud: false,
            source: nil, outputSampleRate: 48_000, allowsOutputDetail: true, tint: .primary
        ) { menu }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.keyWindow
        let window = AccessibilityTreeForTests.makeWindow(in: scene)
        let host = UIHostingController(rootView: VStack {
            Spacer()
            badge
            Spacer().frame(height: 180)
        })
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            host.dismiss(animated: false)
            AccessibilityTreeForTests.tearDown(window)
            window.rootViewController = nil
            previous?.makeKeyAndVisible()
        }
        func activate(_ identifier: String) async throws {
            for _ in 0..<30 {
                try await Task.sleep(for: .milliseconds(100))
                window.layoutIfNeeded()
                if let button = audioButton(identifier, in: window),
                   host.presentedViewController?.transitionCoordinator == nil {
                    if identifier == "nowPlaying.audioInfo.kbps192" {
                        XCTAssertNotNil(host.presentedViewController?.popoverPresentationController)
                        XCTAssertTrue(window.bounds.contains(button.accessibilityFrame))
                    }
                    XCTAssertTrue(button.accessibilityActivate(), identifier)
                    return
                }
            }
            XCTFail("Missing button \(identifier)")
        }
        try await activate("nowPlaying.audioInfo")
        try await activate("nowPlaying.audioInfo.kbps192")
        for _ in 0..<30 where host.presentedViewController != nil || menu.player.activeStreamQualityPreference != .kbps192 {
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertNil(host.presentedViewController)
        XCTAssertEqual(menu.player.activeStreamQualityPreference, .kbps192)
        XCTAssertTrue(opened.isEmpty)
        try await activate("nowPlaying.audioInfo")
        try await activate("nowPlaying.audioInfo.album")
        for _ in 0..<30 where opened.isEmpty || host.presentedViewController != nil {
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertNil(host.presentedViewController)
        XCTAssertEqual(opened, ["record"])
    }

    private func audioButton(_ identifier: String, in window: UIWindow) -> NSObject? {
        var seen = Set<ObjectIdentifier>()
        func search(_ node: NSObject) -> NSObject? {
            guard seen.insert(ObjectIdentifier(node)).inserted else { return nil }
            if node.responds(to: NSSelectorFromString("accessibilityIdentifier")),
               node.value(forKey: "accessibilityIdentifier") as? String == identifier { return node }
            let count = node.accessibilityElementCount()
            if (1..<500).contains(count) {
                for index in 0..<count {
                    if let child = node.accessibilityElement(at: index) as? NSObject, let button = search(child) {
                        return button
                    }
                }
            }
            if let view = node as? UIView {
                for child in view.subviews where !child.isHidden {
                    if let button = search(child) { return button }
                }
            }
            return nil
        }
        return search(window)
    }

    func testPopoverButtonsFitTheCardAndReflowAtAccessibilitySizes() throws {
        let menu = try actions()
        func size(_ typeSize: DynamicTypeSize, _ scheme: ColorScheme) -> CGSize {
            let buttons = NowPlayingAudioActionButtons(actions: menu) { _ in }
                .environment(\.dynamicTypeSize, typeSize)
                .environment(\.colorScheme, scheme)
            return UIHostingController(rootView: buttons)
                .sizeThatFits(in: CGSize(width: 264, height: CGFloat.greatestFiniteMagnitude))
        }
        let regular = size(.large, .light)
        let large = size(.accessibility2, .dark)
        XCTAssertLessThanOrEqual(regular.width, 264)
        XCTAssertLessThanOrEqual(large.width, 264)
        XCTAssertGreaterThanOrEqual(regular.height, 4 * 44)
        XCTAssertGreaterThanOrEqual(large.height, regular.height + 3 * 44)
    }
    #endif
}
