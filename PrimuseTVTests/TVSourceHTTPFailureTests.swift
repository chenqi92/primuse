#if os(tvOS)
import Foundation
import PrimuseKit
import XCTest
@testable import PrimuseTV

final class TVSourceHTTPFailureTests: XCTestCase {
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

    /// 一个文件夹的列目录请求超时一次:挪到最后再列一次,别的文件夹照常扫,整轮扫完;一直超时才停下留着续扫。
    @MainActor
    func testFolderThatTimesOutOnceDoesNotEndTheScan() async throws {
        let folders: [String: [TVDirEntry]] = [
            "/": [.init(name: "A", isDir: true, size: 0, path: "/A"), .init(name: "B", isDir: true, size: 0, path: "/B")],
            "/A": [.init(name: "one.mp3", isDir: false, size: 4096, path: "/A/one.mp3")],
            "/B": [.init(name: "two.mp3", isDir: false, size: 4096, path: "/B/two.mp3")],
        ]
        for (timeouts, listed) in [(1, ["/", "/A", "/B", "/A"]), (9, ["/", "/A", "/B", "/A"])] {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
            defer { try? FileManager.default.removeItem(at: url) }
            let lister = TVTimingOutLister(folders: folders, slowPath: "/A", timeouts: timeouts)
            let result = await TVSourceScanner(metadataInspections: TVMetadataInspectionStore(url: url)).scan(
                source: MusicSource(id: UUID().uuidString, name: "Slow folders", type: .pcloud), lister: lister,
                dirs: ["/"], credential: nil, existingSongs: [], defersMetadata: true,
                onSkeletonBatch: { _ in }, onMetadataBatch: { _ in }
            )
            let requests = await lister.listed
            XCTAssertEqual(requests, listed)
            XCTAssertEqual(result.enumerationCompleted, timeouts == 1)
            XCTAssertEqual(result.songs.count, timeouts == 1 ? 2 : 1)
            XCTAssertEqual(result.resumeState.pendingDirectories, timeouts == 1 ? [] : ["/A"])
        }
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

private actor TVTimingOutLister: TVDirectoryLister {
    private let folders: [String: [TVDirEntry]]
    private let slowPath: String
    private var timeouts: Int
    private(set) var listed: [String] = []

    init(folders: [String: [TVDirEntry]], slowPath: String, timeouts: Int) {
        self.folders = folders
        self.slowPath = slowPath
        self.timeouts = timeouts
    }

    func list(_ path: String) async throws -> [TVDirEntry] {
        listed.append(path)
        if path == slowPath, timeouts > 0 {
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
