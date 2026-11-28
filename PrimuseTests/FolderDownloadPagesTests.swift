import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// U12:「下载整个文件夹」在歌曲模型不在内存里时按页下载(`downloadForOffline(pages:ownerID:)`),与模型在内存里时
/// 那一份 `[Song]` 的一轮(`downloadForOffline(songs:ownerID:)`)相同:按这个文件夹登记一轮、确认框与「还剩几首」的数、
/// 同一个文件夹不另开第二轮、试了哪些歌、跑完收尾。源要求登录(每首都在连接上失败),一页 2 首(跨页)。
/// 目录答不了时什么都不开始,见 `HomeFolderBrowserReleasedTests.testFolderActionsThatCannotBeAnsweredDoNothing`。
@MainActor
final class FolderDownloadPagesTests: LibraryReadyCatalogFixture {
    private var pageSize = 0

    override func setUp() async throws {
        try await super.setUp()
        pageSize = OfflineSourceCachePages.pageSize
        OfflineSourceCachePages.pageSize = 2
    }

    override func tearDown() async throws {
        OfflineSourceCachePages.pageSize = pageSize
        try await super.tearDown()
    }

    private struct Run: Equatable {
        var ownerRegistered: Bool
        var remainingAtStart: Int
        var attempts: Int
        var finished: Bool
    }

    private func run(_ request: HomeFolderDownloadRequest, songs: [Song], source: MusicSource) async throws -> Run {
        let connector = FolderLoginRequiredConnector(sourceID: source.id)
        let manager = SourceManager(sourcesProvider: { [source] }, songsProvider: { songs }, connectorFactory: { _ in connector })
        defer { manager.deleteSourceCaches(sourceID: source.id) }
        await manager.ensureOfflineAudioSnapshot(for: songs[0])
        request.start(on: manager)
        let registered = manager.activeOfflineBatchOwnerIDs.contains(request.ownerID)
        let remaining = manager.offlineBatchRemainingSongCount
        request.start(on: manager)
        XCTAssertEqual(manager.offlineBatchRemainingSongCount, remaining, "the same folder does not start a second run")
        let deadline = ContinuousClock.now + .seconds(20)
        while !manager.activeOfflineBatchOwnerIDs.isEmpty, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        return Run(
            ownerRegistered: registered, remainingAtStart: remaining, attempts: await connector.attempts,
            finished: manager.activeOfflineBatchOwnerIDs.isEmpty && manager.offlineBatchRemainingSongCount == 0
        )
    }

    func testPagedFolderRunEqualsTheArrayRun() async throws {
        let prefix = "folder-pages"
        let (library, _) = try makeLaunchedTwin(prefix, songs: Self.catalogFixture(prefix: prefix))
        await assertShadowMatches(library, "fixture")
        let source = MusicSource(id: Self.sourceA, name: "A", type: .webdav)
        let memoryIndex = LibraryHubPinsReleasedTests.memoryFolderIndex(library)
        let root = try XCTUnwrap(memoryIndex.sourceNode(for: Self.sourceA))
        let loadedRequest = await HomeFolderSongs.offlineRequest(
            node: root, index: memoryIndex, library: library, source: source, cloudBackedLocalSourceIDs: []
        )
        guard case .songs(let request)?? = loadedRequest else {
            XCTFail("loaded: the request with its songs")
            return
        }
        XCTAssertGreaterThan(request.songs.count, OfflineSourceCachePages.pageSize * 2, "several pages")
        let array = try await run(.songs(request), songs: request.songs, source: source)
        XCTAssertTrue(array.ownerRegistered)
        XCTAssertEqual(array.remainingAtStart, request.songs.count)
        XCTAssertTrue(array.finished)

        let before = try await releaseForReal(library)
        let catalogIndex = try await LibraryHubPinsReleasedTests.catalogFolderIndex(library)
        let catalogRoot = try XCTUnwrap(catalogIndex.sourceNode(for: Self.sourceA))
        let releasedRequest = await HomeFolderSongs.offlineRequest(
            node: catalogRoot, index: catalogIndex, library: library, source: source, cloudBackedLocalSourceIDs: []
        )
        guard case .pages(let nodeID, let pages)?? = releasedRequest else {
            XCTFail("released: the paged plan")
            return
        }
        XCTAssertEqual(nodeID, request.id)
        XCTAssertEqual(pages.rowids.count, request.songs.count, "the confirmation's number")
        XCTAssertGreaterThan(pages.pageCount, 2)
        let paged = try await run(.pages(nodeID, pages), songs: request.songs, source: source)
        assertNoLoadAndNoArrayRead(library, since: before, "paged folder run")
        XCTAssertEqual(paged, array, "the same registration, numbers, songs tried and clean-up")
    }
}

/// 每次连接都要求重新登录的源:每首都在连接上失败、不重试,几首之后熔断停下这个源。
private actor FolderLoginRequiredConnector: MusicSourceConnector {
    nonisolated let sourceID: String
    private(set) var attempts = 0

    init(sourceID: String) { self.sourceID = sourceID }

    func connect() async throws {
        attempts += 1
        throw SourceError.authenticationFailed
    }
    func disconnect() async {}
    func listFiles(at path: String) async throws -> [RemoteFileItem] { throw SourceError.authenticationFailed }
    func localURL(for path: String) async throws -> URL { throw SourceError.authenticationFailed }
    func streamData(for path: String) async throws -> AsyncThrowingStream<Data, Error> {
        throw SourceError.authenticationFailed
    }
    func scanAudioFiles(from path: String) async throws -> AsyncThrowingStream<RemoteFileItem, Error> {
        throw SourceError.authenticationFailed
    }
}
