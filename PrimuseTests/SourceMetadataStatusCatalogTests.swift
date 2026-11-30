import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// U12:音乐源「元数据状态」页在歌曲模型不在内存里时(真放掉、这次启动没装)从曲库目录算 —— 待办列表(哪首缺什么、
/// 什么状态,库内顺序)、页面头上的计数、每行能不能「重读标签」与模型在内存里时相同;不装模型、不读整库数组;按批算
/// (一批 3 首,跨批)。目录读不了时页面那一次占用模型、装回来按原来的算法给出同样的列表(装一次),不给空列表。
@MainActor
final class SourceMetadataStatusCatalogTests: LibraryReadyCatalogFixture {
    private var batchSize = 0

    override func setUp() async throws {
        try await super.setUp()
        batchSize = MetadataBackfillService.catalogStatusBatchSize
        MetadataBackfillService.catalogStatusBatchSize = 3
    }

    override func tearDown() async throws {
        MetadataBackfillService.catalogStatusBatchSize = batchSize
        try await super.tearDown()
    }

    private func makeBackfill(_ library: MusicLibrary, _ name: String) async throws -> MetadataBackfillService {
        let state = directory.appendingPathComponent("backfill-\(name)")
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        let backfill = MetadataBackfillService(
            library: library, sourceManager: SourceManager(sourcesProvider: { [] }),
            backfillableSourceIDs: { [Self.sourceA, Self.sourceB] }, storageDirectory: state
        )
        try await waitUntil("\(name): the backfill rows are attached") { backfill.maintenance.isReady }
        return backfill
    }

    private struct Expected {
        var items: [MetadataBackfillStatusDisplayItem]
        var summary: MetadataBackfillSourceSummary
        var rereadable: Set<String>
    }

    private func expected(_ backfill: MetadataBackfillService, _ sourceID: String) async -> Expected {
        XCTAssertTrue(backfill.library.isReady)
        await backfill.refreshStatusSnapshotOffMain()
        let items = await backfill.loadStatusDisplayItems(forSource: sourceID)
        return Expected(
            items: items,
            summary: backfill.sourceStatusSummary(forSource: sourceID),
            rereadable: Set(items.map(\.songID).filter { backfill.canRereadTags(songID: $0, expectedSourceID: sourceID) })
        )
    }

    private func assertFromTheCatalog(
        _ backfill: MetadataBackfillService, _ expected: Expected, _ sourceID: String, _ step: String,
        file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        let answer = await backfill.catalogStatusDisplay(forSource: sourceID)
        let catalog = try XCTUnwrap(answer, "\(step): the catalog answers", file: file, line: line)
        XCTAssertEqual(catalog.items, expected.items, "\(step): the same rows in the same order", file: file, line: line)
        XCTAssertEqual(catalog.summary, expected.summary, "\(step): the same counts", file: file, line: line)
        XCTAssertEqual(catalog.rereadableSongIDs, expected.rereadable, "\(step): re-read offered for the same rows",
                       file: file, line: line)

        // 页面那一层:列表、计数、每行的「重读」与上面相同。
        let status = SourceMetadataCatalogStatus.shared
        status.forget(sourceID)
        let items = await status.items(sourceID, backfill: backfill)
        XCTAssertEqual(items, expected.items, "\(step): the page's rows", file: file, line: line)
        XCTAssertTrue(status.answered.contains(sourceID), file: file, line: line)
        XCTAssertEqual(status.summary(sourceID, backfill: backfill), expected.summary, "\(step): the page's counts",
                       file: file, line: line)
        for item in expected.items {
            XCTAssertEqual(status.canReread(songID: item.songID, expectedSourceID: sourceID, backfill: backfill),
                           expected.rereadable.contains(item.songID), "\(step): re-read \(item.songID)", file: file, line: line)
        }
        status.forget(sourceID)
    }

    func testStatusPageFromTheCatalogEqualsTheModel() async throws {
        let prefix = "status"
        let (library, _) = try makeLaunchedTwin(prefix, songs: Self.catalogFixture(prefix: prefix))
        await assertShadowMatches(library, "fixture")
        let backfill = try await makeBackfill(library, prefix)
        defer { backfill.stop() }
        backfill.markFailedForTesting(["\(prefix)-blue-2", "\(prefix)-book-1", "\(prefix)-blueb-1"])
        let expectedA = await expected(backfill, Self.sourceA)
        let expectedB = await expected(backfill, Self.sourceB)
        XCTAssertGreaterThan(expectedA.items.count, MetadataBackfillService.catalogStatusBatchSize * 2, "several batches")
        XCTAssertTrue(expectedA.items.contains { $0.state == .unreadableTags }, "a failed row is listed")
        let loadedAnswer = await backfill.catalogStatusDisplay(forSource: Self.sourceA)
        XCTAssertEqual(loadedAnswer?.items, expectedA.items, "single-track: status display reads the catalog")

        let before = try await releaseForReal(library)
        let directItems = await backfill.loadStatusDisplayItems(forSource: Self.sourceA)
        XCTAssertEqual(directItems, expectedA.items, "single-track: status items read from the catalog")
        try await assertFromTheCatalog(backfill, expectedA, Self.sourceA, "released, A")
        try await assertFromTheCatalog(backfill, expectedB, Self.sourceB, "released, the disabled B")
        assertNoLoadAndNoArrayRead(library, since: before, "released")

        // 目录读不了:均返回 nil(绝不拿空列表当答案);恢复可读后恢复列表。
        let revisions = try XCTUnwrap(library.catalogHost?.revisions)
        revisions.setReadable(false)
        defer { revisions.setReadable(true) }
        let unreadable = await backfill.catalogStatusDisplay(forSource: Self.sourceA)
        XCTAssertNil(unreadable, "cannot answer")
        let unreadableItems = await SourceMetadataCatalogStatus.shared.items(Self.sourceA, backfill: backfill)
        XCTAssertNil(unreadableItems, "cannot answer while catalog unreadable")
        revisions.setReadable(true)
        let recovered = await SourceMetadataCatalogStatus.shared.items(Self.sourceA, backfill: backfill)
        XCTAssertEqual(recovered, expectedA.items, "catalog answers once readable again")
        SourceMetadataCatalogStatus.shared.forget(Self.sourceA)
    }

    func testStatusPageAfterALaunchThatDidNotLoadTheSongModel() async throws {
        let unloaded = try await launchWithoutTheSongModel("status-unloaded")
        let (twin, _) = try makeLaunchedTwin("status-unloaded-twin", songs: Self.catalogFixture(prefix: "status-unloaded"))
        await assertShadowMatches(twin, "twin")
        let sourceBackfill = try await makeBackfill(twin, "status-source")
        let launchedBackfill = try await makeBackfill(unloaded.library, "status-launched")
        defer {
            sourceBackfill.stop()
            launchedBackfill.stop()
        }
        let expected = await expected(sourceBackfill, Self.sourceA)
        XCTAssertFalse(expected.items.isEmpty)
        let stats = TwinBaseline()
        try await assertFromTheCatalog(launchedBackfill, expected, Self.sourceA, "unloaded launch")
        assertNoLoadAndNoArrayRead(unloaded.library, since: stats, "unloaded launch")
    }
}
