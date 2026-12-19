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

    func testAPIKeyRecoversPlaylistOwnerAndNeverSendsPasswordParameters() async throws {
        try await assertCreate(returnsPlaylist: true, authType: .apiKey)
    }

    private func makeSource(
        returnsPlaylist: Bool = true, authType: SourceAuthType = .password,
        mode: SubsonicPlaylistCreateURLProtocol.Mode = .success
    ) -> (SubsonicSource, URLSession, String) {
        let host = "create-\(UUID().uuidString.lowercased()).invalid"
        SubsonicPlaylistCreateURLProtocol.configure(host: host, returnsPlaylist: returnsPlaylist, authType: authType, mode: mode)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SubsonicPlaylistCreateURLProtocol.self]
        let session = URLSession(configuration: configuration)
        let source = SubsonicSource(
            sourceID: host,
            sourceType: .navidrome,
            host: host,
            port: nil,
            useSsl: true,
            basePath: nil,
            username: authType == .apiKey ? "" : "qa-user",
            password: authType == .apiKey ? "qa+key" : "qa-password",
            authType: authType,
            session: session
        )
        return (source, session, host)
    }

    private func assertCreate(returnsPlaylist: Bool, authType: SourceAuthType = .password) async throws {
        let (source, session, host) = makeSource(returnsPlaylist: returnsPlaylist, authType: authType)
        defer { session.invalidateAndCancel() }
        let playlist = try await source.createServerPlaylist(named: " Road Trip ")
        XCTAssertEqual(playlist.id, "7")
        XCTAssertEqual(playlist.name, "Road Trip")
        XCTAssertTrue(playlist.trackIDs.isEmpty)
        XCTAssertFalse(playlist.isReadOnly)
        if authType == .apiKey {
            let access = try await source.serverAdminAccess()
            XCTAssertNil(access)
        }
        XCTAssertEqual(SubsonicPlaylistCreateURLProtocol.createdNames(host: host), ["Road Trip"])
    }

    @MainActor
    func testNavidromeRenameWritesOnlyNameAndKeepsMembersAcrossAnOlderRefresh() async throws {
        let (connector, session, host) = makeSource(authType: .apiKey)
        defer { session.invalidateAndCancel() }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let library = MusicLibrary(storageDirectory: root)
        let store = SourcesStore(storageDirectoryURL: root.appendingPathComponent("sources"))
        let source = MusicSource(id: host, name: "QA", type: .navidrome, host: host, authType: .apiKey)
        store.add(source)
        let manager = SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in connector })
        let songs = ["b", "a"].map {
            Song(id: $0, title: $0, duration: 60, fileFormat: .mp3, filePath: "/songs/\($0).mp3", sourceID: source.id)
        }
        library.addSongs(songs)
        await library.waitForPendingIndex()
        let previous = ServerPlaylist(id: "7", name: "Road Trip", trackIDs: ["b", "a"], descriptionText: "Route")
        let stale = ServerPlaylistMirror.ProgressiveApplier(source: source, library: library)
        await stale.prepareIndex()
        stale.apply(previous)
        let id = ServerPlaylistIdentity.playlistID(sourceID: source.id, serverPlaylistID: "7")
        let playlist = try XCTUnwrap(library.playlist(id: id))
        XCTAssertNotNil(PlaylistRenameButton.title(for: playlist, sourcesStore: store))
        XCTAssertFalse(library.renamePlaylist(id: id, to: "Offline"))
        let edit = try XCTUnwrap(NavidromePlaylistRename.find(playlist, in: store))
        try await edit.save("  城市 + 海 & 50%  ", in: store, library: library, manager: manager)
        let writes = SubsonicPlaylistCreateURLProtocol.updates(host: source.id)
        XCTAssertEqual(writes, [[URLQueryItem(name: "playlistId", value: "7"),
                                 URLQueryItem(name: "name", value: "城市 + 海 & 50%")]])
        stale.apply(previous)
        XCTAssertEqual(library.playlist(id: id)?.name, "城市 + 海 & 50%")
        XCTAssertEqual(library.playlist(id: id)?.descriptionText, "Route")
        XCTAssertEqual(library.songIDs(forPlaylist: id), ["b", "a"])
        store.setEnabledOnThisDevice(source.id, false)
        XCTAssertNil(NavidromePlaylistRename.find(playlist, in: store))
    }

    @MainActor
    func testNavidromeSeparatesNamePermissionFromReadOnlyMembership() async throws {
        for mode in [SubsonicPlaylistCreateURLProtocol.Mode.smart, .admin, .otherOwner] {
            let (connector, session, host) = makeSource(mode: mode)
            defer { session.invalidateAndCancel() }
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            let library = MusicLibrary(storageDirectory: root)
            let store = SourcesStore(storageDirectoryURL: root.appendingPathComponent("sources"))
            let source = MusicSource(id: host, name: "QA", type: .navidrome, host: host)
            store.add(source)
            let snapshot = try await connector.fetchServerPlaylists()
            _ = ServerPlaylistMirror.apply(snapshot: snapshot, source: source, library: library)
            let id = ServerPlaylistIdentity.playlistID(sourceID: source.id, serverPlaylistID: "7")
            let playlist = try XCTUnwrap(library.playlist(id: id))
            let target = NavidromePlaylistRename.find(playlist, in: store)
            if mode == .otherOwner {
                XCTAssertNil(target)
            } else {
                try await XCTUnwrap(target).save("Mine", in: store, library: library, connector: connector)
                XCTAssertEqual(library.playlist(id: id)?.name, "Mine")
            }
            XCTAssertTrue(ServerPlaylistMirror.readOnlyPlaylistIDs.contains(id))
        }
    }

    @MainActor
    func testNavidromeRenameRejectsReadOnlyStaleAndUnconfirmedWrites() async throws {
        for mode in [SubsonicPlaylistCreateURLProtocol.Mode.otherOwner, .changed, .denied, .ignored, .wrongID] {
            let (connector, session, host) = makeSource(mode: mode)
            defer { session.invalidateAndCancel() }
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            let library = MusicLibrary(storageDirectory: root)
            let store = SourcesStore(storageDirectoryURL: root.appendingPathComponent("sources"))
            let source = MusicSource(id: host, name: "QA", type: .navidrome, host: host)
            store.add(source)
            let id = ServerPlaylistIdentity.playlistID(sourceID: source.id, serverPlaylistID: "7")
            let playlist = library.ensurePlaylist(id: id, name: "Road Trip")
            let edit = try XCTUnwrap(NavidromePlaylistRename.find(playlist, in: store))
            do {
                try await edit.save("New", in: store, library: library, connector: connector)
                XCTFail("Unexpected success for \(mode)")
            } catch {
                let writes = SubsonicPlaylistCreateURLProtocol.updates(host: source.id)
                XCTAssertEqual(writes.count, mode == .otherOwner || mode == .changed ? 0 : 1, "\(mode)")
                XCTAssertEqual(library.playlist(id: id)?.name, mode == .changed ? "Web" : "Road Trip", "\(mode)")
            }
        }
    }
}

private final class SubsonicPlaylistCreateURLProtocol: URLProtocol, @unchecked Sendable {
    enum Mode { case success, smart, admin, otherOwner, changed, denied, ignored, wrongID }

    private struct State {
        let returnsPlaylist: Bool
        let authType: SourceAuthType
        let mode: Mode
        var createdNames: [String] = []
        var updates: [[URLQueryItem]] = []
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var states: [String: State] = [:]

    static func configure(host: String, returnsPlaylist: Bool, authType: SourceAuthType, mode: Mode) {
        lock.withLock { states[host] = State(returnsPlaylist: returnsPlaylist, authType: authType, mode: mode) }
    }

    static func updates(host: String) -> [[URLQueryItem]] {
        lock.withLock { states[host]?.updates ?? [] }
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
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let encoded = components?.percentEncodedQuery
        components?.percentEncodedQuery = encoded?.replacingOccurrences(of: "+", with: "%20")
        let query = components?.queryItems ?? []
        if state.authType == .apiKey {
            XCTAssertTrue(query.contains(URLQueryItem(name: "apiKey", value: "qa+key")))
            XCTAssertFalse(query.contains { ["u", "p", "s", "t"].contains($0.name) })
            XCTAssertFalse(url.absoluteString.contains("qa+key"))
            XCTAssertNotEqual(url.path, "/auth/login")
        }
        let created = !state.createdNames.isEmpty
        let newPlaylist = #"{"id":"7","name":"Road Trip","songCount":0}"#
        switch url.path {
        case "/rest/tokenInfo.view":
            respond(#"{"status":"ok","type":"navidrome","openSubsonic":true,"tokenInfo":{"username":"qa-user"}}"#)
        case "/rest/ping.view":
            respond(#"{"status":"ok","type":"navidrome","openSubsonic":true}"#)
        case "/rest/getPlaylists.view":
            if state.mode != .success {
                respond(#"{"status":"ok","playlists":{"playlist":[\#(newPlaylist)]}}"#)
                return
            }
            let old = #"{"id":"1","name":"Old Favourites","songCount":3}"#
            respond(#"{"status":"ok","playlists":{"playlist":[\#(old)\#(created ? "," + newPlaylist : "")]}}"#)
        case "/rest/createPlaylist.view":
            let name = query.first(where: { $0.name == "name" })?.value ?? ""
            Self.lock.withLock { Self.states[host]?.createdNames.append(name) }
            respond(state.returnsPlaylist ? #"{"status":"ok","playlist":\#(newPlaylist)}"# : #"{"status":"ok"}"#)
        case "/rest/getUser.view":
            respond(#"{"status":"ok","user":{"adminRole":\#(state.mode == .admin)}}"#)
        case "/rest/updatePlaylist.view":
            let fields = query.filter { !["u", "p", "s", "t", "apiKey", "v", "f", "c"].contains($0.name) }
            Self.lock.withLock { Self.states[host]?.updates.append(fields) }
            respond(state.mode == .denied ? #"{"status":"failed","error":{"code":50}}"# : #"{"status":"ok"}"#)
        case "/rest/getPlaylist.view" where query.first(where: { $0.name == "id" })?.value == "7":
            let saved = state.updates.last?.first(where: { $0.name == "name" })?.value
            let name = state.mode == .changed ? "Web" : (state.mode == .ignored ? nil : saved) ?? "Road Trip"
            let id = state.mode == .wrongID && saved != nil ? "8" : "7"
            let owner = state.mode == .otherOwner || state.mode == .admin ? "other" : "qa-user"
            let readOnly = state.mode == .smart || owner == "other"
            respond(#"{"status":"ok","playlist":{"id":"\#(id)","name":"\#(name)","owner":"\#(owner)","readonly":\#(readOnly),"songCount":0,"entry":[]}}"#)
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
