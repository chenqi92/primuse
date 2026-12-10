import Foundation
import Testing
@testable import PrimuseKit

@Suite("Device authorization polling", .serialized, .timeLimit(.minutes(1)))
struct CloudDeviceAuthRequestTests {
    @Test @MainActor func pan115QRCodeAuthorizationUsesAppIDAndPKCEWithoutSecret() async throws {
        let fixture = DeviceAuthFixture([
            .json(200, #"{"state":true,"data":{"uid":"handle","time":123,"sign":"signature","qrcode":"https://115.com/scan/fixture"}}"#),
            .json(200, #"{"state":true,"data":{"status":0}}"#),
            .json(200, #"{"state":true,"data":{"status":1}}"#),
            .json(200, #"{"state":true,"data":{"status":2}}"#),
            .json(200, #"{"state":true,"data":{"access_token":"fresh","refresh_token":"rotated","expires_in":7200}}"#)
        ])
        let service = fixture.service()
        let session = try await service.begin(provider: .pan115, clientID: "  fixture-app  ", clientSecret: nil)
        #expect(session.qrCode == .content("https://115.com/scan/fixture"))
        var scanned = false
        let progress = try await service.pollUntilFinished(session, clientID: "fixture-app", clientSecret: nil) {
            if $0 == .scanned { scanned = true }
        }
        guard case .authorized(let result) = progress else { Issue.record("Expected authorization"); return }
        #expect(scanned)
        #expect(result.credential.token == "fresh")
        #expect(result.credential.refreshToken == "rotated")
        #expect(result.credential.clientID == "fixture-app")
        #expect(fixture.times == [0, 3, 6, 9, 9])
        #expect(fixture.requests.map { $0.url?.path } == [
            "/open/authDeviceCode", "/get/status", "/get/status", "/get/status", "/open/deviceCodeToToken"
        ])
        let begin = try #require(fixture.requests.first)
        let exchange = try #require(fixture.requests.last)
        let fields = try formFields(begin)
        let tokenFields = try formFields(exchange)
        let verifier = try #require(tokenFields["code_verifier"])
        #expect(fields == ["client_id": "fixture-app", "code_challenge_method": "sha256",
                           "code_challenge": CloudDeviceAuthService.codeChallenge(for: verifier)])
        #expect(tokenFields == ["uid": "handle", "code_verifier": verifier])
    }

    @Test(arguments: [-1, -2]) func pan115ExpiredOrDeniedQRCodeNeverExchangesTokens(status: Int) async throws {
        let fixture = DeviceAuthFixture([.json(200, "{\"state\":true,\"data\":{\"status\":\(status)}}")])
        let session = CloudDeviceAuthSession(provider: .pan115, kind: .qrCode, qrCode: .content("fixture"),
            handle: "handle", interval: 3, expiresIn: 300, extra: ["time": "123", "sign": "signature"])
        let progress = try await fixture.service().pollUntilFinished(session, clientID: "fixture-app", clientSecret: nil)
        #expect(progress == (status == -1 ? .expired : .denied))
        #expect(fixture.requests.count == 1)
    }

    private func formFields(_ request: URLRequest) throws -> [String: String] {
        var data = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 1024)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                data.append(contentsOf: buffer.prefix(count))
            }
        }
        var components = URLComponents()
        components.percentEncodedQuery = String(decoding: data, as: UTF8.self)
        return Dictionary(uniqueKeysWithValues: (components.queryItems ?? []).map { ($0.name, $0.value ?? "") })
    }

    @Test func slowDownIncreasesEverySubsequentInterval() async throws {
        let fixture = DeviceAuthFixture([
            .json(400, #"{"error":"slow_down"}"#), .json(400, #"{"error":"slow_down"}"#),
            .json(400, #"{"error":"authorization_pending"}"#), .authorized
        ])
        let result = try await fixture.service().pollUntilFinished(fixture.auth(), clientID: "client", clientSecret: nil)
        guard case .authorized(let tokens) = result else { Issue.record("Expected authorization"); return }
        #expect(tokens.credential.token == "fresh")
        #expect(tokens.credential.refreshToken == "rotated")
        #expect(fixture.times == [5, 15, 30, 45])
    }

    @Test(arguments: [429, 503])
    func explicitRetryAfterDefersTheNextPoll(status: Int) async throws {
        let fixture = DeviceAuthFixture([.init(status: status, headers: ["Retry-After": "20"]), .authorized])
        let result = try await fixture.service().pollUntilFinished(fixture.auth(), clientID: "client", clientSecret: nil)
        guard case .authorized = result else { Issue.record("Expected authorization"); return }
        #expect(fixture.times == [5, 25])
    }

    @Test(arguments: [429, 503])
    func longCooldownSurvivesReopeningAuthorization(status: Int) async throws {
        let fixture = DeviceAuthFixture([.init(status: status, headers: ["Retry-After": "86400"])])
        do { _ = try await fixture.service().poll(fixture.auth(), clientID: "client", clientSecret: nil); Issue.record("Expected quota") }
        catch let failure as HTTPResponseFailure { #expect(failure.retryAfter == 86400) }
        do { _ = try await fixture.service().begin(provider: .oneDrive, clientID: "client", clientSecret: nil); Issue.record("New authorization bypassed quota") }
        catch let failure as HTTPResponseFailure { #expect(failure.retryAfter == 86400) }
        #expect(fixture.times == [0])
    }

    @Test(arguments: [200, 400, 429])
    func slowDownAndRetryAfterBothApply(status: Int) async throws {
        let fixture = DeviceAuthFixture([
            .init(status: status, headers: ["Retry-After": "20"], body: Data(#"{"error":"slow_down"}"#.utf8)),
            .json(400, #"{"error":"authorization_pending"}"#), .authorized
        ])
        _ = try await fixture.service().pollUntilFinished(fixture.auth(), clientID: "client", clientSecret: nil)
        #expect(fixture.times == [5, 25, 35])
    }

    @Test func dateCooldownAndExpiryKeepTheirFullDeadlines() async throws {
        let fixture = DeviceAuthFixture([
            .init(status: 503, headers: ["Retry-After": "Tue, 14 Nov 2023 22:14:25 GMT"]), .authorized
        ])
        _ = try await fixture.service().pollUntilFinished(fixture.auth(), clientID: "client", clientSecret: nil)
        #expect(fixture.times == [5, 65])
        let expired = DeviceAuthFixture([.init(status: 429, headers: ["Retry-After": "86400"])])
        #expect(try await expired.service().pollUntilFinished(expired.auth(expires: 30), clientID: "client", clientSecret: nil) == .expired)
        #expect(expired.times == [5])
    }

    @Test func unknownTokenOutcomeIsNotAutomaticallyReplayed() async throws {
        let fixture = DeviceAuthFixture([.init(status: 0, error: URLError(.timedOut))])
        do { _ = try await fixture.service().pollUntilFinished(fixture.auth(), clientID: "client", clientSecret: nil); Issue.record("Expected timeout") }
        catch { #expect((error as? URLError)?.code == .timedOut) }
        #expect(fixture.times == [5])
    }

    @Test func expiryDuringWaitStopsBeforeSending() async throws {
        let fixture = DeviceAuthFixture([.json(400, #"{"error":"authorization_pending"}"#)])
        let result = try await fixture.service().pollUntilFinished(fixture.auth(expires: 3), clientID: "client", clientSecret: nil)
        #expect(result == .expired)
        #expect(fixture.times.isEmpty)
    }

    @Test func admissionCooldownCannotSendAfterAuthorizationExpires() async throws {
        let fixture = DeviceAuthFixture([.init(status: 429, headers: ["Retry-After": "3"]), .authorized])
        do { _ = try await fixture.service().poll(fixture.auth(), clientID: "client", clientSecret: nil) }
        catch is HTTPResponseFailure {}
        let short = CloudDeviceAuthSession(provider: .oneDrive, kind: .deviceCode,
            qrCode: .content("fixture"), handle: "device", interval: 1, expiresIn: 2)
        let result = try await fixture.service().pollUntilFinished(short, clientID: "client", clientSecret: nil)
        #expect(result == .expired)
        #expect(fixture.times == [0])
    }

    @Test func denialAndCancellationStopPolling() async throws {
        let fixture = DeviceAuthFixture([.json(400, #"{"error":"access_denied"}"#)])
        #expect(try await fixture.service().pollUntilFinished(fixture.auth(), clientID: "client", clientSecret: nil) == .denied)
        #expect(fixture.times == [5])
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await fixture.service().pollUntilFinished(fixture.auth(), clientID: "client", clientSecret: nil)
        }
        do { _ = try await task.value; Issue.record("Cancellation reported a flow result") }
        catch { #expect(OperationCancellationPolicy.isCancellation(error)) }
        #expect(fixture.times == [5])
    }

    @Test func guangYaDeviceCodeAndTokenPollingSendSameDeviceIDAndRespectInterval() async throws {
        let fixedDeviceID = "abcdef0123456789abcdef0123456789"
        let config = GuangYaAPIProtocol.AppConfig(
            clientID: "gy-client",
            projectID: "gy-project",
            signSecret: "gy-secret"
        )
        let fixture = DeviceAuthFixture([
            .json(200, """
            {"device_code":"dc-gy","user_code":"uc-gy","expires_in":120,"interval":3,
             "verification_url":"https://openapi-account.guangyapan.com/__/auth/device/",
             "verification_uri_complete":"https://openapi-account.guangyapan.com/__/auth/device/?user_code=uc-gy"}
            """),
            .init(status: 200, body: Data("authorization_pending".utf8)),
            .json(400, #"{"error":"authorization_pending"}"#),
            .authorized,
        ])
        let service = CloudDeviceAuthService(
            session: fixture.session,
            quotaRegistry: fixture.registry,
            timing: fixture.clock.timing,
            guangYaAppConfig: config,
            guangYaDeviceIDProvider: { fixedDeviceID }
        )
        let session = try await service.begin(provider: .guangya, clientID: "gy-client", clientSecret: nil)
        #expect(session.interval == 3)
        let progress = try await service.pollUntilFinished(session, clientID: "gy-client", clientSecret: nil)
        guard case .authorized(let result) = progress else { Issue.record("Expected GuangYa authorization"); return }
        #expect(result.credential.token == "fresh")
        #expect(fixture.times == [0, 3, 6, 9])
        #expect(fixture.requests.count == 4)
        for request in fixture.requests {
            #expect(request.value(forHTTPHeaderField: "x-device-id") == fixedDeviceID)
            #expect(request.value(forHTTPHeaderField: "x-client-id") == "gy-client")
            #expect(request.value(forHTTPHeaderField: "x-project-id") == "gy-project")
        }
    }
}

private final class DeviceAuthClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: TimeInterval = 0
    var now: TimeInterval { lock.withLock { value } }
    var timing: RequestExecutor.Timing {
        .init(now: { self.now }, date: { Date(timeIntervalSince1970: 1_700_000_000 + self.now) }, sleep: { delay in
            try Task.checkCancellation()
            self.lock.withLock { self.value += delay }
            await Task.yield()
        })
    }
    var requestTiming: RequestExecutor.Timing {
        .init(now: { self.now }, date: { Date(timeIntervalSince1970: 1_700_000_000 + self.now) },
              sleep: { delay in
                  if delay <= 8 { self.lock.withLock { self.value += delay }; await Task.yield() }
                  else { try await Task.sleep(for: .seconds(3600)) }
              })
    }
}

private final class DeviceAuthFixture: @unchecked Sendable {
    struct Reply: Sendable {
        var status: Int
        var headers: [String: String] = [:]
        var body: Data = Data()
        var error: URLError? = nil
        static func json(_ status: Int, _ value: String) -> Reply { .init(status: status, body: Data(value.utf8)) }
        static let authorized = json(200, #"{"access_token":"fresh","refresh_token":"rotated","expires_in":3600}"#)
    }
    private let lock = NSLock()
    private var recorded: [TimeInterval] = []
    private var sent: [URLRequest] = []
    var requests: [URLRequest] { lock.withLock { sent } }
    let replies: [Reply]
    let clock = DeviceAuthClock()
    lazy var registry = RequestQuotaRegistry(timing: clock.requestTiming)
    var times: [TimeInterval] { lock.withLock { recorded } }
    lazy var session: URLSession = {
        DeviceAuthProtocol.lock.withLock { DeviceAuthProtocol.fixture = self }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [DeviceAuthProtocol.self]
        return URLSession(configuration: config)
    }()
    init(_ replies: [Reply]) { self.replies = replies }
    func service() -> CloudDeviceAuthService { .init(session: session, quotaRegistry: registry, timing: clock.timing) }
    func auth(expires: TimeInterval = 300) -> CloudDeviceAuthSession {
        .init(provider: .oneDrive, kind: .deviceCode, qrCode: .content("fixture"), handle: "device",
              interval: 5, expiresIn: expires)
    }
    func reply(to request: URLRequest) -> Reply {
        lock.withLock {
            let reply = replies[min(recorded.count, replies.count - 1)]
            recorded.append(clock.now)
            sent.append(request)
            return reply
        }
    }
}

private final class DeviceAuthProtocol: URLProtocol, @unchecked Sendable {
    static let lock = NSLock()
    nonisolated(unsafe) static var fixture: DeviceAuthFixture?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let reply = Self.lock.withLock { Self.fixture! }.reply(to: request)
        if let error = reply.error { client?.urlProtocol(self, didFailWithError: error); return }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: reply.status,
            httpVersion: nil, headerFields: reply.headers)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: reply.body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
