import AVFoundation
import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// 输出起不来（耳机路由卡住、被通话占着，kAUStartIO 报 'nope'）时停在这首、说明原因，
/// 不把整个队列一首接一首判成坏歌跳过去（PM-T723VH）。
final class AudioOutputStartFailureTests: XCTestCase {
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

    @MainActor
    func testOutputThatCannotStartKeepsTheSongInsteadOfSkippingTheQueue() async throws {
        let suite = "OutputStartFailure-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let source = MusicSource(id: suite, name: "Offline", type: .navidrome, host: "offline.invalid")
        let manager = SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in
            OfflineConnector(sourceID: source.id)
        })
        var songs: [Song] = []
        for index in 0..<3 {
            let fixture = try OfflineAudioFixture.writeWAV(to: directory.appendingPathComponent("\(index).wav"),
                seconds: 4, sampleRate: 44_100, channels: 2)
            let song = Song(id: "\(suite)-\(index)", title: "Track \(index)", duration: 4, fileFormat: .wav,
                filePath: "/Music/\(index).wav", sourceID: source.id,
                fileSize: try OfflineAudioFixture.byteCount(of: fixture))
            let trusted = await manager.prepareAutomaticOfflineDownload(song: song, forceRedownload: false)
            XCTAssertTrue(trusted)
            let cached = manager.cacheURL(for: song)
            try FileManager.default.createDirectory(at: cached.deletingLastPathComponent(),
                withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: fixture, to: cached)
            songs.append(song)
        }
        defer { manager.deleteSourceCaches(sourceID: source.id) }

        let settings = PlaybackSettingsStore(defaults: defaults,
            cloudSync: CloudKVSSync(store: nil, defaults: defaults, observing: nil))
        settings.prewarmQueueCount = 0
        settings.skipLeadingSilenceEnabled = false
        settings.skipTrailingSilenceEnabled = false
        settings.replayGainEnabled = false
        // 1852797029 = 'nope'：诊断里有线耳机输出一直这样拒绝启动。
        let deadOutput = NSError(domain: "com.apple.coreaudio.avfaudio", code: 1_852_797_029)
        let player = AudioPlayerService(sourceManager: manager, playbackSettings: settings,
            playbackSessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json")),
            audioEngine: AudioEngine(startGraph: { _ in throw deadOutput }))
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
        player.shuffleEnabled = false
        player.repeatMode = .off
        player.setQueue(songs)

        await player.play(song: songs[0])
        let started = ContinuousClock.now
        while player.isLoading || player.lastPlaybackError == nil, started.duration(to: .now) < .seconds(5) {
            try await Task.sleep(for: .milliseconds(25))
        }
        // 留出时间：要是还把它当坏歌，这会儿已经跳到下一首了。
        try await Task.sleep(for: .milliseconds(400))

        XCTAssertEqual(player.currentSong?.id, songs[0].id, "a dead output is not a broken song")
        XCTAssertFalse(player.isPlaying)
        XCTAssertFalse(player.isLoading)
        XCTAssertEqual(player.lastPlaybackError, String(localized: "playback_error_audio_output"))
    }

    private func writeDSD128Fixture(
        to file: URL,
        blockCount: Int = 3
    ) throws -> (bytesPerChannel: Int, payloadByte: (Int, Int) -> UInt8) {
        let blockSize = 4096
        let bytesPerChannel = blockSize * blockCount
        let payloadSize = bytesPerChannel * 2
        var dsf = Data("DSD ".utf8)
        func appendLE<T: FixedWidthInteger>(_ value: T) {
            withUnsafeBytes(of: value.littleEndian) { dsf.append(contentsOf: $0) }
        }
        appendLE(UInt64(28))
        appendLE(UInt64(92 + payloadSize))
        appendLE(UInt64(0))
        dsf.append(contentsOf: "fmt ".utf8)
        appendLE(UInt64(52))
        // Version, format ID, stereo layout, 2 channels, DSD128 (5.6448 MHz), MSB-first.
        for field: UInt32 in [1, 0, 2, 2, 5_644_800, 8] { appendLE(field) }
        appendLE(UInt64(bytesPerChannel * 8))
        appendLE(UInt32(blockSize))
        appendLE(UInt32(0))
        dsf.append(contentsOf: "data".utf8)
        appendLE(UInt64(12 + payloadSize))
        let payloadByte: (Int, Int) -> UInt8 = { index, channel in
            UInt8(truncatingIfNeeded: index * 17 + (index >> 8) + channel * 83)
        }
        for block in 0..<blockCount {
            for channel in 0..<2 {
                for offset in 0..<blockSize {
                    dsf.append(payloadByte(block * blockSize + offset, channel))
                }
            }
        }
        try dsf.write(to: file)
        return (bytesPerChannel, payloadByte)
    }

    @MainActor
    func testIOSDSD128DoPPlaybackRendersEveryCarrierWordBitExact() async throws {
        let suite = "IOSDSD128DoP-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(suite).dsf")
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: file)
        }
        let fixture = try writeDSD128Fixture(to: file)

        let decoder = NativeAudioDecoder()
        let format = try XCTUnwrap(decoder.dsdOutputFormat(for: file, mode: .dop))
        XCTAssertEqual(format.sampleRate, 352_800)
        XCTAssertEqual(format.channelCount, 2)
        XCTAssertEqual(format.commonFormat, .pcmFormatFloat32)
        XCTAssertFalse(format.isInterleaved)

        let engine = AudioEngine(
            volumeDefaults: defaults,
            outputDefaults: defaults,
            connectDirectOutput: { graph, player, format in
                try graph.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 1024)
                try AudioEngine.connect(player, to: graph.outputNode, format: format, in: graph)
            }
        )
        defer { engine.stop() }
        XCTAssertTrue(try engine.prepareDSDCarrier(format))
        XCTAssertTrue(engine.usesDSDCarrier)

        let stream = decoder.decode(from: file, outputFormat: format, dsdMode: .dop, onResolveSourceLength: nil)
        for try await buffer in stream { engine.scheduleBuffer(buffer) }
        XCTAssertTrue(engine.play())

        let graph = try XCTUnwrap(engine.engineForVisualizer)
        let output = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1024))
        for start in stride(from: 0, to: fixture.bytesPerChannel / 2, by: 1024) {
            XCTAssertEqual(try graph.renderOffline(1024, to: output), .success)
            XCTAssertEqual(output.frameLength, 1024)
            let samples = try XCTUnwrap(output.floatChannelData)
            for channel in 0..<2 {
                for frame in 0..<1024 {
                    let index = start + frame
                    let marker = index.isMultiple(of: 2) ? 0x05 : 0xfa
                    let expected = marker << 16
                        | Int(fixture.payloadByte(2 * index, channel)) << 8
                        | Int(fixture.payloadByte(2 * index + 1, channel))
                    let actual = Int((samples[channel][frame] * 8_388_608).rounded()) & 0xffffff
                    if actual != expected {
                        return XCTFail("Frame \(index), ch \(channel): expected \(String(format: "%06X", expected)), got \(String(format: "%06X", actual))")
                    }
                }
            }
        }
    }

    @MainActor
    func testDoPFallbackRecordsReasonAndSeekSwitchesBetweenPCMAndDoPDecoders() async throws {
        let suite = "DoPFallbackSeek-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent("track.dsf")
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        _ = try writeDSD128Fixture(to: file, blockCount: 1)

        let settings = PlaybackSettingsStore(
            defaults: defaults,
            cloudSync: CloudKVSSync(store: nil, defaults: defaults, observing: nil)
        )
        settings.outputMode = .highFidelity
        settings.dsdPlaybackMode = .dop

        let player = AudioPlayerService(
            playbackSettings: settings,
            playbackSessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json")),
            audioEngine: AudioEngine(volumeDefaults: defaults, outputDefaults: defaults)
        )
        defer { player.stop() }

        let dsdSong = Song(
            id: "dsd128-test",
            title: "Symphony",
            duration: 211,
            fileFormat: .dsf,
            filePath: file.path,
            sourceID: "local",
            sampleRate: 5_644_800,
            bitDepth: 1
        )
        player.currentSong = dsdSong

        // Switching from PCM (FFmpeg) to DoP mid-track must switch back to NativeAudioDecoder.
        let toDoP = await player.resolvedSeekDecoderKind(
            url: file, dsdMode: .dop, resolvedDecoderKind: .native, previousDecoderKind: .ffmpeg
        )
        XCTAssertEqual(toDoP, .native)

        // Switching from DoP128 to PCM mid-track must choose FFmpeg since SFB DSDPCM only handles DSD64.
        let toPCM = await player.resolvedSeekDecoderKind(
            url: file, dsdMode: .pcm, resolvedDecoderKind: .native, previousDecoderKind: .native
        )
        XCTAssertEqual(toPCM, .ffmpeg)

        // Fallback notices surface concrete reasons and suppress when DSD mode is pinned to PCM.
        player.activeDoPFallbackReason = .unsupportedCarrierRate(carrierSampleRate: 352_800)
        XCTAssertEqual(
            player.highFidelityDirectStatusNotice,
            String(format: String(localized: "dop_fallback_unsupported_rate_format"), "352.8kHz")
        )
        player.activeDoPFallbackReason = .incompatibleRoute
        XCTAssertEqual(
            player.highFidelityDirectStatusNotice,
            String(localized: "dop_fallback_incompatible_route")
        )
        settings.outputMode = .effects
        player.activeDoPFallbackReason = .effectsOutputMode
        XCTAssertEqual(
            player.highFidelityDirectStatusNotice,
            String(localized: "dop_fallback_effects_mode")
        )
        settings.dsdPlaybackMode = .pcm
        XCTAssertNil(player.activeDoPFallbackNotice)
    }
}
