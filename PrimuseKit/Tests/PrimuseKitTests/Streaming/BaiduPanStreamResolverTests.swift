import Foundation
import Testing
@testable import PrimuseKit

@Suite("BaiduPanStreamResolver", .serialized, .timeLimit(.minutes(1)))
struct BaiduPanStreamResolverTests {
    @Test("Cross-origin 302 redirect preserves User-Agent, Referer, and Range while stripping auth headers")
    func redirectedRequestPreservesBaiduHeadersAcrossOrigins() throws {
        let sourceURL = try #require(URL(string: "https://d.pcs.baidu.com/file/abc?sign=1"))
        var original = URLRequest(url: sourceURL)
        original.httpMethod = "GET"
        original.setValue(BaiduPanStreamResolver.userAgent, forHTTPHeaderField: "User-Agent")
        original.setValue(BaiduPanStreamResolver.referer, forHTTPHeaderField: "Referer")
        original.setValue("bytes=0-1023", forHTTPHeaderField: "Range")
        original.setValue("Bearer secret-token", forHTTPHeaderField: "Authorization")
        original.setValue("BDUSS=secret-cookie", forHTTPHeaderField: "Cookie")

        let cdnURL = try #require(URL(string: "https://qdall01.baidupcs.com/file/abc?expires=1"))
        let response = try #require(HTTPURLResponse(
            url: sourceURL,
            statusCode: 302,
            httpVersion: "HTTP/1.1",
            headerFields: ["Location": cdnURL.absoluteString]
        ))

        // Simulate CFNetwork stripping User-Agent and Referer on cross-origin redirect.
        var strippedCFNetworkRequest = URLRequest(url: cdnURL)
        strippedCFNetworkRequest.setValue("PrimuseTV/1.0 CFNetwork/3826.500", forHTTPHeaderField: "User-Agent")
        // 自定义的头系统照样带过去;经 FN Connect 打开的源会有网关的访问码。
        let accessCode = FnMusicAPIProtocol.accessCodeHeaders("4321")
        for (name, value) in accessCode { strippedCFNetworkRequest.setValue(value, forHTTPHeaderField: name) }

        let redirected = try #require(
            BaiduPanStreamResolver.redirectedRequest(
                from: original,
                response: response,
                newRequest: strippedCFNetworkRequest
            )
        )
        #expect(redirected.url == cdnURL)
        #expect(redirected.value(forHTTPHeaderField: "User-Agent") == "pan.baidu.com")
        #expect(redirected.value(forHTTPHeaderField: "Referer") == "https://pan.baidu.com/")
        #expect(redirected.value(forHTTPHeaderField: "Range") == "bytes=0-1023")
        #expect(redirected.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(redirected.value(forHTTPHeaderField: "Cookie") == nil)
        #expect(!accessCode.isEmpty)
        for name in accessCode.keys { #expect(redirected.value(forHTTPHeaderField: name) == nil) }
    }

    @Test("Multi-hop Baidu dispatcher 302 redirect preserves User-Agent and Referer until CDN target")
    func multiHopDispatcherRedirectPreservesHeaders() async throws {
        final class RequestRecorder: @unchecked Sendable {
            private let lock = NSLock()
            private var captured: [URLRequest] = []
            func append(_ request: URLRequest) { lock.withLock { captured.append(request) } }
            var all: [URLRequest] { lock.withLock { captured } }
        }
        let recorder = RequestRecorder()
        let fixtureID = UUID().uuidString
        BaiduRedirectTestProtocol.register(id: fixtureID) { request in
            recorder.append(request)
            let url = request.url!
            if request.httpMethod == "HEAD" {
                if url.host == "pan.baidu.com" {
                    return (302, ["Location": "https://d.pcs.baidu.com/file/999?sign=hop1"], Data())
                }
                if url.host == "d.pcs.baidu.com" {
                    return (302, ["Location": "https://nj02all01.baidupcs.com/file/999?fin=hop2"], Data())
                }
            }
            if url.path.contains("multimedia") {
                return (200, [:], Data(#"{"errno":0,"list":[{"dlink":"https://pan.baidu.com/file/999?fid=1"}]}"#.utf8))
            }
            return (200, [:], Data(#"{"errno":0,"list":[{"server_filename":"track.flac","fs_id":999}]}"#.utf8))
        }
        defer { BaiduRedirectTestProtocol.unregister(id: fixtureID) }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [BaiduRedirectTestProtocol.self]
        config.httpAdditionalHeaders = ["X-Baidu-Fixture": fixtureID]
        let session = URLSession(configuration: config)

        let source = MusicSource(id: UUID().uuidString, name: "Baidu", type: .baiduPan)
        let song = Song(id: "s1", title: "Track", fileFormat: .flac, filePath: "/Music/track.flac", sourceID: source.id)
        let resolver = BaiduPanStreamResolver(session: session, quotaRegistry: RequestQuotaRegistry())
        let resolved = try await resolver.resolve(for: song, source: source, credential: .init(token: "tok"))

        #expect(resolved.url.absoluteString == "https://nj02all01.baidupcs.com/file/999?fin=hop2")
        #expect(resolved.headers["User-Agent"] == "pan.baidu.com")
        #expect(resolved.headers["Referer"] == "https://pan.baidu.com/")

        let heads = recorder.all.filter { $0.httpMethod == "HEAD" }
        #expect(heads.count == 2)
        #expect(heads.map { $0.url?.host } == ["pan.baidu.com", "d.pcs.baidu.com"])
        #expect(heads.allSatisfy { $0.value(forHTTPHeaderField: "User-Agent") == "pan.baidu.com" })
        #expect(heads.allSatisfy { $0.value(forHTTPHeaderField: "Referer") == "https://pan.baidu.com/" })
    }

    @Test("server_filename fallback matches NFC/NFD decomposed Traditional Chinese and accented names")
    func fsIdMatchesNFCNormalizedFilenames() async throws {
        // Decomposed NFD / CJK compatibility ideograph vs precomposed NFC scalar sequences.
        let rawName = "紙船的回聲 - 劉擬聲 (\u{F990}曲 Cafe\u{0301}).flac"
        let nfcTraditional = rawName.precomposedStringWithCanonicalMapping
        let nfdTraditional = rawName.decomposedStringWithCanonicalMapping
        #expect(Array(nfcTraditional.unicodeScalars) != Array(nfdTraditional.unicodeScalars))

        let entriesWithNFC: [[String: Any]] = [
            ["server_filename": nfcTraditional, "fs_id": Int64(88_001_234)]
        ]
        #expect(BaiduPanStreamResolver.fsId(in: entriesWithNFC, name: nfdTraditional) == 88_001_234)

        let entriesWithNFD: [[String: Any]] = [
            ["server_filename": nfdTraditional, "fs_id": "88005678"]
        ]
        #expect(BaiduPanStreamResolver.fsId(in: entriesWithNFD, name: nfcTraditional) == 88_005_678)

        // End-to-end resolve when Song.filePath carries NFD and Baidu list API returns NFC.
        let fixtureID = UUID().uuidString
        BaiduRedirectTestProtocol.register(id: fixtureID) { request in
            let url = request.url!
            if request.httpMethod == "HEAD" {
                return (302, ["Location": "https://cdn.baidupcs.com/file/88001234"], Data())
            }
            if url.path.contains("multimedia") {
                return (200, [:], Data(#"{"errno":0,"list":[{"dlink":"https://d.pcs.baidu.com/file/88001234"}]}"#.utf8))
            }
            let payload: [String: Any] = [
                "errno": 0,
                "list": [["server_filename": nfcTraditional, "fs_id": 88_001_234]],
            ]
            return (200, [:], try JSONSerialization.data(withJSONObject: payload))
        }
        defer { BaiduRedirectTestProtocol.unregister(id: fixtureID) }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [BaiduRedirectTestProtocol.self]
        config.httpAdditionalHeaders = ["X-Baidu-Fixture": fixtureID]
        let session = URLSession(configuration: config)

        let source = MusicSource(id: UUID().uuidString, name: "Baidu", type: .baiduPan)
        let song = Song(
            id: "s-nfc",
            title: "紙船的回聲",
            fileFormat: .flac,
            filePath: "/華語經典/\(nfdTraditional)",
            sourceID: source.id
        )
        let resolver = BaiduPanStreamResolver(session: session, quotaRegistry: RequestQuotaRegistry())
        let stream = try await resolver.resolve(for: song, source: source, credential: .init(token: "tok"))
        #expect(stream.url.absoluteString == "https://cdn.baidupcs.com/file/88001234")
    }

    @Test("Diagnostic logger records specific reason on missing credential, fs_id miss, empty dlink, and missing Location")
    func diagnosticLoggerRecordsSpecificFailureReasons() async throws {
        final class LogBox: @unchecked Sendable {
            private let lock = NSLock()
            private var lines: [String] = []
            func append(_ line: String) { lock.withLock { lines.append(line) } }
            var joined: String { lock.withLock { lines.joined(separator: "\n") } }
        }

        let source = MusicSource(id: "baidu-src-12345678", name: "Baidu", type: .baiduPan)
        let song = Song(id: "s1", title: "紙船的回聲", fileFormat: .flac, filePath: "/Music/紙船的回聲.flac", sourceID: source.id)

        // 1. Missing credential
        let missingLogs = LogBox()
        await #expect(throws: StreamResolveError.missingCredential) {
            try await BaiduPanStreamResolver.$diagnosticLogger.withValue({ missingLogs.append($0) }) {
                try await BaiduPanStreamResolver(quotaRegistry: RequestQuotaRegistry())
                    .resolve(for: song, source: source, credential: SourceCredential())
            }
        }
        #expect(missingLogs.joined.contains("missing credential"))

        // 2. fs_id miss, empty dlink, missing Location
        for mode in ["fsid", "dlink", "location"] {
            let box = LogBox()
            let fixtureID = UUID().uuidString
            BaiduRedirectTestProtocol.register(id: fixtureID) { request in
                let url = request.url!
                if request.httpMethod == "HEAD" {
                    return (302, [:], Data())
                }
                if url.path.contains("multimedia") {
                    let body = mode == "dlink"
                        ? #"{"errno":0,"list":[{"dlink":""}]}"#
                        : #"{"errno":0,"list":[{"dlink":"https://d.pcs.baidu.com/file/1"}]}"#
                    return (200, [:], Data(body.utf8))
                }
                let listBody = mode == "fsid"
                    ? #"{"errno":0,"list":[{"server_filename":"other.flac","fs_id":1}]}"#
                    : #"{"errno":0,"list":[{"server_filename":"紙船的回聲.flac","fs_id":1}]}"#
                return (200, [:], Data(listBody.utf8))
            }
            defer { BaiduRedirectTestProtocol.unregister(id: fixtureID) }

            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [BaiduRedirectTestProtocol.self]
            config.httpAdditionalHeaders = ["X-Baidu-Fixture": fixtureID]
            let session = URLSession(configuration: config)

            await #expect(throws: StreamResolveError.cannotBuildURL) {
                try await BaiduPanStreamResolver.$diagnosticLogger.withValue({ box.append($0) }) {
                    try await BaiduPanStreamResolver(session: session, quotaRegistry: RequestQuotaRegistry())
                        .resolve(for: song, source: source, credential: .init(token: "tok"))
                }
            }
            if mode == "fsid" { #expect(box.joined.contains("fsId miss")) }
            if mode == "dlink" { #expect(box.joined.contains("empty dlink")) }
            if mode == "location" { #expect(box.joined.contains("Location")) }
        }
    }

    @Test("A file replaced under the same name is found again although the folder's listing was kept")
    func aReplacedFileIsListedAgain() async throws {
        final class Server: @unchecked Sendable {
            private let lock = NSLock()
            private var id = 101, lists = 0
            func replace() { lock.withLock { id = 202 } }
            func list() -> Int { lock.withLock { lists += 1; return id } }
            var current: Int { lock.withLock { id } }
            var listCalls: Int { lock.withLock { lists } }
        }
        let server = Server()
        let fixtureID = UUID().uuidString
        BaiduRedirectTestProtocol.register(id: fixtureID) { request in
            let url = request.url!
            if request.httpMethod == "HEAD" { return (302, ["Location": "https://cdn.baidupcs.com\(url.path)"], Data()) }
            if url.path.contains("multimedia") {
                let asked = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "fsids" }?.value
                guard asked == "[\(server.current)]" else { return (200, [:], Data(#"{"errno":0,"list":[]}"#.utf8)) }
                return (200, [:], Data(#"{"errno":0,"list":[{"dlink":"https://d.pcs.baidu.com/file/\#(server.current)"}]}"#.utf8))
            }
            return (200, [:], Data(#"{"errno":0,"list":[{"server_filename":"01.flac","fs_id":\#(server.list())}]}"#.utf8))
        }
        defer { BaiduRedirectTestProtocol.unregister(id: fixtureID) }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [BaiduRedirectTestProtocol.self]
        config.httpAdditionalHeaders = ["X-Baidu-Fixture": fixtureID]
        let source = MusicSource(id: UUID().uuidString, name: "Baidu", type: .baiduPan)
        let resolver = BaiduPanStreamResolver(session: URLSession(configuration: config), quotaRegistry: RequestQuotaRegistry())
        let song = Song(id: "01", title: "01", fileFormat: .flac, filePath: "/Album/01.flac", sourceID: source.id)
        let first = try await resolver.resolve(for: song, source: source, credential: SourceCredential(token: "tok"))
        #expect(first.url.path == "/file/101")
        server.replace()
        let second = try await resolver.resolve(for: song, source: source, credential: SourceCredential(token: "tok"))
        #expect(second.url.path == "/file/202")
        #expect(server.listCalls == 2)
    }

    @Test("Sibling audio and cover.jpg reuse cached directory listing and refresh once on cache miss")
    func siblingFilesReuseCachedDirectoryListingAndRefreshOnMiss() async throws {
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            var listCalls = 0
            var includeThirdTrack = false
            func recordList() -> Bool {
                lock.withLock {
                    listCalls += 1
                    return includeThirdTrack
                }
            }
        }
        let state = Counter()
        let fixtureID = UUID().uuidString
        BaiduRedirectTestProtocol.register(id: fixtureID) { request in
            let url = request.url!
            if request.httpMethod == "HEAD" {
                return (302, ["Location": "https://cdn.baidupcs.com\(url.path)"], Data())
            }
            if url.path.contains("multimedia") {
                let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
                let fsids = query.first(where: { $0.name == "fsids" })?.value ?? "[0]"
                let id = fsids.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
                return (200, [:], Data(#"{"errno":0,"list":[{"dlink":"https://d.pcs.baidu.com/file/\#(id)"}]}"#.utf8))
            }
            let includeThird = state.recordList()
            var items: [[String: Any]] = [
                ["server_filename": "01.flac", "fs_id": 101],
                ["server_filename": "02.flac", "fs_id": 102],
                ["server_filename": "cover.jpg", "fs_id": 109],
            ]
            if includeThird {
                items.append(["server_filename": "03.flac", "fs_id": 103])
            }
            return (200, [:], try JSONSerialization.data(withJSONObject: ["errno": 0, "list": items]))
        }
        defer { BaiduRedirectTestProtocol.unregister(id: fixtureID) }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [BaiduRedirectTestProtocol.self]
        config.httpAdditionalHeaders = ["X-Baidu-Fixture": fixtureID]
        let session = URLSession(configuration: config)

        let source = MusicSource(id: UUID().uuidString, name: "Baidu", type: .baiduPan)
        let resolver = BaiduPanStreamResolver(session: session, quotaRegistry: RequestQuotaRegistry())
        let cred = SourceCredential(token: "tok")

        for (name, expectedID) in [("01.flac", "101"), ("02.flac", "102"), ("cover.jpg", "109")] {
            let item = Song(id: name, title: name, fileFormat: .flac, filePath: "/Album/\(name)", sourceID: source.id)
            let stream = try await resolver.resolve(for: item, source: source, credential: cred)
            #expect(stream.url.absoluteString == "https://cdn.baidupcs.com/file/\(expectedID)")
            #expect(stream.headers["User-Agent"] == "pan.baidu.com")
            #expect(stream.headers["Referer"] == "https://pan.baidu.com/")
        }
        #expect(state.listCalls == 1)

        state.includeThirdTrack = true
        let added = Song(id: "03", title: "03", fileFormat: .flac, filePath: "/Album/03.flac", sourceID: source.id)
        let refreshedStream = try await resolver.resolve(for: added, source: source, credential: cred)
        #expect(refreshedStream.url.absoluteString == "https://cdn.baidupcs.com/file/103")
        #expect(state.listCalls == 2)

        await resolver.invalidateSession(sourceID: source.id)
        let afterInvalidate = Song(id: "01", title: "01", fileFormat: .flac, filePath: "/Album/01.flac", sourceID: source.id)
        _ = try await resolver.resolve(for: afterInvalidate, source: source, credential: cred)
        #expect(state.listCalls == 3)
    }
}

private final class BaiduRedirectTestProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) throws -> (Int, [String: String], Data)
    private static let lock = NSLock()
    private nonisolated(unsafe) static var handlers: [String: Handler] = [:]

    static func register(id: String, handler: @escaping Handler) {
        lock.withLock { handlers[id] = handler }
    }

    static func unregister(id: String) {
        lock.withLock { _ = handlers.removeValue(forKey: id) }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let id = request.value(forHTTPHeaderField: "X-Baidu-Fixture") ?? ""
        let handler = Self.lock.withLock { Self.handlers[id] }
        guard let handler, let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let (status, headers, body) = try handler(request)
            let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            if !body.isEmpty { client?.urlProtocol(self, didLoad: body) }
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}
