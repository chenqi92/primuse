import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

@MainActor
final class SongloftHistoryConnectorTests: XCTestCase {
    func testRemovedSongsRemainInStatsButCannotStartPlaylistPlayback() async throws {
        let source = MusicSource(id: UUID().uuidString, name: "Songloft", type: .songloft,
                                 host: "history.invalid", useSsl: true, username: "tester")
        let transport = SongloftRequestTransport(data: { request in
            let url = try XCTUnwrap(request.url)
            let json: String
            switch url.path {
            case "/api/v1/auth/login":
                json = #"{"access_token":"a","refresh_token":"r","expires_in":3600}"#
            case "/api/v1/songs":
                json = #"{"songs":[{"id":7,"type":"local","format":"flac"}],"total":2,"offset":0,"limit":1}"#
            case "/api/v1/playlists":
                json = #"{"playlists":[{"id":17,"type":"normal","name":"test","song_count":1}],"total":1,"offset":0,"limit":500}"#
            case "/api/v1/playlists/17/song-ids":
                json = #"{"ids":[7],"total":1}"#
            case "/api/v1/play-history":
                json = """
                    {"total":2,"items":[
                        {"song":{"id":7,"type":"local","title":"Present","format":"flac"},
                         "played_at":"2026-11-02T08:00:00Z","play_count":3},
                        {"song":{"id":8,"type":"local","title":"Removed","format":"flac"},
                         "played_at":"2026-11-01T08:00:00Z","play_count":5}
                    ]}
                    """
            default: throw URLError(.unsupportedURL)
            }
            let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
            return (Data(json.utf8), response)
        }, download: { _ in throw URLError(.unsupportedURL) })
        let connector = SongloftSource(sourceID: source.id, host: "history.invalid", port: nil,
                                       useSSL: true, basePath: nil, username: "tester", password: "fixture",
                                       transport: transport)
        let manager = SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in connector })
        let rows = try await connector.playlistHistory(id: 17)
        XCTAssertEqual(rows.map(\.id), [7, 8])
        let present = try XCTUnwrap(rows.first)
        XCTAssertEqual(present.memberSongID, SongloftAPIProtocol.digest("\(source.id):songloft:7"))
        let removed = try XCTUnwrap(rows.last)
        XCTAssertEqual(removed.title, "Removed")
        XCTAssertNil(removed.memberSongID)
        let result = try await manager.fetchServerListeningStats(for: source)
        let stats = try XCTUnwrap(result)
        XCTAssertEqual(stats.tracks.first { $0.remoteTrackID == "7" }?.content?.songID, present.memberSongID)
        XCTAssertEqual(stats.tracks.first { $0.remoteTrackID == "8" }?.playCount, 5)
        await connector.disconnect()
    }
}
