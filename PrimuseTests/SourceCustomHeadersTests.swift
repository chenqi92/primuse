import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// 自定义请求头的应用侧测试。所有头值都是固定的假值,断言只看有没有、等不等。
@MainActor
final class SourceCustomHeadersTests: XCTestCase {
    private let idName = "CF-Access-Client-Id"
    private let idValue = "fake-id-0001"
    private let secretName = "CF-Access-Client-Secret"
    private let secretValue = "fake-secret-0001"
    private var registeredSourceIDs: [String] = []

    private let memory = InMemoryHeaderBackend()
    private var originalBackend = SourceCustomHeaderCredentialStore.backend

    override func setUp() async throws {
        try await super.setUp()
        originalBackend = SourceCustomHeaderCredentialStore.backend
        SourceCustomHeaderCredentialStore.backend = memory.backend
    }

    override func tearDown() async throws {
        for id in registeredSourceIDs {
            SourceCustomHeaderStore.shared.unregister(sourceID: id)
            SourceCustomHeaderCredentialStore.delete(sourceID: id)
        }
        registeredSourceIDs = []
        SourceCustomHeaderCredentialStore.backend = originalBackend
        try await super.tearDown()
    }

    private var headers: [SourceCustomHeader] {
        [SourceCustomHeader(name: idName, value: idValue), SourceCustomHeader(name: secretName, value: secretValue)]
    }

    private func makeHost() -> String { "hdr-\(UUID().uuidString.lowercased()).invalid" }

    private func register(_ sourceID: String, host: String) {
        registeredSourceIDs.append(sourceID)
        SourceCustomHeaderStore.shared.register(
            sourceID: sourceID,
            origins: [NetworkEndpointIdentity(scheme: "https", host: host)!],
            headers: headers
        )
    }

    private func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CustomHeaderRecordingProtocol.self]
        return URLSession(configuration: configuration)
    }

    private func makeSource(host: String, session: URLSession, sourceID: String) -> SubsonicSource {
        SubsonicSource(
            sourceID: sourceID, sourceType: .navidrome, host: host, port: nil, useSsl: true,
            basePath: nil, username: "qa-user", password: "qa-password", session: session
        )
    }

    // MARK: 连接器请求

    func testOwnOriginRequestsCarryHeadersAndAThirdPartyArtistImageDoesNot() async throws {
        let host = makeHost()
        let thirdParty = makeHost()
        CustomHeaderRecordingProtocol.configure(host: host, thirdPartyHost: thirdParty)
        let sourceID = "hdr-source-\(UUID().uuidString)"
        register(sourceID, host: host)
        let session = makeSession()
        defer { session.invalidateAndCancel() }
        let source = makeSource(host: host, session: session, sourceID: sourceID)

        try await source.connect()
        let bytes = try await source.fetchRange(path: "/songs/track.a-42.flac", offset: 0, length: 4)
        XCTAssertEqual(bytes, Data("fLaC".utf8))
        let coverReference = try await source.imageURL(for: "subsonic-cover/cover-42")
        let coverURL = try XCTUnwrap(coverReference)
        _ = try await TrustedHTTPTransport.data(for: URLRequest(url: coverURL), session: session)
        _ = try await source.fetchArtworkData(for: "subsonic-artist/AR1", maximumBytes: 1_000_000, purpose: .thumbnail)

        let own = CustomHeaderRecordingProtocol.requests(host: host)
        for path in ["/rest/ping.view", "/rest/stream.view", "/rest/getCoverArt.view", "/rest/getArtist.view"] {
            let request = try XCTUnwrap(own.first { $0.url?.path == path }, path)
            XCTAssertEqual(request.value(forHTTPHeaderField: idName), idValue, path)
            XCTAssertEqual(request.value(forHTTPHeaderField: secretName), secretValue, path)
        }
        XCTAssertEqual(
            own.first { $0.url?.path == "/rest/stream.view" }?.value(forHTTPHeaderField: "Range"), "bytes=0-3"
        )
        let foreign = CustomHeaderRecordingProtocol.requests(host: thirdParty)
        XCTAssertFalse(foreign.isEmpty, "the server-supplied image URL must actually be fetched")
        for request in foreign {
            XCTAssertNil(request.value(forHTTPHeaderField: idName))
            XCTAssertNil(request.value(forHTTPHeaderField: secretName))
        }
        await source.disconnect()
    }

    func testHTTPRangeFetcherForARegisteredOriginSendsTheHeaders() async throws {
        let host = makeHost()
        CustomHeaderRecordingProtocol.configure(host: host, thirdPartyHost: nil)
        register("hdr-range-\(UUID().uuidString)", host: host)
        let session = makeSession()
        defer { session.invalidateAndCancel() }
        let fetcher = HTTPRangeFetcher(
            url: URL(string: "https://\(host)/rest/stream.view?id=1")!, totalLength: 100, session: session
        )
        let data = try await fetcher.fetch(offset: 0, length: 4)
        XCTAssertEqual(data, Data("fLaC".utf8))
        let request = try XCTUnwrap(CustomHeaderRecordingProtocol.requests(host: host).first)
        XCTAssertEqual(request.value(forHTTPHeaderField: idName), idValue)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Range"), "bytes=0-3")
    }

    func testCrossHostMediaRedirectHopCarriesNoHeaderAndSameEndpointHopKeepsThem() async throws {
        let host = makeHost()
        let cdn = makeHost()
        CustomHeaderRecordingProtocol.configure(host: host, thirdPartyHost: cdn)
        register("hdr-redirect-\(UUID().uuidString)", host: host)
        let session = makeSession()
        defer { session.invalidateAndCancel() }

        var toCDN = URLRequest(url: URL(string: "https://\(host)/redirect-cross?to=\(cdn)")!)
        toCDN.setValue(idValue, forHTTPHeaderField: idName)
        _ = try await TrustedHTTPTransport.mediaData(for: toCDN, session: session)
        let cdnRequests = CustomHeaderRecordingProtocol.requests(host: cdn)
        XCTAssertFalse(cdnRequests.isEmpty)
        XCTAssertNil(cdnRequests.first?.value(forHTTPHeaderField: idName))

        _ = try await TrustedHTTPTransport.mediaData(
            for: URLRequest(url: URL(string: "https://\(host)/redirect-same")!), session: session
        )
        let hops = CustomHeaderRecordingProtocol.requests(host: host).filter { $0.url?.path == "/rest/stream.view" }
        XCTAssertEqual(hops.last?.value(forHTTPHeaderField: idName), idValue)
    }

    // MARK: 钥匙串与凭据

    func testStoreRoundTripAndDeleteUnregisters() throws {
        let sourceID = "hdr-keychain-\(UUID().uuidString)"
        registeredSourceIDs.append(sourceID)
        XCTAssertTrue(SourceCustomHeaderCredentialStore.save(headers, sourceID: sourceID))
        let loaded = SourceCustomHeaderCredentialStore.headers(sourceID: sourceID)
        XCTAssertTrue(loaded.readable)
        XCTAssertEqual(loaded.headers, headers)
        let source = MusicSource(id: sourceID, name: "N", type: .navidrome, host: makeHost())
        XCTAssertNil(SourceCustomHeaderCredentialStore.prepare(source))
        XCTAssertFalse(SourceCustomHeaderStore.shared.registeredHeaderNames(sourceID: sourceID).isEmpty)

        XCTAssertTrue(SourceCustomHeaderCredentialStore.delete(sourceID: sourceID))
        XCTAssertTrue(SourceCustomHeaderStore.shared.registeredHeaderNames(sourceID: sourceID).isEmpty)
        XCTAssertEqual(SourceCustomHeaderCredentialStore.headers(sourceID: sourceID).headers, [])
        XCTAssertNil(SourceCustomHeaderCredentialStore.prepare(source))
        XCTAssertTrue(SourceCustomHeaderStore.shared.registeredHeaderNames(sourceID: sourceID).isEmpty)
    }

    func testBundleEntryCarriesHeadersForNavidromeAndNothingForOtherTypes() throws {
        let sourceID = "hdr-bundle-\(UUID().uuidString)"
        registeredSourceIDs.append(sourceID)
        XCTAssertTrue(SourceCustomHeaderCredentialStore.save(headers, sourceID: sourceID))
        let source = MusicSource(id: sourceID, name: "N", type: .navidrome, host: makeHost())
        var entry = CredentialEntry(username: "u", password: "p")
        XCTAssertNil(LibrarySnapshotSync.appendSecondaryCredentialExtras(for: source, to: &entry))
        XCTAssertEqual(
            SourceCustomHeaders.decode(entry.extra[SourceCustomHeaders.credentialExtraKey]), headers
        )

        let other = MusicSource(id: sourceID, name: "J", type: .jellyfin, host: makeHost())
        var otherEntry = CredentialEntry(username: "u", password: "p")
        XCTAssertNil(LibrarySnapshotSync.appendSecondaryCredentialExtras(for: other, to: &otherEntry))
        XCTAssertNil(otherEntry.extra[SourceCustomHeaders.credentialExtraKey])

        let plain = MusicSource(id: "hdr-none-\(UUID().uuidString)", name: "N", type: .navidrome, host: makeHost())
        var plainEntry = CredentialEntry(username: "u", password: "p")
        XCTAssertNil(LibrarySnapshotSync.appendSecondaryCredentialExtras(for: plain, to: &plainEntry))
        XCTAssertNil(plainEntry.extra[SourceCustomHeaders.credentialExtraKey])
    }

    func testOptOutRegistryCoversTheHeaderAccount() {
        let sourceID = "hdr-optout-\(UUID().uuidString)"
        SourceCloudSyncOptOutRegistry.update(optedOutSourceIDs: [sourceID])
        defer { SourceCloudSyncOptOutRegistry.update(optedOutSourceIDs: []) }
        XCTAssertTrue(SourceCloudSyncOptOutRegistry.isOptedOut(account: SourceCustomHeaders.keychainAccount(sourceID: sourceID)))
    }

    // MARK: 凭据变更

    func testDraftReportsAChangeOnlyWhenTheHeaderSetChanges() throws {
        let sourceID = "hdr-draft-\(UUID().uuidString)"
        registeredSourceIDs.append(sourceID)
        let source = MusicSource(id: sourceID, name: "N", type: .navidrome, host: makeHost())
        let draft = SourceCustomHeadersDraft()
        draft.load(sourceID: nil)
        XCTAssertFalse(draft.hasChanges)
        draft.addRow()
        XCTAssertFalse(draft.hasChanges, "a blank placeholder row is not a header")
        draft.rows[0].name = idName
        draft.rows[0].value = " \(idValue) "
        XCTAssertTrue(draft.hasChanges)
        XCTAssertTrue(draft.isValid)
        XCTAssertTrue(draft.persist(for: source))
        XCTAssertFalse(draft.hasChanges, "saving the same set again is not a credential change")
        draft.rows[0].value = "fake-id-0002"
        XCTAssertTrue(draft.hasChanges)
        draft.rows.removeAll()
        XCTAssertTrue(draft.hasChanges)
        XCTAssertTrue(draft.persist(for: source))
        XCTAssertTrue(SourceCustomHeaderStore.shared.registeredHeaderNames(sourceID: sourceID).isEmpty)
    }

    func testDraftMarksInvalidRowsAndCannotSaveThem() {
        let draft = SourceCustomHeadersDraft()
        draft.load(sourceID: nil)
        draft.addRow(); draft.addRow(); draft.addRow()
        draft.rows[0].name = "Host"
        draft.rows[1].name = "X-A"
        draft.rows[2].name = "x-a"
        XCTAssertFalse(draft.isValid)
        XCTAssertEqual(draft.violation(for: draft.rows[0].id), .reservedName)
        XCTAssertNil(draft.violation(for: draft.rows[1].id))
        XCTAssertEqual(draft.violation(for: draft.rows[2].id), .duplicateName)
    }

    func testHeaderOnlyCredentialChangeBumpsRevisionAndRebuildsTheConnector() async throws {
        let sourceID = "hdr-revision-\(UUID().uuidString)"
        registeredSourceIDs.append(sourceID)
        let source = MusicSource(
            id: sourceID, name: "N", type: .navidrome, host: makeHost(), username: "u", basePath: nil
        )
        let manager = SourceManager(sourcesProvider: { [source] in [source] })
        let initial = try XCTUnwrap(MusicSourceSecurityRevision.revision(for: sourceID))
        _ = manager.connector(for: source)
        XCTAssertTrue(SourceCustomHeaderStore.shared.registeredHeaderNames(sourceID: sourceID).isEmpty)

        try manager.credentialsWillChange(for: sourceID)
        XCTAssertTrue(SourceCustomHeaderCredentialStore.save(headers, sourceID: sourceID))
        try manager.credentialsDidChange(for: sourceID)
        XCTAssertEqual(MusicSourceSecurityRevision.revision(for: sourceID), initial + 1)
        await manager.refreshConnector(for: sourceID, force: true)
        _ = manager.connector(for: source)
        XCTAssertEqual(
            Set(SourceCustomHeaderStore.shared.registeredHeaderNames(sourceID: sourceID)),
            [idName, secretName]
        )
        await manager.disconnectAll()
    }

    // MARK: DLNA

    func testCastRoutingTreatsRegisteredSourcesAndOriginsAsNeedingHeaders() {
        let host = makeHost()
        let sourceID = "hdr-cast-\(UUID().uuidString)"
        register(sourceID, host: host)
        XCTAssertTrue(AudioPlayerService.castNeedsCustomHeaders(sourceID: sourceID, url: nil))
        XCTAssertTrue(AudioPlayerService.castNeedsCustomHeaders(sourceID: "other", url: URL(string: "https://\(host)/x")))
        XCTAssertFalse(AudioPlayerService.castNeedsCustomHeaders(sourceID: "other", url: URL(string: "https://elsewhere.invalid/x")))
        XCTAssertFalse(AudioPlayerService.castCannotUseCustomHeadersError(title: "T").localizedDescription.contains(secretValue))
    }

    /// AVFoundation 自己发请求,带不了自定义请求头:要带头的远端地址不交给它,别的远端地址和本机文件照旧。
    func testTheAssetDecoderDoesNotTakeRemoteURLsThatNeedHeaders() {
        let host = makeHost()
        register("hdr-asset-\(UUID().uuidString)", host: host)
        let decoder = AssetReaderDecoder()
        XCTAssertFalse(decoder.canDecode(url: URL(string: "https://\(host)/rest/stream.view?format=mp3")!))
        XCTAssertTrue(decoder.canDecode(url: URL(string: "https://elsewhere.invalid/rest/stream.view?format=mp3")!))
        XCTAssertTrue(decoder.canDecode(url: URL(fileURLWithPath: "/tmp/a.m4a")))
    }
}

/// 内存里的钥匙串替身:只验证存取、登记和删除的逻辑,真的钥匙串调用只有 `Backend.keychain` 里那三行。
private final class InMemoryHeaderBackend: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: String] = [:]

    var backend: SourceCustomHeaderCredentialStore.Backend {
        .init(
            lookup: { [self] account in
                lock.lock(); defer { lock.unlock() }
                return values[account].map { .found($0) } ?? .notFound
            },
            save: { [self] account, value in
                lock.lock(); defer { lock.unlock() }
                values[account] = value
                return true
            },
            delete: { [self] account in
                lock.lock(); defer { lock.unlock() }
                values[account] = nil
                return true
            }
        )
    }
}

private final class CustomHeaderRecordingProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var recorded: [String: [URLRequest]] = [:]
    nonisolated(unsafe) private static var thirdParty: [String: String] = [:]

    static func configure(host: String, thirdPartyHost: String?) {
        lock.lock()
        recorded[host] = []
        if let thirdPartyHost {
            recorded[thirdPartyHost] = []
            thirdParty[host] = thirdPartyHost
        }
        lock.unlock()
    }

    static func requests(host: String) -> [URLRequest] {
        lock.lock()
        defer { lock.unlock() }
        return recorded[host] ?? []
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let host = url.host else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        Self.lock.lock()
        Self.recorded[host, default: []].append(request)
        let cdn = Self.thirdParty[host]
        Self.lock.unlock()

        switch url.path {
        case "/redirect-cross":
            let target = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?.first { $0.name == "to" }?.value ?? ""
            redirect(to: "https://\(target)/file")
        case "/redirect-same":
            redirect(to: "https://\(host)/rest/stream.view?id=1")
        case "/rest/stream.view":
            send(status: 206, body: Data("fLaC".utf8), headers: [
                "Content-Type": "audio/flac", "Content-Range": "bytes 0-3/100", "Content-Length": "4",
            ])
        case "/rest/getCoverArt.view", "/file":
            send(status: 200, body: Data([0x00]), headers: ["Content-Type": "image/jpeg"])
        case "/rest/getArtist.view":
            let image = cdn.map { "https://\($0)/artist.jpg" } ?? ""
            let json = #"{"subsonic-response":{"status":"ok","version":"1.16.1","artist":{"id":"AR1","name":"A","artistImageUrl":"\#(image)"}}}"#
            send(status: 200, body: Data(json.utf8), headers: ["Content-Type": "application/json"])
        default:
            send(status: 200, body: Data(#"{"subsonic-response":{"status":"ok","version":"1.16.1"}}"#.utf8),
                 headers: ["Content-Type": "application/json"])
        }
    }

    override func stopLoading() {}

    private func redirect(to location: String) {
        send(status: 302, body: Data(), headers: ["Location": location])
    }

    private func send(status: Int, body: Data, headers: [String: String]) {
        guard let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
}
