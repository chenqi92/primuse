import Foundation
import Testing
@testable import PrimuseKit

struct SongloftHistoryTests {
    @Test func playCarriesPlaylistAndFinishDoesNotRecordAgain() async throws {
        let server = HistoryServer()
        let client = server.client()
        try await client.reportPlayback(trackID: 23, submission: false, playlistID: 15)
        try await client.reportPlayback(trackID: 23, submission: true, playlistID: 17)
        try await client.reportPlayback(trackPath: "/songloft/songs/23.flac", submission: false)
        let sent = await server.played
        #expect(sent == [
            ["type": "play", "source": "primuse", "context_type": "playlist", "context_key": "15"],
            ["type": "finish", "source": "primuse"],
            ["type": "play", "source": "primuse"],
        ])
    }

    @Test func combinesOnlyRetainedPlaylistCountsWithoutManufacturingEvents() async throws {
        let server = HistoryServer()
        let payload = try await server.client().listeningStats()
        #expect(payload.isStructurallyValid)
        #expect(payload.temporalDetail == .aggregate)
        #expect(payload.durationAvailability == .unavailable)
        #expect(payload.events.isEmpty)
        #expect(payload.allTimePlayCount == nil)
        #expect(payload.accountFingerprint == ServerListeningStatsFingerprint.account(
            service: MusicSourceType.songloft.rawValue, endpoint: "https://music.invalid:58091/base", accountIdentifier: "tester"
        ))
        let contexts = await server.contexts
        #expect(contexts.sorted() == ["1", "15", "16", "17", "18"])
        #expect(payload.tracks.count == 2)
        let track = try #require(payload.tracks.first { $0.remoteTrackID == "23" })
        #expect(track.title == "Current")
        #expect(track.playCount == 7)
        #expect(track.lastPlayedAt == ISO8601DateFormatter().date(from: "2026-11-06T23:00:00Z"))
        #expect(track.content == ServerListeningContent(
            songID: SongloftAPIProtocol.digest("history-test:songloft:23"),
            filePath: "/songloft/songs/23.flac", genre: "Jazz"
        ))
        let remote = try #require(payload.tracks.first { $0.remoteTrackID == "32" })
        #expect(remote.playCount == 1)
        #expect(remote.content?.filePath == "/songloft/songs/32.mp3")
    }

    @Test func incompleteContextsDoNotReplaceAnExistingSnapshot() async throws {
        let duplicate = [HistoryServer.song, HistoryServer.song].joined(separator: ",")
        for body in [
            #"{"total":1,"items":[]}"#,
            #"{"total":2,"items":[\#(duplicate)]}"#,
            #"{"total":1,"items":[{"song":{"id":23,"type":"local"},"played_at":"bad","play_count":1}]}"#,
            #"{"total":1,"items":[{"song":{"id":23,"type":"local"},"played_at":"2026-11-04T12:00:00Z","play_count":-2}]}"#,
        ] {
            let client = HistoryServer(replacement: body).client()
            await #expect(throws: SongloftServiceError.invalidResponse) {
                try await client.listeningStats()
            }
        }
    }

    @Test func noServerHistoryIsDifferentFromAReadError() async throws {
        let client = HistoryServer().client()
        #expect(try await client.playlistHistory(id: 15).isEmpty)
        await #expect(throws: SongloftServiceError.badServerResponse(403)) {
            try await client.playlistHistory(id: 99)
        }
        await #expect(throws: SongloftServiceError.invalidResponse) {
            try await client.playlistHistory(id: 0)
        }
    }
}

private actor HistoryServer {
    static let song = #"{"song":{"id":23,"type":"local","title":"Earlier","format":"flac"},"played_at":"2026-11-06T15:00:00.121Z","play_count":3}"#
    private let replacement: String?
    private(set) var played: [[String: String]] = []
    private(set) var contexts: [String] = []

    init(replacement: String? = nil) { self.replacement = replacement }

    nonisolated func client() -> SongloftServiceClient {
        let source = MusicSource(id: "history-test", name: "Songloft", type: .songloft,
                                 host: "music.invalid", port: 58091, useSsl: true, basePath: "/base")
        let transport = SongloftRequestTransport(
            data: { try await self.response($0) },
            download: { _ in throw URLError(.unsupportedURL) }
        )
        return SongloftServiceClient(source: source, credential: SourceCredential(username: "tester", password: "fixture"),
                                     transport: transport)
    }

    private func response(_ request: URLRequest) throws -> (Data, URLResponse) {
        let url = try #require(request.url)
        let query = (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? [])
            .reduce(into: [String: String]()) { $0[$1.name] = $1.value }
        var status = 200
        let json: String
        switch url.path {
        case "/base/api/v1/auth/login":
            json = #"{"access_token":"access","refresh_token":"refresh","expires_in":3600}"#
        case "/base/api/v1/songs/23/played":
            #expect(request.httpMethod == "POST")
            played.append(query)
            status = 204
            json = ""
        case "/base/api/v1/playlists":
            json = """
                {"total":6,"offset":0,"limit":500,"playlists":[
                {"id":1,"type":"normal","labels":["built_in"]},{"id":15},{"id":16},{"id":17},{"id":18},
                {"id":19,"type":"normal","labels":["audiobook"]}]}
                """
        case "/base/api/v1/play-history":
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer access")
            #expect(request.httpMethod == "GET")
            #expect(query["context_type"] == "playlist")
            #expect(query["limit"] == "50")
            let id = try #require(query["context_key"])
            contexts.append(id)
            switch id {
            case "1":
                json = #"{"total":1,"items":[\#(Self.song)]}"#
            case "16":
                json = replacement ?? """
                    {"total":3,"items":[
                      {"song":{"id":23,"type":"local","title":"Current","format":"flac","genre":"Jazz"},
                       "played_at":"2026-11-07T07:00:00+08:00","play_count":4},
                      {"song":{"id":32,"type":"remote","title":"Stream"},"played_at":"2026-11-01T00:00:00Z","play_count":1},
                      {"song":{"id":51,"type":"radio","format":"mp3"},"played_at":"2026-10-01T00:00:00Z","play_count":2}
                    ]}
                    """
            case "99":
                status = 403
                json = "{}"
            default:
                json = #"{"total":0,"items":[]}"#
            }
        default:
            throw URLError(.unsupportedURL)
        }
        let response = try #require(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil))
        return (Data(json.utf8), response)
    }
}
