import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

@MainActor
final class WebDAVRouteRepairTests: XCTestCase {
    private func savedSource(prefix: String? = "/proxy") throws -> (SourcesStore, MusicSource, URL) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let store = SourcesStore(storageDirectoryURL: directory)
        let source = MusicSource(name: "DAV", type: .webdav, connectionConfiguration: .init(
            localEndpoint: .init(host: "lan.invalid", port: 5244, useSsl: true, pathPrefix: "/music"),
            publicEndpoint: .init(host: "public.invalid", port: 8443, useSsl: true, pathPrefix: prefix)
        ), username: "listener").projectingPreferredConnectionForLegacy()
        try store.addDurably(source)
        return (store, source, directory)
    }

    private func connector(_ source: MusicSource, _ route: SourceConnectionCandidateKind, _ store: SourcesStore,
                           _ fixture: DirectoryQuotaFixture) throws -> WebDAVSource {
        let candidate = try XCTUnwrap(source.connectionCandidates.first { $0.kind == route })
        let projected = source.applyingConnectionCandidate(candidate)
        return WebDAVSource(
            sourceID: source.id, host: try XCTUnwrap(projected.host), port: projected.port,
            useSsl: projected.useSsl, basePath: projected.basePath, username: source.username ?? "", password: "",
            routeRepair: WebDAVRouteRepair(source: projected, route: route, store: store),
            sessionConfiguration: { fixture.configuration() }, quotaRegistry: fixture.registry
        )
    }

    #if os(iOS)
    func testManagerRebuildsFromVerifiedAddressWithoutCancellingTheFirstConnection() async throws {
        let invalid = Data("HTTP/1.1 405 Method Not Allowed\r\nConnection: close\r\nContent-Length: 0\r\n\r\n".utf8)
        let dav = URL(string: "http://127.0.0.1/dav/")!
        let body = DirectoryQuotaFixture.listing(URLRequest(url: dav)).2
        let valid = Data("HTTP/1.1 207 Multi-Status\r\nConnection: close\r\nContent-Length: \(body.count)\r\n\r\n".utf8) + body
        let server = try ScriptedHTTPServer(script: [.reply(invalid)], otherwise: .reply(valid))
        defer { server.stop() }
        let address = try await server.start()
        let (store, original, _) = try savedSource(prefix: nil)
        let port = try XCTUnwrap(address.port)
        try store.updateDurably(original.id) {
            $0.authType = .none
            $0.username = nil
            $0.connectionConfiguration?.selectedRoute = .publicAddress
            $0.connectionConfiguration?.publicEndpoint = .init(host: "127.0.0.1", port: port, useSsl: false)
            $0 = $0.projectingPreferredConnectionForLegacy()
        }
        let source = try XCTUnwrap(store.source(id: original.id))
        let manager = SourceManager(sourcesProvider: { await store.sources })
        manager.webDAVSourceStore = store
        let first = manager.connector(for: source)
        try await first.connect()
        _ = try await first.listFiles(at: "/")
        let next = await manager.connectorForDirectoryBrowsing(fallback: source)
        XCTAssertEqual(next.source.basePath, "/dav")
        try await next.connector.connect()
        XCTAssertEqual(server.requestCount, 4)
        await first.disconnect()
        await next.connector.disconnect()
    }
    #endif

    func testLANWorksThenOnlyPublicAddressIsRepairedAndSurvivesReload() async throws {
        let (store, source, directory) = try savedSource()
        let fixture = DirectoryQuotaFixture { request in
            request.url?.path == "/proxy" ? (405, [:], Data()) : DirectoryQuotaFixture.listing(request)
        }
        defer { fixture.close() }
        let runtime = SourceConnectionRuntime()
        let candidates = try source.connectionCandidates.map { candidate in
            RoutedConnectorCandidate(kind: candidate.kind, endpoint: candidate.endpoint,
                                     connector: try connector(source, candidate.kind, store, fixture))
        }
        let router = SourceConnectionRouter(sourceID: source.id, candidates: candidates, runtime: runtime,
                                            endpointProbe: { _ in }) { _ in }
        await runtime.observeNetworkPath(prefersLocalNetwork: true, pathChanged: true)
        try await router.connect()
        XCTAssertEqual(fixture.requests.map { $0.url?.host }, ["lan.invalid"])
        XCTAssertEqual(store.source(id: source.id)?.connectionConfiguration, source.connectionConfiguration)
        await runtime.observeNetworkPath(prefersLocalNetwork: false, pathChanged: true)
        _ = try await router.withRead { try await $0.listFiles(at: "/Music") }
        let active = await runtime.activeKind(for: source.id)
        XCTAssertEqual(active, .publicAddress)
        let reloaded = SourcesStore(storageDirectoryURL: directory)
        let saved = try XCTUnwrap(reloaded.source(id: source.id))
        XCTAssertNil(saved.connectionConfiguration?.selectedRoute)
        XCTAssertEqual(saved.connectionConfiguration?.localEndpoint, source.connectionConfiguration?.localEndpoint)
        XCTAssertEqual(saved.basePath, "/music")
        XCTAssertEqual(saved.connectionConfiguration?.publicEndpoint,
                       .init(host: "public.invalid", port: 8443, useSsl: true, pathPrefix: "/proxy/dav"))
        let next = try connector(saved, .publicAddress, reloaded, fixture)
        try await next.connect()
        XCTAssertEqual(fixture.requests.compactMap { $0.url?.path },
                       ["/music", "/proxy", "/proxy/dav", "/proxy/dav/Music", "/proxy/dav"])
        XCTAssertEqual(fixture.requests.compactMap { $0.value(forHTTPHeaderField: "Depth") }, ["0", "0", "0", "1", "0"])
        await router.disconnect()
        await next.disconnect()
    }

    func testRootListingRepairsPinnedAddressWithoutOverwritingOtherEdits() async throws {
        let (store, source, _) = try savedSource(prefix: nil)
        try store.updateDurably(source.id) { $0.connectionConfiguration?.selectedRoute = .publicAddress }
        let fixture = DirectoryQuotaFixture { request in
            request.url?.path == "/" ? (405, [:], Data()) : DirectoryQuotaFixture.listing(request)
        }
        defer { fixture.close() }
        let remote = try connector(try XCTUnwrap(store.source(id: source.id)), .publicAddress, store, fixture)
        try store.updateDurably(source.id) {
            $0.name = "Renamed"
            $0.connectionConfiguration?.localEndpoint?.pathPrefix = "/new"
        }
        _ = try await remote.openRootDirectory()
        let saved = try XCTUnwrap(store.source(id: source.id))
        XCTAssertEqual(saved.name, "Renamed")
        XCTAssertEqual(saved.connectionConfiguration?.selectedRoute, .publicAddress)
        XCTAssertEqual(saved.connectionConfiguration?.localEndpoint?.pathPrefix, "/new")
        XCTAssertEqual(saved.basePath, "/dav")
        XCTAssertEqual(fixture.requests.compactMap { $0.value(forHTTPHeaderField: "Depth") }, ["1", "1"])
        await remote.disconnect()
    }

    func testOnly405RetriesAndUnverifiedDAVNeverChangesStorage() async throws {
        for (first, second, expected) in [(401, 207, 1), (403, 207, 1), (404, 207, 1), (405, 401, 2),
                                          (405, 405, 2), (405, 200, 2), (405, 207, 2)] {
            let (store, source, _) = try savedSource()
            let fixture = DirectoryQuotaFixture { request in
                if request.url?.path == "/proxy" { return (first, [:], Data()) }
                let body = second == 207
                    ? "<multistatus xmlns=\"DAV:\"><response><href>/proxy/dav/</href><propstat><prop><resourcetype/></prop><status>HTTP/1.1 200 OK</status></propstat></response></multistatus>"
                    : "<html>Welcome</html>"
                return (second, [:], Data(body.utf8))
            }
            defer { fixture.close() }
            let remote = try connector(source, .publicAddress, store, fixture)
            do {
                try await remote.connect()
                XCTFail("Unexpected success for \(first), \(second)")
            } catch {}
            XCTAssertEqual(fixture.requests.count, expected)
            XCTAssertEqual(store.source(id: source.id)?.connectionConfiguration, source.connectionConfiguration)
            await remote.disconnect()
        }
    }

    /// 删顶层的歌答 404、看顶层文件夹答 405：别的请求这时会改用 /dav，但那是另一个位置，说明不了刚才删的地方还在。
    /// 别的请求恰好在中间把地址改成了 /dav，也一样不算。
    func testADeletedSongIsNotConfirmedThroughTheRepairedAddress() async throws {
        for repairedMeanwhile in [false, true] {
            let (store, source, _) = try savedSource()
            let moved = MovedServer()
            let fixture = DirectoryQuotaFixture { request in
                if request.httpMethod == "DELETE" { return repairedMeanwhile ? nil : (404, [:], Data()) }
                return moved.toDAV && request.url?.path == "/proxy" ? (405, [:], Data()) : DirectoryQuotaFixture.listing(request)
            }
            defer { fixture.close() }
            let remote = try connector(source, .publicAddress, store, fixture)
            try await remote.connect()
            moved.toDAV = true
            let song = Song(id: "top", title: "Top", fileFormat: .flac, filePath: "/01.flac", sourceID: source.id, fileSize: 4)
            let deletion = Task { await SourceManager.performSourceFileDeletion(for: song, connector: remote, deleteSidecars: false, connectFirst: false) }
            if repairedMeanwhile {
                try await fixture.waitForRequests(2)
                _ = try await remote.listFiles(at: "/")
                fixture.releaseHeld(path: "/proxy/01.flac", status: 404)
            }
            let result = await deletion.value
            XCTAssertEqual(result.audioStatus, .failed, "repaired meanwhile: \(repairedMeanwhile)")
            XCTAssertEqual(fixture.requests.filter { $0.httpMethod == "DELETE" }.compactMap { $0.url?.path }, ["/proxy/01.flac"])
            XCTAssertEqual(store.source(id: source.id)?.connectionConfiguration?.publicEndpoint?.pathPrefix,
                           repairedMeanwhile ? "/proxy/dav" : "/proxy", "a deletion never rewrites the address")
            await remote.disconnect()
        }
    }

    func testAnEditDuringTheProbeSupersedesTheRepair() async throws {
        let (store, source, _) = try savedSource()
        let fixture = DirectoryQuotaFixture { request in
            request.url?.path == "/proxy" ? (405, [:], Data()) : nil
        }
        defer { fixture.close() }
        let remote = try connector(source, .publicAddress, store, fixture)
        let probe = Task { try await remote.connect() }
        try await fixture.waitForRequests(2)
        try store.updateDurably(source.id) { $0.connectionConfiguration?.publicEndpoint?.host = "new.invalid" }
        fixture.releaseHeld(path: "/proxy/dav")
        do {
            try await probe.value
            XCTFail("Superseded route was accepted")
        } catch is CancellationError {}
        let endpoint = try XCTUnwrap(store.source(id: source.id)?.connectionConfiguration?.publicEndpoint)
        XCTAssertEqual(endpoint.host, "new.invalid")
        XCTAssertEqual(endpoint.pathPrefix, "/proxy")
        await remote.disconnect()
    }
}

private final class MovedServer: @unchecked Sendable {
    private let lock = NSLock()
    private var moved = false
    var toDAV: Bool {
        get { lock.withLock { moved } }
        set { lock.withLock { moved = newValue } }
    }
}
