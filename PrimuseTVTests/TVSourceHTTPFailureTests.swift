#if os(tvOS)
import Foundation
import PrimuseKit
import XCTest
@testable import PrimuseTV

final class TVSourceHTTPFailureTests: XCTestCase {
    func testCreationSeparatesAuthenticationOTPAndTransportFailures() async {
        struct RejectingLister: TVDirectoryLister {
            let error: any Error
            func list(_ path: String) async throws -> [TVDirEntry] { throw error }
        }
        let source = MusicSource(name: "Library", type: .webdav, host: "dav.example")
        let cases: [(any Error, TVSourceDraftLogin.Result)] = [
            (SourceError.authenticationFailed, .failed(PMString("ext.tv.test.authFailed"))),
            (HTTPResponseFailure(statusCode: 401), .failed(PMString("ext.tv.test.authFailed"))),
            (StreamResolveError.needs2FA, .needsTwoFactor),
            (URLError(.timedOut), .failed(PMString("ext.tv.source.error.unreachable"))),
            (CancellationError(), .cancelled)
        ]
        for (error, expected) in cases {
            let result = await TVSourceDraftLogin.check(source: source) { _ in RejectingLister(error: error) }
            XCTAssertEqual(result, expected)
        }
        let emptyServer = TVTimingOutLister(folders: [:], slowPaths: [], timeouts: 0)
        let result = await TVSourceDraftLogin.check(source: source) { _ in emptyServer }
        XCTAssertEqual(result, .connected)
        let paths = await emptyServer.listed
        XCTAssertEqual(paths, ["/"])
        let corrected = await TVSourceDraftLogin.check(source: source) { candidate in
            if candidate.basePath == "/dav" { return emptyServer }
            return RejectingLister(error: RemoteDirectoryHTTPStatusError(service: "WebDAV", statusCode: 405))
        }
        guard case .corrected(let config) = corrected else { return XCTFail("Expected a validated DAV path") }
        XCTAssertEqual(config.publicEndpoint?.pathPrefix, "/dav")
        XCTAssertNil(config.selectedRoute)
    }

    func testDraftResultCannotAuthorizeChangedAddressOrSecret() {
        var source = MusicSource(id: "draft", name: "Music", type: .synology, host: "nas.invalid",
                                 username: "tester", authType: .password)
        func login(_ password: String) -> TVSourceDraftLogin {
            TVSourceDraftLogin(source: source, password: password, accessCode: "")
        }
        let original = login("password")
        source.modifiedAt = .now
        source.deviceId = "verified"
        XCTAssertEqual(original, login("password"))
        XCTAssertNotEqual(original, login(" password "))
        source.host = "other.invalid"
        XCTAssertNotEqual(original, login("password"))
    }

    func testTokenRefreshHonorsSharedCooldownWithoutReplay() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [TVTokenQuotaProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        TVTokenQuotaProtocol.lock.withLock { TVTokenQuotaProtocol.requests = 0 }
        let requests = OAuthTokenRequests(registry: RequestQuotaRegistry())
        for _ in 0..<2 {
            do {
                _ = try await CloudDriveHelper(sourceID: UUID().uuidString).tokenRequest(
                    URLRequest(url: URL(string: "https://oauth.example/token")!), clientID: "fixture",
                    session: session, requests: requests)
                XCTFail("Expected token endpoint cooldown")
            } catch let failure as HTTPResponseFailure {
                XCTAssertEqual(failure.statusCode, 429)
                XCTAssertGreaterThan(failure.retryAfter ?? 0, 3590)
            }
        }
        XCTAssertEqual(TVTokenQuotaProtocol.lock.withLock { TVTokenQuotaProtocol.requests }, 1)
    }

    func testHTTPFailuresUseTheSharedLocalizedSourcePresentation() {
        for status in [200, 403, 429, 503] {
            let failure = HTTPResponseFailure(statusCode: status, retryAfter: 2.2, isRateLimited: status == 200)
            XCTAssertEqual(TVSourceErrorText.message(error: failure), PMString("request.rateLimited.wait", 3.0))
            XCTAssertFalse(TVSourceErrorText.isSilent(failure))
        }
        for status in [401, 403] {
            XCTAssertEqual(TVSourceErrorText.message(error: HTTPResponseFailure(statusCode: status)), PMString("ext.tv.test.authFailed"))
        }
        XCTAssertEqual(TVSourceErrorText.message(error: HTTPResponseFailure(statusCode: 500)), PMString("ext.tv.playback.httpError", 500))
        XCTAssertTrue(TVSourceErrorText.isSilent(CancellationError()))
    }

    /// 一个文件夹的列目录请求超时一次、三次:先扫别的,最后歇一会儿再列它,整轮扫完;补列三次还不行才停下留着续扫。
    @MainActor
    func testFolderThatTimesOutAFewTimesDoesNotEndTheScan() async throws {
        let folders: [String: [TVDirEntry]] = [
            "/": [.init(name: "A", isDir: true, size: 0, path: "/A"), .init(name: "B", isDir: true, size: 0, path: "/B")],
            "/A": [.init(name: "one.mp3", isDir: false, size: 4096, path: "/A/one.mp3")],
            "/B": [.init(name: "two.mp3", isDir: false, size: 4096, path: "/B/two.mp3")],
        ]
        let once = ["/", "/A", "/B", "/A"]
        for (timeouts, listed) in [(1, once), (3, once + ["/A", "/A"]), (Int.max, once + ["/A", "/A"])] {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
            defer { try? FileManager.default.removeItem(at: url) }
            let lister = TVTimingOutLister(folders: folders, slowPaths: ["/A"], timeouts: timeouts)
            let scanner = TVSourceScanner(metadataInspections: TVMetadataInspectionStore(url: url))
            scanner.listingPauses = (short: [0.01, 0.01, 0.01], long: [])
            let result = await scanner.scan(
                source: MusicSource(id: UUID().uuidString, name: "Slow folders", type: .pcloud), lister: lister,
                dirs: ["/"], credential: nil, existingSongs: [], defersMetadata: true,
                onSkeletonBatch: { _ in }, onMetadataBatch: { _ in }
            )
            let requests = await lister.listed
            XCTAssertEqual(requests, listed)
            XCTAssertEqual(result.enumerationCompleted, timeouts <= 3)
            XCTAssertEqual(result.songs.count, timeouts <= 3 ? 2 : 1)
            XCTAssertEqual(result.resumeState.pendingDirectories, timeouts <= 3 ? [] : ["/A"])
        }
    }

    /// 音乐源列到一半不应答了:不把剩下的文件夹一个个撞一遍,一次比一次歇得久,还是不行才停下,没列的都留在断点里。
    @MainActor
    func testSourceThatStopsAnsweringIsNotAskedForEveryFolderLeft() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        defer { try? FileManager.default.removeItem(at: url) }
        let names = (0..<20).map { "F\($0)" }
        let paths = Set(names.map { "/" + $0 })
        let lister = TVTimingOutLister(
            folders: ["/": names.map { TVDirEntry(name: $0, isDir: true, size: 0, path: "/" + $0) }], slowPaths: paths, timeouts: .max
        )
        let scanner = TVSourceScanner(metadataInspections: TVMetadataInspectionStore(url: url))
        scanner.listingPauses = (short: [0.01, 0.01, 0.01], long: [0.02, 0.02])
        let result = await scanner.scan(
            source: MusicSource(id: UUID().uuidString, name: "Silent drive", type: .pcloud), lister: lister,
            dirs: ["/"], credential: nil, existingSongs: [], defersMetadata: true,
            onSkeletonBatch: { _ in }, onMetadataBatch: { _ in }
        )
        let requests = await lister.listed
        XCTAssertEqual(requests.count, 1 + 2 + 5, "the root, two folders, then one in each of five more rounds")
        XCTAssertFalse(result.enumerationCompleted)
        XCTAssertEqual(Set(result.resumeState.pendingDirectories), paths)
    }

    /// Audiobookshelf 走到一半网络断了一下:这一页清单、这一批书隔一会儿再要,不从头来,也不当成没读到。
    @MainActor
    func testAudiobookshelfWalkAsksAgainForWhatDidNotArrive() async throws {
        let list = "/api/libraries/lib/items", batch = "/api/items/batch/get"
        // 一批书没要到时会单独再要这一本(两次),再问一个小请求看服务器还在不在:都没答上来才算网络断了。
        let server = TVScriptedServer([
            list: [.timesOut], batch: [.timesOut], "/api/items/one": [.timesOut, .timesOut], "/api/libraries": [.answers, .timesOut],
        ])
        let transport = AudiobookshelfRequestTransport(data: { request in
            let url = try XCTUnwrap(request.url)
            var book: [String: Any] = ["id": "one", "libraryId": "lib", "mediaType": "book"]
            let body: [String: Any]
            switch url.path {
            case "/api/libraries":
                body = ["libraries": [["id": "lib", "name": "Books", "mediaType": "book"]]]
            case list:
                book["media"] = ["numTracks": 1, "metadata": ["title": "One"]] as [String: Any]
                body = ["total": 1, "results": [book]]
            case batch:
                let file: [String: Any] = ["ino": "one-1", "index": 1, "duration": 60.0,
                                           "metadata": ["filename": "1.mp3", "ext": ".mp3", "size": 1_000] as [String: Any]]
                book["media"] = ["metadata": ["title": "One"], "audioFiles": [file]] as [String: Any]
                body = ["libraryItems": [book]]
            default:
                body = ["mediaProgress": [Any]()]
            }
            return try await server.answer(url.path, url: url, body: try JSONSerialization.data(withJSONObject: body))
        }, download: { _ in throw URLError(.unsupportedURL) })
        let store = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        defer { try? FileManager.default.removeItem(at: store) }
        let scanner = TVSourceScanner(metadataInspections: TVMetadataInspectionStore(url: store))
        scanner.listingPauses = (short: [0.01, 0.01, 0.01], long: [])
        var found: [String] = []
        let source = MusicSource(id: UUID().uuidString, name: "Books", type: .audiobookshelf, host: "books.invalid", authType: .apiKey)
        try await scanner.scanAudiobookshelf(
            source: source,
            credential: SourceCredential(token: "fixture"),
            existing: TVScanExistingSongCatalog(sourceID: source.id, catalog: nil, inlineSongs: []),
            reread: true, retainsResultSongs: false, transport: transport,
            keepID: { _ in }, keepSong: { _ in }, onSong: { found.append($0.id) }
        )
        XCTAssertEqual(found.count, 1)
        XCTAssertFalse(scanner.catalogDriftObserved, "nothing was missed")
        for request in [list, batch] {
            let asked = await server.count(of: request)
            XCTAssertEqual(asked, 2, request)
        }
    }

    /// Songloft 的第二页超时、走完之后核对的请求碰上反向代理代答 502:都隔一会儿再要,前面的页不重来。
    @MainActor
    func testSongloftWalkAsksAgainForWhatDidNotArrive() async throws {
        let pageSize = SongloftAPIProtocol.pageSize
        let total = pageSize + 1
        // 走之前核对两次(按新增、按改动各一次),走完再核对一遍。
        let server = TVScriptedServer(["page \(pageSize)": [.timesOut], "newest": [.answers, .answers, .status(502)]])
        let transport = SongloftRequestTransport(data: { request in
            let url = try XCTUnwrap(request.url)
            if url.path.hasSuffix("/auth/login") {
                let tokens = Data(#"{"access_token":"token","refresh_token":"refresh","expires_in":3600}"#.utf8)
                return try await server.answer("login", url: url, body: tokens)
            }
            // 老版本没有有声书歌单,不问歌单。
            if url.path.hasSuffix("/version") { return try await server.answer("version", url: url, body: Data(), status: 404) }
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let offset = Int(query.first { $0.name == "offset" }?.value ?? "") ?? 0
            let limit = Int(query.first { $0.name == "limit" }?.value ?? "") ?? 0
            let newestFirst = query.contains(URLQueryItem(name: "order", value: "desc"))
            let songs = (offset..<min(total, offset + limit)).map { index -> [String: Any] in
                ["id": newestFirst ? total - index : index + 1, "type": "local", "title": "Song", "format": "mp3",
                 "updated_at": "2026-01-01T00:00:00Z"]
            }
            let body: [String: Any] = ["songs": songs, "limit": limit, "offset": offset, "total": total]
            return try await server.answer(
                newestFirst ? "newest" : "page \(offset)", url: url, body: try JSONSerialization.data(withJSONObject: body)
            )
        }, download: { _ in throw URLError(.unsupportedURL) })
        let store = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        defer { try? FileManager.default.removeItem(at: store) }
        let scanner = TVSourceScanner(metadataInspections: TVMetadataInspectionStore(url: store))
        scanner.listingPauses = (short: [0.01, 0.01, 0.01], long: [])
        var found: Set<String> = []
        let source = MusicSource(id: UUID().uuidString, name: "Songs", type: .songloft, host: "songs.invalid")
        try await scanner.scanSongloft(
            source: source,
            credential: SourceCredential(username: "listener", password: "fixture"),
            existing: TVScanExistingSongCatalog(sourceID: source.id, catalog: nil, inlineSongs: []),
            reread: true, retainsResultSongs: false, transport: transport,
            keepID: { _ in }, keepSong: { _ in }, onSong: { found.insert($0.id) }
        )
        XCTAssertEqual(found.count, total)
        XCTAssertFalse(scanner.catalogDriftObserved)
        let firstPage = await server.count(of: "page 0")
        XCTAssertEqual(firstPage, 1)
        let secondPage = await server.count(of: "page \(pageSize)")
        XCTAssertEqual(secondPage, 2)
    }

    /// 电视能列目录的网盘都要能按段读里面的文件:以前百度、阿里云盘这些一首都没读就记成「没能完整读取」。
    func testEveryCloudDriveTheTVScansCanAlsoReadItsFiles() async throws {
        for type in TVCloudConnectorFactory.supportedTypes {
            XCTAssertTrue(TVMetadataReaderPool.canRead(MusicSource(id: UUID().uuidString, name: "Drive", type: type)), type.rawValue)
        }
        let pool = TVMetadataReaderPool(source: MusicSource(id: UUID().uuidString, name: "Drive", type: .baiduPan), credential: nil)
        let reader = try await pool.reader(path: "/Album   One/Track.flac", size: 4096)
        let length = try await reader.contentLength()
        XCTAssertEqual(length, 4096)
        await pool.closeAll()
    }

    /// 读标签要的那一段由连接器去取:路径原样交给它(连续空格不能丢),第一次读之前先连上。
    func testCloudDriveRangeReaderAsksTheConnectorForTheExactPath() async throws {
        let connector = TVRangeOnlyConnector()
        let path = "/Album   One/Track.flac"
        let reader = TVCloudConnectorFactory.makeRangeReader(
            connector: connector, source: MusicSource(id: UUID().uuidString, name: "Drive", type: .drime),
            credential: nil, path: path, size: 4096
        )
        let data = try await reader.read(offset: 16, length: 4)
        XCTAssertEqual(data, Data([16, 17, 18, 19]))
        let requests = await connector.requests
        XCTAssertEqual(requests, ["connect", "\(path) 16 4"])
    }
}

private actor TVRangeOnlyConnector: MusicSourceConnector {
    nonisolated let sourceID = "range-only"
    private(set) var requests: [String] = []

    func connect() async throws { requests.append("connect") }
    func disconnect() async {}
    func listFiles(at path: String) async throws -> [RemoteFileItem] { [] }
    func localURL(for path: String) async throws -> URL { throw URLError(.unsupportedURL) }
    func streamData(for path: String) async throws -> AsyncThrowingStream<Data, Error> { throw URLError(.unsupportedURL) }
    func scanAudioFiles(from path: String) async throws -> AsyncThrowingStream<RemoteFileItem, Error> { throw URLError(.unsupportedURL) }
    func fetchRange(path: String, offset: Int64, length: Int64) async throws -> Data {
        requests.append("\(path) \(offset) \(length)")
        return Data((offset..<offset + length).map { UInt8($0) })
    }
}

/// 照写好的次序作答的假服务器:每一种请求头几次怎么答,用完了都照常。
private actor TVScriptedServer {
    enum Answer: Sendable { case answers, timesOut, status(Int) }
    private var script: [String: [Answer]]
    private var counts: [String: Int] = [:]

    init(_ script: [String: [Answer]]) { self.script = script }

    func count(of request: String) -> Int { counts[request] ?? 0 }

    func answer(_ request: String, url: URL, body: Data, status: Int = 200) throws -> (Data, URLResponse) {
        counts[request, default: 0] += 1
        var status = status
        if var left = script[request], !left.isEmpty {
            let next = left.removeFirst()
            script[request] = left
            switch next {
            case .answers: break
            case .timesOut: throw URLError(.timedOut)
            case .status(let code): status = code
            }
        }
        guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil) else {
            throw URLError(.badServerResponse)
        }
        return (body, response)
    }
}

private actor TVTimingOutLister: TVDirectoryLister {
    private let folders: [String: [TVDirEntry]]
    private let slowPaths: Set<String>
    private var timeouts: Int
    private(set) var listed: [String] = []

    init(folders: [String: [TVDirEntry]], slowPaths: Set<String>, timeouts: Int) {
        self.folders = folders
        self.slowPaths = slowPaths
        self.timeouts = timeouts
    }

    func list(_ path: String) async throws -> [TVDirEntry] {
        listed.append(path)
        if slowPaths.contains(path), timeouts > 0 {
            timeouts -= 1
            throw URLError(.timedOut)
        }
        return folders[path] ?? []
    }
}

private final class TVTokenQuotaProtocol: URLProtocol, @unchecked Sendable {
    static let lock = NSLock()
    nonisolated(unsafe) static var requests = 0
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "oauth.example" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.lock.withLock { Self.requests += 1 }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 429, httpVersion: nil,
            headerFields: ["Retry-After": "3600"])!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
#endif
