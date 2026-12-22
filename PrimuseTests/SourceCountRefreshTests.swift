import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// 入库批次(扫描的中间提交)之后刷新「按源歌数」与「有可播放歌的源」:一次聚合读出两个数,结果与以前分三次读相同
/// (总数按路上的改动算、可播放数来自目录、路上的可播放歌让它的源算有、停用源不算);目录读不出时「有可播放歌的源」保持上一次的值,
/// 不当作「没有」。夹具:一个启用的源(样例库)、一个停用的源(样例库里的 B)、入库时新来的一个可播放的源与一个只有不可播放行的源。
@MainActor
final class SourceCountRefreshTests: IncomingRowsTwinTestCase {
    private static let playableSource = "count-playable"
    private static let unplayableSource = "count-unplayable"

    private func launchedLibrary(_ name: String) async throws -> MusicLibrary {
        let storage = try await fixtureDirectory(name, songs: Self.fixture(prefix: name))
        let library = await launch(storage, unloaded: true)
        try await waitUntilUsable(library)
        await library.waitForCatalogMirror()
        // 每源歌数账本由一次权威读播种(启动时的刷新也会播;这里显式做一次,不依赖那个时序),入库的一批才按增量走。
        library.refreshSourceCounts(publishing: .lookup)
        return library
    }

    /// 入库的一批:启用源里新来两首、新的可播放源一首、新的不可播放源一首(没有路径也没有时长)。
    private func incomingRows(_ prefix: String) -> [Song] {
        [
            Self.row("\(prefix)-a1", "A1", album: "Fresh", artist: "Nova", path: "/Music/Nova/Fresh/1.flac"),
            Self.row("\(prefix)-a2", "A2", album: "Fresh", artist: "Nova", path: "/Music/Nova/Fresh/2.flac"),
            Self.row("\(prefix)-p1", "P1", album: "Fresh", artist: "Nova", path: "/Music/Nova/Fresh/3.flac", source: Self.playableSource),
            Self.row("\(prefix)-u1", "U1", album: nil, artist: nil, path: "", source: Self.unplayableSource, duration: 0),
        ]
    }

    private func ingest(_ library: MusicLibrary, _ rows: [Song]) {
        library.addSongs(
            rows, affectedSourceIDs: [Self.sourceA, Self.playableSource, Self.unplayableSource],
            notifyRemovals: false, pruneMissingSongs: false
        )
    }

    /// 目录落定之后的目录(路上的写都落了盘、镜像空闲)。
    private func settledCatalog(_ library: MusicLibrary) async throws -> LibraryCatalog {
        await library.waitForCatalogMirror()
        let host = try XCTUnwrap(library.catalogHost)
        let acknowledged = await host.pendingWrites.waitUntilAcknowledged(through: host.pendingWrites.lastSequence, timeout: .seconds(20))
        XCTAssertTrue(acknowledged, "the catalog acknowledged every write")
        await host.mirror.waitUntilIdle()
        return try XCTUnwrap(host.mirror.caughtUpCatalog)
    }

    /// 以前的算法:分别问目录两个查询。
    private func separateAnswers(_ catalog: LibraryCatalog) throws -> (totals: [String: Int], playable: Set<String>) {
        let totals = try catalog.songCountsBySource(.everything)
        let playable = try catalog.songCountsBySource(LibrarySongScope(includesDisabledSources: false, playableOnly: true))
        return (totals, Set(playable.filter { $0.value > 0 }.keys))
    }

    /// 入库批次刚落下、目录还没吃下这些行(路上的写在覆盖层里)时:总数是覆盖层算进去的那份,
    /// 路上的可播放歌让它的源算有,只有不可播放行的源和停用的源不算。
    func testIngestBatchPublishesTheCountsTheSeparateReadsGave() async throws {
        let library = try await launchedLibrary("u5a-batch")
        let before = library.songCountsBySourceID()
        ingest(library, incomingRows("u5a-batch"))

        let lookup = try XCTUnwrap(library.lookupOutsideTheModel)
        let expectedTotals = try lookup.songCountsBySource()
        XCTAssertEqual(library.songCountBySourceID, expectedTotals, "totals published by the batch = the overlay-aware totals")
        XCTAssertEqual(library.songCountBySourceID[Self.sourceA], (before[Self.sourceA] ?? 0) + 2)
        XCTAssertEqual(library.songCountBySourceID[Self.playableSource], 1)
        XCTAssertEqual(library.songCountBySourceID[Self.unplayableSource], 1, "an unplayable row counts in the total")
        XCTAssertEqual(library.sourceIDsWithPlayableSongs, [Self.sourceA, Self.playableSource],
                       "the pending playable song makes its source playable; the unplayable-only and the disabled source are not")

        // 落定之后(覆盖层空了),同一批的结果与分别问目录的结果相同。
        let catalog = try await settledCatalog(library)
        library.refreshSourceCounts(publishing: .lookup)
        let separate = try separateAnswers(catalog)
        XCTAssertEqual(library.songCountBySourceID, separate.totals)
        XCTAssertEqual(library.sourceIDsWithPlayableSongs, separate.playable)
    }

    /// 总数为零的源不算有可播放歌:源里仅有的一首可播放歌刚删掉(路上的删除还没落盘或刚落盘),
    /// 它的源不能因为目录里还留着旧的可播放行就算有。删除由后台镜像落盘,落盘的时刻相对这次刷新是随机的:
    /// 连做多个源,刷新读目录与套覆盖层规则之间被落盘插进来的那种时序也要对(以前这时会留到下一次目录变化才纠正)。
    func testASourceWhoseOnlySongWasDeletedIsNotPlayable() async throws {
        let library = try await launchedLibrary("u5a-zero")
        for round in 0..<24 {
            let source = "\(Self.playableSource)-\(round)"
            let only = Self.row(
                "u5a-zero-only-\(round)", "Only \(round)", album: "One", artist: "Solo",
                path: "/Music/Solo/only-\(round).flac", source: source
            )
            library.addSongs([only], affectedSourceIDs: [source], notifyRemovals: false, pruneMissingSongs: false)
            _ = try await settledCatalog(library)
            library.refreshSourceCounts(publishing: .lookup)
            XCTAssertTrue(library.sourceIDsWithPlayableSongs.contains(source), "round \(round)")

            _ = library.deleteSong(only)
            // 让出几次主线程,给镜像一个在「删除入队」与「刷新」之间落盘的机会(每一轮让的次数不同)。
            for _ in 0..<(round % 4) { await Task.yield() }
            library.refreshSourceCounts(publishing: .lookup)
            XCTAssertFalse(library.sourceIDsWithPlayableSongs.contains(source), "round \(round)")
            XCTAssertEqual(library.songCountBySourceID[source] ?? 0, 0, "round \(round)")
            XCTAssertTrue(library.sourceIDsWithPlayableSongs.contains(Self.sourceA), "the other source stays")
        }
    }

    /// 目录读不出(不可读)时,「有可播放歌的源」保持上一次的值,恢复可读后照常刷新。以前这里会清成空集合。
    func testAFailedReadKeepsTheLastKnownPlayableSources() async throws {
        let library = try await launchedLibrary("u5a-keep")
        ingest(library, incomingRows("u5a-keep"))
        _ = try await settledCatalog(library)
        library.refreshSourceCounts(publishing: .lookup)
        let known = library.sourceIDsWithPlayableSongs
        XCTAssertEqual(known, [Self.sourceA, Self.playableSource])

        let mirror = try XCTUnwrap(library.catalogHost?.mirror)
        mirror.setReadable(false)
        library.refreshSourceIDsWithPlayableSongs()
        XCTAssertEqual(library.sourceIDsWithPlayableSongs, known, "cannot answer is not 'nothing playable'")
        library.refreshSourceCounts(publishing: .lookup)
        XCTAssertEqual(library.sourceIDsWithPlayableSongs, known)

        mirror.setReadable(true)
        library.refreshSourceIDsWithPlayableSongs()
        XCTAssertEqual(library.sourceIDsWithPlayableSongs, known)
    }

    /// 卡片上的歌曲数、章节数不跟着扫描进度走：增量扫描先数专辑或目录时，已有的总数不能变成 0 或 1。
    func testCardKeepsTheStoredTotalWhileAScanCountsOtherUnits() {
        var scan = ScanService.ScanState(isScanning: true)
        for progress in [0, 1, 342] {
            scan.scannedCount = progress
            XCTAssertEqual(SourceCardCountStyle.displayedTotal(settled: 17_125, scan: scan), 17_125)
        }
        XCTAssertNil(SourceCardCountStyle.displayedTotal(settled: 0, scan: scan), "a first import has no total yet")

        scan.isScanning = false
        scan.hasPendingWork = true
        XCTAssertTrue(scan.canResume)
        XCTAssertEqual(SourceCardCountStyle.displayedTotal(settled: 17_125, scan: scan), 17_125)
        XCTAssertNil(SourceCardCountStyle.displayedTotal(settled: 0, scan: scan))

        scan.hasPendingWork = false
        XCTAssertEqual(SourceCardCountStyle.displayedTotal(settled: 17_100, scan: scan), 17_100, "a finished scan may lower the total")
        XCTAssertEqual(SourceCardCountStyle.displayedTotal(settled: 0, scan: scan), 0)
        XCTAssertEqual(SourceCardCountStyle.displayedTotal(settled: 0, scan: nil), 0)
    }

    #if DEBUG
    /// 一次刷新只做一次整表聚合读(以前入库批次一次最多三次:总数、可播放数、有等待中的写时再读一遍总数),
    /// 在路上的写还没落盘(要把覆盖层算进总数)时也是。
    func testOneRefreshIsOneAggregateRead() async throws {
        let library = try await launchedLibrary("u5a-count")
        MusicLibrary.sourceCountScansForTesting = 0
        ingest(library, incomingRows("u5a-count"))
        let batchScans = MusicLibrary.sourceCountScansForTesting
        XCTAssertLessThanOrEqual(batchScans, 1, "the post-persist refresh reads the table once")

        let pendingBefore = try XCTUnwrap(library.lookupOutsideTheModel).pendingWrites.pendingLookups().count
        MusicLibrary.sourceCountScansForTesting = 0
        library.refreshSourceCounts(publishing: .lookup)
        XCTAssertEqual(MusicLibrary.sourceCountScansForTesting, 1, "one aggregate read per refresh (pending writes: \(pendingBefore))")

        _ = try await settledCatalog(library)
        MusicLibrary.sourceCountScansForTesting = 0
        library.refreshSourceCounts(publishing: .lookup)
        XCTAssertEqual(MusicLibrary.sourceCountScansForTesting, 1, "one aggregate read per refresh without pending writes")
        MusicLibrary.sourceCountScansForTesting = 0
        library.refreshSourceIDsWithPlayableSongs()
        XCTAssertEqual(MusicLibrary.sourceCountScansForTesting, 1)
    }
    #endif
}
