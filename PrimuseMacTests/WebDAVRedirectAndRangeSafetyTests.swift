#if os(macOS)
import CryptoKit
import Foundation
import Network
import PrimuseKit
import XCTest
@testable import Primuse

final class WebDAVRedirectAndRangeSafetyTests: XCTestCase {
    override func tearDown() async throws {
        Wave5WebDAVURLProtocol.reset()
        try await super.tearDown()
    }

    // MARK: - WDV-P0-1 & WDV-P1-1: Multistatus propstat safety, nested href & path policy

    func testWebDAVMultistatusRejectsFailedPropstatsAndIgnoresNestedPropHref() throws {
        let xml = Data("""
        <?xml version="1.0" encoding="utf-8"?>
        <D:multistatus xmlns:D="DAV:">
          <D:response><D:href>/dav/Rock/</D:href>
            <D:propstat><D:prop><D:resourcetype><D:collection/></D:resourcetype><D:lockdiscovery><D:activelock><D:owner><D:href>mailto:admin@example.com</D:href></D:owner></D:activelock></D:lockdiscovery></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat>
            <D:propstat><D:prop><D:getcontentlength/></D:prop><D:status>HTTP/1.1 404 Not Found</D:status></D:propstat>
          </D:response>
          <D:response><D:href>/dav/Rock/Locked.flac</D:href><D:propstat><D:prop><D:getcontentlength/></D:prop><D:status>HTTP/1.1 403 Forbidden</D:status></D:propstat></D:response>
          <D:response><D:href>/dav/Rock/Vanished.flac</D:href><D:propstat><D:prop><D:getcontentlength/></D:prop><D:status>HTTP/1.1 404 Not Found</D:status></D:propstat></D:response>
        </D:multistatus>
        """.utf8)

        let result = try WebDAVMultistatusParser.parseResult(xml)
        XCTAssertEqual(result.entries.map(\.href), ["/dav/Rock/"])
        XCTAssertTrue(result.entries.first?.isDirectory == true)
        XCTAssertEqual(result.failedEntries.map(\.href), ["/dav/Rock/Locked.flac", "/dav/Rock/Vanished.flac"])
        XCTAssertTrue(result.failedEntries[0].isNonAuthoritativeDirectoryFailure)
        XCTAssertFalse(result.failedEntries[1].isNonAuthoritativeDirectoryFailure)
    }

    func testWebDAVTargetDirectory503AndChild403PropstatThrowInsteadOfReturningEmptyList() async throws {
        let host = "propstat-\(UUID().uuidString.lowercased()).test"
        let rootOK = """
        <?xml version="1.0" encoding="utf-8"?>
        <D:multistatus xmlns:D="DAV:"><D:response><D:href>/dav/</D:href>
        <D:propstat><D:prop><D:resourcetype><D:collection/></D:resourcetype></D:prop>
        <D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response></D:multistatus>
        """
        let target503 = """
        <?xml version="1.0" encoding="utf-8"?>
        <D:multistatus xmlns:D="DAV:"><D:response><D:href>/dav/Mount/</D:href>
        <D:propstat><D:prop><D:resourcetype/></D:prop>
        <D:status>HTTP/1.1 503 Service Unavailable</D:status></D:propstat></D:response></D:multistatus>
        """
        let child403 = """
        <?xml version="1.0" encoding="utf-8"?>
        <D:multistatus xmlns:D="DAV:">
          <D:response><D:href>./</D:href><D:propstat><D:prop><D:resourcetype><D:collection/></D:resourcetype></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>
          <D:response><D:href>Secret.flac</D:href><D:propstat><D:prop><D:getcontentlength/></D:prop><D:status>HTTP/1.1 403 Forbidden</D:status></D:propstat></D:response>
        </D:multistatus>
        """
        let relativeOK = """
        <?xml version="1.0" encoding="utf-8"?>
        <D:multistatus xmlns:D="DAV:">
          <D:response><D:href>./</D:href><D:propstat><D:prop><D:resourcetype><D:collection/></D:resourcetype></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>
          <D:response><D:href>50%2550.flac</D:href><D:propstat><D:prop><D:getcontentlength>128</D:getcontentlength></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>
        </D:multistatus>
        """
        Wave5WebDAVURLProtocol.register(host: host) { req in
            switch req.url?.path {
            case "/dav/Mount/", "/dav/Mount": return (207, ["Content-Type": "application/xml"], Data(target503.utf8))
            case "/dav/Partial/", "/dav/Partial": return (207, ["Content-Type": "application/xml"], Data(child403.utf8))
            case "/dav/Rock/", "/dav/Rock": return (207, ["Content-Type": "application/xml"], Data(relativeOK.utf8))
            default: return (207, ["Content-Type": "application/xml"], Data(rootOK.utf8))
            }
        }
        let source = makeMockWebDAVSource(host: host)
        defer { Task { await source.disconnect() } }
        try await source.connect()

        do {
            _ = try await source.listFiles(at: "/Mount")
            XCTFail("503 propstat on directory must throw")
        } catch SourceError.connectionFailed {}

        do {
            _ = try await source.listFiles(at: "/Partial")
            XCTFail("403 child propstat must mark listing non-authoritative")
        } catch SourceError.connectionFailed {}

        let rockItems = try await source.listFiles(at: "/Rock")
        XCTAssertEqual(rockItems.map(\.path), ["/Rock/50%50.flac"])
    }

    func testWebDAVPathPolicyPreservesLiteralPercentRawHashQuestionAndRequestDirectory() throws {
        let baseURL = try XCTUnwrap(URL(string: "https://dav.example.com/dav/"))
        let dirURL = try XCTUnwrap(URL(string: "https://dav.example.com/dav/Albums/Rock/"))
        let policy = WebDAVPathPolicy(basePath: baseURL.path)

        XCTAssertEqual(policy.sourcePath(forHref: "/dav/50%2550.flac", baseURL: baseURL), "/50%50.flac")
        XCTAssertEqual(policy.sourcePath(forHref: "/dav/100%2520Pure.flac", baseURL: baseURL), "/100%20Pure.flac")
        XCTAssertEqual(policy.sourcePath(forHref: "/dav/[24-96]%20Live/01.flac", baseURL: baseURL), "/[24-96] Live/01.flac")
        XCTAssertEqual(policy.sourcePath(forHref: "/dav/Track #1?Live.flac", baseURL: baseURL), "/Track #1?Live.flac")
        XCTAssertEqual(policy.sourcePath(forHref: "http://192.168.1.9:5005/dav/C# Minor.flac", baseURL: baseURL), "/C# Minor.flac")
        XCTAssertEqual(policy.sourcePath(forHref: "./", baseURL: baseURL, requestURL: dirURL), "/Albums/Rock")
        XCTAssertEqual(policy.sourcePath(forHref: "Song.flac", baseURL: baseURL, requestURL: dirURL), "/Albums/Rock/Song.flac")
    }

    // MARK: - DEC-NEW-P0-2 (WebDAV): Reject non-media & non-audio HTTP-200 bodies before caching

    func testWebDAVLocalURLAndOpenListSTRMRejectHTMLJSONAndPlainTextErrorPayloads() async throws {
        let host = "cacheguard-\(UUID().uuidString.lowercased()).test"
        let rootOK = """
        <?xml version="1.0" encoding="utf-8"?>
        <D:multistatus xmlns:D="DAV:"><D:response><D:href>/dav/</D:href>
        <D:propstat><D:prop><D:resourcetype><D:collection/></D:resourcetype></D:prop>
        <D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response></D:multistatus>
        """
        Wave5WebDAVURLProtocol.register(host: host) { req in
            switch req.url?.path {
            case "/dav/html.flac": return (200, ["Content-Type": "application/octet-stream"], Data("<html>Login</html>".utf8))
            case "/dav/text.flac", "/d/text": return (200, ["Content-Type": "audio/flac"], Data("Unauthorized token expired".utf8))
            case "/dav/valid.flac", "/d/valid": return (200, ["Content-Type": "audio/flac"], Data("fLaC\u{00}\u{00}\u{00}\u{22}valid-stream".utf8))
            default: return (207, ["Content-Type": "application/xml"], Data(rootOK.utf8))
            }
        }
        let source = makeMockWebDAVSource(host: host)
        defer { Task { await source.disconnect() } }
        try await source.connect()

        for badPath in ["/html.flac", "/text.flac"] {
            do {
                _ = try await source.localURL(for: badPath)
                XCTFail("Expected non-audio rejection for \(badPath)")
            } catch SourceError.connectionFailed {}
        }
        do {
            _ = try await source.localOpenListSTRMURL(for: "/d/text")
            XCTFail("Expected non-audio rejection for OpenList STRM")
        } catch SourceError.connectionFailed {}

        let validURL = try await source.localURL(for: "/valid.flac")
        XCTAssertTrue(try Data(contentsOf: validURL).starts(with: Data("fLaC".utf8)))
        let validSTRM = try await source.localOpenListSTRMURL(for: "/d/valid")
        XCTAssertTrue(try Data(contentsOf: validSTRM).starts(with: Data("fLaC".utf8)))
    }

    // MARK: - WDV-P1-2, WDV-P1-3, WDV-P2-2: Same-origin presigned auth strip, idle timeout & gate

    func testSameOriginPresignedRedirectStripsAuthorizationWhileKeepingRegularSameOriginAuth() throws {
        let origin = try XCTUnwrap(URL(string: "https://nas.example.com/dav/01.flac"))
        var request = URLRequest(url: origin)
        request.httpMethod = "GET"
        request.setValue("Basic c2VjcmV0", forHTTPHeaderField: "Authorization")

        let presigned = try XCTUnwrap(HTTPURLResponse(
            url: origin, statusCode: 302, httpVersion: "HTTP/1.1",
            headerFields: ["Location": "/minio/music/01.flac?X-Amz-Credential=ak&X-Amz-Signature=deadbeef"]
        ))
        let stripped = try XCTUnwrap(HTTPMediaRedirectRequestPolicy.redirectedRequest(from: request, response: presigned))
        XCTAssertNil(stripped.value(forHTTPHeaderField: "Authorization"))

        let plain = try XCTUnwrap(HTTPURLResponse(
            url: origin, statusCode: 302, httpVersion: "HTTP/1.1",
            headerFields: ["Location": "/dav/canonical/01.flac"]
        ))
        let kept = try XCTUnwrap(HTTPMediaRedirectRequestPolicy.redirectedRequest(from: request, response: plain))
        XCTAssertEqual(kept.value(forHTTPHeaderField: "Authorization"), "Basic c2VjcmV0")
    }

    func testPlainHTTPDownloadUsesChunkIdleTimeoutInsteadOfTotalWallClockKill() async throws {
        let chunk = Data(repeating: 0x5A, count: 4096)
        let streamingServer = try Wave5LocalTCPServer { connection, queue in
            let header = Data("HTTP/1.1 200 OK\r\nContent-Length: \(chunk.count * 3)\r\n\r\n".utf8)
            connection.send(content: header, completion: .contentProcessed { _ in
                for index in 0..<3 {
                    queue.asyncAfter(deadline: .now() + .milliseconds(110 * (index + 1))) {
                        let isLast = index == 2
                        connection.send(content: chunk, isComplete: isLast, completion: .contentProcessed { _ in
                            if isLast { connection.cancel() }
                        })
                    }
                }
            })
        }
        let port = try await streamingServer.start()
        defer { streamingServer.stop() }

        var request = URLRequest(url: try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/track.flac")))
        request.timeoutInterval = 0.24 // Total stream ~330ms > 240ms, per-chunk gap 110ms < 240ms.
        let (fileURL, _) = try await PlainHTTPClient.download(for: request)
        defer { try? FileManager.default.removeItem(at: fileURL) }
        XCTAssertEqual(try Data(contentsOf: fileURL).count, chunk.count * 3)
    }

    // MARK: - WDV-P1-5 & WDV-P2-1: Bounded 200 OK range handling & memoized range capability

    func testCloudDriveRangeRequestAcceptsBounded200AtStartAndRejectsOversizeOrMidOffset() async throws {
        let cuePayload = Data("PERFORMER \"Artist\"\nFILE \"01.flac\" WAVE\n".utf8)
        let host = "cloud200-\(UUID().uuidString.lowercased()).test"
        Wave5WebDAVURLProtocol.register(host: host) { _ in
            (200, ["Content-Type": "text/plain"], cuePayload)
        }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [Wave5WebDAVURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        let helper = CloudDriveHelper(sourceID: UUID().uuidString)
        let url = try XCTUnwrap(URL(string: "https://\(host)/disc.cue"))
        let accepted = try await helper.rangeRequest(url: url, offset: 0, length: 2048, session: session)
        XCTAssertEqual(accepted, cuePayload)
        do { _ = try await helper.rangeRequest(url: url, offset: 0, length: 8, session: session); XCTFail("Oversize 200 OK must fail") }
        catch CloudDriveError.apiError(let status, _) { XCTAssertEqual(status, 200) }
        do { _ = try await helper.rangeRequest(url: url, offset: 16, length: 2048, session: session); XCTFail("Mid-offset 200 OK must fail") }
        catch CloudDriveError.apiError(let status, _) { XCTAssertEqual(status, 200) }

        let openListHost = "openlist200-\(UUID().uuidString.lowercased()).test"
        let fullFlac = Data("fLaC".utf8) + Data(repeating: 0x44, count: 120)
        let openListListing = """
        {"code":200,"message":"success","data":{"content":[
        {"name":"Album.cue","size":\(cuePayload.count),"is_dir":false,"modified":"2024-05-01T12:00:00Z","sign":"","thumb":"","type":0},
        {"name":"01.flac","size":\(fullFlac.count),"is_dir":false,"modified":"2024-05-01T12:00:00Z","sign":"","thumb":"","type":3}
        ],"total":2,"readme":"","header":"","write":false,"provider":"Local"}}
        """
        Wave5WebDAVURLProtocol.register(host: openListHost) { req in
            switch req.url?.path {
            case "/api/public/settings": return (200, ["Content-Type": "application/json"], Data(#"{"code":200,"message":"success","data":{"version":"v4.0.0"}}"#.utf8))
            case "/api/me": return (200, ["Content-Type": "application/json"], Data(#"{"code":200,"message":"success","data":{"id":1,"username":"guest","base_path":"/","role":1,"disabled":false,"permission":1,"otp":false}}"#.utf8))
            case "/api/fs/list": return (200, ["Content-Type": "application/json"], Data(openListListing.utf8))
            case "/d/Album.cue": return (200, ["Content-Type": "text/plain"], cuePayload)
            default: return (200, ["Content-Type": "audio/flac"], fullFlac)
            }
        }
        let openList = OpenListSource(sourceID: "ol-\(openListHost)", host: openListHost, port: 443, useSsl: true, basePath: nil, username: "", password: "", sessionConfiguration: config)
        defer { Task { await openList.disconnect() } }
        let olCue = try await openList.fetchRange(path: "/Album.cue", offset: 0, length: 2048)
        XCTAssertEqual(olCue, cuePayload)
        let olPrefix = try await openList.fetchMetadataRange(path: "/01.flac", offset: 0, length: 16, intent: .bulkBounded)
        XCTAssertEqual(olPrefix, fullFlac.prefix(16))
        do { _ = try await openList.fetchMetadataRange(path: "/01.flac", offset: -16, length: 16, intent: .bulkBounded); XCTFail("Suffix on 200 OK must throw") }
        catch MetadataRangeReadError.suffixRangeUnsupported {}
    }

    func testWebDAVMetadataRange200MemoizesRangeUnsupportedAndSkipsRepeatedRestreams() async throws {
        let host = "meta200-\(UUID().uuidString.lowercased()).test"
        let rootOK = """
        <?xml version="1.0" encoding="utf-8"?>
        <D:multistatus xmlns:D="DAV:"><D:response><D:href>/dav/</D:href>
        <D:propstat><D:prop><D:resourcetype><D:collection/></D:resourcetype></D:prop>
        <D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response></D:multistatus>
        """
        let fullAudio = Data("fLaC".utf8) + Data(repeating: 0x33, count: 512)
        nonisolated(unsafe) var getCount = 0
        Wave5WebDAVURLProtocol.register(host: host) { req in
            if req.httpMethod == "GET" {
                getCount += 1
                return (200, ["Content-Type": "audio/flac"], fullAudio)
            }
            return (207, ["Content-Type": "application/xml"], Data(rootOK.utf8))
        }
        let source = makeMockWebDAVSource(host: host)
        defer { Task { await source.disconnect() } }
        try await source.connect()

        let head = try await source.fetchMetadataRange(path: "/a.flac", offset: 0, length: 32, intent: .bulkBounded)
        XCTAssertEqual(head, fullAudio.prefix(32))
        XCTAssertEqual(getCount, 1)

        do {
            _ = try await source.fetchMetadataRange(path: "/a.flac", offset: 32, length: 64, intent: .bulkBounded)
            XCTFail("Expansion offset > 0 on range-ignoring endpoint must stop immediately")
        } catch MetadataRangeReadError.suffixRangeUnsupported {}
        do {
            _ = try await source.fetchMetadataRange(path: "/a.flac", offset: -32, length: 32, intent: .bulkBounded)
            XCTFail("Suffix probe on range-ignoring endpoint must stop immediately")
        } catch MetadataRangeReadError.suffixRangeUnsupported {}
        XCTAssertEqual(getCount, 1, "Must not issue redundant GETs after first 200 OK")
    }

    // MARK: - WDV-P1-9, DEC-NEW-P1-6 & WDV-P2-5: Digest auth, 80->443 upgrade & SSL grace expiry

    func testCredentialChallengeAllowsSameHost80To443UpgradeAndWebDAVNegotiatesDigestAuth() async throws {
        let http80 = try XCTUnwrap(NetworkEndpointIdentity(scheme: "http", host: "nas.local", port: 80))
        let https443 = try XCTUnwrap(NetworkEndpointIdentity(scheme: "https", host: "nas.local", port: 443))
        let https8443 = try XCTUnwrap(NetworkEndpointIdentity(scheme: "https", host: "nas.local", port: 8443))
        let evil443 = try XCTUnwrap(NetworkEndpointIdentity(scheme: "https", host: "evil.local", port: 443))

        XCTAssertTrue(NetworkCredentialPolicy.allowsCredentialChallenge(from: http80, to: http80))
        XCTAssertTrue(NetworkCredentialPolicy.allowsCredentialChallenge(from: http80, to: https443))
        XCTAssertFalse(NetworkCredentialPolicy.allowsCredentialChallenge(from: https443, to: http80))
        XCTAssertFalse(NetworkCredentialPolicy.allowsCredentialChallenge(from: http80, to: https8443))
        XCTAssertFalse(NetworkCredentialPolicy.allowsCredentialChallenge(from: http80, to: evil443))

        let host = "digest-\(UUID().uuidString.lowercased()).test"
        let rootOK = """
        <?xml version="1.0" encoding="utf-8"?>
        <D:multistatus xmlns:D="DAV:">
          <D:response><D:href>/dav/</D:href><D:propstat><D:prop><D:resourcetype><D:collection/></D:resourcetype></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>
          <D:response><D:href>/dav/01.flac</D:href><D:propstat><D:prop><D:getcontentlength>32</D:getcontentlength></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>
        </D:multistatus>
        """
        nonisolated(unsafe) var authHeaders: [String] = []
        Wave5WebDAVURLProtocol.register(host: host) { req in
            let auth = req.value(forHTTPHeaderField: "Authorization") ?? ""
            authHeaders.append(auth)
            guard auth.hasPrefix("Digest "),
                  auth.contains("username=\"alice\""),
                  auth.contains("algorithm=SHA-256"),
                  auth.contains("qop=auth") else {
                return (401, ["WWW-Authenticate": "Digest realm=\"NAS\", nonce=\"nonce-1\", qop=\"auth\", algorithm=SHA-256"], Data())
            }
            if req.httpMethod == "GET" {
                return (200, ["Content-Type": "audio/flac"], Data("fLaC-digest-authenticated-audio!".utf8))
            }
            return (207, ["Content-Type": "application/xml"], Data(rootOK.utf8))
        }

        let source = makeMockWebDAVSource(host: host, username: "alice", password: "secret")
        defer { Task { await source.disconnect() } }
        try await source.connect()
        let prefersDigest = await source.prefersDigestAuth
        XCTAssertTrue(prefersDigest)

        let items = try await source.listFiles(at: "/")
        XCTAssertEqual(items.map(\.path), ["/01.flac"])
        let local = try await source.localURL(for: "/01.flac")
        XCTAssertTrue(try Data(contentsOf: local).starts(with: Data("fLaC".utf8)))
        XCTAssertTrue(authHeaders.dropFirst().allSatisfy { $0.hasPrefix("Digest ") }, "Subsequent requests must omit Basic")
    }

    @MainActor
    func testSSLTrustStoreCertificatePromptGraceTimerFailsClosedWithoutHanging() async throws {
        let store = SSLTrustStore.shared
        let previousOverride = SSLTrustStore.interactiveTrustPromptsOverrideForTesting
        let previousGrace = SSLTrustStore.certificatePromptGraceDuration
        SSLTrustStore.interactiveTrustPromptsOverrideForTesting = true
        SSLTrustStore.certificatePromptGraceDuration = 0.05
        defer {
            SSLTrustStore.interactiveTrustPromptsOverrideForTesting = previousOverride
            SSLTrustStore.certificatePromptGraceDuration = previousGrace
        }

        let domain = "https://headless-\(UUID().uuidString.lowercased()).local:8443"
        let approved = await store.requestTrustForChangedCertificate(domain: domain, certificateInfo: nil)
        XCTAssertFalse(approved)
        XCTAssertFalse(store.isAwaitingTransportDecision)
    }

    private func makeMockWebDAVSource(host: String, username: String = "user", password: String = "pass") -> WebDAVSource {
        WebDAVSource(
            sourceID: "w5-\(host)", host: host, port: 443, useSsl: true, basePath: "/dav",
            username: username, password: password,
            sessionConfiguration: {
                let config = URLSessionConfiguration.ephemeral
                config.protocolClasses = [Wave5WebDAVURLProtocol.self]
                return config
            }
        )
    }
}

private final class Wave5WebDAVURLProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) -> (Int, [String: String], Data)
    private static let lock = NSLock()
    nonisolated(unsafe) private static var handlers: [String: Handler] = [:]
    static func register(host: String, handler: @escaping Handler) { lock.withLock { handlers[host.lowercased()] = handler } }
    static func reset() { lock.withLock { handlers.removeAll() } }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let host = url.host?.lowercased(),
              let handler = Self.lock.withLock({ Self.handlers[host] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost)); return
        }
        let (status, headers, body) = handler(request)
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !body.isEmpty { client?.urlProtocol(self, didLoad: body) }
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

private final class Wave5LocalTCPServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "Wave5LocalTCPServer.\(UUID().uuidString)")
    private let responder: @Sendable (NWConnection, DispatchQueue) -> Void
    init(responder: @escaping @Sendable (NWConnection, DispatchQueue) -> Void) throws {
        self.listener = try NWListener(using: .tcp, on: .any); self.responder = responder
    }
    func start() async throws -> UInt16 {
        let responder = self.responder; let queue = self.queue
        listener.newConnectionHandler = { connection in
            connection.start(queue: queue)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { _, _, _, _ in responder(connection, queue) }
        }
        return try await withCheckedThrowingContinuation { continuation in
            final class Once: @unchecked Sendable { var done = false }
            let once = Once()
            listener.stateUpdateHandler = { [weak listener] state in
                guard !once.done else { return }
                if case .ready = state, let port = listener?.port?.rawValue { once.done = true; continuation.resume(returning: port) }
                else if case .failed(let error) = state { once.done = true; continuation.resume(throwing: error) }
            }
            listener.start(queue: queue)
        }
    }
    func stop() { listener.cancel() }
}
#endif
