import Foundation
import Network
import PrimuseKit
import XCTest
@testable import Primuse

@MainActor
final class NonNASWiFiAnd115RegressionTests: XCTestCase {
    func testU115FetchRangeBacksOffOnCDN403AndFallsBackToPlainPrefixForCueReads() async throws {
        let downurlCalls = CloudTestCounter()
        let cdnCalls = CloudTestCounter()
        let sleeps = LockedDurations()
        let cueBytes = Data("PERFORMER \"ChaCha\"\nTITLE \"CD1\"\nFILE \"CD1.wav\" WAVE\n".utf8)

        let fixture = CloudHTTPFixture(responses: [], responder: { request, _ in
            guard let url = request.url else { return .init(status: 500) }
            if url.host == "proapi.115.com", url.path.hasSuffix("/ufile/downurl") {
                downurlCalls.increment()
                let attempt = downurlCalls.value
                let body = """
                {"state":true,"data":{"101":{"file_name":"CD1.cue","file_size":\(cueBytes.count),"pick_code":"pc_cue","url":{"url":"https://cdnfhnfile.115cdn.net/cd1-\(attempt).cue"}}}}
                """
                return .init(status: 200, body: Data(body.utf8))
            }
            if url.host == "cdnfhnfile.115cdn.net" {
                cdnCalls.increment()
                // 前两次带 Range 的请求均模拟 115 CDN 403 限流,第三次不带 Range 的小文件读取回 200。
                if request.value(forHTTPHeaderField: "Range") != nil {
                    return .init(status: 403, body: Data("Forbidden".utf8))
                }
                return .init(status: 200, body: cueBytes)
            }
            return .init(status: 404)
        })
        let session = fixture.session()
        let manager = CloudTokenManager(sourceID: fixture.id)
        defer {
            session.invalidateAndCancel()
            fixture.remove()
            _ = CloudTokenManager.deleteStoredCredentials(for: fixture.id)
        }
        let saved = await manager.saveTokens(
            .init(accessToken: "tok", refreshToken: "ref", expiresAt: Date().addingTimeInterval(3600))
        )
        XCTAssertTrue(saved)

        let connector = U115Source(
            sourceID: fixture.id,
            session: session,
            rangeSession: session,
            requests: CloudRequestScheduler(timing: CloudAdvancingClock().timing),
            sleep: { sleeps.append($0) }
        )
        let fetched = try await connector.fetchRange(path: "pc_cue", offset: 0, length: Int64(cueBytes.count))
        XCTAssertEqual(fetched, cueBytes)
        XCTAssertEqual(downurlCalls.value, 2)
        XCTAssertEqual(cdnCalls.value, 3)
        XCTAssertEqual(sleeps.values, [U115Source.cdnRetryBackoffSeconds])
    }

    func testU115DiagnosticDownloadProbeExposesCDN403WhenListingSucceeds() async throws {
        let fixture = CloudHTTPFixture(responses: [], responder: { request, _ in
            guard let url = request.url else { return .init(status: 500) }
            if url.host == "proapi.115.com", url.path.hasSuffix("/ufile/files") {
                let body = #"{"state":true,"count":1,"data":[{"fn":"Song.flac","fc":"1","fs":"4096","pc":"pc_song","fid":"202"}]}"#
                return .init(status: 200, body: Data(body.utf8))
            }
            if url.host == "proapi.115.com", url.path.hasSuffix("/ufile/downurl") {
                let body = #"{"state":true,"data":{"202":{"file_name":"Song.flac","file_size":4096,"pick_code":"pc_song","url":{"url":"https://cdnfhnfile.115cdn.net/song.flac"}}}}"#
                return .init(status: 200, body: Data(body.utf8))
            }
            if url.host == "cdnfhnfile.115cdn.net" {
                return .init(status: 403, body: Data("Forbidden".utf8))
            }
            return .init(status: 404)
        })
        let session = fixture.session()
        let manager = CloudTokenManager(sourceID: fixture.id)
        defer {
            session.invalidateAndCancel()
            fixture.remove()
            _ = CloudTokenManager.deleteStoredCredentials(for: fixture.id)
        }
        let saved = await manager.saveTokens(
            .init(accessToken: "tok", refreshToken: "ref", expiresAt: Date().addingTimeInterval(3600))
        )
        XCTAssertTrue(saved)

        XCTAssertTrue(SourceManager.diagnosticDownloadProbeTypes.contains(.pan115))
        let connector = U115Source(
            sourceID: fixture.id,
            session: session,
            rangeSession: session,
            requests: CloudRequestScheduler(timing: CloudAdvancingClock().timing),
            sleep: { _ in }
        )
        do {
            _ = try await connector.diagnosticDownloadProbe(roots: ["0"])
            XCTFail("Expected 115 diagnosticDownloadProbe to surface persistent 115cdn 403")
        } catch CloudDriveError.apiError(let code, _) {
            XCTAssertEqual(code, 403)
        }
    }

    func testTingReaderConnectorRevalidatesLiveSessionAfterNetworkPathChange() async throws {
        let attempts = CloudTestCounter()
        let onHomeLAN = LockedFlag(true)
        let transport = TingReaderRequestTransport(
            data: { request in
                attempts.increment()
                guard let url = request.url else { throw URLError(.badURL) }
                if !onHomeLAN.value {
                    // 非 NAS 所在的其它 Wi-Fi:虽然内网某个设备应答了 TCP,但并不是 TingReader 服务。
                    throw URLError(.cannotConnectToHost)
                }
                let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
                if url.path.hasSuffix("/api/auth/login") {
                    return (Data(#"{"token":"tok-home"}"#.utf8), response)
                }
                return (Data(#"{"libraries":[{"id":"lib-1","name":"有声书"}]}"#.utf8), response)
            },
            download: { _ in throw URLError(.unsupportedURL) }
        )
        let connector = TingReaderSource(
            sourceID: "tr-\(UUID().uuidString)",
            host: "192.168.50.10",
            port: 3000,
            useSSL: false,
            basePath: nil,
            username: "reader",
            password: "secret",
            transport: transport
        )

        try await connector.connect()
        let initialCount = attempts.value
        XCTAssertGreaterThan(initialCount, 0)

        // 同一网络代次下重复 connect 不重复发验证请求。
        try await connector.connect()
        XCTAssertEqual(attempts.value, initialCount)

        // 切到非 NAS 所在的 Wi-Fi:SourceConnectionRuntime 推进 routeGeneration 后必须重验而不是短路放行内网。
        onHomeLAN.set(false)
        await SourceConnectionRuntime.shared.observeNetworkPath(prefersLocalNetwork: true, pathChanged: true)
        do {
            try await connector.connect()
            XCTFail("Expected connect() on non-NAS Wi-Fi to revalidate and reject stale LAN session")
        } catch {
            XCTAssertGreaterThan(attempts.value, initialCount)
        }
    }

    func testLocalRouteRejectionProjectionClearsOnNetworkGenerationAdvanceOrLocalSuccess() {
        let projection = LocalRouteRejectionProjection()
        projection.recordLocalFailure(sourceID: "nas-1", networkGeneration: 7)
        XCTAssertTrue(projection.isRejected(sourceID: "nas-1", networkGeneration: 7))
        XCTAssertFalse(projection.isRejected(sourceID: "nas-1", networkGeneration: 8))
        projection.clear(sourceID: "nas-1")
        XCTAssertFalse(projection.isRejected(sourceID: "nas-1", networkGeneration: 7))
    }

    func testSourceListAutomaticallySwitchesDisplayedRouteAcrossNetworksWithoutCardTap() async throws {
        let lanListener = try LoopbackTCPAcceptServer()
        let wanListener = try LoopbackTCPAcceptServer()
        defer {
            lanListener.stop()
            wanListener.stop()
        }
        let lanPort = try await lanListener.start()
        let wanPort = try await wanListener.start()

        let lanReachable = LockedFlag(true)
        let source = MusicSource(
            id: "auto-switch-\(UUID().uuidString)",
            name: "Home Navidrome",
            type: .navidrome,
            connectionConfiguration: SourceConnectionConfiguration(
                localEndpoint: SourceConnectionEndpoint(host: "127.0.0.1", port: Int(lanPort), useSsl: false),
                publicEndpoint: SourceConnectionEndpoint(host: "127.0.0.1", port: Int(wanPort), useSsl: false),
                remoteAccessMode: .direct
            )
        )
        let manager = SourceManager(
            sourcesProvider: { [source] },
            connectorFactory: { projected in
                RouteSwitchStubConnector(
                    sourceID: projected.id,
                    isLocalCandidate: projected.port == Int(lanPort),
                    lanServiceReachable: lanReachable
                )
            }
        )

        // 1. 家中 Wi-Fi:音乐源列表自动探测并展示「内网直连」。
        await SourceConnectionRuntime.shared.observeNetworkPath(prefersLocalNetwork: true, pathChanged: true)
        await manager.refreshAdaptiveConnectionRoutesNow(sources: [source])
        XCTAssertEqual(manager.activeConnectionRoutes[source.id], .localAddress)
        XCTAssertEqual(LocalRouteRejectionProjection.displayedRoute(for: source, in: manager)?.kind, .localAddress)

        // 2. 切换到非 NAS Wi-Fi(即便 TCP 端口被同网段设备/代理应答,应用层校验不通过):
        //    无需点击卡片,自动重探并切换到「公网直连」。
        lanReachable.set(false)
        NetworkMonitor.shared.simulatePathGenerationBumpForTesting()
        // 网络刚变、重探尚未完成的那一帧,旧代次的 active 内网已不再冒充当前线路。
        XCTAssertNil(LocalRouteRejectionProjection.effectiveActiveRoute(
            manager.activeConnectionRoutes[source.id],
            for: source.id
        ))
        manager.clearActiveConnectionRoutesForNetworkChange()
        await SourceConnectionRuntime.shared.observeNetworkPath(prefersLocalNetwork: true, pathChanged: true)
        await manager.refreshAdaptiveConnectionRoutesNow(sources: [source])
        XCTAssertEqual(manager.activeConnectionRoutes[source.id], .publicAddress)
        XCTAssertEqual(LocalRouteRejectionProjection.displayedRoute(for: source, in: manager)?.kind, .publicAddress)

        // 3. 重新回到家中 NAS Wi-Fi:无需点击卡片,再次自动切回「内网直连」。
        lanReachable.set(true)
        NetworkMonitor.shared.simulatePathGenerationBumpForTesting()
        manager.clearActiveConnectionRoutesForNetworkChange()
        await SourceConnectionRuntime.shared.observeNetworkPath(prefersLocalNetwork: true, pathChanged: true)
        await manager.refreshAdaptiveConnectionRoutesNow(sources: [source])
        XCTAssertEqual(manager.activeConnectionRoutes[source.id], .localAddress)
        XCTAssertEqual(LocalRouteRejectionProjection.displayedRoute(for: source, in: manager)?.kind, .localAddress)
    }

    func testExternalSameSubnetWiFiCollisionFailsOverToPalveniConnectAndBacksOffLAN() async throws {
        let lanListener = try LoopbackTCPAcceptServer()
        let tunnelListener = try LoopbackTCPAcceptServer()
        defer {
            lanListener.stop()
            tunnelListener.stop()
        }
        let lanPort = try await lanListener.start()
        let tunnelPort = try await tunnelListener.start()

        let collisionErrors: [any Error] = [
            HTTPResponseFailure(statusCode: 404),
            HTTPResponseFailure(statusCode: 401),
            SourceError.authenticationFailed,
        ]
        for collisionError in collisionErrors {
            let runtime = SourceConnectionRuntime()
            await runtime.observeNetworkPath(prefersLocalNetwork: true, pathChanged: true)
            let sourceID = "same-subnet-palveni-\(UUID().uuidString)"
            let localConnector = SameSubnetCollisionStubConnector(
                sourceID: sourceID,
                connectError: collisionError
            )
            let tunnelConnector = SameSubnetCollisionStubConnector(sourceID: sourceID, connectError: nil)
            let observedRoutes = LockedRoutes()

            let router = SourceConnectionRouter(
                sourceID: sourceID,
                candidates: [
                    .init(
                        kind: .localAddress,
                        endpoint: SourceConnectionEndpoint(host: "127.0.0.1", port: Int(lanPort), useSsl: false),
                        connector: localConnector
                    ),
                    .init(
                        kind: .palveniConnect,
                        endpoint: nil,
                        connector: SameSubnetCollisionStubConnector(sourceID: sourceID, connectError: URLError(.badURL)),
                        resolve: {
                            XCTAssertGreaterThan(tunnelPort, 0)
                            return tunnelConnector
                        }
                    ),
                ],
                runtime: runtime
            ) { kind in
                observedRoutes.append(kind)
            }

            try await router.connect()
            XCTAssertEqual(observedRoutes.values, [.palveniConnect])
            let activeKind = await runtime.activeKind(for: sourceID)
            XCTAssertEqual(activeKind, .palveniConnect)
            let lanBackedOff = await runtime.isLocalRouteBackedOff(for: sourceID)
            XCTAssertTrue(lanBackedOff)
            XCTAssertTrue(LocalRouteRejectionProjection.shared.isRejected(sourceID: sourceID))
            let localAttempts = await localConnector.connectAttempts
            let tunnelAttempts = await tunnelConnector.connectAttempts
            XCTAssertEqual(localAttempts, 1)
            XCTAssertEqual(tunnelAttempts, 1)
        }
    }
}

private final class LockedRoutes: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [SourceConnectionCandidateKind?] = []
    func append(_ kind: SourceConnectionCandidateKind?) { lock.withLock { storage.append(kind) } }
    var values: [SourceConnectionCandidateKind?] { lock.withLock { storage } }
}

private actor SameSubnetCollisionStubConnector: MusicSourceConnector {
    let sourceID: String
    private let connectError: (any Error)?
    private(set) var connectAttempts = 0

    init(sourceID: String, connectError: (any Error)?) {
        self.sourceID = sourceID
        self.connectError = connectError
    }

    func connect() async throws {
        connectAttempts += 1
        if let connectError { throw connectError }
    }

    func disconnect() async {}
    func listFiles(at path: String) async throws -> [RemoteFileItem] { [] }
    func localURL(for path: String) async throws -> URL { throw SourceError.fileNotFound(path) }
    func streamData(for path: String) async throws -> AsyncThrowingStream<Data, Error> { .init { $0.finish() } }
    func scanAudioFiles(from path: String) async throws -> AsyncThrowingStream<RemoteFileItem, Error> { .init { $0.finish() } }
}

private actor RouteSwitchStubConnector: MusicSourceConnector {
    let sourceID: String
    private let isLocalCandidate: Bool
    private let lanServiceReachable: LockedFlag

    init(sourceID: String, isLocalCandidate: Bool, lanServiceReachable: LockedFlag) {
        self.sourceID = sourceID
        self.isLocalCandidate = isLocalCandidate
        self.lanServiceReachable = lanServiceReachable
    }

    func connect() async throws {
        if isLocalCandidate, !lanServiceReachable.value {
            throw URLError(.cannotConnectToHost)
        }
    }

    func disconnect() async {}
    func listFiles(at path: String) async throws -> [RemoteFileItem] { [] }
    func localURL(for path: String) async throws -> URL { throw SourceError.fileNotFound(path) }
    func streamData(for path: String) async throws -> AsyncThrowingStream<Data, Error> { .init { $0.finish() } }
    func scanAudioFiles(from path: String) async throws -> AsyncThrowingStream<RemoteFileItem, Error> { .init { $0.finish() } }
}

final class DLNAMediaServerTests: XCTestCase {
    func testIncompleteHeaderTimesOutAndNextRequestIsServed() async throws {
        let server = await DLNAMediaServer(headerTimeout: 0.25)
        let listener = try LoopbackTCPAcceptServer()
        defer { listener.stop() }
        let port = try await listener.start { connection in
            Task { @MainActor in server.handleConnection(connection) }
        }

        let client = NWConnection(host: .ipv4(.loopback), port: try XCTUnwrap(NWEndpoint.Port(rawValue: port)), using: .tcp)
        defer { client.cancel() }
        let closed = expectation(description: "Server closes the incomplete request without a response")
        let start = ContinuousClock.now
        client.start(queue: .global())
        client.send(content: Data("GET /missing HTTP/1.1\r\n".utf8), completion: .contentProcessed { error in
            XCTAssertNil(error)
        })
        client.receive(minimumIncompleteLength: 1, maximumLength: 1) { data, _, complete, error in
            XCTAssertNil(error)
            XCTAssertTrue(complete)
            XCTAssertTrue(data?.isEmpty ?? true)
            XCTAssertGreaterThanOrEqual(start.duration(to: .now), .milliseconds(200))
            closed.fulfill()
        }
        await fulfillment(of: [closed], timeout: 3)

        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/missing"))
        let (_, response) = try await URLSession.shared.data(for: URLRequest(url: url, timeoutInterval: 3))
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 404)
    }
}

/// 道理鱼把音频转到网盘直链:手机和 Mac 的分段读取、整首下载都跟得过去,登录信息只留在道理鱼。
final class DaoLiYuMediaRedirectTests: XCTestCase {
    func testDaoLiYuMediaRedirectsKeepTokenAtOrigin() async throws {
        let host = "daoliyu-\(UUID().uuidString.lowercased()).invalid"
        let relay = "relay-\(UUID().uuidString.lowercased()).invalid"
        let cdn = "cdn-\(UUID().uuidString.lowercased()).invalid"
        let content = Data("fLaC-0123456789abcdef".utf8)
        let cdnRejectsWith403 = LockedFlag(false)
        let apiRedirects = LockedFlag(false)

        let fixture = CloudHTTPFixture(responses: [], responder: { request, _ in
            guard let url = request.url, let requestHost = url.host else { return .init(status: 404) }
            if requestHost == host {
                if apiRedirects.value {
                    return .init(status: 302, headers: ["Location": "https://\(relay)/tracks"])
                }
                switch url.path {
                case "/api/auth/login":
                    return .init(
                        status: 200,
                        headers: ["Content-Type": "application/json"],
                        body: Data(#"{"token":"daoliyu-token"}"#.utf8)
                    )
                case "/api/tracks":
                    return .init(
                        status: 200,
                        headers: ["Content-Type": "application/json"],
                        body: Data(#"{"items":[],"total":0,"skip":0,"take":1}"#.utf8)
                    )
                default:
                    return .init(status: 302, headers: ["Location": "https://\(relay)/audio"])
                }
            }
            if requestHost == relay {
                return .init(status: 307, headers: ["Location": "https://\(cdn)/audio?signature=cdn-only"])
            }
            if requestHost == cdn {
                if cdnRejectsWith403.value {
                    return .init(status: 403)
                }
                if let rangeHeader = request.value(forHTTPHeaderField: "Range") {
                    let bounds = rangeHeader.replacingOccurrences(of: "bytes=", with: "").split(separator: "-")
                    guard bounds.count == 2,
                          let lower = Int(bounds[0]),
                          let upper = Int(bounds[1]),
                          lower >= 0, upper >= lower, upper < content.count else {
                        return .init(status: 416)
                    }
                    let slice = content.subdata(in: lower..<(upper + 1))
                    return .init(
                        status: 206,
                        headers: [
                            "Content-Type": "audio/flac",
                            "Content-Range": "bytes \(lower)-\(upper)/\(content.count)",
                            "Content-Length": String(slice.count),
                        ],
                        body: slice
                    )
                }
                return .init(
                    status: 200,
                    headers: [
                        "Content-Type": "audio/flac",
                        "Content-Length": String(content.count),
                    ],
                    body: content
                )
            }
            return .init(status: 404)
        })
        let fixtureSession = fixture.session()
        defer {
            fixtureSession.invalidateAndCancel()
            fixture.remove()
        }

        let source = DaoLiYuSource(
            sourceID: host, host: host, port: nil, useSSL: true, basePath: nil,
            username: "reader", password: "secret", sessionConfiguration: fixtureSession.configuration
        )
        let path = DaoLiYuAPIProtocol.trackPath(id: "trk_1", fileExtension: "flac")

        let first = try await source.fetchRange(path: path, offset: 0, length: 4)
        let seek = try await source.fetchRange(path: path, offset: 8, length: 4)
        XCTAssertEqual(first, content.subdata(in: 0..<4))
        XCTAssertEqual(seek, content.subdata(in: 8..<12))

        let local = try await source.localURL(for: path)
        defer { try? FileManager.default.removeItem(at: local) }
        XCTAssertEqual(try Data(contentsOf: local), content)

        let originDownloads = fixture.requests.filter {
            $0.url?.host == host && $0.url?.path == "/api/tracks/trk_1/download"
        }
        XCTAssertEqual(originDownloads.count, 3)
        XCTAssertTrue(originDownloads.allSatisfy {
            $0.value(forHTTPHeaderField: "Authorization") == "Bearer daoliyu-token"
        })

        for destination in [relay, cdn] {
            let hops = fixture.requests.filter { $0.url?.host == destination }
            XCTAssertFalse(hops.isEmpty)
            for request in hops {
                XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
                XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
                XCTAssertFalse(request.httpShouldHandleCookies)
                XCTAssertEqual(request.value(forHTTPHeaderField: "User-Agent"), "Primuse/1.0")
            }
        }
        let cdnRangeRequests = fixture.requests.filter {
            $0.url?.host == cdn && $0.value(forHTTPHeaderField: "Range") != nil
        }
        XCTAssertEqual(cdnRangeRequests.map { $0.value(forHTTPHeaderField: "Range") }, ["bytes=0-3", "bytes=8-11"])
        XCTAssertEqual(cdnRangeRequests.map { $0.value(forHTTPHeaderField: "Accept-Encoding") }, ["identity", "identity"])

        // 外部 CDN 返回 403 时按媒体跳转策略重试一次后报错，不触发道理鱼重新登录。
        let cdnCountBefore403 = fixture.requests.filter { $0.url?.host == cdn }.count
        cdnRejectsWith403.set(true)
        do {
            _ = try await source.fetchRange(path: path, offset: 0, length: 4)
            XCTFail("Expected CDN 403 to surface without clearing the DaoLiYu login token")
        } catch DaoLiYuServiceError.badServerResponse(403) {}
        XCTAssertEqual(
            fixture.requests.filter { $0.url?.host == cdn }.count - cdnCountBefore403,
            HTTPMediaRedirectRetryPolicy.maximumAttempts
        )
        XCTAssertEqual(
            fixture.requests.filter { $0.url?.host == host && $0.url?.path == "/api/auth/login" }.count,
            1
        )

        // 目录 API 仍留在 .sameEndpoint，不跟随跨源 302。
        let relayCountBeforeAPI = fixture.requests.filter { $0.url?.host == relay }.count
        apiRedirects.set(true)
        do {
            _ = try await source.fetchServerCatalogScanStatus(changedSince: nil)
            XCTFail("The catalogue API must not follow a media redirect")
        } catch DaoLiYuServiceError.badServerResponse(302) {}
        XCTAssertEqual(fixture.requests.filter { $0.url?.host == relay }.count, relayCountBeforeAPI)
        await source.disconnect()
    }
}

private final class LoopbackTCPAcceptServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "com.primuse.tests.loopback-tcp")

    init() throws {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        self.listener = try NWListener(using: params)
    }

    func start(accept: (@Sendable (NWConnection) -> Void)? = nil) async throws -> UInt16 {
        try await withCheckedThrowingContinuation { continuation in
            let settled = LockedFlag(false)
            listener.newConnectionHandler = accept ?? { [queue] connection in
                connection.start(queue: queue)
            }
            listener.stateUpdateHandler = { [weak listener] state in
                switch state {
                case .ready:
                    guard !settled.value else { return }
                    settled.set(true)
                    if let port = listener?.port?.rawValue, port > 0 {
                        continuation.resume(returning: port)
                    } else {
                        continuation.resume(throwing: URLError(.cannotConnectToHost))
                    }
                case .failed(let error):
                    guard !settled.value else { return }
                    settled.set(true)
                    continuation.resume(throwing: error)
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }
    }

    func stop() {
        listener.cancel()
    }
}

private final class LockedDurations: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [TimeInterval] = []
    func append(_ interval: TimeInterval) { lock.withLock { storage.append(interval) } }
    var values: [TimeInterval] { lock.withLock { storage } }
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Bool
    init(_ initial: Bool) { self.storage = initial }
    var value: Bool { lock.withLock { storage } }
    func set(_ newValue: Bool) { lock.withLock { storage = newValue } }
}
