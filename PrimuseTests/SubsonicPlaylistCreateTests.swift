import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// Subsonic `createPlaylist`: 新式响应直接带新歌单, 老式只回 ok 时到列表里认出新出现的那个。
final class SubsonicPlaylistCreateTests: XCTestCase {
    func testCreateUsesThePlaylistInTheResponse() async throws {
        try await assertCreate(returnsPlaylist: true)
    }

    func testCreateFindsTheNewPlaylistWhenTheResponseIsBare() async throws {
        try await assertCreate(returnsPlaylist: false)
    }

    private func assertCreate(returnsPlaylist: Bool) async throws {
        let host = "create-\(UUID().uuidString.lowercased()).invalid"
        SubsonicPlaylistCreateURLProtocol.configure(host: host, returnsPlaylist: returnsPlaylist)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SubsonicPlaylistCreateURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let source = SubsonicSource(
            sourceID: host,
            sourceType: .navidrome,
            host: host,
            port: nil,
            useSsl: true,
            basePath: nil,
            username: "qa-user",
            password: "qa-password",
            session: session
        )

        let playlist = try await source.createServerPlaylist(named: " Road Trip ")
        XCTAssertEqual(playlist.id, "7")
        XCTAssertEqual(playlist.name, "Road Trip")
        XCTAssertTrue(playlist.trackIDs.isEmpty)
        XCTAssertEqual(SubsonicPlaylistCreateURLProtocol.createdNames(host: host), ["Road Trip"])
    }
}

private final class SubsonicPlaylistCreateURLProtocol: URLProtocol, @unchecked Sendable {
    private struct State {
        let returnsPlaylist: Bool
        var createdNames: [String] = []
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var states: [String: State] = [:]

    static func configure(host: String, returnsPlaylist: Bool) {
        lock.withLock { states[host] = State(returnsPlaylist: returnsPlaylist) }
    }

    static func createdNames(host: String) -> [String] {
        lock.withLock { states[host]?.createdNames ?? [] }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let host = url.host,
              let state = Self.lock.withLock({ Self.states[host] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let created = !state.createdNames.isEmpty
        let newPlaylist = #"{"id":"7","name":"Road Trip","songCount":0}"#
        switch url.path {
        case "/rest/ping.view":
            respond(#"{"status":"ok","type":"navidrome","openSubsonic":true}"#)
        case "/rest/getPlaylists.view":
            let old = #"{"id":"1","name":"Old Favourites","songCount":3}"#
            respond(#"{"status":"ok","playlists":{"playlist":[\#(old)\#(created ? "," + newPlaylist : "")]}}"#)
        case "/rest/createPlaylist.view":
            let name = query.first(where: { $0.name == "name" })?.value ?? ""
            Self.lock.withLock { Self.states[host]?.createdNames.append(name) }
            respond(state.returnsPlaylist ? #"{"status":"ok","playlist":\#(newPlaylist)}"# : #"{"status":"ok"}"#)
        case "/rest/getPlaylist.view" where query.first(where: { $0.name == "id" })?.value == "7":
            respond(#"{"status":"ok","playlist":{"id":"7","name":"Road Trip","songCount":0,"entry":[]}}"#)
        case "/auth/login":
            respond("{}", statusCode: 404)
        default:
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
        }
    }

    override func stopLoading() {}

    private func respond(_ body: String, statusCode: Int = 200) {
        guard let url = request.url,
              let response = HTTPURLResponse(
                url: url,
                statusCode: statusCode,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
              ) else { return }
        let json = statusCode == 200 && body.hasPrefix(#"{"status""#) ? #"{"subsonic-response":\#(body)}"# : body
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(json.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}
