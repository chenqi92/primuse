import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// 分页服务器目录的收尾提交按批落地:每批不超过上限、结果与单次提交相同、删除只在最后一批之后、
/// 中途被打断留下可续的状态、等目录确认的耐心有限。
@MainActor
final class PagedCommitBatchesTests: IncomingRowsTwinTestCase {
    override func setUp() async throws {
        try await super.setUp()
        ConnectorScanner.dateAddedForNewRowsForTesting = Date(timeIntervalSince1970: 1_700_800_000)
    }

    override func tearDown() async throws {
        ScanService.pagedCommitBatchSizeForTesting = nil
        ScanService.pagedBatchedCommitThresholdForTesting = nil
        ScanService.pagedCommitEventsForTesting = nil
        ScanService.pagedCommitFailAfterBatchesForTesting = nil
        ScanService.pagedCommitAcknowledgementPatienceForTesting = nil
        ScanService.pagedCommitReadBatchSizeForTesting = nil
        ScanService.pagedCommitCompareChunkForTesting = nil
        ScanService.pagedPreviewLibrarySongCountForTesting = nil
        ScanService.continuedProcessingHeartbeatIntervalForTesting = nil
        ScanService.pagedPreviewPublishesForTesting = nil
        ScanService.intermediateCommitBacklogLimitForTesting = nil
        LibraryCatalogHost.authoritativeWriteHookForTesting = nil
        ConnectorScanner.dateAddedForNewRowsForTesting = nil
        // 扫描结束时，暂存页的清理仍可能在后台占用同一临时目录。
        await withCheckedContinuation { finished in
            SourceCacheReclamationQueue.enqueue { finished.resume() }
        }
        for library in libraries {
            await library.stopCatalogMirror()
            library.catalogHost?.mirror.caughtUpCatalog?.close()
        }
        libraries = []
        try await super.tearDown()
    }

    // MARK: 等目录确认

    private final class FakeClock: @unchecked Sendable {
        var instant = ContinuousClock.now
        func advance(_ seconds: Int) { instant = instant.advanced(by: .seconds(seconds)) }
    }

    func testAcknowledgementWaitGivesUpWhenTheCountDoesNotMoveFor60Seconds() async throws {
        let clock = FakeClock()
        var steps = 0
        let outcome = try await PagedCommitAcknowledgementWait.run(
            pendingCount: { 10 },
            mirrorHasFailed: { false },
            waitStep: {
                steps += 1
                clock.advance(5)
                return false
            },
            now: { clock.instant }
        )
        XCTAssertEqual(outcome, .noProgress)
        XCTAssertEqual(steps, 12, "5 s steps: the twelfth reaches 60 s without progress")
    }

    func testAcknowledgementWaitKeepsWaitingWhileTheCountFalls() async throws {
        let clock = FakeClock()
        var pending = 100
        let outcome = try await PagedCommitAcknowledgementWait.run(
            pendingCount: { pending },
            mirrorHasFailed: { false },
            waitStep: {
                clock.advance(5)
                pending -= 1
                return pending == 0
            },
            now: { clock.instant }
        )
        XCTAssertEqual(outcome, .acknowledged)
        XCTAssertEqual(pending, 0)
    }

    func testMergedWritesCanTakeOverAMinuteWithoutAcknowledgingPartialRows() async throws {
        let clock = FakeClock()
        var steps = 0
        var progress = 0
        let outcome = try await PagedCommitAcknowledgementWait.run(
            pendingCount: { 80_000 },
            committedChunks: { steps / 3 },
            onProgress: { progress += 1 },
            mirrorHasFailed: { false },
            waitStep: {
                steps += 1
                clock.advance(5)
                return steps == 20
            },
            now: { clock.instant }
        )
        XCTAssertEqual(outcome, .acknowledged)
        XCTAssertEqual(steps, 20, "partial writes must not release the acknowledgement fence")
        XCTAssertEqual(progress, 6, "only a new durable chunk is progress")
    }

    func testAcknowledgementWaitStopsAtOnceWhenTheMirrorFailed() async throws {
        let clock = FakeClock()
        var failed = false
        var steps = 0
        let outcome = try await PagedCommitAcknowledgementWait.run(
            pendingCount: { failed ? 0 : 50 },
            onProgress: { XCTFail("a failed mirror clearing its queue cannot report progress") },
            mirrorHasFailed: { failed },
            waitStep: {
                steps += 1
                // 目录停止跟写:覆盖层被清空,等待立刻返回 false。
                failed = true
                return false
            },
            now: { clock.instant }
        )
        XCTAssertEqual(outcome, .mirrorFailed, "an emptied overlay after a failure is not an acknowledgement")
        XCTAssertEqual(steps, 1)
    }

    // MARK: 整条路径

    func testPagedTotalTracksUnderestimatesWithoutGuessingUnknownTotals() {
        XCTAssertEqual(ScanService.pagedWalkTotal(expected: 343_210, staged: 360_000, atEnd: false), 360_000)
        XCTAssertEqual(ScanService.pagedWalkTotal(expected: 0, staged: 360_000, atEnd: false), 0)
        XCTAssertEqual(ScanService.pagedWalkTotal(expected: 400_000, staged: 361_668, atEnd: true), 361_668)
    }

    private func makeRig(
        _ label: String, items: [EnrichingPagedServerCatalogConnector.Entry], enriches: Bool, library: MusicLibrary,
        server: MusicSource, reportsExpectedCount: Bool = true, capsPageWidth: Bool = false
    ) -> (scan: ScanService, store: SourcesStore, manager: SourceManager) {
        let root = directory.appendingPathComponent("\(label)-paged-\(UUID().uuidString.prefix(6))", isDirectory: true)
        let store = SourcesStore(storageDirectoryURL: root.appendingPathComponent("sources"))
        store.add(server)
        let connector = EnrichingPagedServerCatalogConnector(
            sourceID: server.id, entries: items, pageWidth: 5, enriches: enriches,
            reportsExpectedCount: reportsExpectedCount, capsPageWidth: capsPageWidth
        )
        let manager = SourceManager(sourcesProvider: { [server] }, connectorFactory: { _ in connector })
        let scan = ScanService(
            fileManager: ScanStateRootFileManager(root: root),
            connectorProvider: { _ in connector },
            diagnosticProvider: { src, _ in SourceDiagnosticReport(source: src, startedAt: Date(), checks: []) },
            reclaimDiscardedStages: { _, store in store.reclaimDiskLoggingSizes() }
        )
        scan.serverCatalogRemovalModeHandler = { _ in .immediate }
        return (scan, store, manager)
    }

    private func runScan(
        _ rig: (scan: ScanService, store: SourcesStore, manager: SourceManager), server: MusicSource, library: MusicLibrary,
        mode: SourceSyncMode = .deep
    ) async throws {
        XCTAssertTrue(rig.scan.scanSource(
            server, mode: mode, sourceManager: rig.manager, library: library, sourceStore: rig.store,
            requestsContinuedProcessing: false
        ))
        await rig.scan.waitForActiveScansToComplete()
        let deadline = ContinuousClock.now + .seconds(30)
        while rig.scan.postScanMaintenance.pendingSourceIDs.contains(server.id), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        await library.waitForPendingIndex()
        _ = await library.persistIncrementalWithoutWaitingForTheModel()
    }

    private func merged(_ landing: Landing) -> (upserts: [Song], deletes: Set<String>) {
        var upserts: [String: Song] = [:]
        var deletes = Set<String>()
        for set in landing.changeSets {
            for song in set.upserts {
                upserts[song.id] = song
                deletes.remove(song.id)
            }
            for id in set.deletingIDs {
                deletes.insert(id)
                upserts[id] = nil
            }
        }
        return (upserts.values.sorted { $0.id < $1.id }, deletes)
    }

    private func waitUntilSmallStateIsWritable(_ library: MusicLibrary) async throws {
        for _ in 0..<250 where !library.appliesSmallStateWithoutTheModel { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(library.appliesSmallStateWithoutTheModel, "small state is writable without the model")
    }

    /// 夹具:12 首没有专辑补全的库;之后的一轮扫描删掉 tr-3、tr-4、改 tr-1 的歌名、新增 tr-12、tr-13,并带专辑补全
    /// (补全只在收尾那一遍套,所以库里每一首都与收尾比对出的行不同,有变化的行就是整个源)。
    private struct Scenario {
        let server: MusicSource
        let storage: URL
        let nextItems: [EnrichingPagedServerCatalogConnector.Entry]
    }

    private func makeScenario(
        _ name: String, initialCount: Int = 12, edit: ((inout [EnrichingPagedServerCatalogConnector.Entry]) -> Void)? = nil
    ) async throws -> Scenario {
        let server = MusicSource(id: "\(name)-nav", name: "Navidrome", type: .navidrome, host: "https://nav.example.com", username: "u")
        let initial: [EnrichingPagedServerCatalogConnector.Entry] = (0..<initialCount).map {
            .init(itemID: "tr-\($0)", title: "Song \($0)", album: "Album \($0 / 4)", artist: "Artist \($0 / 6)")
        }
        let (fixtureLibrary, storage) = try makeLaunchedTwin(name, songs: Self.fixture(prefix: name))
        let rig = makeRig("\(name)-fix", items: initial, enriches: false, library: fixtureLibrary, server: server)
        try await runScan(rig, server: server, library: fixtureLibrary)
        fixtureLibrary.markPortableSnapshotDirtyForTesting()
        guard case .success = await fixtureLibrary.persistNowAndWait(materializePortableSnapshot: true) else {
            throw XCTSkip("paged fixture did not persist")
        }
        await fixtureLibrary.waitForCatalogMirror()
        await fixtureLibrary.stopCatalogMirror()
        if let edit {
            var next = initial
            edit(&next)
            return Scenario(server: server, storage: storage, nextItems: next)
        }
        var next = initial.filter { $0.itemID != "tr-3" && $0.itemID != "tr-4" }
        if let index = next.firstIndex(where: { $0.itemID == "tr-1" }) { next[index].title = "Song 1 Remastered" }
        next.append(.init(itemID: "tr-12", title: "Brand New 12", album: "Album 3", artist: "Artist 2"))
        next.append(.init(itemID: "tr-13", title: "Brand New 13", album: "Album 3", artist: "Artist 2"))
        return Scenario(server: server, storage: storage, nextItems: next)
    }

    func testBatchedCommitLandsLikeTheSingleCallAndRemovesOnlyAfterTheLastBatch() async throws {
        let scenario = try await makeScenario("s2-batches")
        let trio = try await launchTrio(scenario.storage, "s2-batches")
        try await waitUntilSmallStateIsWritable(trio.released)
        try await waitUntilSmallStateIsWritable(trio.neverLoaded)
        let server = scenario.server

        // 单次提交(默认阈值):作对照。
        let singleRig = makeRig("s2-single", items: scenario.nextItems, enriches: true, library: trio.neverLoaded, server: server)
        let single = try await land(trio.neverLoaded) {
            try await runScan(singleRig, server: server, library: trio.neverLoaded)
        }

        // 分批提交:阈值压到 0、每批 4 首。
        ScanService.pagedBatchedCommitThresholdForTesting = 0
        ScanService.pagedCommitBatchSizeForTesting = 4
        var events: [String] = []
        ScanService.pagedCommitEventsForTesting = { events.append($0) }
        let batchedRig = makeRig("s2-batched", items: scenario.nextItems, enriches: true, library: trio.released, server: server)
        let batched = try await land(trio.released) {
            try await runScan(batchedRig, server: server, library: trio.released)
        }

        let batchSizes = events.compactMap { event -> Int? in
            event.hasPrefix("batch ") ? Int(event.dropFirst("batch ".count)) : nil
        }
        XCTAssertGreaterThan(batchSizes.count, 1, "the final commit ran in several batches")
        XCTAssertLessThanOrEqual(batchSizes.max() ?? 0, 4, "no batch above the forced size")
        let lastBatch = events.lastIndex { $0.hasPrefix("batch ") } ?? -1
        let firstRemoval = events.firstIndex { $0.hasPrefix("removals ") || $0 == "final" } ?? Int.max
        XCTAssertGreaterThan(firstRemoval, lastBatch, "removals only after the last upsert batch")
        XCTAssertEqual(events.last, "final")

        let expected = merged(single)
        let actual = merged(batched)
        assertSameSongs(actual.upserts, expected.upserts, "batched commit upserts")
        XCTAssertEqual(actual.deletes, expected.deletes, "batched commit deletes")
        XCTAssertEqual(actual.deletes.count, 2, "tr-3 and tr-4 are removed")
        XCTAssertEqual(
            batchedRig.store.source(id: server.id)?.songCount, singleRig.store.source(id: server.id)?.songCount
        )
        XCTAssertEqual(MusicLibrary.incomingRowsRefusalsForTesting ?? [], [], "nothing refused")
    }

    func testAnInterruptedBatchedCommitKeepsEveryRowAndResumesToTheSameLibrary() async throws {
        let scenario = try await makeScenario("s2-resume")
        let trio = try await launchTrio(scenario.storage, "s2-resume")
        let library = trio.released
        try await waitUntilSmallStateIsWritable(library)
        let server = scenario.server
        let before = library.songCountsBySourceID()[server.id] ?? 0

        ScanService.pagedBatchedCommitThresholdForTesting = 0
        ScanService.pagedCommitBatchSizeForTesting = 3
        ScanService.pagedCommitFailAfterBatchesForTesting = 2
        let rig = makeRig("s2-resume-run", items: scenario.nextItems, enriches: true, library: library, server: server)
        var savedBeforeLastWrite: PagedCatalogCommitProgress?
        ScanService.pagedCommitEventsForTesting = { event in
            if event.hasPrefix("batch ") {
                savedBeforeLastWrite = rig.scan.checkpoints[server.id]?.subsonicCatalogState?.commitProgress
            }
        }
        try await runScan(rig, server: server, library: library)
        ScanService.pagedCommitEventsForTesting = nil
        let interrupted = rig.scan.scanStates[server.id]
        XCTAssertEqual(interrupted?.isScanning, false, "the scan stopped")
        XCTAssertEqual(interrupted?.scannedCount, scenario.nextItems.count)
        XCTAssertEqual(rig.scan.checkpoints[server.id]?.subsonicCatalogState?.commitProgress?.comparedCount, 6)
        XCTAssertEqual(interrupted?.hasPendingWork, true, "the checkpoint is kept so the scan can resume")
        // 删除还没发生:两首要删的歌和页内入库的新歌都在。
        XCTAssertEqual(library.songCountsBySourceID()[server.id] ?? 0, before + 2, "no removal before the last batch")

        // 模拟第二批在保存断点后才写入。恢复时第二批要重看，第一批仍然可以跳过。
        XCTAssertEqual(savedBeforeLastWrite?.comparedCount, 3)
        rig.scan.checkpoints[server.id]?.subsonicCatalogState?.commitProgress = savedBeforeLastWrite
        ScanService.pagedCommitFailAfterBatchesForTesting = nil
        let reads = CompareCounter()
        ScanService.pagedCommitReadBatchSizeForTesting = 1
        ScanService.pagedCommitCompareChunkForTesting = { _ = reads.increment() }
        try await runScan(rig, server: server, library: library, mode: .automatic)
        XCTAssertEqual(reads.count, scenario.nextItems.count - 3, "the confirmed prefix is not compared again")
        XCTAssertEqual(library.songCountsBySourceID()[server.id] ?? 0, scenario.nextItems.count, "the resumed scan converges")
        XCTAssertNil(rig.scan.scanStates[server.id]?.failureMessage)
    }

    func testUnversionedSubsonicRestartsAtTheSavedPageAndThenResumesOnlyTheRemainingCommit() async throws {
        let scenario = try await makeScenario("unversioned")
        let trio = try await launchTrio(scenario.storage, "unversioned")
        let library = trio.released
        try await waitUntilSmallStateIsWritable(library)
        let server = scenario.server
        let root = directory.appendingPathComponent("unversioned-rig")
        let store = SourcesStore(storageDirectoryURL: root.appendingPathComponent("sources"))
        store.add(server)
        let connector = EnrichingPagedServerCatalogConnector(
            sourceID: server.id, entries: scenario.nextItems, pageWidth: 5, enriches: true,
            capsPageWidth: true, reportsRevision: false, interruptOnceAtOffset: 10
        )
        let manager = SourceManager(sourcesProvider: { [server] }, connectorFactory: { _ in connector })
        func service() -> ScanService {
            let scan = ScanService(
                fileManager: ScanStateRootFileManager(root: root),
                connectorProvider: { _ in connector },
                diagnosticProvider: { src, _ in SourceDiagnosticReport(source: src, startedAt: Date(), checks: []) },
                reclaimDiscardedStages: { _, store in store.reclaimDiskLoggingSizes() }
            )
            scan.serverCatalogRemovalModeHandler = { _ in .immediate }
            return scan
        }
        // 第一次启动排的整理一直没轮到,拖到第二次启动、续扫之前才跑:它不能把要接着用的那份暂存当成没人要的删掉。
        let cleanupTurn = AsyncStream<Void>.makeStream()
        defer { cleanupTurn.continuation.finish() }
        SourceCacheReclamationQueue.enqueue { for await _ in cleanupTurn.stream {} }
        let first = service()
        try await runScan((first, store, manager), server: server, library: library)
        XCTAssertEqual(first.scanStates[server.id]?.scannedCount, 10)
        let session = try XCTUnwrap(first.checkpoints[server.id]?.subsonicCatalogState?.stageSessionID)
        let persisted = await first.persistCheckpoints(force: true)?.value
        XCTAssertEqual(persisted, true)

        ScanService.pagedBatchedCommitThresholdForTesting = 0
        ScanService.pagedCommitBatchSizeForTesting = 3
        ScanService.pagedCommitFailAfterBatchesForTesting = 2
        let second = service()
        cleanupTurn.continuation.finish()
        await withCheckedContinuation { finished in
            SourceCacheReclamationQueue.enqueue { finished.resume() }
        }
        XCTAssertEqual(second.scanStates[server.id]?.scannedCount, 10, "the source card survives a cold start")
        try await runScan((second, store, manager), server: server, library: library, mode: .automatic)
        XCTAssertEqual(second.checkpoints[server.id]?.subsonicCatalogState?.stageSessionID, session)
        XCTAssertEqual(second.checkpoints[server.id]?.subsonicCatalogState?.commitProgress?.comparedCount, 6)
        second.cancelScan(for: server.id, automaticallyResumes: false)
        let paused = await second.persistCheckpoints(force: true)?.value
        XCTAssertEqual(paused, true)

        let third = service()
        XCTAssertEqual(third.scanStates[server.id]?.scannedCount, 12)
        XCTAssertFalse(third.hasResumableScanWork, "explicit pause requires a tap")
        let reads = CompareCounter()
        ScanService.pagedCommitReadBatchSizeForTesting = 1
        ScanService.pagedCommitCompareChunkForTesting = { _ = reads.increment() }
        ScanService.pagedCommitFailAfterBatchesForTesting = nil
        try await runScan((third, store, manager), server: server, library: library, mode: .automatic)
        let offsets = await connector.requestedOffsets
        XCTAssertEqual(offsets, [0, 5, 10, 10, 12, 0, 12, 0], "only the head and tail are probed again")
        let revisions = await connector.albumRevisions
        XCTAssertEqual(revisions, Array(repeating: "stage:\(session)", count: 3))
        XCTAssertEqual(reads.count, 6)
        XCTAssertNil(third.checkpoints[server.id])
        XCTAssertEqual(library.songCountsBySourceID()[server.id], 14, "a resumed unversioned walk cannot confirm removals")
    }

    /// 轮到删除时目录答不了:「答不了」不是「没有要删的」,也不是「可以删」。一首都不删,断点留着,下一轮收完。
    func testACatalogThatCannotAnswerWhenRemovalsAreDueRemovesNothingAndTheNextScanFinishes() async throws {
        let scenario = try await makeScenario("s2-unreadable")
        let trio = try await launchTrio(scenario.storage, "s2-unreadable")
        let library = trio.released
        try await waitUntilSmallStateIsWritable(library)
        let server = scenario.server
        let before = library.songCountsBySourceID()[server.id] ?? 0

        ScanService.pagedBatchedCommitThresholdForTesting = 0
        ScanService.pagedCommitBatchSizeForTesting = 4
        var silenced = false
        ScanService.pagedCommitEventsForTesting = { event in
            guard event.hasPrefix("removals "), !silenced else { return }
            silenced = true
            library.catalogHost?.mirror.setReadable(false)
        }
        let rig = makeRig("s2-unreadable-run", items: scenario.nextItems, enriches: true, library: library, server: server)
        XCTAssertTrue(rig.scan.scanSource(
            server, mode: .deep, sourceManager: rig.manager, library: library, sourceStore: rig.store,
            requestsContinuedProcessing: false
        ))
        await rig.scan.waitForActiveScansToComplete()
        XCTAssertTrue(silenced, "the commit reached its removal step")
        library.catalogHost?.mirror.setReadable(true)
        XCTAssertEqual(rig.scan.scanStates[server.id]?.isScanning, false, "the scan stopped")
        XCTAssertEqual(rig.scan.scanStates[server.id]?.hasPendingWork, true, "the checkpoint is kept")
        XCTAssertEqual(library.songCountsBySourceID()[server.id] ?? 0, before + 2, "nothing was removed")

        ScanService.pagedCommitEventsForTesting = nil
        try await runScan(rig, server: server, library: library)
        XCTAssertEqual(library.songCountsBySourceID()[server.id] ?? 0, scenario.nextItems.count, "the next scan converges")
        XCTAssertNil(rig.scan.scanStates[server.id]?.failureMessage)
    }

    /// 提交到一半这一轮被取消:已经落地的批留着(幂等),删除一步都没走,之后的一轮收完,结果与没被打断一样。
    func testACancelledBatchedCommitRemovesNothingAndTheNextScanFinishes() async throws {
        let scenario = try await makeScenario("s2-cancel")
        let trio = try await launchTrio(scenario.storage, "s2-cancel")
        let library = trio.released
        try await waitUntilSmallStateIsWritable(library)
        let server = scenario.server
        let before = library.songCountsBySourceID()[server.id] ?? 0

        ScanService.pagedBatchedCommitThresholdForTesting = 0
        ScanService.pagedCommitBatchSizeForTesting = 3
        let rig = makeRig("s2-cancel-run", items: scenario.nextItems, enriches: true, library: library, server: server)
        var events: [String] = []
        ScanService.pagedCommitEventsForTesting = { event in
            events.append(event)
            if events.count == 1 { rig.scan.cancelScan(for: server.id) }
        }
        XCTAssertTrue(rig.scan.scanSource(
            server, mode: .deep, sourceManager: rig.manager, library: library, sourceStore: rig.store,
            requestsContinuedProcessing: false
        ))
        await rig.scan.waitForActiveScansToComplete()
        await library.waitForPendingIndex()
        XCTAssertEqual(events, ["batch 3"], "one batch landed, then the commit stopped: no further batch, no removal")
        XCTAssertEqual(library.songCountsBySourceID()[server.id] ?? 0, before + 2, "nothing was removed")

        ScanService.pagedCommitEventsForTesting = nil
        try await runScan(rig, server: server, library: library)
        XCTAssertEqual(library.songCountsBySourceID()[server.id] ?? 0, scenario.nextItems.count, "the next scan converges")
        XCTAssertNil(rig.scan.scanStates[server.id]?.failureMessage)
    }

    /// 收尾比对读到一半这一轮被取消:取消转进后台那一段,比对当场停下(以前照样把暂存读完,一直占着暂存库与目录的读连接),
    /// 这一轮干净地结束,之后的一轮收完。
    func testCancellingDuringTheCompareStopsTheBackgroundRead() async throws {
        let scenario = try await makeScenario("s2-cancel-compare")
        let trio = try await launchTrio(scenario.storage, "s2-cancel-compare")
        let library = trio.released
        try await waitUntilSmallStateIsWritable(library)
        let server = scenario.server
        let before = library.songCountsBySourceID()[server.id] ?? 0

        // 一次调用读完整个暂存(每批上限比暂存多),每读一行比对一次。
        ScanService.pagedBatchedCommitThresholdForTesting = 0
        ScanService.pagedCommitBatchSizeForTesting = 1_000
        ScanService.pagedCommitReadBatchSizeForTesting = 1
        let compares = CompareCounter()
        let release = DispatchSemaphore(value: 0)
        ScanService.pagedCommitCompareChunkForTesting = {
            if compares.increment() == 1 { release.wait() } // 第一段停住,等这一轮被取消再放行
        }
        let rig = makeRig("s2-cancel-compare-run", items: scenario.nextItems, enriches: true, library: library, server: server)
        XCTAssertTrue(rig.scan.scanSource(
            server, mode: .deep, sourceManager: rig.manager, library: library, sourceStore: rig.store,
            requestsContinuedProcessing: false
        ))
        let deadline = ContinuousClock.now + .seconds(30)
        while compares.count == 0, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(compares.count, 1, "the compare started")
        rig.scan.cancelScan(for: server.id)
        release.signal()
        await rig.scan.waitForActiveScansToComplete()
        // 取消会立刻把这一轮从进行中摘掉,等不到后台那一段;以前放行后它接着逐行比对到暂存读完,给它一秒钟露出来。
        let settle = ContinuousClock.now + .seconds(1)
        while compares.count == 1, ContinuousClock.now < settle { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(compares.count, 1, "no further compare after the cancel")
        XCTAssertEqual(library.songCountsBySourceID()[server.id] ?? 0, before + 2, "nothing was removed")

        ScanService.pagedCommitCompareChunkForTesting = nil
        ScanService.pagedCommitReadBatchSizeForTesting = nil
        try await runScan(rig, server: server, library: library)
        XCTAssertEqual(library.songCountsBySourceID()[server.id] ?? 0, scenario.nextItems.count, "the next scan converges")
        XCTAssertNil(rig.scan.scanStates[server.id]?.failureMessage)
    }

    func testBatchedCommitFeedsContinuationWatchdogPreservesStatusTextAndSeedsSyncMarkerWithoutExpectedCount() async throws {
        let scenario = try await makeScenario("s2-watchdog")
        let trio = try await launchTrio(scenario.storage, "s2-watchdog")
        let library = trio.released
        try await waitUntilSmallStateIsWritable(library)
        let server = scenario.server
        let exactMultipleItems = Array(scenario.nextItems.prefix(10))

        ScanService.pagedBatchedCommitThresholdForTesting = 0
        ScanService.pagedCommitBatchSizeForTesting = 4
        let rig = makeRig(
            "s2-watchdog-run",
            items: exactMultipleItems,
            enriches: true,
            library: library,
            server: server,
            reportsExpectedCount: false
        )
        #if os(iOS)
        let continuation = RecordingContinuation()
        #endif
        var observedFinalizingFiles: [String] = []
        ScanService.pagedCommitEventsForTesting = { event in
            if event.hasPrefix("batch ") {
                observedFinalizingFiles.append(rig.scan.scanStates[server.id]?.currentFile ?? "")
            }
        }
        XCTAssertTrue(rig.scan.scanSource(
            server, mode: .deep, sourceManager: rig.manager, library: library, sourceStore: rig.store,
            requestsContinuedProcessing: false
        ))
        #if os(iOS)
        rig.scan.continuedScanSessions[server.id] = continuation
        #endif
        await rig.scan.waitForActiveScansToComplete()
        let deadline = ContinuousClock.now + .seconds(30)
        while rig.scan.postScanMaintenance.pendingSourceIDs.contains(server.id), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        await library.waitForPendingIndex()

        XCTAssertFalse(observedFinalizingFiles.isEmpty)
        XCTAssertTrue(observedFinalizingFiles.allSatisfy { !$0.isEmpty }, "empty terminal probe page must not blank currentFile")
        #if os(iOS)
        XCTAssertGreaterThan(continuation.activityCalls + continuation.auxiliaryCounts.count, 0)
        XCTAssertEqual(continuation.comparisons.filter { $0 > 0 }, [4, 8, 10])
        #endif
        let marker = rig.scan.syncStates[server.id]?.catalogSyncMarker
        XCTAssertNotNil(marker?.catalogRevision)
        XCTAssertEqual(marker?.itemCount, exactMultipleItems.count)
    }

    // MARK: 大曲库上的分页预览攒着交

    /// 四页都有变化的一轮:第 1、6、11 首改名,再加两首新歌(每页 5 首)。
    private func makeFourChangedPagesScenario(_ name: String) async throws -> Scenario {
        try await makeScenario(name, initialCount: 15) { next in
            for id in ["tr-0", "tr-5", "tr-10"] {
                if let index = next.firstIndex(where: { $0.itemID == id }) { next[index].title += " Live" }
            }
            next.append(.init(itemID: "tr-15", title: "Brand New 15", album: "Album 3", artist: "Artist 2"))
            next.append(.init(itemID: "tr-16", title: "Brand New 16", album: "Album 3", artist: "Artist 2"))
        }
    }

    func testPreviewSamplesExistingChangesAfterAllNewPagesAndLongNewPrefixes() async throws {
        let previous = ScanService.pagedPreviewWhyChangedSources
        ScanService.pagedPreviewWhyChangedSources = []
        defer { ScanService.pagedPreviewWhyChangedSources = previous }
        let server = MusicSource(id: "preview-sample", name: "Sample", type: .navidrome)
        let song = Self.row("old", "Original", album: "Album", artist: "Artist", path: "/old.flac", source: server.id)
        let (library, _) = try makeLaunchedTwin("preview-sample", songs: [song])
        await library.waitForCatalogMirror()
        let rig = makeRig("preview-sample", items: [], enriches: false, library: library, server: server)
        let incoming = (0..<120).map { index in
            Self.row("new-\(index)", "New \(index)", album: nil, artist: nil, path: "/\(index).flac", source: server.id)
        }
        let newPage = await rig.scan.filterChangedPagedPreviewSongs(incoming, library: library)
        XCTAssertEqual(newPage, incoming)
        XCTAssertFalse(ScanService.pagedPreviewWhyChangedSources.contains(server.id))
        var renamed = try XCTUnwrap(library.storedSong(id: song.id))
        renamed.title = "New title"
        let mixed = await rig.scan.filterChangedPagedPreviewSongs(incoming + [renamed], library: library)
        XCTAssertEqual(mixed, incoming + [renamed])
        XCTAssertTrue(ScanService.pagedPreviewWhyChangedSources.contains(server.id))
    }

    func testLargeLibraryPreviewPagesLandTogetherWithTheSameResult() async throws {
        let scenario = try await makeFourChangedPagesScenario("s2-preview")
        let trio = try await launchTrio(scenario.storage, "s2-preview")
        try await waitUntilSmallStateIsWritable(trio.released)
        try await waitUntilSmallStateIsWritable(trio.neverLoaded)
        let server = scenario.server

        var published: [Set<String>] = []
        ScanService.pagedPreviewPublishesForTesting = { published.append(Set($0)) }
        let id = { (item: String) in "\(server.id)-\(item)" }
        // 小曲库:每页一交,作对照。
        let everyPageRig = makeRig(
            "s2-preview-each", items: scenario.nextItems, enriches: true, library: trio.neverLoaded, server: server,
            capsPageWidth: true
        )
        let everyPage = try await land(trio.neverLoaded) {
            try await runScan(everyPageRig, server: server, library: trio.neverLoaded)
        }
        XCTAssertEqual(
            published, [[id("tr-0")], [id("tr-5")], [id("tr-10")], [id("tr-15"), id("tr-16")]],
            "a small library lands every page on its own"
        )
        // 按几十万首的曲库:第一页立刻交,之后的攒到走完再一起交。
        published = []
        ScanService.pagedPreviewLibrarySongCountForTesting = 500_000
        let coalescedRig = makeRig(
            "s2-preview-coalesced", items: scenario.nextItems, enriches: true, library: trio.released, server: server,
            capsPageWidth: true
        )
        let coalesced = try await land(trio.released) {
            try await runScan(coalescedRig, server: server, library: trio.released)
        }
        XCTAssertEqual(
            published, [[id("tr-0")], [id("tr-5"), id("tr-10"), id("tr-15"), id("tr-16")]],
            "the first page lands at once, pages two to four land together"
        )
        let expected = merged(everyPage)
        let actual = merged(coalesced)
        assertSameSongs(actual.upserts, expected.upserts, "coalesced preview upserts")
        XCTAssertEqual(actual.deletes, expected.deletes, "coalesced preview deletes")
        XCTAssertEqual(
            coalescedRig.store.source(id: server.id)?.songCount, everyPageRig.store.source(id: server.id)?.songCount
        )
        XCTAssertNil(coalescedRig.scan.pagedPreviewBuffers[server.id], "nothing is left pending after the walk")
    }

    /// 目录写得慢:第一页照交,没写进去的过了上限,下一页就等目录写下去再交;放开之后走完,一首不少。
    func testAWalkWaitsForASlowCatalogBeforeHandingOverTheNextPage() async throws {
        let gate = CatalogWriteGate()
        LibraryCatalogHost.authoritativeWriteHookForTesting = { gate.pass() }
        let scenario = try await makeFourChangedPagesScenario("s2-backlog")
        let library = try await launchTrio(scenario.storage, "s2-backlog").released
        try await waitUntilSmallStateIsWritable(library)
        ScanService.intermediateCommitBacklogLimitForTesting = 0
        // 每次交付时目录是不是还停着。第一次交付之前关上,一秒后在别的线程放开。
        var closedAtPublishes: [Bool] = []
        ScanService.pagedPreviewPublishesForTesting = { _ in
            if closedAtPublishes.isEmpty {
                gate.close()
                DispatchQueue.global().asyncAfter(deadline: .now() + 1) { gate.open() }
            }
            closedAtPublishes.append(gate.isClosed)
        }
        let rig = makeRig(
            "s2-backlog", items: scenario.nextItems, enriches: true, library: library, server: scenario.server, capsPageWidth: true
        )
        try await runScan(rig, server: scenario.server, library: library)
        XCTAssertEqual(closedAtPublishes, [true, false, false, false], "pages two to four waited for the catalog")
        let missing = scenario.nextItems.filter { library.visibleSong(id: "\(scenario.server.id)-\($0.itemID)") == nil }
        XCTAssertEqual(missing.map(\.itemID), [], "every row landed")
    }

    /// 让指定页一直不回来。默认卡在第四页，第一页已经交了，第二、三页攒着。
    private func startWalkHeldAtThePageThatDoesNotReturn(
        _ name: String, blockAtOffset: Int = 15, onStart: (ScanService, String) -> Void = { _, _ in }
    ) async throws -> (scan: ScanService, library: MusicLibrary, server: MusicSource, connector: EnrichingPagedServerCatalogConnector) {
        let scenario = try await makeFourChangedPagesScenario(name)
        let trio = try await launchTrio(scenario.storage, name)
        let library = trio.released
        try await waitUntilSmallStateIsWritable(library)
        let server = scenario.server
        ScanService.pagedPreviewLibrarySongCountForTesting = 500_000
        ScanService.continuedProcessingHeartbeatIntervalForTesting = .milliseconds(20)
        let root = directory.appendingPathComponent("\(name)-rig", isDirectory: true)
        let store = SourcesStore(storageDirectoryURL: root.appendingPathComponent("sources"))
        store.add(server)
        let connector = EnrichingPagedServerCatalogConnector(
            sourceID: server.id, entries: scenario.nextItems, pageWidth: 5, enriches: true, capsPageWidth: true,
            blockAtOffset: blockAtOffset
        )
        let manager = SourceManager(sourcesProvider: { [server] }, connectorFactory: { _ in connector })
        let scan = ScanService(
            fileManager: ScanStateRootFileManager(root: root),
            connectorProvider: { _ in connector },
            diagnosticProvider: { src, _ in SourceDiagnosticReport(source: src, startedAt: Date(), checks: []) },
            reclaimDiscardedStages: { _, store in store.reclaimDiskLoggingSizes() }
        )
        XCTAssertTrue(scan.scanSource(
            server, mode: .deep, sourceManager: manager, library: library, sourceStore: store,
            requestsContinuedProcessing: false
        ))
        onStart(scan, server.id)
        let deadline = ContinuousClock.now + .seconds(30)
        while await connector.blockedRequests == 0, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let blockedRequests = await connector.blockedRequests
        XCTAssertEqual(blockedRequests, 1, "the walk reached the page that does not come back")
        if blockAtOffset == 15 { XCTAssertNotNil(scan.pagedPreviewBuffers[server.id], "pages two and three are held") }
        return (scan, library, server, connector)
    }

    #if os(iOS)
    func testKnownTotalReachesSystemBeforeTheFirstSongPageReturns() async throws {
        let continuation = RecordingContinuation()
        let walk = try await startWalkHeldAtThePageThatDoesNotReturn("s2-preparation", blockAtOffset: 0) { scan, id in
            scan.continuedScanSessions[id] = continuation
        }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(continuation.preparingTotal, 17)
        XCTAssertGreaterThan(continuation.inFlightCalls, 0)
        XCTAssertEqual(walk.scan.scanStates[walk.server.id]?.scannedCount, 0)
        walk.scan.cancelScan(for: walk.server.id, automaticallyResumes: false)
        await walk.scan.waitForActiveScansToComplete()
    }
    #endif

    private func assertHeldPagesLanded(_ landed: Set<String>, server: MusicSource, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(
            landed, ["\(server.id)-tr-5", "\(server.id)-tr-10"], "held pages two and three land, the first had already landed",
            file: file, line: line
        )
    }

    func testStoppingAWalkLandsTheHeldPreviewAndAWaitingPageKeepsTheSystemTaskAlive() async throws {
        #if os(iOS)
        let continuation = RecordingContinuation()
        #endif
        let walk = try await startWalkHeldAtThePageThatDoesNotReturn("s2-preview-stop")
        #if os(iOS)
        walk.scan.continuedScanSessions[walk.server.id] = continuation
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertGreaterThan(continuation.inFlightCalls, 1, "the system task hears from a page still in flight")
        #endif
        var landed = Set<String>()
        ScanService.pagedPreviewPublishesForTesting = { landed.formUnion($0) }
        walk.scan.cancelScan(for: walk.server.id, automaticallyResumes: false)
        await walk.scan.waitForActiveScansToComplete()
        assertHeldPagesLanded(landed, server: walk.server)
        XCTAssertNil(walk.scan.pagedPreviewBuffers[walk.server.id])
    }

    func testLeavingTheForegroundLandsTheHeldPreviewWhileTheWalkGoesOn() async throws {
        let walk = try await startWalkHeldAtThePageThatDoesNotReturn("s2-preview-bg")
        var landed = Set<String>()
        ScanService.pagedPreviewPublishesForTesting = { landed.formUnion($0) }
        walk.scan.sceneTransitionPhaseChanged(.background)
        walk.scan.sceneTransitionPhaseChanged(.active)
        assertHeldPagesLanded(landed, server: walk.server)
        XCTAssertTrue(walk.scan.hasActiveScans, "the walk itself keeps going")
        walk.scan.cancelScan(for: walk.server.id, automaticallyResumes: false)
        await walk.scan.waitForActiveScansToComplete()
    }

    func testInitialLargeCatalogCoalescesFromEmptyLibraryAndSkipsRedundantFinalRewriteWhenPreviewEnriched() async throws {
        let (library, _) = try makeLaunchedTwin("s2-initial-fast", songs: [])
        let before = try await releaseForReal(library)
        _ = before
        try await waitUntilSmallStateIsWritable(library)
        let server = MusicSource(id: "fast-nav", name: "Navidrome", type: .navidrome, host: "https://nav.example.com", username: "u")
        let entries: [EnrichingPagedServerCatalogConnector.Entry] = (0..<12).map {
            .init(itemID: "tr-\($0)", title: "Song \($0)", album: "Album \($0 / 4)", artist: "Artist \($0 / 6)")
        }
        let root = directory.appendingPathComponent("s2-initial-fast-rig", isDirectory: true)
        let store = SourcesStore(storageDirectoryURL: root.appendingPathComponent("sources"))
        store.add(server)
        let connector = PreviewEnrichingPagedServerCatalogConnector(
            base: EnrichingPagedServerCatalogConnector(
                sourceID: server.id, entries: entries, pageWidth: 5, enriches: true,
                capsPageWidth: true, expectedCountOverride: 200_000
            )
        )
        let manager = SourceManager(sourcesProvider: { [server] }, connectorFactory: { _ in connector })
        let scan = ScanService(
            fileManager: ScanStateRootFileManager(root: root),
            connectorProvider: { _ in connector },
            diagnosticProvider: { src, _ in SourceDiagnosticReport(source: src, startedAt: Date(), checks: []) },
            reclaimDiscardedStages: { _, stage in stage.reclaimDiskLoggingSizes() }
        )

        var published: [Int] = []
        ScanService.pagedPreviewPublishesForTesting = { published.append($0.count) }
        ScanService.pagedBatchedCommitThresholdForTesting = 0
        ScanService.pagedCommitBatchSizeForTesting = 4
        var commitEvents: [String] = []
        ScanService.pagedCommitEventsForTesting = { commitEvents.append($0) }

        try await runScan((scan, store, manager), server: server, library: library)

        XCTAssertEqual(published, [5, 7], "first page lands at once; remaining pages coalesce even when local library started empty")
        XCTAssertEqual(commitEvents, ["final"], "preview-enriched rows match the final enriched delta and need zero second-pass rewrites")
        XCTAssertEqual(library.songCountsBySourceID()[server.id], 12)
        let firstSong = try XCTUnwrap(library.visibleSong(id: "\(server.id)-tr-0"))
        XCTAssertEqual(firstSong.serverLibraryID, "lib-1")
        XCTAssertEqual(firstSong.serverAlbumDateAdded, Date(timeIntervalSince1970: 1_650_000_000))
    }
}

#if os(iOS)
@MainActor
private final class RecordingContinuation: ScanBackgroundContinuation {
    let identifier = UUID()
    var isGranted = true
    var activityCalls = 0
    var inFlightCalls = 0
    var auxiliaryCounts: [Int] = []
    var comparisons: [Int] = []
    var preparingTotal: Int?
    func update(scannedCount: Int, totalCount: Int, pagedComparisonCount: Int?) {
        if scannedCount == 0, pagedComparisonCount == 0 { preparingTotal = totalCount }
        if let pagedComparisonCount { comparisons.append(pagedComparisonCount) }
    }
    func updateAuxiliaryProgress(_ count: Int) { auxiliaryCounts.append(count) }
    func noteActivity() { activityCalls += 1 }
    func noteInFlightWork() { inFlightCalls += 1 }
    func finish(scanCompleted: Bool) { isGranted = false }
}
#endif

/// 目录每次落一笔写入之前过这里,关上时停住。
private final class CatalogWriteGate: @unchecked Sendable {
    private let condition = NSCondition()
    private var closed = false
    var isClosed: Bool { condition.withLock { closed } }
    func close() { condition.withLock { closed = true } }
    func open() { condition.withLock { closed = false; condition.broadcast() } }
    func pass() { condition.withLock { while closed { condition.wait() } } }
}

private final class CompareCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    var count: Int { lock.withLock { value } }
    func increment() -> Int { lock.withLock { value += 1; return value } }
}

/// 带专辑补全的分页服务器连接器(同 `PagedServerCatalogConnector`,多一个只在收尾才给出的专辑信息)。
actor EnrichingPagedServerCatalogConnector: ResumablePagedSongCatalogConnector, ServerCatalogEnrichingConnector {
    struct Entry: Sendable {
        var itemID: String
        var title: String
        var album: String
        var artist: String
    }

    let sourceID: String
    private let entries: [Entry]
    private let pageWidth: Int
    private let enriches: Bool
    private let reportsExpectedCount: Bool
    private let expectedCountOverride: Int?
    /// 这个偏移的页一直不回来(直到请求被取消)。
    private let blockAtOffset: Int?
    /// 服务器自己按 `pageWidth` 截页(要 500 首也只给这么多),一轮走查就有好几页。
    private let capsPageWidth: Bool
    private(set) var blockedRequests = 0
    private let reportsRevision: Bool
    private var interruptOnceAtOffset: Int?
    private(set) var requestedOffsets: [Int] = []
    private(set) var albumRevisions: [String?] = []

    init(
        sourceID: String, entries: [Entry], pageWidth: Int, enriches: Bool, reportsExpectedCount: Bool = true,
        capsPageWidth: Bool = false, blockAtOffset: Int? = nil, reportsRevision: Bool = true,
        interruptOnceAtOffset: Int? = nil, expectedCountOverride: Int? = nil
    ) {
        self.sourceID = sourceID
        self.entries = entries
        self.pageWidth = pageWidth
        self.enriches = enriches
        self.reportsExpectedCount = reportsExpectedCount
        self.expectedCountOverride = expectedCountOverride
        self.blockAtOffset = blockAtOffset
        self.capsPageWidth = capsPageWidth
        self.reportsRevision = reportsRevision
        self.interruptOnceAtOffset = interruptOnceAtOffset
    }

    func connect() async throws {}
    func disconnect() async {}
    func listFiles(at path: String) async throws -> [RemoteFileItem] { [] }
    func localURL(for path: String) async throws -> URL { throw SourceError.fileNotFound(path) }
    func streamData(for path: String) async throws -> AsyncThrowingStream<Data, Error> { .init { $0.finish() } }
    func scanAudioFiles(from path: String) async throws -> AsyncThrowingStream<RemoteFileItem, Error> { .init { $0.finish() } }

    func preferredSongCatalogPageSize() async throws -> Int { pageWidth }
    func stableSongCatalogRevision() async throws -> String? {
        guard reportsRevision else { return nil }
        return "rev-\(entries.map { "\($0.itemID):\($0.title)" }.joined(separator: ","))"
    }
    func expectedSongCatalogCount() async throws -> Int? {
        guard reportsExpectedCount else { return nil }
        return expectedCountOverride ?? entries.count
    }

    func songCatalogPage(from path: String, offset: Int) async throws -> PagedSongCatalogPage {
        try await songCatalogPage(from: path, offset: offset, pageSize: pageWidth)
    }

    func songCatalogPage(from path: String, offset: Int, pageSize: Int) async throws -> PagedSongCatalogPage {
        requestedOffsets.append(offset)
        if offset == interruptOnceAtOffset {
            interruptOnceAtOffset = nil
            throw CancellationError()
        }
        if offset == blockAtOffset {
            blockedRequests += 1
            try await Task.sleep(for: .seconds(120))
        }
        guard offset < entries.count else {
            return PagedSongCatalogPage(songs: [], itemIDs: [], nextOffset: nil)
        }
        let width = capsPageWidth ? min(pageSize, pageWidth) : pageSize
        let slice = Array(entries[offset..<min(offset + width, entries.count)])
        let scanned = slice.map { entry -> ConnectorScannedSong in
            var song = Song(
                id: "\(sourceID)-\(entry.itemID)", title: entry.title, albumTitle: entry.album,
                artistName: entry.artist, albumArtistName: entry.artist, duration: 200,
                fileFormat: .flac, filePath: "/songs/\(entry.itemID).flac", sourceID: sourceID
            )
            song.dateAdded = ConnectorScanner.dateAddedForNewRow()
            song.serverCatalogAlbum = ServerCatalogAlbumReference(id: "al-\(entry.album)", taggedArtist: nil)
            return ConnectorScannedSong(song: song, displayName: entry.title, titleMetadataInspected: true)
        }
        let hasMore = reportsExpectedCount
            ? (offset + slice.count < entries.count)
            : (slice.count == width)
        let nextOffset = hasMore ? offset + slice.count : nil
        return PagedSongCatalogPage(songs: scanned, itemIDs: slice.map(\.itemID), nextOffset: nextOffset)
    }

    func beginCatalogEnrichment(scanID: UUID, revision: String?) async throws {
        albumRevisions.append(revision)
    }

    func finishCatalogEnrichment(
        scanID: UUID, progress: (@Sendable (Int) async -> Void)?
    ) async throws -> ServerCatalogEnrichment? {
        guard enriches else { return nil }
        return makeEnrichment()
    }

    func makeEnrichment() -> ServerCatalogEnrichment {
        var albums: [String: ServerCatalogAlbumMetadata] = [:]
        for entry in entries {
            albums["al-\(entry.album)"] = ServerCatalogAlbumMetadata(
                id: "al-\(entry.album)", artist: entry.artist,
                created: Date(timeIntervalSince1970: 1_650_000_000), libraryID: "lib-1"
            )
        }
        return ServerCatalogEnrichment(albums: albums)
    }

    func endCatalogEnrichment(scanID: UUID) async {}
}

private actor PreviewEnrichingPagedServerCatalogConnector: ResumablePagedSongCatalogConnector, PreviewCatalogEnrichmentProviding {
    private let base: EnrichingPagedServerCatalogConnector
    nonisolated let sourceID: String

    init(base: EnrichingPagedServerCatalogConnector) {
        self.base = base
        self.sourceID = base.sourceID
    }

    func connect() async throws { try await base.connect() }
    func disconnect() async { await base.disconnect() }
    func listFiles(at path: String) async throws -> [RemoteFileItem] { try await base.listFiles(at: path) }
    func localURL(for path: String) async throws -> URL { try await base.localURL(for: path) }
    func streamData(for path: String) async throws -> AsyncThrowingStream<Data, Error> { try await base.streamData(for: path) }
    func scanAudioFiles(from path: String) async throws -> AsyncThrowingStream<RemoteFileItem, Error> { try await base.scanAudioFiles(from: path) }
    func preferredSongCatalogPageSize() async throws -> Int { try await base.preferredSongCatalogPageSize() }
    func stableSongCatalogRevision() async throws -> String? { try await base.stableSongCatalogRevision() }
    func expectedSongCatalogCount() async throws -> Int? { try await base.expectedSongCatalogCount() }
    func songCatalogPage(from path: String, offset: Int) async throws -> PagedSongCatalogPage {
        try await base.songCatalogPage(from: path, offset: offset)
    }
    func songCatalogPage(from path: String, offset: Int, pageSize: Int) async throws -> PagedSongCatalogPage {
        try await base.songCatalogPage(from: path, offset: offset, pageSize: pageSize)
    }
    func beginCatalogEnrichment(scanID: UUID, revision: String?) async throws {
        try await base.beginCatalogEnrichment(scanID: scanID, revision: revision)
    }
    func readyCatalogEnrichment(scanID: UUID) async -> ServerCatalogEnrichment? {
        await base.makeEnrichment()
    }
    func finishCatalogEnrichment(
        scanID: UUID, progress: (@Sendable (Int) async -> Void)?
    ) async throws -> ServerCatalogEnrichment? {
        try await base.finishCatalogEnrichment(scanID: scanID, progress: progress)
    }
    func endCatalogEnrichment(scanID: UUID) async {
        await base.endCatalogEnrichment(scanID: scanID)
    }
}
