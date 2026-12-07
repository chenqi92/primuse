import Foundation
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
