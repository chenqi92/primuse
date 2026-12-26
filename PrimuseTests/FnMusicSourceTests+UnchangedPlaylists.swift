import Foundation
import os
import PrimuseKit
import XCTest
@testable import Primuse

extension FnMusicSourceTests {
    /// 没变过的歌单只花清单那一次请求;读明细的每一次请求都经过「在后台要不要歇」那一处。
    func testUnchangedPlaylistsCostOnlyTheIndexAndEveryPagePassesTheRest() async throws {
        let source = makeSource()
        let host = await source.sourceID
        let ids = ["harbor", "compass", "lantern"]
        FnMusicSourceURLProtocol.setPlaylists(ids.map {
            ["guid": $0, "name": "List \($0)", "trackCount": 1, "updatedAt": 1_700_000_000]
        }, host: host)
        for id in ids {
            FnMusicSourceURLProtocol.setPlaylistTracks([["guid": "track-\(id)", "title": "Track \(id)"]], playlistID: id, host: host)
        }
        let known = try await source.fetchServerPlaylists().indexFingerprints
        XCTAssertEqual(Set(known.keys), Set(ids))

        func read(_ isUnchanged: @escaping ServerPlaylistUnchangedCheck) async throws -> (ServerPlaylistSnapshot, requests: Int) {
            let requests = OSAllocatedUnfairLock(initialState: 0)
            let snapshot = try await LibraryPasses.readingServerPages(rest: { requests.withLock { $0 += 1 } }) {
                try await source.fetchServerPlaylists(isUnchanged: isUnchanged, progress: { _ in })
            }
            return (snapshot, requests.withLock { $0 })
        }
        let full = try await read { _, _ in false }
        XCTAssertEqual(full.0.playlists.map(\.id), ids)
        XCTAssertTrue(full.0.unchangedPlaylistIDs.isEmpty)
        let skipped = try await read { known[$0] == $1 }
        XCTAssertEqual(skipped.0.playlists.count, 0)
        XCTAssertEqual(skipped.0.unchangedPlaylistIDs, Set(ids))
        XCTAssertTrue(skipped.0.failedPlaylistIDs.isEmpty)
        XCTAssertEqual(full.requests - skipped.requests, ids.count, "one request per playlist saved")
        XCTAssertLessThanOrEqual(skipped.requests, 2, "the index, and the version line for the log")
        await source.disconnect()
    }

    /// 配了多条线路的源经代理转发,同样跳得过。
    func testTheRoutedConnectorCanSkipToo() {
        XCTAssertTrue(RoutedFnMusicConnector.self is any UnchangedServerPlaylistSkippingConnector.Type)
    }


    /// 冷启动存下的飞牛与 Emby/Jellyfin 令牌先轻量探路：通了直接复用，401/过期自动重登，线路不通保留令牌给下一条线路。
    func testSavedLoginIsProbedBeforeReuseForFnMusicAndMediaServer() async throws {
        let stored = OSAllocatedUnfairLock(initialState: [String: Data]())
        let persistence = SourceLoginSessionStore.Persistence(
            load: { id in stored.withLock { $0[id] } },
            save: { data, id in
                stored.withLock {
                    if let data { $0[id] = data }
                    else { $0.removeValue(forKey: id) }
                }
            }
        )

        // 1) 飞牛 API：首次登录落盘 -> 第二次冷启动内网不通不丢令牌，换线路探针通过免重登 -> 第三次冷启动令牌失效(120001)自动重登。
        let fnHost = "fn-probe-\(UUID().uuidString.lowercased()).local"
        FnSavedTokenProbeURLProtocol.register(host: fnHost)
        defer { FnSavedTokenProbeURLProtocol.unregister(host: fnHost) }
        let fnCfg = URLSessionConfiguration.ephemeral
        fnCfg.protocolClasses = [FnSavedTokenProbeURLProtocol.self]
        let fnSession = URLSession(configuration: fnCfg)

        let fnAPI1 = FnMusicAPI(
            sourceID: "fn-saved", host: fnHost, port: 5666, useSSL: false, basePath: nil,
            connectionMode: .address, accessCode: nil, session: fnSession,
            sessionStore: SourceLoginSessionStore(persistence: persistence)
        )
        try await fnAPI1.login(username: "alice", password: "secret")
        XCTAssertEqual(FnSavedTokenProbeURLProtocol.loginCount(host: fnHost), 1)

        FnSavedTokenProbeURLProtocol.setMode(.offline, host: fnHost)
        let fnOffline = FnMusicAPI(
            sourceID: "fn-saved", host: fnHost, port: 5666, useSSL: false, basePath: nil,
            connectionMode: .address, accessCode: nil, session: fnSession,
            sessionStore: SourceLoginSessionStore(persistence: persistence)
        )
        do {
            try await fnOffline.login(username: "alice", password: "secret")
            XCTFail("Expected route error when server is unreachable")
        } catch {}

        FnSavedTokenProbeURLProtocol.setMode(.accept("fn-tok-1"), host: fnHost)
        let fnAPI2 = FnMusicAPI(
            sourceID: "fn-saved", host: fnHost, port: 5667, useSSL: false, basePath: nil,
            connectionMode: .address, accessCode: nil, session: fnSession,
            sessionStore: SourceLoginSessionStore(persistence: persistence)
        )
        try await fnAPI2.login(username: "alice", password: "secret")
        XCTAssertEqual(FnSavedTokenProbeURLProtocol.loginCount(host: fnHost), 1)
        XCTAssertGreaterThanOrEqual(FnSavedTokenProbeURLProtocol.probeCount(host: fnHost), 1)

        FnSavedTokenProbeURLProtocol.setMode(.accept("fn-tok-2"), host: fnHost)
        let fnAPI3 = FnMusicAPI(
            sourceID: "fn-saved", host: fnHost, port: 5667, useSSL: false, basePath: nil,
            connectionMode: .address, accessCode: nil, session: fnSession,
            sessionStore: SourceLoginSessionStore(persistence: persistence)
        )
        try await fnAPI3.login(username: "alice", password: "secret")
        XCTAssertEqual(FnSavedTokenProbeURLProtocol.loginCount(host: fnHost), 2)

        // 2) Emby 连接器：冷启动带持久化令牌先探 /Users/<id>/Views，200 免重登，401 自动重登。
        let embyLogins = OSAllocatedUnfairLock(initialState: 0)
        let embyAccepted = OSAllocatedUnfairLock(initialState: "emby-tok-1")
        let loader: MediaServerSource.RequestDataLoader = { req in
            let url = try XCTUnwrap(req.url)
            if url.path.hasSuffix("/Users/AuthenticateByName") {
                let n = embyLogins.withLock { $0 += 1; return $0 }
                let body = Data(#"{"AccessToken":"emby-tok-\#(n)","User":{"Id":"u-9"}}"#.utf8)
                let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
                return (body, resp)
            }
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let token = query.first(where: { $0.name == "api_key" })?.value
                ?? req.value(forHTTPHeaderField: "X-Emby-Token")
            let ok = token == embyAccepted.withLock { $0 }
            let resp = HTTPURLResponse(url: url, statusCode: ok ? 200 : 401, httpVersion: "HTTP/1.1", headerFields: nil)!
            return (Data(#"{"Items":[]}"#.utf8), resp)
        }

        let emby1 = MediaServerSource(
            sourceID: "emby-saved", kind: .emby, host: "192.168.1.9", port: 8096, useSsl: false,
            basePath: nil, username: "bob", secret: "pw", authType: .password,
            requestDataLoader: loader, sessionStore: SourceLoginSessionStore(persistence: persistence)
        )
        try await emby1.connect()
        XCTAssertEqual(embyLogins.withLock { $0 }, 1)

        let emby2 = MediaServerSource(
            sourceID: "emby-saved", kind: .emby, host: "192.168.1.9", port: 8096, useSsl: false,
            basePath: nil, username: "bob", secret: "pw", authType: .password,
            requestDataLoader: loader, sessionStore: SourceLoginSessionStore(persistence: persistence)
        )
        try await emby2.connect()
        XCTAssertEqual(embyLogins.withLock { $0 }, 1)

        embyAccepted.withLock { $0 = "emby-tok-2" }
        let emby3 = MediaServerSource(
            sourceID: "emby-saved", kind: .emby, host: "192.168.1.9", port: 8096, useSsl: false,
            basePath: nil, username: "bob", secret: "pw", authType: .password,
            requestDataLoader: loader, sessionStore: SourceLoginSessionStore(persistence: persistence)
        )
        try await emby3.connect()
        XCTAssertEqual(embyLogins.withLock { $0 }, 2)
    }
}

private final class FnSavedTokenProbeURLProtocol: URLProtocol, @unchecked Sendable {
    enum Mode { case accept(String), offline }
    private struct State {
        var logins = 0
        var probes = 0
        var mode: Mode = .accept("fn-tok-1")
    }
    private static let states = OSAllocatedUnfairLock(initialState: [String: State]())

    static func register(host: String) { states.withLock { $0[host] = State() } }
    static func unregister(host: String) { states.withLock { _ = $0.removeValue(forKey: host) } }
    static func setMode(_ mode: Mode, host: String) { states.withLock { $0[host]?.mode = mode } }
    static func loginCount(host: String) -> Int { states.withLock { $0[host]?.logins ?? 0 } }
    static func probeCount(host: String) -> Int { states.withLock { $0[host]?.probes ?? 0 } }

    override class func canInit(with request: URLRequest) -> Bool {
        guard let host = request.url?.host?.lowercased() else { return false }
        return states.withLock { $0[host] != nil }
    }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let host = url.host?.lowercased() else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let outcome = Self.states.withLock { dict -> Result<(Int, Data), URLError> in
            guard var st = dict[host] else { return .failure(URLError(.cannotFindHost)) }
            if case .offline = st.mode { return .failure(URLError(.cannotConnectToHost)) }
            if url.path.hasSuffix("/user/password-login") {
                st.logins += 1
                let tok = "fn-tok-\(st.logins)"
                dict[host] = st
                return .success((200, Data(#"{"code":0,"data":{"userToken":"\#(tok)"}}"#.utf8)))
            }
            st.probes += 1
            dict[host] = st
            let cookie = request.value(forHTTPHeaderField: "Cookie") ?? ""
            let accepted: Bool
            if case .accept(let expected) = st.mode {
                accepted = cookie.contains(expected)
            } else {
                accepted = false
            }
            let body = accepted
                ? #"{"code":0,"data":{"list":[],"total":0}}"#
                : #"{"code":120001,"msg":"expired"}"#
            return .success((200, Data(body.utf8)))
        }
        switch outcome {
        case .failure(let err):
            client?.urlProtocol(self, didFailWithError: err)
        case .success(let (code, data)):
            let resp = HTTPURLResponse(
                url: url, statusCode: code, httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {}
}
