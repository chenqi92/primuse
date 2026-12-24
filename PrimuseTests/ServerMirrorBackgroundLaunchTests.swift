import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// 服务端歌单、收藏、电台的自动刷新只在前台开始:系统把 App 直接在后台启动时一个源都不读,回到前台补上,不多不少一轮。
@MainActor
final class ServerMirrorBackgroundLaunchTests: XCTestCase {
    private final class FolderFileManager: FileManager, @unchecked Sendable {
        let root: URL
        init(root: URL) { self.root = root; super.init() }
        override func urls(for directory: FileManager.SearchPathDirectory,
                           in domainMask: FileManager.SearchPathDomainMask) -> [URL] { [root] }
    }

    private final class Reads {
        var names: [String] = []
        /// 每个源读的时候,两页之间会不会问一次要不要歇。
        var rests: [Bool] = []
        var whileReading: (String) async -> Void = { _ in }
    }

    private struct Fixture {
        let coordinator: ServerMirrorRefreshCoordinator
        let background: AppBackgroundState
        let store: SourcesStore
        let reads: Reads
        let sources: [MusicSource]
    }

    private func makeFixture(_ names: [String], startsInBackground: Bool) throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("MirrorLaunch-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let sources = names.map { name in
            var source = MusicSource(id: "\(name)-\(UUID().uuidString)", name: name, type: .fnMusic, host: "https://fixture.invalid")
            source.songCount = 1
            return source
        }
        let connector = LocalFileSource(sourceID: sources[0].id, basePath: root)
        let manager = SourceManager(sourcesProvider: { sources }, connectorFactory: { _ in connector })
        let library = makePlaylistFixtureLibrary(at: root.appendingPathComponent("Library"))
        let store = SourcesStore(storageDirectoryURL: root.appendingPathComponent("Sources"))
        for source in sources { store.add(source) }
        let scanner = ScanService(fileManager: FolderFileManager(root: root.appendingPathComponent("Scan")),
                                  connectorProvider: { _ in connector })
        let background = AppBackgroundState(isSet: startsInBackground)
        let reads = Reads()
        let coordinator = ServerMirrorRefreshCoordinator(
            sourcesStore: store, sourceManager: manager, library: library, scanService: scanner,
            launchDelay: .milliseconds(20), background: background
        ) { source, _, _ in
            reads.names.append(source.name)
            reads.rests.append(LibraryPasses.pageRest != nil)
            await reads.whileReading(source.name)
        }
        return Fixture(coordinator: coordinator, background: background, store: store, reads: reads, sources: sources)
    }

    private func waitForReads(_ count: Int, _ reads: Reads) async throws {
        for _ in 0..<500 where reads.names.count < count { try await Task.sleep(for: .milliseconds(10)) }
    }

    func testALaunchInTheBackgroundReadsNothingUntilActiveAndThenOnce() async throws {
        let fixture = try makeFixture(["first", "second"], startsInBackground: true)
        fixture.coordinator.startColdLaunchRefresh()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(fixture.reads.names, [])

        // 系统又唤醒一次、又退回去,都没有到前台过。
        fixture.background.set(true)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(fixture.reads.names, [])

        fixture.background.set(false)
        fixture.coordinator.applicationDidBecomeActive()
        try await waitForReads(2, fixture.reads)
        XCTAssertEqual(fixture.reads.names, ["first", "second"])
        for _ in 0..<3 {
            fixture.coordinator.applicationDidBecomeActive()
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertEqual(fixture.reads.names, ["first", "second"], "one round only")
        XCTAssertEqual(fixture.reads.rests, [true, true])
    }

    func testGoingToTheBackgroundHoldsBackTheNextSource() async throws {
        let fixture = try makeFixture(["first", "second"], startsInBackground: false)
        let background = fixture.background
        fixture.reads.whileReading = { name in if name == "first" { background.set(true) } }
        fixture.coordinator.startColdLaunchRefresh()
        try await waitForReads(1, fixture.reads)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(fixture.reads.names, ["first"])
        background.set(false)
        fixture.coordinator.applicationDidBecomeActive()
        try await waitForReads(2, fixture.reads)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(fixture.reads.names, ["first", "second"])
    }

    func testASourceSwitchedOffWhileWaitingIsNotRead() async throws {
        let fixture = try makeFixture(["first", "second"], startsInBackground: true)
        fixture.coordinator.startColdLaunchRefresh()
        try await Task.sleep(for: .milliseconds(100))
        fixture.store.update(fixture.sources[0].id) { $0.isEnabled = false }
        fixture.background.set(false)
        try await waitForReads(1, fixture.reads)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(fixture.reads.names, ["second"])
    }

    // MARK: 扫描与扫描收尾

    /// 一页一页给曲目、也有歌单的服务器,记下每次来读时在不在「两页之间歇着」里面。
    private actor RecordingServer: ResumablePagedSongCatalogConnector, ServerPlaylistConnector {
        let sourceID: String
        private(set) var pages: [Bool] = []
        private(set) var playlists: [Bool] = []

        init(sourceID: String) { self.sourceID = sourceID }

        func connect() async throws {}
        func disconnect() async {}
        func listFiles(at path: String) async throws -> [RemoteFileItem] { [] }
        func localURL(for path: String) async throws -> URL { throw SourceError.fileNotFound(path) }
        func streamData(for path: String) async throws -> AsyncThrowingStream<Data, Error> { .init { $0.finish() } }
        func scanAudioFiles(from path: String) async throws -> AsyncThrowingStream<RemoteFileItem, Error> { .init { $0.finish() } }
        func preferredSongCatalogPageSize() async throws -> Int { 2 }
        func stableSongCatalogRevision() async throws -> String? { "fixture" }
        func expectedSongCatalogCount() async throws -> Int? { 4 }
        func songCatalogPage(from path: String, offset: Int) async throws -> PagedSongCatalogPage {
            try await songCatalogPage(from: path, offset: offset, pageSize: 2)
        }
        func songCatalogPage(from path: String, offset: Int, pageSize: Int) async throws -> PagedSongCatalogPage {
            pages.append(LibraryPasses.pageRest != nil)
            let ids = (offset..<max(offset, min(offset + pageSize, 4))).map { "track-\($0)" }
            return PagedSongCatalogPage(songs: ids.map { id in
                ConnectorScannedSong(song: Song(id: "\(sourceID)-\(id)", title: "Lantern \(id)", duration: 200, fileFormat: .flac,
                                                filePath: "/songs/\(id).flac", sourceID: sourceID),
                                     displayName: id, titleMetadataInspected: true)
            }, itemIDs: ids, nextOffset: offset + ids.count < 4 ? offset + ids.count : nil)
        }
        func fetchServerPlaylists() async throws -> ServerPlaylistSnapshot {
            playlists.append(LibraryPasses.pageRest != nil)
            return ServerPlaylistSnapshot(playlists: [ServerPlaylist(id: "picks", name: "Picks", trackIDs: ["track-1"])])
        }
    }

    /// 放着歌退到后台时扫描照样往下走:曲目页、收尾里的歌单都要在两页之间歇着。
    func testAScanAndItsFollowUpRestBetweenPages() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ScanRest-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let source = MusicSource(id: "rest-\(UUID().uuidString)", name: "Fixture", type: .navidrome, host: "https://fixture.invalid")
        let server = RecordingServer(sourceID: source.id)
        let store = SourcesStore(storageDirectoryURL: root.appendingPathComponent("Sources"))
        store.add(source)
        let library = makePlaylistFixtureLibrary(at: root.appendingPathComponent("Library"))
        await library.waitForPendingIndex()
        let scanner = ScanService(
            fileManager: FolderFileManager(root: root.appendingPathComponent("Scan")), connectorProvider: { _ in server },
            diagnosticProvider: { source, _ in SourceDiagnosticReport(source: source, startedAt: Date(), checks: []) }
        )
        let manager = SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in server })
        XCTAssertTrue(scanner.scanSource(source, mode: .deep, sourceManager: manager, library: library, sourceStore: store,
                                         requestsContinuedProcessing: false))
        await scanner.waitForActiveScansToComplete()
        for _ in 0..<1_000 where scanner.postScanMaintenance.pendingSourceIDs.contains(source.id) {
            try await Task.sleep(for: .milliseconds(20))
        }
        let pages = await server.pages
        let playlists = await server.playlists
        XCTAssertGreaterThanOrEqual(pages.count, 2)
        XCTAssertFalse(pages.contains(false), "\(pages)")
        XCTAssertEqual(playlists, [true])
        XCTAssertNil(LibraryPasses.pageRest, "nothing outside a whole read rests")
    }
}
