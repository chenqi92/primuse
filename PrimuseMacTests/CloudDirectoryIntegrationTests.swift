import Foundation
import os
import PrimuseKit
import XCTest
@testable import Primuse

final class CloudDirectoryIntegrationTests: XCTestCase {
    func testPCloudFollowsShortPagesAndNeverQueuesAnotherRoot() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PCloudListingProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let source = PCloudSource(sourceID: UUID().uuidString, session: session, tokenProvider: {
            CloudTokenManager.Tokens(accessToken: "fixture", refreshToken: nil, expiresAt: nil, tokenType: nil, extra: nil)
        })
        var index = SourceSyncIndex()
        index["f5"] = SourceSyncIndexedItem(stableKey: "f5", path: "f5", parentPath: "d7", isDirectory: false,
                                           songIDs: ["s"], size: 1, modifiedDate: nil, revision: "hash")
        let initial = try await source.initialChangeCursors(for: ["d7"])
        XCTAssertEqual(initial["account"], "10")
        let moved = try await source.changes(since: initial, roots: ["d7"], index: index)
        XCTAssertFalse(moved.requiresDeepScan)
        XCTAssertEqual(moved.cursors["account"], "13")
        XCTAssertEqual(moved.changedParentPaths, ["d7"])
        XCTAssertEqual(moved.deletedStableKeys, ["f5"])
        let quiet = try await source.changes(since: moved.cursors, roots: ["d7"], index: SourceSyncIndex())
        XCTAssertFalse(quiet.requiresDeepScan)
        XCTAssertTrue(quiet.changedParentPaths.isEmpty && quiet.deletedStableKeys.isEmpty)
    }

    /// 目录树里同一个文件夹只有一行:网盘重复返回、或同一层被读回两次,都不能再插一份相同的行。
    func testFolderTreeNeverListsTheSameFolderTwice() {
        func item(_ path: String, isDirectory: Bool = true) -> RemoteFileItem {
            RemoteFileItem(name: String(path.split(separator: "/").last ?? ""), path: path, isDirectory: isDirectory,
                           size: 0, modifiedDate: nil)
        }
        let root = MacDirTreeRow.rows(from: [item("/b"), item("/a"), item("/b"), item("/c.mp3", isDirectory: false)], depth: 0)
        XCTAssertEqual(root.map(\.id), ["/a", "/b"])
        let children = MacDirTreeRow.rows(from: [item("/a/2"), item("/a/1"), item("/a")], depth: 1, excluding: root)
        XCTAssertEqual(children.map(\.id), ["/a/1", "/a/2"])
        XCTAssertEqual(children.map(\.depth), [1, 1])
        XCTAssertTrue(MacDirTreeRow.rows(from: [item("/a/1")], depth: 1, excluding: root + children).isEmpty)
    }

    func testDirectoryReuseKeepsIndexedIDsAndFallsBackIfCatalogIsMissing() async throws {
        let scanner = ConnectorScanner(connector: U115Source(sourceID: "fixture"), sourceID: "fixture")
        let item = RemoteFileItem(name: "media.mp3", path: "item", isDirectory: false, size: 4,
                                  modifiedDate: nil, revision: "sha", providerID: "id", parentPath: "dir")
        let sidecars = SidecarHintResolver.DirectoryIndex([item])
        let media = try XCTUnwrap(SidecarHintResolver.scannableItem(item, index: sidecars))
        var index = SourceSyncIndex()
        index["id"] = SourceSyncIndexedItem(
            stableKey: "id", path: "item", displayName: item.name, parentPath: "dir", isDirectory: false,
            songIDs: ["existing"], size: 4, modifiedDate: nil, revision: "sha",
            sidecarFingerprint: media.sidecarHints?.snapshotFingerprint
        )
        var history = try XCTUnwrap(CloudListingSnapshot(source: .pan115, baseline: nil, deep: false))
        _ = history.unchanged("dir", files: [.init(id: "id", path: item.path, name: item.name, parent: "dir",
                                                 size: item.size, modified: nil, revision: item.revision)])
        let state = SourceSyncState(sourceID: "fixture", scopeFingerprint: "scope", cursors: history.current,
                                    index: index, scanEpoch: 1)
        await scanner.configureCloudListings(.pan115, baseline: state, deep: false)
        for exists in [true, false] {
            var walk = SourceScanWalkLog()
            var claimed = Set<String>()
            let remaining = await scanner.filesNeedingScan(
                [item], directory: "dir", sidecars: sidecars, baseline: SourceSyncIndexOverlay(lower: index),
                epoch: 2, walk: &walk, claimed: &claimed, exists: { _ in exists }
            )
            XCTAssertEqual(remaining.count, exists ? 0 : 1)
            XCTAssertEqual(walk.songIDSet(), exists ? ["existing"] : [])
            XCTAssertEqual(walk["id"]?.seenEpoch, exists ? 2 : nil)
        }
    }

    func testBaiduOnlyListsRootAndChangedGrandchild() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FolderListingProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        FolderListingProtocol.calls.withLock { $0.removeAll() }
        let source = BaiduPanSource(sourceID: UUID().uuidString, session: session, tokenProvider: { "fixture" })
        var index = SourceSyncIndex()
        for (id, path) in [(1, "/root/a"), (2, "/root/a/b"), (3, "/root/c")] {
            let key = "baidu:\(id)"
            index[key] = SourceSyncIndexedItem(stableKey: key, path: path, displayName: (path as NSString).lastPathComponent,
                                               parentPath: (path as NSString).deletingLastPathComponent, isDirectory: true,
                                               size: 0, modifiedDate: Date(timeIntervalSince1970: 1_700_000_000), revision: nil)
        }
        let cursor = try await source.initialChangeCursors(for: ["/root"])
        let result = try await source.changes(since: cursor, roots: ["/root"], index: index)
        XCTAssertEqual(FolderListingProtocol.calls.withLock { $0.sorted() }, ["/root", "/root/a/b", "metadata"])
        XCTAssertEqual(result.changedParentPaths, ["/root/a/b"])
        XCTAssertEqual(result.reconciledIndex?["baidu:4"]?.path, "/root/a/b/new.mp3")
        XCTAssertFalse(result.requiresDeepScan)
    }
}

private final class FolderListingProtocol: URLProtocol, @unchecked Sendable {
    static let calls = OSAllocatedUnfairLock(initialState: [String]())
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        guard let url = request.url, let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        func value(_ name: String) -> String? { query.first { $0.name == name }?.value }
        func folder(_ id: Int, _ path: String) -> [String: Any] {
            ["isdir": 1, "fs_id": id, "server_filename": (path as NSString).lastPathComponent,
             "path": path, "server_mtime": id == 2 ? 1_700_000_001 : 1_700_000_000]
        }
        let rows: [[String: Any]]
        switch (value("method"), value("dir")) {
        case ("filemetas", _):
            XCTAssertEqual(value("fsids"), "[1,2,3]")
            XCTAssertNil(value("dlink"))
            rows = [folder(2, "/root/a/b"), folder(1, "/root/a"), folder(3, "/root/c")]
        case ("list", "/root"):
            rows = [folder(1, "/root/a"), folder(3, "/root/c")]
        case ("list", "/root/a/b"):
            rows = [["isdir": 0, "fs_id": 4, "server_filename": "new.mp3", "path": "/root/a/b/new.mp3",
                     "server_mtime": 1_700_000_001, "size": 1234, "md5": "fresh"]]
        default:
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        let call = value("dir") ?? "metadata"
        Self.calls.withLock { $0.append(call) }
        do {
            let data = try JSONSerialization.data(withJSONObject: ["errno": 0, "list": rows])
            let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }
}

private final class PCloudListingProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        guard let url = request.url, url.path == "/diff",
              let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let json: String
        if query.contains(.init(name: "last", value: "0")) {
            json = #"{"result":0,"diffid":10,"entries":[]}"#
        } else if query.contains(.init(name: "diffid", value: "10")) {
            json = #"{"result":0,"diffid":11,"entries":[{"event":"modifyfile","metadata":{"fileid":5,"parentfolderid":99}}]}"#
        } else if query.contains(.init(name: "diffid", value: "11")) {
            json = #"{"result":0,"diffid":13,"entries":[{"event":"createfile","metadata":{"fileid":6,"parentfolderid":7}}]}"#
        } else if query.contains(.init(name: "diffid", value: "13")) {
            json = #"{"result":0,"diffid":13,"entries":[]}"#
        } else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(json.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

/// Mac 没有「回到前台」来续扫:这次打开以后停在网络上的扫描自己接着扫(REQ-500);上次退出时留下的断点照旧等人点「继续扫描」。
@MainActor
final class MacScanContinuationTests: XCTestCase {
    func testOnlyAScanThatStoppedInThisSessionGoesOnByItself() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("MacScanContinuation-\(UUID().uuidString)")
        let state = root.appendingPathComponent("Primuse")
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        func drive(_ id: String) -> MusicSource {
            MusicSource(id: id, name: id, type: .webdav, host: "\(id).invalid", extraConfig: "[\"/Music\"]")
        }
        // 以前扫过的:这次一时连不上,写「稍后会自动继续」,接着写该查什么(从来没扫过、又什么都没列出来的照旧按失败写)。
        var fresh = drive("fresh")
        fresh.lastScannedAt = Date(timeIntervalSince1970: 1_000)
        let earlier = drive("earlier")
        // 头四次都列不出来:第一轮在原地重发三次还是不行,停下;第二轮就好了。
        let connectors = [fresh.id: SilentAtFirstConnector(sourceID: fresh.id, timeouts: 4),
                          earlier.id: SilentAtFirstConnector(sourceID: earlier.id, timeouts: 0)]
        let library = MusicLibrary(storageDirectory: root.appendingPathComponent("library"))
        let store = SourcesStore(storageDirectoryURL: root.appendingPathComponent("sources"))
        store.add(fresh)
        store.add(earlier)
        let manager = SourceManager(sourcesProvider: { [] })
        let leftover = ScanCheckpointPreparationPolicy.preparingCheckpoint(
            existing: nil, directories: ["/Music"], mode: .automatic,
            scopeFingerprint: ScanService.scopeFingerprint(for: earlier, directories: ["/Music"])
        )
        try ScanCheckpointFileStore.writeSnapshot([earlier.id: leftover], to: state.appendingPathComponent("scan-checkpoints.json"))
        let scan = ScanService(
            fileManager: ScanFolderFileManager(root: root), connectorProvider: { connectors[$0.id]! },
            diagnosticProvider: { source, _ in SourceDiagnosticReport(source: source, startedAt: Date(), checks: []) }
        )
        defer { scan.cancelAllActiveScans() }
        scan.sceneHistory.continuation = ScanContinuationPolicy(pauses: [0.1], restartPauses: [0.1], requestPauses: [0.01, 0.01, 0.01])
        scan.sceneHistory.networkMayWork = { true }
        XCTAssertEqual(scan.scanStates[earlier.id]?.canResume, true)

        XCTAssertTrue(scan.scanSource(fresh, sourceManager: manager, library: library, sourceStore: store))
        await scan.waitForActiveScansToComplete()
        XCTAssertEqual(
            scan.scanStates[fresh.id]?.pauseMessage,
            PMString("scan.paused.format", String(localized: "source_diag_advice_timeout_title"))
        )
        XCTAssertEqual(scan.scanStates[fresh.id]?.pauseAdvice, String(localized: "source_diag_advice_timeout_suggestion"))
        let deadline = ContinuousClock.now + .seconds(20)
        func hasFinished() -> Bool { (store.source(id: fresh.id)?.lastScannedAt?.timeIntervalSince1970 ?? 0) > 1_000 }
        while !hasFinished(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(hasFinished(), "it went on without anyone tapping")
        let untouched = await connectors[earlier.id]!.requests
        XCTAssertEqual(untouched, 0)
        XCTAssertEqual(scan.scanStates[earlier.id]?.canResume, true)
        // 续扫时只弱引用着这两个,要活到最后。
        withExtendedLifetime((manager, library)) {}
    }
}

private actor SilentAtFirstConnector: MusicSourceConnector {
    let sourceID: String
    private var timeouts: Int
    private(set) var requests = 0

    init(sourceID: String, timeouts: Int) {
        self.sourceID = sourceID
        self.timeouts = timeouts
    }

    func connect() async throws {}
    func disconnect() async {}
    func listFiles(at path: String) async throws -> [RemoteFileItem] {
        requests += 1
        if timeouts > 0 {
            timeouts -= 1
            throw URLError(.timedOut)
        }
        return [RemoteFileItem(name: "song.mp3", path: "/Music/song.mp3", isDirectory: false, size: 1_000, modifiedDate: nil)]
    }
    func localURL(for path: String) async throws -> URL { throw SourceError.fileNotFound(path) }
    func streamData(for path: String) async throws -> AsyncThrowingStream<Data, Error> { .init { $0.finish() } }
    func scanAudioFiles(from path: String) async throws -> AsyncThrowingStream<RemoteFileItem, Error> { .init { $0.finish() } }
}

private final class ScanFolderFileManager: FileManager, @unchecked Sendable {
    let root: URL
    init(root: URL) { self.root = root; super.init() }
    override func urls(for directory: FileManager.SearchPathDirectory, in domainMask: FileManager.SearchPathDomainMask) -> [URL] {
        [root]
    }
}
