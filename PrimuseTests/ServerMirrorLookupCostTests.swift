import Foundation
import os
import PrimuseKit
import SQLite3
import XCTest
@testable import Primuse

/// 一轮服务端歌单同步对着曲库对照要走多少行:歌单再多,整个源也只走固定的几遍,从不为找歌逐首解出整库;
/// 系统把 App 直接在后台启动时一行都不走,已经在走的每两张歌单之间也歇。
@MainActor
final class ServerMirrorLookupCostTests: XCTestCase {
    private static let playlistCount = 6
    private static let sourceSongs = 600
    private static let otherSongs = 40

    private final class FolderFileManager: FileManager, @unchecked Sendable {
        let root: URL
        init(root: URL) { self.root = root; super.init() }
        override func urls(for directory: FileManager.SearchPathDirectory,
                           in domainMask: FileManager.SearchPathDomainMask) -> [URL] { [root] }
    }

    private struct Fixture {
        let root: URL
        let source: MusicSource
        let library: MusicLibrary
        let manager: SourceManager
        let catalog: LibraryCatalog
        let ledger: ServerPlaylistReadLedger

        @MainActor func members(of list: Int) -> [String] {
            library.rawSongIDs(forPlaylist: ServerPlaylistIdentity.playlistID(sourceID: source.id, serverPlaylistID: "list-\(list)"))
        }

        @MainActor func sync() async -> ServerPlaylistSyncService.SyncResult {
            await ServerPlaylistSyncService.sync(
                source: source, sourceManager: manager, library: library, automaticRefresh: true, readLedger: ledger
            )
        }
    }

    /// 每张歌单三首:这个源上有的、只在另一个源里有同一首的、哪里都没有的。
    private func makeFixture() async throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("MirrorCost-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let host = "mirror-\(UUID().uuidString.lowercased()).invalid"
        NavidromeFixtureProtocol.configure(host: host, playlists: Self.playlistCount)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [NavidromeFixtureProtocol.self]
        let session = URLSession(configuration: configuration)
        addTeardownBlock { session.invalidateAndCancel() }
        let connector = SubsonicSource(
            sourceID: host, sourceType: .navidrome, host: host, port: nil, useSsl: true, basePath: nil,
            username: "fixture-user", password: "fixture-password", authType: .password, session: session
        )
        var source = MusicSource(id: host, name: "Fixture", type: .navidrome, host: host)
        source.songCount = Self.sourceSongs
        let library = closingAtTeardown(MusicLibrary(storageDirectory: root.appendingPathComponent("Library"), startsPreparing: false))
        library.addSongs((0..<Self.sourceSongs).map { index in
            Song(id: "server-\(index)", title: "Harbour \(index)", artistName: "Mira Sol", duration: 180, fileFormat: .flac,
                 filePath: "/songs/item-\(index).flac", sourceID: host)
        } + (0..<Self.otherSongs).map { index in
            Song(id: "other-\(index)", title: "Paper Lantern \(index)", artistName: "Kai Rowan", duration: 200, fileFormat: .flac,
                 filePath: "Music/\(index).flac", sourceID: "elsewhere")
        })
        await library.waitForPendingIndex()
        let reader = try XCTUnwrap(LibraryCatalogAccess.reader(for: library))
        let pinned = source
        return Fixture(
            root: root, source: source, library: library,
            manager: SourceManager(sourcesProvider: { [pinned] }, connectorFactory: { _ in connector }),
            catalog: try await reader.catalogHandle(),
            ledger: ServerPlaylistReadLedger(url: root.appendingPathComponent("reads.json"))
        )
    }

    /// 曲库刚建好时自己的整理也会走几批,等它停下再数。
    private func settledCounts(_ catalog: LibraryCatalog) async throws -> LibraryCatalogWalkedRows {
        var last = catalog.walkedRows
        for _ in 0..<50 {
            try await Task.sleep(for: .milliseconds(200))
            let now = catalog.walkedRows
            if now == last { return now }
            last = now
        }
        return last
    }

    private func assertMirrored(_ fixture: Fixture, line: UInt = #line) {
        for list in 0..<Self.playlistCount {
            let members = fixture.members(of: list)
            XCTAssertEqual(members.count, 3, line: line)
            XCTAssertEqual(Array(members.prefix(2)), ["server-\(list)", "other-\(list)"], line: line)
            XCTAssertTrue(members.last?.hasPrefix(PlaylistPendingEntry.idPrefix) == true, line: line)
        }
    }

    func testARefreshOfSeveralPlaylistsReadsCandidatesThroughTheIndex() async throws {
        let fixture = try await makeFixture()
        let before = try await settledCounts(fixture.catalog)
        let result = await fixture.sync()
        let after = fixture.catalog.walkedRows

        XCTAssertEqual(result.syncedPlaylistCount, Self.playlistCount)
        assertMirrored(fixture)
        XCTAssertEqual(after.songs - before.songs, 0, "no whole song is decoded to look for candidates")
        XCTAssertEqual(after.titles - before.titles, 0, "the stored keys answer")
        XCTAssertLessThanOrEqual(after.identities - before.identities, 2 * Self.sourceSongs,
                                 "one walk for the playlists as they arrive and one for the final pass, not one per playlist")
        XCTAssertGreaterThan(after.identities - before.identities, 0)
    }

    /// 键还没验证过(旧版写的、系统升级之后):整轮只把标题一列读一遍,结果相同,整首歌照样一首都不走。
    func testWithoutVerifiedKeysTheTitlesAreReadOncePerRefresh() async throws {
        let fixture = try await makeFixture()
        var database: OpaquePointer?
        XCTAssertEqual(sqlite3_open(fixture.catalog.path, &database), SQLITE_OK)
        sqlite3_busy_timeout(database, 5_000)
        XCTAssertEqual(sqlite3_exec(database, "DELETE FROM catalogMeta WHERE key LIKE 'matchKeys.%'", nil, nil, nil), SQLITE_OK)
        sqlite3_close(database)
        let before = try await settledCounts(fixture.catalog)
        _ = await fixture.sync()
        let after = fixture.catalog.walkedRows

        assertMirrored(fixture)
        XCTAssertEqual(after.songs - before.songs, 0)
        XCTAssertEqual(after.titles - before.titles, Self.sourceSongs + Self.otherSongs, "one pass for all playlists together")
        XCTAssertLessThanOrEqual(after.identities - before.identities, 2 * Self.sourceSongs)
    }

    /// 对照时不再有请求了,歇的地方在两张歌单之间;不在自动刷新里面的调用(用户的操作)一次都不问。
    func testMatchingRestsBetweenPlaylists() async throws {
        let fixture = try await makeFixture()
        let snapshot = ServerPlaylistSnapshot(playlists: (0..<Self.playlistCount).map { list in
            ServerPlaylist(id: "list-\(list)", name: "List \(list)", trackIDs: ["item-\(list)"])
        })
        let rests = OSAllocatedUnfairLock(initialState: 0)
        _ = await ServerPlaylistMirror.prepareOffMain(snapshot: snapshot, source: fixture.source, library: fixture.library)
        XCTAssertEqual(rests.withLock { $0 }, 0)
        await LibraryPasses.readingServerPages(rest: { rests.withLock { $0 += 1 } }) {
            _ = await ServerPlaylistMirror.prepareOffMain(snapshot: snapshot, source: fixture.source, library: fixture.library)
        }
        XCTAssertEqual(rests.withLock { $0 }, Self.playlistCount)
    }

    func testALaunchInTheBackgroundNeitherAsksTheServerNorWalksTheLibrary() async throws {
        let fixture = try await makeFixture()
        let store = SourcesStore(storageDirectoryURL: fixture.root.appendingPathComponent("Sources"))
        store.add(fixture.source)
        let (manager, library, ledger, folder) = (fixture.manager, fixture.library, fixture.ledger, fixture.root)
        let background = AppBackgroundState(isSet: true)
        let coordinator = ServerMirrorRefreshCoordinator(
            sourcesStore: store, sourceManager: manager, library: library,
            scanService: ScanService(fileManager: FolderFileManager(root: fixture.root.appendingPathComponent("Scan")),
                                     connectorProvider: { source in LocalFileSource(sourceID: source.id, basePath: folder) }),
            launchDelay: .milliseconds(20), background: background
        ) { source, applyFence, songModel in
            await ServerPlaylistSyncService.sync(
                source: source, sourceManager: manager, library: library, applyFence: applyFence,
                songModel: songModel, automaticRefresh: true, readLedger: ledger
            )
        }
        let before = try await settledCounts(fixture.catalog)
        coordinator.startColdLaunchRefresh()
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(NavidromeFixtureProtocol.requests(host: fixture.source.id), [])
        XCTAssertEqual(fixture.catalog.walkedRows, before)

        background.set(false)
        for _ in 0..<500 where fixture.members(of: Self.playlistCount - 1).count < 3 { try await Task.sleep(for: .milliseconds(20)) }
        try await Task.sleep(for: .milliseconds(300))
        assertMirrored(fixture)
        let requests = NavidromeFixtureProtocol.requests(host: fixture.source.id)
        XCTAssertEqual(requests.filter { $0 == "getPlaylists" }.count, 1, "one round")
        XCTAssertEqual(requests.filter { $0 == "getPlaylist" }.count, Self.playlistCount)
        XCTAssertEqual(fixture.catalog.walkedRows.songs, before.songs)
    }
}

private final class NavidromeFixtureProtocol: URLProtocol {
    private static let hosts = OSAllocatedUnfairLock(initialState: [String: (playlists: Int, requests: [String])]())

    static func configure(host: String, playlists: Int) { hosts.withLock { $0[host] = (playlists, []) } }
    static func requests(host: String) -> [String] { hosts.withLock { $0[host]?.requests ?? [] } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, let host = url.host else { return fail() }
        let method = url.deletingPathExtension().lastPathComponent
        let playlists = Self.hosts.withLock { hosts -> Int? in
            hosts[host]?.requests.append(method)
            return hosts[host]?.playlists
        }
        guard let playlists else { return fail() }
        func summary(_ id: String) -> String {
            #""id":"\#(id)","name":"\#(id)","owner":"fixture-user","readonly":false,"songCount":3"#
        }
        switch method {
        case "ping":
            respond(#""type":"navidrome","openSubsonic":true"#)
        case "getPlaylists":
            respond(#""playlists":{"playlist":[\#((0..<playlists).map { "{\(summary("list-\($0)"))}" }.joined(separator: ","))]}"#)
        case "getPlaylist":
            let id = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "id" }?.value ?? ""
            let list = id.replacingOccurrences(of: "list-", with: "")
            let entries = [
                #"{"id":"item-\#(list)","title":"Harbour \#(list)","artist":"Mira Sol","duration":180}"#,
                #"{"id":"far-\#(list)","title":"Paper Lantern \#(list)","artist":"Kai Rowan","duration":200}"#,
                #"{"id":"lost-\#(list)","title":"Unknown Tide \#(list)","artist":"Nobody Here","duration":90}"#,
            ]
            respond(#""playlist":{\#(summary(id)),"entry":[\#(entries.joined(separator: ","))]}"#)
        case "login":
            finish(Data("{}".utf8), status: 404)
        default:
            respond(#""type":"navidrome""#)
        }
    }

    private func fail() { client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost)) }

    private func respond(_ body: String) {
        finish(Data(#"{"subsonic-response":{"status":"ok",\#(body)}}"#.utf8), status: 200)
    }

    private func finish(_ body: Data, status: Int) {
        guard let url = request.url, let response = HTTPURLResponse(
            url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"]
        ) else { return fail() }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
}
