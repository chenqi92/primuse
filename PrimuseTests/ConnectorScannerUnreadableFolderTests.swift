import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// 一个读不了的子文件夹（SMB 空回执、换新会话又是空回执）、一个绕回上级的文件夹，都不能拖住整次扫描：跳过它、
/// 接着往下扫，扫描能扫完；读不了的那个下面已经在曲库里的照旧留着。选中的根本身读不了照旧算这次扫描失败。
final class ConnectorScannerUnreadableFolderTests: XCTestCase {
    private func scan(
        _ connector: UnreadableFolderConnector,
        existing: [Song] = []
    ) async throws -> (songs: [Song], pending: [String], skipped: Int) {
        let scanner = ConnectorScanner(connector: connector, sourceID: connector.sourceID)
        var songs: [Song] = []
        var pending: [String] = []
        for try await update in await scanner.scan(directories: ["/Music"], existingSongs: existing) {
            if update.carriesFullSnapshot { songs = update.songs }
            if let state = update.resumeState { pending = state.pendingDirectories }
        }
        return (songs, pending, await scanner.skippedUnreadableDirectoryCount)
    }

    func testUnreadableChildFolderIsSkippedAndTheScanFinishes() async throws {
        let connector = UnreadableFolderConnector(unreadable: ["/Music/B"])
        let kept = Song(id: "old-b", title: "B1", fileFormat: .flac, filePath: "/Music/B/B1.flac",
                        sourceID: connector.sourceID)
        let result = try await scan(connector, existing: [kept])
        XCTAssertEqual(result.skipped, 1)
        XCTAssertEqual(Set(result.songs.map(\.filePath)), ["/Music/A/A1.flac", "/Music/C/C1.flac", "/Music/B/B1.flac"])
        XCTAssertTrue(result.pending.isEmpty, "the skipped folder must not stay queued for an endless resume")
        let listed = await connector.listed
        XCTAssertEqual(listed.filter { $0 == "/Music/B" }.count, 1, "the unreadable folder is asked once per scan")
    }

    func testUnreadableSelectedRootStillFailsTheScan() async throws {
        let connector = UnreadableFolderConnector(unreadable: ["/Music"])
        do {
            _ = try await scan(connector)
            XCTFail("a selected root that cannot be read must fail the scan")
        } catch is RemoteLocationUnreadableError {
        }
    }

    func testAFolderThatLinksBackIntoTheTreeDoesNotRecurseForever() async throws {
        let connector = LoopingFolderConnector()
        let scanner = ConnectorScanner(connector: connector, sourceID: connector.sourceID)
        var songs: [Song] = []
        for try await update in await scanner.scan(directories: ["/Music"]) where update.carriesFullSnapshot {
            songs = update.songs
        }
        let listed = await connector.listed
        // 「link」指回 /Music：走到第三层重复就停下，扫描能扫完。
        XCTAssertLessThanOrEqual(listed.count, 4)
        XCTAssertFalse(listed.contains("/Music/link/link/link"))
        XCTAssertTrue(songs.contains { $0.filePath == "/Music/A.flac" })
    }

    func testAppleDoubleFilesAndHiddenSystemFoldersAreSkipped() async throws {
        let connector = HiddenArtifactsConnector()
        let scanner = ConnectorScanner(connector: connector, sourceID: connector.sourceID)
        var songs: [Song] = []
        for try await update in await scanner.scan(directories: ["/Music"]) where update.carriesFullSnapshot {
            songs = update.songs
        }
        let listed = await connector.listed
        XCTAssertEqual(Set(songs.map(\.filePath)), ["/Music/01.flac", "/Music/...And Justice for All/01.flac"])
        XCTAssertFalse(listed.contains("/Music/.Trash"))
        XCTAssertFalse(listed.contains("/Music/.dropbox.cache"))
    }
}

/// 文件一个字节都没变，第二次扫描不能给歌换封面：读标签读出来的内嵌封面留着，不让位给混合文件夹里那张 cover.jpg。
/// 没有内嵌封面的照旧用文件夹封面，歌旁边的同名图片照旧先用。
final class RescanKeepsEmbeddedCoverTests: XCTestCase {
    func testRescanningUnchangedFilesKeepsTheCoverReadFromTheFile() async throws {
        let connector = MixedFolderConnector()
        let first = try await scan(connector, existing: [])
        XCTAssertEqual(first["/Mix/01 Lantern.mp3"]?.coverArtFileName, "/Mix/cover.jpg")
        let embedded = "embedded-" + String(repeating: "a", count: 64) + ".jpg"
        let read = first.values.map { song -> Song in
            guard song.filePath != "/Mix/03 Plain.mp3" else { return song }
            var tagged = song
            tagged.coverArtFileName = embedded
            return tagged
        }
        let second = try await scan(connector, existing: read)
        XCTAssertEqual(second.count, 3)
        XCTAssertEqual(second["/Mix/01 Lantern.mp3"]?.coverArtFileName, embedded)
        XCTAssertEqual(second["/Mix/02 Harbor.mp3"]?.coverArtFileName, "/Mix/02 Harbor.jpg")
        XCTAssertEqual(second["/Mix/03 Plain.mp3"]?.coverArtFileName, "/Mix/cover.jpg")
    }

    private func scan(_ connector: MixedFolderConnector, existing: [Song]) async throws -> [String: Song] {
        let scanner = ConnectorScanner(connector: connector, sourceID: connector.sourceID)
        var songs: [Song] = []
        for try await update in await scanner.scan(directories: ["/Mix"], existingSongs: existing) where update.carriesFullSnapshot {
            songs = update.songs
        }
        return Dictionary(uniqueKeysWithValues: songs.map { ($0.filePath, $0) })
    }
}

private actor MixedFolderConnector: MusicSourceConnector {
    nonisolated let sourceID = "mixed-folder-" + UUID().uuidString
    func connect() async throws { }
    func disconnect() async { }
    func listFiles(at path: String) async throws -> [RemoteFileItem] {
        ["01 Lantern.mp3", "02 Harbor.mp3", "02 Harbor.jpg", "03 Plain.mp3", "cover.jpg"].map {
            RemoteFileItem(name: $0, path: "\(path)/\($0)", isDirectory: false, size: 1_000_000,
                           modifiedDate: Date(timeIntervalSince1970: 1_761_819_630), parentPath: path)
        }
    }
    func localURL(for path: String) async throws -> URL { throw SourceError.fileNotFound(path) }
    func streamData(for path: String) async throws -> AsyncThrowingStream<Data, Error> { .init { $0.finish() } }
    func scanAudioFiles(from path: String) async throws -> AsyncThrowingStream<RemoteFileItem, Error> { .init { $0.finish() } }
}

private actor HiddenArtifactsConnector: MusicSourceConnector {
    nonisolated let sourceID = "hidden-artifacts-" + UUID().uuidString
    private(set) var listed: [String] = []
    func connect() async throws { }
    func disconnect() async { }
    func listFiles(at path: String) async throws -> [RemoteFileItem] {
        listed.append(path)
        let date = Date(timeIntervalSince1970: 1_761_819_630)
        if path == "/Music" {
            return [
                RemoteFileItem(name: "01.flac", path: "/Music/01.flac", isDirectory: false, size: 10_000_000, modifiedDate: date, parentPath: "/Music"),
                RemoteFileItem(name: "._01.flac", path: "/Music/._01.flac", isDirectory: false, size: 4_096, modifiedDate: date, parentPath: "/Music"),
                RemoteFileItem(name: "._Album.cue", path: "/Music/._Album.cue", isDirectory: false, size: 4_096, modifiedDate: date, parentPath: "/Music"),
                RemoteFileItem(name: "._bonus.mp4", path: "/Music/._bonus.mp4", isDirectory: false, size: 4_096, modifiedDate: date, parentPath: "/Music"),
                RemoteFileItem(name: ".Trash", path: "/Music/.Trash", isDirectory: true, size: 0, modifiedDate: nil, parentPath: "/Music"),
                RemoteFileItem(name: ".dropbox.cache", path: "/Music/.dropbox.cache", isDirectory: true, size: 0, modifiedDate: nil, parentPath: "/Music"),
                RemoteFileItem(name: "...And Justice for All", path: "/Music/...And Justice for All", isDirectory: true, size: 0, modifiedDate: nil, parentPath: "/Music"),
            ]
        }
        if path == "/Music/...And Justice for All" {
            return [
                RemoteFileItem(name: "01.flac", path: "/Music/...And Justice for All/01.flac", isDirectory: false, size: 10_000_000, modifiedDate: date, parentPath: path),
            ]
        }
        return [
            RemoteFileItem(name: "deleted.flac", path: "\(path)/deleted.flac", isDirectory: false, size: 10_000_000, modifiedDate: date, parentPath: path),
        ]
    }
    func localURL(for path: String) async throws -> URL { throw SourceError.fileNotFound(path) }
    func streamData(for path: String) async throws -> AsyncThrowingStream<Data, Error> { .init { $0.finish() } }
    func scanAudioFiles(from path: String) async throws -> AsyncThrowingStream<RemoteFileItem, Error> { .init { $0.finish() } }
}

/// 「/Music/link」是指回 /Music 的链接：服务端把它当普通文件夹给出来，列出来的东西和 /Music 一样。
private actor LoopingFolderConnector: MusicSourceConnector {
    nonisolated let sourceID = "looping-folder-" + UUID().uuidString
    private(set) var listed: [String] = []
    func connect() async throws { }
    func disconnect() async { }
    func listFiles(at path: String) async throws -> [RemoteFileItem] {
        listed.append(path)
        guard listed.count < 50 else { throw SourceError.connectionFailed("runaway") }
        return [
            RemoteFileItem(name: "A.flac", path: "\(path)/A.flac", isDirectory: false, size: 1_000_000,
                           modifiedDate: Date(timeIntervalSince1970: 1_761_819_630), parentPath: path),
            RemoteFileItem(name: "link", path: "\(path)/link", isDirectory: true, size: 0, modifiedDate: nil),
        ]
    }
    func localURL(for path: String) async throws -> URL { throw SourceError.fileNotFound(path) }
    func streamData(for path: String) async throws -> AsyncThrowingStream<Data, Error> { .init { $0.finish() } }
    func scanAudioFiles(from path: String) async throws -> AsyncThrowingStream<RemoteFileItem, Error> { .init { $0.finish() } }
}

private actor UnreadableFolderConnector: MusicSourceConnector {
    nonisolated let sourceID = "unreadable-folder-" + UUID().uuidString
    private let unreadable: Set<String>
    private(set) var listed: [String] = []
    init(unreadable: Set<String>) { self.unreadable = unreadable }
    func connect() async throws { }
    func disconnect() async { }
    func listFiles(at path: String) async throws -> [RemoteFileItem] {
        listed.append(path)
        if unreadable.contains(path) { throw RemoteLocationUnreadableError(path: path, operation: "list") }
        if path == "/Music" {
            return ["A", "B", "C"].map {
                RemoteFileItem(name: $0, path: "/Music/\($0)", isDirectory: true, size: 0, modifiedDate: nil)
            }
        }
        let name = (path as NSString).lastPathComponent
        return [RemoteFileItem(name: "\(name)1.flac", path: "\(path)/\(name)1.flac", isDirectory: false,
                               size: 1_000_000, modifiedDate: Date(timeIntervalSince1970: 1_761_819_630), parentPath: path)]
    }
    func localURL(for path: String) async throws -> URL { throw SourceError.fileNotFound(path) }
    func streamData(for path: String) async throws -> AsyncThrowingStream<Data, Error> { .init { $0.finish() } }
    func scanAudioFiles(from path: String) async throws -> AsyncThrowingStream<RemoteFileItem, Error> { .init { $0.finish() } }
}

/// UPnP 的 Browse：用的会话被别处作废（-999）、回包解析不了，都换新会话再取一次；任务真被取消照旧马上停。
/// 扫描中途别处 connect() 不重新发现、不打断正在跑的请求。子目录读不了跳过、这一轮只增不删；选中的根读不了照旧失败。
/// 设备描述（fetchServer）只在 SSDP 发现里走，单元测试里没法不碰真网络去触发，那一条靠它改用自己的会话保证。
final class UPnPBrowseRecoveryTests: XCTestCase {
    private func makeSource(hosts: [String]) async throws -> (UPnPSource, [String]) {
        let sourceID = "upnp-recovery-" + UUID().uuidString
        let source = UPnPSource(sourceID: sourceID, sessionConfiguration: {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [UPnPBrowseStubProtocol.self]
            return configuration
        })
        for host in hosts {
            let controlURL = try XCTUnwrap(URL(string: "https://\(host)/ctl"))
            await source.registerServerForTesting(id: "uuid:\(host)", controlURL: controlURL)
        }
        addTeardownBlock {
            await source.disconnect()
            for host in hosts { UPnPBrowseStubProtocol.remove(host) }
            let cache = FileManager.default.temporaryDirectory.appendingPathComponent("primuse_upnp_cache")
            try? FileManager.default.removeItem(at: cache.appendingPathComponent(sourceID))
        }
        // 已经认到的服务器直接列出来，不发请求；各台的根容器路径照名字对回主机。
        let roots = try await source.listFiles(at: "/")
        let paths = try hosts.map { host in try XCTUnwrap(roots.first { $0.name == "uuid:\(host)" }?.path) }
        return (source, paths)
    }

    private func makeHost() -> String { "upnp-\(UUID().uuidString.lowercased()).invalid" }

    func testStrayCancellationIsRetriedOnAFreshSession() async throws {
        let host = makeHost()
        let (source, paths) = try await makeSource(hosts: [host])
        UPnPBrowseStubProtocol.script(host, [.cancelled, .body(UPnPBrowseFixture.containers(["a"]))])
        let items = try await source.listFiles(at: paths[0])
        XCTAssertEqual(items.map(\.name), ["a"])
        XCTAssertEqual(UPnPBrowseStubProtocol.requestCount(host), 2)
    }

    func testUnreadablePageIsRetriedOnceAndACDATAResultIsRead() async throws {
        let host = makeHost()
        let (source, paths) = try await makeSource(hosts: [host])
        UPnPBrowseStubProtocol.script(host, [
            .body(UPnPBrowseFixture.malformed), .body(UPnPBrowseFixture.containers(["a", "b"], cdata: true)),
        ])
        let items = try await source.listFiles(at: paths[0])
        XCTAssertEqual(items.map(\.name), ["a", "b"])
        XCTAssertEqual(UPnPBrowseStubProtocol.requestCount(host), 2)

        UPnPBrowseStubProtocol.script(host, [.body(UPnPBrowseFixture.malformed)])
        do {
            _ = try await source.listFiles(at: paths[0])
            XCTFail("a page that stays unreadable must fail after one retry")
        } catch {
            XCTAssertFalse(error is CancellationError)
        }
        XCTAssertEqual(UPnPBrowseStubProtocol.requestCount(host), 2, "only one retry")
    }

    func testCancellingTheTaskStopsWithoutRetrying() async throws {
        let host = makeHost()
        let (source, paths) = try await makeSource(hosts: [host])
        UPnPBrowseStubProtocol.script(host, [.hold])
        let path = paths[0]
        let listing = Task { try await source.listFiles(at: path) }
        try await UPnPBrowseStubProtocol.waitForRequests(1, host: host)
        listing.cancel()
        do {
            _ = try await listing.value
            XCTFail("a cancelled browse must not succeed")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertEqual(UPnPBrowseStubProtocol.requestCount(host), 1)
    }

    func testAnotherBrowseResettingTheSharedSessionDoesNotFailAnInFlightBrowse() async throws {
        let slow = makeHost(), flaky = makeHost()
        let (source, paths) = try await makeSource(hosts: [slow, flaky])
        UPnPBrowseStubProtocol.script(slow, [.hold, .body(UPnPBrowseFixture.containers(["slow"]))])
        UPnPBrowseStubProtocol.script(flaky, [.status(503), .body(UPnPBrowseFixture.containers(["flaky"]))])
        let slowPath = paths[0]
        let slowListing = Task { try await source.listFiles(at: slowPath) }
        try await UPnPBrowseStubProtocol.waitForRequests(1, host: slow)
        // 另一台的 503 换掉了共用的 Browse 会话，扣着的那个请求被取消（-999）：换新会话再取，不算失败。
        let flakyItems = try await source.listFiles(at: paths[1])
        let slowItems = try await slowListing.value
        XCTAssertEqual(flakyItems.map(\.name), ["flaky"])
        XCTAssertEqual(slowItems.map(\.name), ["slow"])
        XCTAssertEqual(UPnPBrowseStubProtocol.requestCount(slow), 2)
        XCTAssertEqual(UPnPBrowseStubProtocol.requestCount(flaky), 2)
    }

    func testConnectWhileBrowsingNeitherRediscoversNorInterrupts() async throws {
        let host = makeHost()
        let (source, paths) = try await makeSource(hosts: [host])
        UPnPBrowseStubProtocol.script(host, [.hold])
        let path = paths[0]
        let listing = Task { try await source.listFiles(at: path) }
        try await UPnPBrowseStubProtocol.waitForRequests(1, host: host)
        // 播放、补信息在扫描中途 connect()：服务器刚联系过，不再走一轮 3 秒的 SSDP，扣着的请求也不受影响。
        let started = Date()
        try await source.connect()
        XCTAssertLessThan(Date().timeIntervalSince(started), 1)
        UPnPBrowseStubProtocol.release(host, with: UPnPBrowseFixture.containers(["a"]))
        let items = try await listing.value
        XCTAssertEqual(items.map(\.name), ["a"])
        XCTAssertEqual(UPnPBrowseStubProtocol.requestCount(host), 1)
    }

    /// 走到一半有一页超时(换新会话立刻再取也没成):隔一会儿再要那一页,整轮照常走完,不从头来。
    func testAContainerThatTimesOutMidWalkIsAskedForAgain() async throws {
        let host = makeHost()
        let (source, paths) = try await makeSource(hosts: [host])
        UPnPBrowseStubProtocol.script(host, [
            .body(UPnPBrowseFixture.containers(["a", "b"])), .body(UPnPBrowseFixture.song("a1")),
            .timedOut, .timedOut, .body(UPnPBrowseFixture.song("b1")),
        ])
        var filePaths: Set<String> = []
        for try await scanned in try await source.scanSongs(from: paths[0]) { filePaths.insert(scanned.song.filePath) }
        XCTAssertEqual(filePaths, ["https://media.invalid/a1.flac", "https://media.invalid/b1.flac"])
        XCTAssertEqual(UPnPBrowseStubProtocol.requestCount(host), 5)
    }

    func testUnreadableChildContainerIsSkippedWithoutRemovalsAndAnUnreadableRootFails() async throws {
        let host = makeHost()
        let (source, paths) = try await makeSource(hosts: [host])
        // 根下两个子目录：a 两次都解析不了，b 正常。请求依次是根、a、a（重试）、b。
        UPnPBrowseStubProtocol.script(host, [
            .body(UPnPBrowseFixture.containers(["a", "b"])),
            .body(UPnPBrowseFixture.malformed), .body(UPnPBrowseFixture.malformed),
            .body(UPnPBrowseFixture.song("b1")),
        ])
        var filePaths: Set<String> = []
        for try await scanned in try await source.scanSongs(from: paths[0]) {
            filePaths.insert(scanned.song.filePath)
        }
        XCTAssertEqual(filePaths, ["https://media.invalid/b1.flac"])
        let drifted = await source.takeCatalogDriftObservation()
        XCTAssertTrue(drifted, "a walk that skipped a container must commit without removals")

        UPnPBrowseStubProtocol.script(host, [.body(UPnPBrowseFixture.malformed)])
        do {
            for try await _ in try await source.scanSongs(from: paths[0]) {}
            XCTFail("an unreadable selected root must fail the scan")
        } catch {
            XCTAssertFalse(error is CancellationError)
        }
        XCTAssertEqual(UPnPBrowseStubProtocol.requestCount(host), 2)
    }
}

private enum UPnPBrowseFixture {
    static let malformed = "<Envelope><Result>unterminated"

    static func containers(_ ids: [String], cdata: Bool = false) -> String {
        page(ids.map {
            #"<container id="\#($0)" parentID="0"><dc:title>\#($0)</dc:title><upnp:class>object.container</upnp:class></container>"#
        }.joined(), count: ids.count, cdata: cdata)
    }

    static func song(_ id: String) -> String {
        page(#"<item id="\#(id)" parentID="b"><dc:title>Track</dc:title><upnp:class>object.item.audioItem.musicTrack</upnp:class>"#
            + #"<res protocolInfo="http-get:*:audio/flac:*">https://media.invalid/\#(id).flac</res></item>"#, count: 1, cdata: false)
    }

    private static func page(_ objects: String, count: Int, cdata: Bool) -> String {
        let didl = #"<DIDL-Lite xmlns="urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/" xmlns:dc="http://purl.org/dc/elements/1.1/" "#
            + #"xmlns:upnp="urn:schemas-upnp-org:metadata-1-0/upnp/">"# + objects + "</DIDL-Lite>"
        let escaped = didl.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
        let result = cdata ? "<![CDATA[\(didl)]]>" : escaped
        return #"<?xml version="1.0" encoding="utf-8"?><s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/"><s:Body>"#
            + #"<u:BrowseResponse xmlns:u="urn:schemas-upnp-org:service:ContentDirectory:1"><Result>"# + result
            + "</Result><NumberReturned>\(count)</NumberReturned><TotalMatches>\(count)</TotalMatches><UpdateID>1</UpdateID>"
            + "</u:BrowseResponse></s:Body></s:Envelope>"
    }
}

/// 按主机分派的假 ContentDirectory：每台主机的请求按到达顺序取脚本里的下一条回复，最后一条一直重复。
private final class UPnPBrowseStubProtocol: URLProtocol, @unchecked Sendable {
    enum Reply: Sendable { case body(String), status(Int), cancelled, timedOut, hold }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var scripts: [String: [Reply]] = [:]
    nonisolated(unsafe) private static var counts: [String: Int] = [:]
    nonisolated(unsafe) private static var held: [String: UPnPBrowseStubProtocol] = [:]

    static func script(_ host: String, _ replies: [Reply]) {
        lock.withLock {
            scripts[host] = replies
            counts[host] = 0
        }
    }
    static func requestCount(_ host: String) -> Int { lock.withLock { counts[host] ?? 0 } }
    static func remove(_ host: String) {
        lock.withLock {
            scripts[host] = nil
            counts[host] = nil
            held[host] = nil
        }
    }
    static func release(_ host: String, with body: String) {
        lock.withLock { held.removeValue(forKey: host) }?.answer(.body(body))
    }
    static func waitForRequests(_ count: Int, host: String) async throws {
        for _ in 0..<2000 {
            if requestCount(host) >= count { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw URLError(.timedOut)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let host = request.url?.host ?? ""
        let reply: Reply = Self.lock.withLock {
            Self.counts[host, default: 0] += 1
            guard var replies = Self.scripts[host], let next = replies.first else { return .status(404) }
            if replies.count > 1 {
                replies.removeFirst()
                Self.scripts[host] = replies
            }
            if case .hold = next { Self.held[host] = self }
            return next
        }
        answer(reply)
    }
    override func stopLoading() {
        let host = request.url?.host ?? ""
        Self.lock.withLock {
            if Self.held[host] === self { Self.held[host] = nil }
        }
    }

    private func answer(_ reply: Reply) {
        guard let url = request.url else { return }
        let status: Int
        let body: Data
        switch reply {
        case .hold:
            return
        case .cancelled:
            client?.urlProtocol(self, didFailWithError: URLError(.cancelled))
            return
        case .timedOut:
            client?.urlProtocol(self, didFailWithError: URLError(.timedOut))
            return
        case .status(let code):
            status = code
            body = Data()
        case .body(let xml):
            status = 200
            body = Data(xml.utf8)
        }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "text/xml; charset=\"utf-8\""])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
}
