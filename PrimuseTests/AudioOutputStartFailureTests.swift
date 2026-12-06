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
}
