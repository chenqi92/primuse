import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// OpenList 连接器对着假服务器跑:`/d` 跳到网盘直链、百度的 User-Agent、直链过期重取、
/// 文件夹密码与两步验证变成选目录页能问的那两件事。
final class OpenListSourceTests: XCTestCase {
    func testRangeReadsFollowTheRedirectOnceThenReuseTheCDNLinkWithTheBaiduAgent() async throws {
        let fixture = OpenListHTTPFixture()
        defer { fixture.remove() }
        let source = fixture.makeSource()

        let first = try await source.fetchRange(path: "/Music/01.flac", offset: 0, length: 4)
        let second = try await source.fetchRange(path: "/Music/01.flac", offset: 4, length: 4)

        XCTAssertEqual(first, Data("ABCD".utf8))
        XCTAssertEqual(second, Data("EFGH".utf8))
        let media = fixture.requests.filter { $0.url?.path.hasPrefix("/ol/d/") == true || $0.url?.host == "d.pcs.baidu.com" }
        XCTAssertEqual(media.map { $0.url?.host ?? "" }, ["openlist.test", "d.pcs.baidu.com", "d.pcs.baidu.com"])
        XCTAssertEqual(media.first?.url?.query, "sign=s1")
        XCTAssertTrue(media.allSatisfy { $0.value(forHTTPHeaderField: "User-Agent") == "pan.baidu.com" })
        XCTAssertTrue(media.dropFirst().allSatisfy { $0.value(forHTTPHeaderField: "Authorization") == nil })
        XCTAssertEqual(media.last?.value(forHTTPHeaderField: "Range"), "bytes=4-7")
    }

    func testAnExpiredCDNLinkIsResolvedAgainThroughTheServer() async throws {
        let fixture = OpenListHTTPFixture()
        defer { fixture.remove() }
        let source = fixture.makeSource()

        _ = try await source.fetchRange(path: "/Music/01.flac", offset: 0, length: 4)
        fixture.expireFirstLink()
        let again = try await source.fetchRange(path: "/Music/01.flac", offset: 0, length: 4)

        XCTAssertEqual(again, Data("ABCD".utf8))
        XCTAssertEqual(fixture.requests.filter { $0.url?.path.hasPrefix("/ol/d/") == true }.count, 2)
        XCTAssertEqual(fixture.requests.last?.url?.path, "/file/second")
    }

    func testListingMapsFullPathsAndALockedFolderAsksForItsPassword() async throws {
        let fixture = OpenListHTTPFixture()
        defer { fixture.remove() }
        let source = fixture.makeSource()

        let items = try await source.listFiles(at: "/Music")
        XCTAssertEqual(items.map(\.path), ["/Music/01.flac"])
        XCTAssertEqual(items.first?.parentPath, "/Music")
        XCTAssertEqual(items.first?.size, 8)

        do {
            _ = try await source.listFiles(at: "/Locked")
            XCTFail("a password-protected folder must not list")
        } catch let error as RemoteLocationUnreadableError {
            XCTAssertEqual(error.reason, .passwordRequired)
            XCTAssertEqual(error.path, "/Locked")
            XCTAssertTrue(ScanDirectoryFailureKind.isUnreadable(error))
            let prompt = OpenListCredentialPrompt.request(for: error, source: fixture.musicSource)
            XCTAssertEqual(prompt?.kind, .folderPassword(path: "/Locked"))
        }
    }

    func testATwoFactorAccountTurnsIntoACodePromptAndUsesTheCodeOnce() async throws {
        let fixture = OpenListHTTPFixture(requiredCode: "246810")
        defer { fixture.remove() }
        let source = fixture.makeSource()

        do {
            try await source.connect()
            XCTFail("sign-in must stop for the verification code")
        } catch {
            XCTAssertTrue(error is SourceConnectionTerminalError)
            XCTAssertTrue(OpenListSessionStore.needsOneTimeCode(sourceID: fixture.sourceID))
            XCTAssertEqual(OpenListCredentialPrompt.request(for: error, source: fixture.musicSource)?.kind, .oneTimeCode)
        }

        OpenListSessionStore.setOneTimeCode("246810", sourceID: fixture.sourceID)
        try await source.connect()
        XCTAssertFalse(OpenListSessionStore.needsOneTimeCode(sourceID: fixture.sourceID))
        XCTAssertNil(OpenListSessionStore.takeOneTimeCode(sourceID: fixture.sourceID))
        XCTAssertEqual(fixture.lastLoginCode, "246810")
    }
}

/// 一台假的 OpenList:`/ol` 反代前缀下的接口,`/d` 302 到百度的下载节点。
final class OpenListHTTPFixture: @unchecked Sendable {
    let id = UUID().uuidString
    let sourceID = "openlist-\(UUID().uuidString)"
    private let lock = NSLock()
    private let requiredCode: String?
    private var sent: [URLRequest] = []
    private var firstLinkExpired = false
    private var redirects = 0
    private var loginCode: String?

    init(requiredCode: String? = nil) {
        self.requiredCode = requiredCode
        OpenListHTTPProtocol.register(self)
    }

    var requests: [URLRequest] { lock.withLock { sent } }
    var lastLoginCode: String? { lock.withLock { loginCode } }
    func expireFirstLink() { lock.withLock { firstLinkExpired = true } }
    func remove() {
        OpenListHTTPProtocol.unregister(id)
        OpenListSessionStore.deleteAll(sourceID: sourceID)
    }

    var musicSource: MusicSource {
        MusicSource(id: sourceID, name: "OpenList", type: .openList, host: "openlist.test", port: 443,
                    useSsl: true, username: "admin", basePath: "/ol")
    }

    func makeSource() -> OpenListSource {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [OpenListHTTPProtocol.self]
        configuration.httpAdditionalHeaders = ["X-OpenList-Fixture": id]
        return OpenListSource(
            sourceID: sourceID, host: "openlist.test", port: 443, useSsl: true, basePath: "/ol",
            username: "admin", password: "123456", sessionConfiguration: configuration
        )
    }

    func respond(to request: URLRequest) -> (status: Int, headers: [String: String], body: Data) {
        lock.withLock {
            sent.append(request)
            let url = request.url!
            let body = (try? JSONSerialization.jsonObject(with: Self.body(of: request))) as? [String: Any] ?? [:]
            func json(_ text: String) -> (Int, [String: String], Data) { (200, ["Content-Type": "application/json"], Data(text.utf8)) }
            switch (url.host ?? "", url.path) {
            case ("openlist.test", "/ol/api/public/settings"):
                return json(#"{"code":200,"message":"success","data":{"allow_indexed":"false","version":"v4.2.10"}}"#)
            case ("openlist.test", "/ol/api/auth/login/hash"):
                loginCode = body["otp_code"] as? String
                if let requiredCode, loginCode != requiredCode {
                    return json(#"{"code":402,"message":"Invalid 2FA code","data":null}"#)
                }
                return json(#"{"code":200,"message":"success","data":{"token":"jwt-1"}}"#)
            case ("openlist.test", "/ol/api/me"):
                return json(#"{"code":200,"message":"success","data":{"id":1,"username":"admin","password":"","base_path":"/","role":2,"disabled":false,"permission":16383,"otp":false}}"#)
            case ("openlist.test", "/ol/api/fs/list"):
                if body["path"] as? String == "/Locked" {
                    return json(#"{"code":403,"message":"password is incorrect or you have no permission","data":null}"#)
                }
                return json(#"{"code":200,"message":"success","data":{"content":[{"name":"01.flac","size":8,"is_dir":false,"modified":"2024-05-01T12:34:56+08:00","created":"2024-05-01T12:34:56+08:00","sign":"s1","thumb":"","type":3,"hashinfo":"null","hash_info":null}],"total":1,"readme":"","header":"","write":true,"provider":"BaiduNetdisk"}}"#)
            case ("openlist.test", "/ol/d/Music/01.flac"):
                redirects += 1
                let target = redirects == 1 ? "first" : "second"
                return (302, ["Location": "https://d.pcs.baidu.com/file/\(target)"], Data())
            case ("d.pcs.baidu.com", "/file/first") where firstLinkExpired:
                return (403, [:], Data("expired".utf8))
            case ("d.pcs.baidu.com", _):
                let bytes = Data("ABCDEFGH".utf8)
                let range = request.value(forHTTPHeaderField: "Range") ?? "bytes=0-7"
                let bounds = range.dropFirst("bytes=".count).split(separator: "-").compactMap { Int($0) }
                let start = bounds.first ?? 0
                let end = min(bounds.count > 1 ? bounds[1] : 7, 7)
                return (206, ["Content-Range": "bytes \(start)-\(end)/8"], bytes.subdata(in: start..<(end + 1)))
            default:
                return (404, [:], Data("404 page not found".utf8))
            }
        }
    }

    private static func body(of request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 1024)
        while true {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            data.append(contentsOf: buffer.prefix(count))
        }
        return data
    }
}

private final class OpenListHTTPProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var fixtures: [String: OpenListHTTPFixture] = [:]

    static func register(_ fixture: OpenListHTTPFixture) { lock.withLock { fixtures[fixture.id] = fixture } }
    static func unregister(_ id: String) { lock.withLock { _ = fixtures.removeValue(forKey: id) } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let id = request.value(forHTTPHeaderField: "X-OpenList-Fixture"),
              let fixture = Self.lock.withLock({ Self.fixtures[id] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        let result = fixture.respond(to: request)
        let response = HTTPURLResponse(url: request.url!, statusCode: result.status,
                                       httpVersion: "HTTP/1.1", headerFields: result.headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: result.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
