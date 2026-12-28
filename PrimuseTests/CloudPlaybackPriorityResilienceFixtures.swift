import Foundation
import PrimuseKit
@testable import Primuse

final class CloudPlaybackPriorityHTTPFixture: @unchecked Sendable {
    struct Reply: Sendable {
        let status: Int
        let headers: [String: String]
        let body: Data
        init(status: Int, headers: [String: String] = [:], body: Data = Data()) {
            self.status = status
            self.headers = headers
            self.body = body
        }
    }

    let id = UUID().uuidString
    let url: URL
    let session: URLSession
    private let lock = NSLock()
    private let replies: [Reply]
    private var count = 0
    private var priorities: [Float] = []

    init(responses: [Reply]) {
        self.replies = responses
        self.url = URL(string: "https://prio-\(id.lowercased()).invalid/media")!
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CloudPlaybackPriorityURLProtocol.self]
        config.httpAdditionalHeaders = ["X-Cloud-Prio-Fixture": id]
        self.session = URLSession(configuration: config)
        CloudPlaybackPriorityURLProtocol.register(self)
    }

    var requestCount: Int { lock.withLock { count } }
    var recordedTaskPriorities: [Float] { lock.withLock { priorities } }

    func nextReply(taskPriority: Float) -> Reply {
        lock.withLock {
            priorities.append(taskPriority)
            let index = min(count, max(0, replies.count - 1))
            count += 1
            return replies[index]
        }
    }

    func remove() {
        CloudPlaybackPriorityURLProtocol.unregister(id)
        session.invalidateAndCancel()
    }
}

final class CloudPlaybackPriorityURLProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var fixtures: [String: CloudPlaybackPriorityHTTPFixture] = [:]

    static func register(_ fixture: CloudPlaybackPriorityHTTPFixture) {
        lock.withLock { fixtures[fixture.id] = fixture }
    }

    static func unregister(_ id: String) {
        lock.withLock { _ = fixtures.removeValue(forKey: id) }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let id = request.value(forHTTPHeaderField: "X-Cloud-Prio-Fixture"),
              let fixture = Self.lock.withLock({ Self.fixtures[id] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        let reply = fixture.nextReply(taskPriority: task?.priority ?? URLSessionTask.defaultPriority)
        var headers = reply.headers
        if headers["Content-Length"] == nil {
            headers["Content-Length"] = String(reply.body.count)
        }
        let response = HTTPURLResponse(
            url: request.url!, statusCode: reply.status, httpVersion: "HTTP/1.1", headerFields: headers
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !reply.body.isEmpty {
            client?.urlProtocol(self, didLoad: reply.body)
        }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

final class OpenListPriorityTestFixture: @unchecked Sendable {
    let id = UUID().uuidString
    let sourceID = "ol-prio-\(UUID().uuidString)"
    private let lock = NSLock()
    private var priorities: [Float] = []

    init() { OpenListPriorityTestProtocol.register(self) }
    var mediaTaskPriorities: [Float] { lock.withLock { priorities } }

    func remove() {
        OpenListPriorityTestProtocol.unregister(id)
        OpenListSessionStore.deleteAll(sourceID: sourceID)
    }

    func makeSource() -> OpenListSource {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [OpenListPriorityTestProtocol.self]
        config.httpAdditionalHeaders = ["X-OpenList-Prio": id]
        return OpenListSource(
            sourceID: sourceID, host: "openlist-prio.test", port: 443, useSsl: true, basePath: nil,
            username: "admin", password: "pw", sessionConfiguration: config
        )
    }

    func respond(to request: URLRequest, priority: Float) -> (Int, [String: String], Data) {
        let url = request.url!
        func json(_ text: String) -> (Int, [String: String], Data) {
            (200, ["Content-Type": "application/json"], Data(text.utf8))
        }
        switch (url.host ?? "", url.path) {
        case ("openlist-prio.test", "/api/public/settings"):
            return json(#"{"code":200,"message":"success","data":{"allow_indexed":"false","version":"v4.2.10"}}"#)
        case ("openlist-prio.test", "/api/auth/login/hash"):
            return json(#"{"code":200,"message":"success","data":{"token":"jwt-1"}}"#)
        case ("openlist-prio.test", "/api/me"):
            return json(#"{"code":200,"message":"success","data":{"id":1,"username":"admin","password":"","base_path":"/","role":2,"disabled":false,"permission":16383,"otp":false}}"#)
        case ("openlist-prio.test", "/api/fs/list"):
            return json(#"{"code":200,"message":"success","data":{"content":[{"name":"01.flac","size":8,"is_dir":false,"modified":"2024-05-01T12:34:56+08:00","created":"2024-05-01T12:34:56+08:00","sign":"s1","thumb":"","type":3,"hashinfo":"null","hash_info":null}],"total":1,"readme":"","header":"","write":true,"provider":"BaiduNetdisk"}}"#)
        case ("openlist-prio.test", "/d/Music/01.flac"):
            return (302, ["Location": "https://cdn-prio.test/file/1"], Data())
        case ("cdn-prio.test", "/file/1"):
            lock.withLock { priorities.append(priority) }
            let bytes = Data("ABCDEFGH".utf8)
            let range = request.value(forHTTPHeaderField: "Range") ?? "bytes=0-7"
            let bounds = range.dropFirst("bytes=".count).split(separator: "-").compactMap { Int($0) }
            let start = bounds.first ?? 0
            let end = min(bounds.count > 1 ? bounds[1] : 7, 7)
            return (206, ["Content-Range": "bytes \(start)-\(end)/8"], bytes.subdata(in: start..<(end + 1)))
        default:
            return (404, [:], Data())
        }
    }
}

final class OpenListPriorityTestProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var fixtures: [String: OpenListPriorityTestFixture] = [:]

    static func register(_ fixture: OpenListPriorityTestFixture) {
        lock.withLock { fixtures[fixture.id] = fixture }
    }

    static func unregister(_ id: String) {
        lock.withLock { _ = fixtures.removeValue(forKey: id) }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let id = request.value(forHTTPHeaderField: "X-OpenList-Prio"),
              let fixture = Self.lock.withLock({ Self.fixtures[id] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        let (status, headers, body) = fixture.respond(
            to: request, priority: task?.priority ?? URLSessionTask.defaultPriority
        )
        let response = HTTPURLResponse(
            url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !body.isEmpty { client?.urlProtocol(self, didLoad: body) }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

actor ScriptedFailureRangeConnector: MusicSourceConnector {
    let sourceID: String
    private let payload: Data
    private var scriptedErrors: [any Error]
    private(set) var attempts = 0

    init(sourceID: String, payload: Data, scriptedErrors: [any Error]) {
        self.sourceID = sourceID
        self.payload = payload
        self.scriptedErrors = scriptedErrors
    }

    func connect() async throws {}
    func disconnect() async {}
    func listFiles(at path: String) async throws -> [RemoteFileItem] { [] }
    func scanAudioFiles(from path: String) async throws -> AsyncThrowingStream<RemoteFileItem, Error> {
        AsyncThrowingStream { $0.finish() }
    }
    func localURL(for path: String) async throws -> URL { throw URLError(.unsupportedURL) }
    func streamData(for path: String) async throws -> AsyncThrowingStream<Data, Error> { throw URLError(.unsupportedURL) }

    func fetchRange(path: String, offset: Int64, length: Int64) async throws -> Data {
        try await fetchRange(path: path, offset: offset, length: length, priority: .userInitiated)
    }

    func fetchRange(path: String, offset: Int64, length: Int64, priority: RangeFetchPriority) async throws -> Data {
        attempts += 1
        if !scriptedErrors.isEmpty {
            throw scriptedErrors.removeFirst()
        }
        let start = Int(max(0, offset))
        let end = min(payload.count, start + Int(max(0, length)))
        guard start < end else { return Data() }
        return payload.subdata(in: start..<end)
    }
}

actor RecordingRangeConnector: MusicSourceConnector {
    struct Request: Sendable {
        let offset: Int64
        let length: Int64
        let priority: RangeFetchPriority
    }

    let sourceID: String
    private let payload: Data
    private let backgroundGate: AsyncFetchTestGate?
    private(set) var recordedRequests: [Request] = []

    init(sourceID: String, payload: Data, backgroundGate: AsyncFetchTestGate? = nil) {
        self.sourceID = sourceID
        self.payload = payload
        self.backgroundGate = backgroundGate
    }

    func connect() async throws {}
    func disconnect() async {}
    func listFiles(at path: String) async throws -> [RemoteFileItem] { [] }
    func scanAudioFiles(from path: String) async throws -> AsyncThrowingStream<RemoteFileItem, Error> {
        AsyncThrowingStream { $0.finish() }
    }
    func localURL(for path: String) async throws -> URL { throw URLError(.unsupportedURL) }
    func streamData(for path: String) async throws -> AsyncThrowingStream<Data, Error> { throw URLError(.unsupportedURL) }

    func fetchRange(path: String, offset: Int64, length: Int64) async throws -> Data {
        try await fetchRange(path: path, offset: offset, length: length, priority: .userInitiated)
    }

    func fetchRange(path: String, offset: Int64, length: Int64, priority: RangeFetchPriority) async throws -> Data {
        recordedRequests.append(Request(offset: offset, length: length, priority: priority))
        if priority == .background, let backgroundGate {
            await backgroundGate.enterAndWait()
        }
        let start = offset >= 0 ? Int(offset) : max(0, payload.count + Int(offset))
        let end = min(payload.count, start + Int(max(0, length)))
        guard start < end else { return Data() }
        return payload.subdata(in: start..<end)
    }
}

actor AsyncFetchTestGate {
    private var entered = false
    private var released = false
    private var enterWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func enterAndWait() async {
        entered = true
        let pendingEnter = enterWaiters
        enterWaiters.removeAll()
        pendingEnter.forEach { $0.resume() }
        guard !released else { return }
        await withCheckedContinuation { continuation in
            releaseWaiters.append(continuation)
        }
    }

    func waitUntilEntered(timeout: TimeInterval) async -> Bool {
        if entered { return true }
        let deadline = Date().addingTimeInterval(timeout)
        while !entered, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        return entered
    }

    func release() {
        released = true
        let pending = releaseWaiters
        releaseWaiters.removeAll()
        pending.forEach { $0.resume() }
    }
}

final class LockedInt64Sequence: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [Int64] = []
    func append(_ value: Int64) { lock.withLock { items.append(value) } }
    var values: [Int64] { lock.withLock { items } }
}
