import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

@MainActor
final class DiagnosticRegressionR0AFH5AndMQEEZYTests: XCTestCase {
    func testMultiRouteMediaServerAllowsAdaptiveTranscodingAndCachesRejectedUntranscodedTracks() {
        let saved = UserDefaults.standard.data(forKey: PlaybackSettings.defaultsKey)
        defer {
            if let saved { UserDefaults.standard.set(saved, forKey: PlaybackSettings.defaultsKey) }
            else { UserDefaults.standard.removeObject(forKey: PlaybackSettings.defaultsKey) }
        }
        var settings = PlaybackSettings.load()
        settings.wifiStreamQuality = .kbps320
        settings.cellularStreamQuality = .kbps320
        settings.streamTranscodeFormat = .mp3
        settings.save()

        var emby = MusicSource(
            id: "emby-routed-test",
            name: "Emby Routed",
            type: .emby,
            host: "192.168.1.20",
            port: 8920,
            useSsl: true
        )
        emby.connectionConfiguration = SourceConnectionConfiguration(
            localEndpoint: SourceConnectionEndpoint(host: "192.168.1.20", port: 8920, useSsl: true),
            publicEndpoint: SourceConnectionEndpoint(host: "emby.example.com", port: 443, useSsl: true)
        )
        XCTAssertTrue(emby.routesThroughConnector)
        let snapshot = emby
        let stub = MediaServerTranscodeStubConnector(sourceID: emby.id)
        let manager = SourceManager(sourcesProvider: { [snapshot] }, connectorFactory: { _ in stub })

        let connector = manager.connector(for: emby)
        XCTAssertFalse(connector is MediaServerTranscodeStubConnector)
        XCTAssertTrue(connector is any NetworkAdaptiveTranscodingConnector)
        XCTAssertFalse(manager.requiresConnectorBackedHTTPTransportForTranscoding(for: emby))

        let flacSong = Song(
            id: "emby-flac-1",
            title: "Lossless Track",
            duration: 245,
            fileFormat: .flac,
            filePath: "/Items/1001",
            sourceID: emby.id,
            fileSize: 0
        )
        XCTAssertTrue(manager.supportsUserAdaptiveStreamQuality(for: flacSong, source: emby))
        XCTAssertEqual(
            manager.transcodePlan(for: flacSong, source: emby),
            .transcode(bitRateKbps: 320, format: .mp3)
        )
        XCTAssertFalse(
            manager.canAutomaticallyMaterializeOriginalCache(
                for: flacSong,
                source: emby,
                connector: connector
            ),
            "Zero-size virtual Emby tracks must not trigger automatic original-file offline download"
        )

        XCTAssertFalse(manager.isAdaptiveTranscodeRejected(songID: flacSong.id, format: .mp3))
        manager.noteRejectedAdaptiveTranscode(
            songID: flacSong.id,
            plan: .transcode(bitRateKbps: 320, format: .mp3)
        )
        XCTAssertTrue(manager.isAdaptiveTranscodeRejected(songID: flacSong.id, format: .mp3))
        XCTAssertFalse(manager.isAdaptiveTranscodeRejected(songID: flacSong.id, format: .opus))
        XCTAssertEqual(manager.transcodePlan(for: flacSong, source: emby), .original)
    }

    func testTranscodeStreamPrefixThrowsImmediatelyOnUntranscodedLosslessPayloads() {
        let flacPrefix: [UInt8] = [
            0x66, 0x4C, 0x61, 0x43, 0x00, 0x00, 0x00, 0x22,
            0x10, 0x00, 0x10, 0x00, 0x00, 0x00, 0x0E, 0x00,
        ]
        XCTAssertThrowsError(
            try StreamingDownloadDecoder.verifyTranscodeStreamPrefixOrThrow(
                contentType: "application/octet-stream",
                leadingBytes: flacPrefix,
                expectedFormat: .mp3
            )
        ) { error in
            XCTAssertEqual(
                error as? TranscodedPayloadRejectedError,
                TranscodedPayloadRejectedError(verdict: .rejectedUnexpectedContainer("flac"))
            )
        }

        let m4aPrefix: [UInt8] = [
            0x00, 0x00, 0x00, 0x20, 0x66, 0x74, 0x79, 0x70,
            0x4D, 0x34, 0x41, 0x20, 0x00, 0x00, 0x00, 0x00,
        ]
        XCTAssertThrowsError(
            try StreamingDownloadDecoder.verifyTranscodeStreamPrefixOrThrow(
                contentType: "audio/mp4",
                leadingBytes: m4aPrefix,
                expectedFormat: .mp3
            )
        ) { error in
            XCTAssertEqual(
                error as? TranscodedPayloadRejectedError,
                TranscodedPayloadRejectedError(verdict: .rejectedUnexpectedContainer("mp4"))
            )
        }

        let mp3Prefix: [UInt8] = [
            0x49, 0x44, 0x33, 0x04, 0x00, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x54, 0x49, 0x54, 0x32, 0x00, 0x00,
        ]
        XCTAssertNoThrow(
            try StreamingDownloadDecoder.verifyTranscodeStreamPrefixOrThrow(
                contentType: "audio/mpeg",
                leadingBytes: mp3Prefix,
                expectedFormat: .mp3
            )
        )
    }
}

private actor MediaServerTranscodeStubConnector: NetworkAdaptiveTranscodingConnector {
    let sourceID: String

    init(sourceID: String) {
        self.sourceID = sourceID
    }

    func connect() async throws {}
    func disconnect() async {}
    func listFiles(at path: String) async throws -> [RemoteFileItem] { [] }
    func localURL(for path: String) async throws -> URL { throw URLError(.unsupportedURL) }
    func streamData(for path: String) async throws -> AsyncThrowingStream<Data, Error> { .init { $0.finish() } }
    func scanAudioFiles(from path: String) async throws -> AsyncThrowingStream<RemoteFileItem, Error> { .init { $0.finish() } }

    func streamingURL(for path: String) async throws -> URL? {
        URL(string: "https://emby.example.com/Audio/1001/stream?static=true")
    }

    func streamingURL(for path: String, transcode plan: SourceTranscodePlan) async throws -> URL? {
        var components = URLComponents(string: "https://emby.example.com/Audio/1001/universal")!
        components.queryItems = [
            URLQueryItem(name: "transcodingContainer", value: (plan.transcodedFormat ?? .mp3).rawValue),
            URLQueryItem(name: "maxStreamingBitrate", value: plan.transcodedBitRateKbps.map { String($0 * 1_000) }),
            URLQueryItem(name: SourceStreamQuery.adaptive, value: "1"),
        ]
        return components.url
    }
}
