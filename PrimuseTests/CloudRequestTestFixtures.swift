import Foundation
import Network
import PrimuseKit
import XCTest
@testable import Primuse

final class AliyunTokenLoginTests: XCTestCase {
    func testImportRotatesOnceAndRetriesPersistenceWithoutExchangingAgain() async throws {
        let fixture = CloudHTTPFixture(responses: [
            .init(status: 200, body: Data(#"{"access_token":"now","refresh_token":"next","expires_in":"7200","token_type":"Bearer"}"#.utf8)),
            .init(status: 200, body: Data("{}".utf8)),
            .init(status: 200, body: Data(#"{"resource_drive_id":"music","default_drive_id":"other"}"#.utf8))
        ])
        let session = fixture.session()
        defer {
            session.invalidateAndCancel()
            fixture.remove()
            _ = CloudTokenManager.deleteStoredCredentials(for: fixture.id)
        }
        let manager = CloudTokenManager(sourceID: fixture.id)
        let input = try XCTUnwrap(AliyunRefreshRequest(clientID: "  sample ", refreshToken: "  abc+/=&\n"))
        let grant = try await manager.authorizeAliyun(input, pending: nil, session: session)
        let retry = try await manager.authorizeAliyun(input, pending: grant, session: session)
        XCTAssertEqual(fixture.requests.count, 1)
        let request = try XCTUnwrap(fixture.requests.first)
        XCTAssertEqual(request.url?.absoluteString, "https://openapi.alipan.com/oauth/access_token")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
        let before = await manager.getTokens()
        XCTAssertNil(before)
        do {
            _ = try await retry.resolvingDrive(session: session)
            XCTFail("Accepted missing drive")
        } catch CloudDriveError.invalidResponse {}
        let verified = try await retry.resolvingDrive(session: session)
        let ready = try await verified.resolvingDrive(session: session)
        XCTAssertEqual(fixture.requests.map { $0.url?.path }, [
            "/oauth/access_token", "/adrive/v1.0/user/getDriveInfo", "/adrive/v1.0/user/getDriveInfo"
        ])
        XCTAssertEqual(fixture.requests.last?.value(forHTTPHeaderField: "Authorization"), "Bearer now")
        try await manager.saveAliyunAuthorization(ready)
        let reopened = CloudTokenManager(sourceID: fixture.id)
        let credentials = try await reopened.requireAppCredentials()
        XCTAssertEqual(credentials.clientId, "sample")
        XCTAssertNil(credentials.clientSecret)
        let saved = try await reopened.requireTokens()
        XCTAssertEqual(saved.accessToken, "now")
        XCTAssertEqual(saved.refreshToken, "next")
        XCTAssertEqual(saved.tokenType, "Bearer")
        XCTAssertEqual(saved.extra?["drive_id"], "music")
        XCTAssertGreaterThan(try XCTUnwrap(saved.expiresAt).timeIntervalSinceNow, 7100)
    }

    func testNewClientCannotInheritSecretOrReplaceTokensOnRejection() async throws {
        let fixture = CloudHTTPFixture(responses: [
            .init(status: 400, body: Data(#"{"error":"invalid_grant"}"#.utf8)),
            .init(status: 200, body: Data(#"{"access_token":"unusable"}"#.utf8)),
            .init(status: 200, body: Data(#"{"access_token":" ","refresh_token":"unusable"}"#.utf8)),
            .init(status: 200, body: Data(#"{"access_token":"new","refresh_token":"rotated"}"#.utf8)),
            .init(status: 200, body: Data(#"{"access_token":"other","refresh_token":"rotated-again"}"#.utf8))
        ])
        let session = fixture.session()
        defer {
            session.invalidateAndCancel()
            fixture.remove()
            _ = CloudTokenManager.deleteStoredCredentials(for: fixture.id)
        }
        let manager = CloudTokenManager(sourceID: fixture.id)
        let old = CloudTokenManager.AppCredentials(clientId: "old", clientSecret: "old-secret")
        let seededClient = await manager.saveAppCredentials(old)
        let seededTokens = await manager.saveTokens(.init(accessToken: "old-access", refreshToken: "old-refresh"))
        XCTAssertTrue(seededClient && seededTokens)
        let input = try XCTUnwrap(AliyunRefreshRequest(clientID: "other", refreshToken: "import"))
        for _ in 0..<3 {
            do {
                _ = try await manager.authorizeAliyun(input, pending: nil, session: session)
                XCTFail("Accepted rejected or incomplete authorization")
            } catch is CloudDriveError {}
            let existing = try await manager.requireAppCredentials()
            let tokens = try await manager.requireTokens()
            XCTAssertEqual(existing.clientId, "old")
            XCTAssertEqual(existing.clientSecret, "old-secret")
            XCTAssertEqual(tokens.refreshToken, "old-refresh")
        }
        let same = try XCTUnwrap(AliyunRefreshRequest(clientID: "old", refreshToken: "same-client"))
        let pending = try await manager.authorizeAliyun(same, pending: nil, session: session)
        XCTAssertEqual(pending.credentials.clientSecret, "old-secret")
        let changed = try await manager.authorizeAliyun(input, pending: pending, session: session)
        XCTAssertNil(changed.credentials.clientSecret)
        XCTAssertEqual(changed.tokens.refreshToken, "rotated-again")
        XCTAssertEqual(fixture.requests.count, 5)
    }
}

final class CloudHTTPFixture: @unchecked Sendable {
    struct Response: Sendable {
        let status: Int
        var headers: [String: String] = [:]
        var body: Data = Data()
    }
    let id = UUID().uuidString
    var url: URL { URL(string: "https://fixture.invalid/\(id)")! }
    private let lock = NSLock()
    private let responses: [Response]
    private let responder: (@Sendable (URLRequest, Int) -> Response)?
    private var sent: [URLRequest] = []
    var requests: [URLRequest] { lock.withLock { sent } }
    static func formFields(of request: URLRequest) -> [String: String] {
        var body = request.httpBody ?? Data()
        if body.isEmpty, let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 1024)
            while true {
                let count = stream.read(&buffer, maxLength: buffer.count)
                guard count > 0 else { break }
                body.append(contentsOf: buffer.prefix(count))
            }
        }
        var components = URLComponents()
        components.percentEncodedQuery = String(decoding: body, as: UTF8.self)
        return Dictionary(uniqueKeysWithValues: (components.queryItems ?? []).map { ($0.name, $0.value ?? "") })
    }
    init(responses: [Response], responder: (@Sendable (URLRequest, Int) -> Response)? = nil) {
        self.responses = responses
        self.responder = responder
    }
    func response(to request: URLRequest) -> Response {
        lock.withLock {
            sent.append(request)
            return responder?(request, sent.count) ?? responses[min(sent.count - 1, responses.count - 1)]
        }
    }
    func session() -> URLSession {
        CloudHTTPProtocol.fixtures.insert(self)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CloudHTTPProtocol.self]
        configuration.httpAdditionalHeaders = ["X-Fixture-ID": id]
        return URLSession(configuration: configuration)
    }
    func remove() { CloudHTTPProtocol.fixtures.remove(id) }
}

/// 一个 Google Drive 已选文件源加上真实的扫描服务:列表由测试决定,连接器不碰钥匙串。
@MainActor
final class PickedFilesScanHarness {
    let root: URL
    let listing: PickedFilesListing
    let fixture: CloudHTTPFixture
    let session: URLSession
    let sourceID: String
    let sourceStore: SourcesStore
    let library: MusicLibrary
    let scanService: ScanService
    let sourceManager: SourceManager

    init() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let listing = PickedFilesListing()
        self.root = root
        self.listing = listing
        fixture = CloudHTTPFixture(responses: [], responder: { request, _ in
            let path = request.url?.path ?? ""
            if path == "/drive/v3/files" { return .init(status: 200, body: listing.body) }
            if path.hasSuffix("/changes/startPageToken") {
                return .init(status: 200, body: Data(#"{"startPageToken":"cursor-1"}"#.utf8))
            }
            if path.hasSuffix("/changes") {
                return .init(status: 200, body: Data(#"{"newStartPageToken":"cursor-1","changes":[]}"#.utf8))
            }
            return .init(status: 404, body: Data("{}".utf8))
        })
        session = fixture.session()
        var source = MusicSource(id: fixture.id, name: "Google Drive", type: .googleDrive, authType: .oauth)
        source.googleDriveAccessMode = .pickedFiles
        source.extraConfig = MusicSource.encodeScannedDirectories(["/"], into: nil, type: .googleDrive)
        sourceID = source.id
        sourceStore = SourcesStore(storageDirectoryURL: root.appendingPathComponent("sources"))
        sourceStore.add(source)
        library = MusicLibrary(storageDirectory: root.appendingPathComponent("library"))
        let connector = GoogleDriveSource(
            sourceID: source.id, session: session, tokenProvider: { "fixture" },
            requests: CloudRequestScheduler(), storedAccessMode: .pickedFiles
        )
        scanService = ScanService(
            fileManager: PickedFilesScanFileManager(root: root),
            connectorProvider: { _ in connector },
            diagnosticProvider: { source, _ in SourceDiagnosticReport(source: source, startedAt: Date(), checks: []) }
        )
        sourceManager = SourceManager(sourcesProvider: { [source] in [source] })
    }

    var filePaths: [String] {
        library.songs.filter { $0.sourceID == sourceID }.map(\.filePath).sorted()
    }

    /// 再次选择文件:目录仍是「/」、访问方式不变。这里故意不让扫描范围变(不改源、不换钥匙串的
    /// 安全修订),证明暂存靠的是选择文件之后那条扫描入口,不靠范围变化碰巧让上一份状态失效。
    func simulatePickerCommit() {}

    func scan(afterPicker: Bool = false) async throws {
        if afterPicker {
            let started = await scanService.scanAfterPickedFilesChange(
                sourceID: sourceID, sourceManager: sourceManager, library: library, sourceStore: sourceStore
            )
            XCTAssertTrue(started)
        } else {
            let current = try XCTUnwrap(sourceStore.source(id: sourceID))
            XCTAssertTrue(scanService.scanSource(
                current, sourceManager: sourceManager, library: library,
                sourceStore: sourceStore, requestsContinuedProcessing: false
            ))
        }
        try await waitForScan()
    }

    func waitForScan() async throws {
        let deadline = Date().addingTimeInterval(20)
        while scanService.scanStates[sourceID]?.isScanning == true, Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(scanService.scanStates[sourceID]?.isScanning == true)
        XCTAssertNil(scanService.scanStates[sourceID]?.failureMessage)
    }

    func tearDown() {
        scanService.cancelAllActiveScans()
        session.invalidateAndCancel()
        fixture.remove()
        try? FileManager.default.removeItem(at: root)
    }
}

final class PickedFilesListing: @unchecked Sendable {
    private let lock = NSLock()
    private var ids: [String] = []
    func set(_ ids: [String]) { lock.withLock { self.ids = ids } }
    var body: Data {
        let files = lock.withLock { ids }.map { id -> [String: Any] in
            ["id": id, "name": "\(id).mp3", "mimeType": "audio/mpeg", "size": "4320000",
             "modifiedTime": "2026-10-30T10:20:30.123Z", "md5Checksum": "content-\(id)", "parents": ["folderA"]]
        }
        return (try? JSONSerialization.data(withJSONObject: ["files": files])) ?? Data()
    }
}

private final class PickedFilesScanFileManager: FileManager, @unchecked Sendable {
    let root: URL
    init(root: URL) { self.root = root; super.init() }
    override func urls(for directory: FileManager.SearchPathDirectory, in domainMask: FileManager.SearchPathDomainMask) -> [URL] { [root] }
}

/// CloudHTTPFixture serializes calls to this in-memory provider.
final class Pan115WriteFixture: @unchecked Sendable {
    enum Outcome: CaseIterable {
        case success, duplicate, originalChanged, stageRenameFailed, denied, lostDeleteReply, uploadDenied
    }
    enum UploadMode {
        case instant, multipart, oss203LateCommit, oss203ThenSucceed, oss203Persistent, ossCallbackProviderError, listingLag
    }
    let outcome: Outcome
    let uploadMode: UploadMode
    let cdn: URL?
    private var files: [[String: String]]
    private var pendingUpload: [String: String]?
    private var pendingStageCommitPolls = 0
    private var uploadInitCount = 0
    private(set) var multipartSequentialEnabled = false
    private(set) var multipartPartNumbers: [Int] = []
    private(set) var multipartTotalBytes: Int64 = 0
    private(set) var multipartCompleted = false

    private static func requestBody(of request: URLRequest) -> Data {
        if let body = request.httpBody, !body.isEmpty { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            data.append(contentsOf: buffer.prefix(count))
        }
        return data
    }

    init(_ outcome: Outcome, cdn: URL? = nil, sidecar: String? = nil) {
        self.outcome = outcome
        self.uploadMode = .instant
        self.cdn = cdn
        let old = ["fn": "Ballad.flac", "fc": "1", "fid": "71", "pc": "old", "fs": "8",
                   "sha1": String(repeating: "A", count: 40)]
        files = [old]
        if let sidecar {
            files.append(old.merging(["fn": sidecar, "pc": "side", "fid": "72"]) { _, value in value })
        }
        if outcome == .duplicate {
            files.append(old.merging(["fid": "72", "pc": "other"]) { _, new in new })
        }
    }

    init(_ uploadMode: UploadMode) {
        self.outcome = .success
        self.uploadMode = uploadMode
        self.cdn = nil
        let old = ["fn": "Ballad.flac", "fc": "1", "fid": "71", "pc": "old", "fs": "8",
                   "sha1": String(repeating: "A", count: 40)]
        files = [old]
    }

    func respond(_ request: URLRequest, _ count: Int) -> CloudHTTPFixture.Response {
        if request.url?.host == "fixture.oss-cn-shenzhen.aliyuncs.com" {
            if uploadMode == .multipart {
                guard request.value(forHTTPHeaderField: "Authorization")?.hasPrefix("OSS4-HMAC-SHA256 ") == true,
                      request.value(forHTTPHeaderField: "x-oss-security-token") == "sts",
                      request.value(forHTTPHeaderField: "x-oss-content-sha256") == "UNSIGNED-PAYLOAD" else {
                    return .init(status: 403, body: Data("<Error><Code>SignatureDoesNotMatch</Code></Error>".utf8))
                }
                let query = request.url?.query ?? ""
                if request.httpMethod == "POST", query == "sequential&uploads" {
                    multipartSequentialEnabled = true
                    return .init(status: 200, body: Data("<InitiateMultipartUploadResult><UploadId>up-115</UploadId></InitiateMultipartUploadResult>".utf8))
                }
                if request.httpMethod == "POST", query == "uploads" {
                    multipartSequentialEnabled = false
                    return .init(status: 200, body: Data("<InitiateMultipartUploadResult><UploadId>up-115</UploadId></InitiateMultipartUploadResult>".utf8))
                }
                let queryItems = request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems } ?? []
                if request.httpMethod == "PUT",
                   let partString = queryItems.first(where: { $0.name == "partNumber" })?.value,
                   let partNumber = Int(partString),
                   queryItems.first(where: { $0.name == "uploadId" })?.value == "up-115" {
                    let body = Self.requestBody(of: request)
                    multipartPartNumbers.append(partNumber)
                    multipartTotalBytes += Int64(body.count)
                    return .init(status: 200, headers: ["ETag": "\"0123456789ABCDEF0123456789ABCDEF\""])
                }
                if request.httpMethod == "POST", query == "uploadId=up-115" {
                    let xml = String(decoding: Self.requestBody(of: request), as: UTF8.self)
                    guard request.value(forHTTPHeaderField: "x-oss-callback") != nil,
                          request.value(forHTTPHeaderField: "x-oss-callback-var") != nil,
                          xml.contains("<PartNumber>1</PartNumber>"),
                          xml.contains("<PartNumber>9</PartNumber>") else {
                        return .init(status: 400)
                    }
                    guard multipartSequentialEnabled else {
                        return .init(status: 200, body: Data(#"{"state":false,"message":"校验文件失败，请重新上传。","code":10002}"#.utf8))
                    }
                    multipartCompleted = true
                    if let staged = pendingUpload {
                        files.append(staged)
                        pendingUpload = nil
                    }
                    return .init(status: 200, body: Data(#"{"state":true,"code":0,"data":{"pick_code":"new","file_id":"81"}}"#.utf8))
                }
                return .init(status: 400)
            }
            let staged = pendingUpload
            pendingUpload = nil
            switch uploadMode {
            case .oss203LateCommit:
                if let staged {
                    pendingUpload = staged
                    pendingStageCommitPolls = 1
                }
                return .init(status: 203, body: Data("<Error><Code>CallbackFailed</Code><Message>timeout</Message></Error>".utf8))
            case .oss203ThenSucceed:
                if uploadInitCount == 1 {
                    return .init(status: 203, body: Data("<Error><Code>CallbackFailed</Code><Message>timeout</Message></Error>".utf8))
                }
                if let staged { files.append(staged) }
                return .init(status: 200, body: Data(#"{"state":true,"code":0,"data":{"pick_code":"new","file_id":"81"}}"#.utf8))
            case .oss203Persistent:
                return .init(status: 203, body: Data("<Error><Code>CallbackFailed</Code><Message>timeout</Message></Error>".utf8))
            case .ossCallbackProviderError:
                return .init(status: 200, body: Data(#"{"state":false,"code":10002,"message":"校验文件失败"}"#.utf8))
            case .instant, .listingLag, .multipart:
                if let staged { files.append(staged) }
                return .init(status: 200, body: Data(#"{"state":true}"#.utf8))
            }
        }
        let fields = CloudHTTPFixture.formFields(of: request)
        var payload: [String: Any] = ["state": true]
        switch request.url?.path {
        case "/open/ufile/files":
            if let delayed = pendingUpload, pendingStageCommitPolls > 0 {
                pendingStageCommitPolls -= 1
                if pendingStageCommitPolls == 0 {
                    files.append(delayed)
                    pendingUpload = nil
                }
            }
            payload["count"] = files.count
            payload["data"] = files
        case "/open/upload/init":
            if outcome == .uploadDenied { return .init(status: 403) }
            guard let name = fields["file_name"], let hash = fields["fileid"], let size = fields["file_size"],
                  fields["target"] == "U_1_42" else { return .init(status: 400) }
            uploadInitCount += 1
            let staged = ["fn": name, "fc": "1", "fid": "81", "pc": "new", "fs": size, "sha1": hash]
            switch uploadMode {
            case .instant:
                files.append(staged)
                if outcome == .originalChanged { files[0]["sha1"] = String(repeating: "B", count: 40) }
                payload["data"] = ["status": 2, "pick_code": "new"]
            case .listingLag:
                pendingUpload = staged
                pendingStageCommitPolls = 2
                payload["data"] = ["status": 2, "pick_code": "new"]
            case .multipart, .oss203LateCommit, .oss203ThenSucceed, .oss203Persistent, .ossCallbackProviderError:
                pendingUpload = staged
                payload["data"] = [
                    "status": 1,
                    "bucket": "fixture",
                    "object": "a/b",
                    "callback": ["callback": "{\"callbackUrl\":\"https://115.example/cb\"}", "callback_var": "{\"x:k\":\"v\"}"]
                ]
            }
        case "/open/upload/get_token":
            payload["data"] = [
                "endpoint": "https://oss-cn-shenzhen.aliyuncs.com",
                "AccessKeyId": "id",
                "AccessKeySecret": "secret",
                "SecurityToken": "sts"
            ]
        case "/open/ufile/downurl":
            guard fields["pick_code"] == "new", let cdn else { return .init(status: 404) }
            payload["data"] = ["81": ["url": ["url": cdn.absoluteString]]]
        case "/open/ufile/update":
            guard let id = fields["file_id"], let i = files.firstIndex(where: { $0["fid"] == id }),
                  let name = fields["file_name"], !name.isEmpty else { return .init(status: 400) }
            if outcome == .stageRenameFailed && id == "81" && name == "Ballad.flac" {
                payload = ["state": false, "code": 50000, "message": "rename failed"]
                break
            }
            // Real 115 `/open/ufile/update` silently keeps the file's original extension even when
            // `file_name` requests another extension, returning state=true with the requested name.
            let existingName = files[i]["fn"] ?? ""
            let existingExt = (existingName as NSString).pathExtension
            let effectiveName: String
            if !existingExt.isEmpty && (name as NSString).pathExtension != existingExt {
                effectiveName = (name as NSString).deletingPathExtension + "." + existingExt
            } else {
                effectiveName = name
            }
            // Real 115 `/open/ufile/update` rejects renaming onto an existing sibling name with 20004.
            if files.contains(where: { $0["fid"] != id && $0["fn"]?.caseInsensitiveCompare(effectiveName) == .orderedSame }) {
                payload = ["state": false, "code": 20004, "message": "很抱歉，该目录名称已存在。"]
                break
            }
            files[i]["fn"] = effectiveName
        case "/open/ufile/delete":
            guard fields["parent_id"] == "42", let id = fields["file_ids"] else { return .init(status: 400) }
            if outcome == .denied && id == "71" { return .init(status: 403) }
            files.removeAll { $0["fid"] == id }
            if outcome == .lostDeleteReply && id == "71" { return .init(status: 500) }
        default: return .init(status: 404)
        }
        return .init(status: 200, body: (try? JSONSerialization.data(withJSONObject: payload)) ?? Data())
    }
}

private final class CloudHTTPFixtures: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: CloudHTTPFixture] = [:]
    func insert(_ fixture: CloudHTTPFixture) { lock.withLock { values[fixture.id] = fixture } }
    func remove(_ id: String) { _ = lock.withLock { values.removeValue(forKey: id) } }
    func get(_ id: String) -> CloudHTTPFixture? { lock.withLock { values[id] } }
}

private final class CloudHTTPProtocol: URLProtocol, @unchecked Sendable {
    static let fixtures = CloudHTTPFixtures()
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let id = request.value(forHTTPHeaderField: "X-Fixture-ID"),
              let fixture = Self.fixtures.get(id) else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL)); return
        }
        let result = fixture.response(to: request)
        let response = HTTPURLResponse(url: request.url!, statusCode: result.status,
                                       httpVersion: "HTTP/1.1", headerFields: result.headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: result.body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

final class CloudClock: @unchecked Sendable {
    private let lock = NSLock()
    private var instant: TimeInterval = 0
    private var recorded: [TimeInterval] = []
    private var sleepers: [UUID: (TimeInterval, CheckedContinuation<Void, Error>)] = [:]
    var now: TimeInterval { lock.withLock { instant } }
    var starts: [TimeInterval] { lock.withLock { recorded } }
    func recordStart() { lock.withLock { recorded.append(instant) } }
    func advance(to value: TimeInterval) {
        let ready = lock.withLock {
            instant = value
            let ready = sleepers.filter { $0.value.0 <= value }
            for id in ready.keys { sleepers.removeValue(forKey: id) }
            return Array(ready.values)
        }
        for (_, continuation) in ready { continuation.resume() }
    }
    private func sleep(_ interval: TimeInterval) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                lock.withLock {
                    if Task.isCancelled { continuation.resume(throwing: CancellationError()) }
                    else { sleepers[id] = (instant + interval, continuation) }
                }
            }
        } onCancel: {
            self.lock.withLock { self.sleepers.removeValue(forKey: id) }?.1.resume(throwing: CancellationError())
        }
    }
    func waitForSleep(at deadline: TimeInterval, count: Int = 1) async throws {
        for _ in 0..<10000 {
            if lock.withLock({ sleepers.values.filter { abs($0.0 - deadline) < 0.00001 }.count >= count }) { return }
            try await Task.sleep(for: .milliseconds(1))
        }
        throw URLError(.timedOut)
    }
    var timing: RequestExecutor.Timing {
        .init(now: { self.now }, sleep: { try await self.sleep($0) })
    }
}

/// An in-process HTTP peer exercises URLSession bytes/download transports,
/// including temporary-file creation. It never contacts a provider.
final class LocalCloudServer: @unchecked Sendable {
    private let listener: NWListener
    private let response: CloudHTTPFixture.Response
    private let bodyChunkDelay: TimeInterval?
    private let queue = DispatchQueue(label: "CloudRequestTests.server")
    private let lock = NSLock()
    private var connections: [NWConnection] = []
    private var headers: [String] = []
    var requestCount: Int { lock.withLock { headers.count } }
    var connectionCount: Int { lock.withLock { connections.count } }
    var requestHeaders: String { lock.withLock { headers.joined(separator: "\n") } }

    init(response: CloudHTTPFixture.Response, holdConnections: Bool = false, bodyChunkDelay: TimeInterval? = nil) throws {
        self.response = response
        self.bodyChunkDelay = bodyChunkDelay
        listener = try NWListener(using: .tcp, on: .any)
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { connection.cancel(); return }
            self.lock.withLock { self.connections.append(connection) }
            connection.start(queue: self.queue)
            if !holdConnections { self.receive(connection, buffered: Data()) }
        }
    }
    func start() async throws -> URL {
        listener.start(queue: queue)
        for _ in 0..<10000 {
            if let port = listener.port, port.rawValue != 0 { return URL(string: "http://127.0.0.1:\(port.rawValue)/fixture")! }
            try await Task.sleep(for: .milliseconds(1))
        }
        throw URLError(.timedOut)
    }
    func stop() {
        listener.cancel()
        lock.withLock { connections }.forEach { $0.cancel() }
    }
    private func receive(_ connection: NWConnection, buffered: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, complete, error in
            guard let self, error == nil else { connection.cancel(); return }
            var input = buffered
            input.append(data ?? Data())
            guard input.range(of: Data("\r\n\r\n".utf8)) != nil else {
                if complete { connection.cancel() }
                else { self.receive(connection, buffered: input) }
                return
            }
            self.lock.withLock { self.headers.append(String(decoding: input, as: UTF8.self)) }
            var head = "HTTP/1.1 \(self.response.status) Fixture\r\nConnection: close\r\nContent-Length: \(self.response.body.count)\r\n"
            for (key, value) in self.response.headers { head += "\(key): \(value)\r\n" }
            var payload = Data((head + "\r\n").utf8)
            if let delay = self.bodyChunkDelay {
                connection.send(content: payload, completion: .contentProcessed { error in
                    guard error == nil else { connection.cancel(); return }
                    self.sendBody(connection, index: 0, delay: delay)
                })
                return
            }
            payload.append(self.response.body)
            connection.send(content: payload, contentContext: .finalMessage, isComplete: true,
                            completion: .contentProcessed { _ in connection.cancel() })
        }
    }

    private func sendBody(_ connection: NWConnection, index: Int, delay: TimeInterval) {
        guard index < response.body.count else { connection.cancel(); return }
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { connection.cancel(); return }
            connection.send(content: Data([self.response.body[index]]), completion: .contentProcessed { error in
                guard error == nil else { connection.cancel(); return }
                self.sendBody(connection, index: index + 1, delay: delay)
            })
        }
    }
}

/// 限频间隔、退避这类短等待即时完成,时钟跟着往前走,测试不真的睡;请求的总超时(几十秒起)照常真睡,
/// 请求结束时被取消,不会抢在请求前面判超时。
final class CloudAdvancingClock: @unchecked Sendable {
    private let lock = NSLock()
    private var instant: TimeInterval = 0
    func advance(by interval: TimeInterval) { lock.withLock { instant += interval } }
    var timing: RequestExecutor.Timing {
        .init(now: { self.lock.withLock { self.instant } },
              sleep: { interval in
                  guard interval <= 10 else {
                      try await Task.sleep(for: .seconds(interval))
                      return
                  }
                  self.lock.withLock { self.instant += max(0, interval) }
              })
    }
}

final class CloudTestCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func increment() { lock.withLock { count += 1 } }
}

final class RemoteConnectionProbeTests: XCTestCase {
    func testS3ConnectSharesOneProbeWithoutFollowingContinuationTokens() async throws {
        let body = Data("""
        <ListBucketResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/">
        <IsTruncated>true</IsTruncated><NextContinuationToken>second</NextContinuationToken>
        <Contents><Key>first.flac</Key><Size>10</Size></Contents></ListBucketResult>
        """.utf8)
        let server = try LocalCloudServer(response: .init(status: 200, body: body))
        defer { server.stop() }
        let url = try await server.start()
        let source = S3Source(
            sourceID: UUID().uuidString, endpoint: "127.0.0.1", port: url.port, region: "us-east-1",
            bucket: "music", accessKey: "fixture", secretKey: "fixture", useSsl: false
        )
        async let first: Void = source.connect()
        async let second: Void = source.connect()
        _ = try await (first, second)
        try await source.connect()
        XCTAssertEqual(server.requestCount, 1)
        XCTAssertNotNil(server.requestHeaders.range(of: #"[?&]max-keys=1[& ]"#, options: .regularExpression))
        XCTAssertFalse(server.requestHeaders.contains("continuation-token"))
        await source.disconnect()
        try await source.connect()
        XCTAssertEqual(server.requestCount, 2)
        await source.disconnect()
    }

    func testFailedS3ProbeDoesNotPreventRetry() async throws {
        let server = try LocalCloudServer(response: .init(status: 403))
        defer { server.stop() }
        let url = try await server.start()
        let source = S3Source(
            sourceID: UUID().uuidString, endpoint: "127.0.0.1", port: url.port, region: "us-east-1",
            bucket: "music", accessKey: "fixture", secretKey: "fixture", useSsl: false
        )
        for _ in 0..<2 {
            do {
                try await source.connect()
                XCTFail("A rejected bucket must not be marked as connected")
            } catch SourceError.authenticationFailed {}
        }
        XCTAssertEqual(server.requestCount, 2)
        await source.disconnect()
    }

    func testConcurrentWebDAVConnectionsShareTheRootProbe() async throws {
        let body = Data("""
        <D:multistatus xmlns:D="DAV:"><D:response><D:href>/</D:href><D:propstat>
        <D:prop><D:resourcetype><D:collection/></D:resourcetype></D:prop>
        <D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response></D:multistatus>
        """.utf8)
        let server = try LocalCloudServer(response: .init(status: 207, body: body))
        defer { server.stop() }
        let url = try await server.start()
        let source = WebDAVSource(
            sourceID: UUID().uuidString, host: "127.0.0.1", port: try XCTUnwrap(url.port),
            useSsl: false, username: "", password: ""
        )
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<8 { group.addTask { try await source.connect() } }
            try await group.waitForAll()
        }
        XCTAssertEqual(server.requestCount, 1)
        XCTAssertTrue(server.requestHeaders.lowercased().contains("depth: 0"))
        await source.disconnect()
    }
}
