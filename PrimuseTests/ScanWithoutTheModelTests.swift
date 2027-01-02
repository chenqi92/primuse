import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// S7f:一轮整源文件走查在歌曲模型不在内存里时(真放掉之后、这次启动没装)从曲库目录起步、按 id 提交、收尾按目录的一个版本
/// 剪枝,与一直装着模型的库落地的相同。三个库(装着的、真放掉的、从没装过的)从同一份落了盘的目录启动,各自一个扫描服务
/// (状态目录各自一份)、同一棵文件树;每一步之后比交给旧库与目录的改动(并成一份:中间提交的时机看机器忙不忙)、删除与剪枝的
/// 通知、按源计数、源卡片上的歌数、目录与小状态,最后装回来逐项比。没装模型的两个不排队、不占用、不装、不读整库数组。
@MainActor
final class ScanWithoutTheModelTests: IncomingRowsTwinTestCase {
    /// 一棵文件树:路径 → (大小, 版本)。
    typealias Tree = [String: (size: Int64, revision: String)]

    override func setUp() async throws {
        try await super.setUp()
        // 三个库先后扫同一棵树:新行的入库时刻定成同一个(平时是此刻)。
        ConnectorScanner.dateAddedForNewRowsForTesting = Date(timeIntervalSince1970: 1_700_800_000)
    }

    override func tearDown() async throws {
        MusicLibrary.scanPruneRemovalLimitForTesting = nil
        MusicLibrary.serverSyncReadsCannotAnswerForTesting = false
        ConnectorScanner.dateAddedForNewRowsForTesting = nil
        try await super.tearDown()
    }

    /// 整库快照里服务端观测评分的修订时刻是落地那一刻取的,三个库各不相同:换成记号再比(同 `PlaylistFamilyWithoutTheModelTests`)。
    override func normalizedExport(_ export: MusicLibrary.PortableSnapshotExport, _ step: String) throws -> NSDictionary {
        let object = try super.normalizedExport(export, step)
        guard let reviews = object["libraryReviews"] as? [[String: Any]] else { return object }
        let copy = NSMutableDictionary(dictionary: object)
        copy["libraryReviews"] = reviews.map { review -> [String: Any] in
            var masked = review
            for key in ["ratingModifiedAt", "commentModifiedAt"] where masked[key] != nil { masked[key] = "<time>" }
            return masked
        }
        return copy
    }

    static func tree(directories: Int, filesPerDirectory: Int, root: String = "/Music", extra: [String] = []) -> Tree {
        var tree: Tree = [:]
        for directory in 0..<directories {
            for file in 0..<filesPerDirectory { tree["\(root)/D\(directory)/f\(file).flac"] = (1_000 + Int64(file), "r1") }
        }
        for path in extra { tree[path] = (777, "r1") }
        return tree
    }

    static func source(_ id: String, root: String = "/Music") -> MusicSource {
        var source = MusicSource(id: id, name: id, type: .webdav)
        source.extraConfig = MusicSource.encodeScannedDirectories([root], into: nil, type: source.type)
        return source
    }

    /// 一个库的一套扫描:扫描服务(状态目录各自一份)、源列表、连接器。
    struct Scanner {
        let scan: ScanService
        let store: SourcesStore
        let manager: SourceManager
        let connectors: [String: ScanTreeConnector]
    }

    func scanner(_ name: String, sources: [MusicSource], trees: [String: Tree]) -> Scanner {
        let root = directory.appendingPathComponent("\(name)-scan-\(UUID().uuidString.prefix(6))", isDirectory: true)
        let store = SourcesStore(storageDirectoryURL: root.appendingPathComponent("sources"))
        for source in sources { store.add(source) }
        var connectors: [String: ScanTreeConnector] = [:]
        for source in sources { connectors[source.id] = ScanTreeConnector(sourceID: source.id, tree: trees[source.id] ?? [:]) }
        let byID = connectors
        let scan = ScanService(
            fileManager: ScanStateRootFileManager(root: root),
            connectorProvider: { byID[$0.id]! },
            diagnosticProvider: { source, _ in SourceDiagnosticReport(source: source, startedAt: Date(), checks: []) }
        )
        // 列不出来的目录很快再试一次就算;什么时候续扫由用例决定。
        scan.sceneHistory.continuation = ScanContinuationPolicy(pauses: [600], restartPauses: [600], requestPauses: [0.01])
        return Scanner(scan: scan, store: store, manager: SourceManager(sourcesProvider: { sources }), connectors: connectors)
    }

    /// 扫这几个源(同时起),等扫描与收尾那一趟都完。
    func runScans(_ scanner: Scanner, _ sourceIDs: [String], library: MusicLibrary) async throws {
        for id in sourceIDs {
            let source = try XCTUnwrap(scanner.store.source(id: id))
            XCTAssertTrue(scanner.scan.scanSource(source, sourceManager: scanner.manager, library: library,
                                                  sourceStore: scanner.store, requestsContinuedProcessing: false), "scan \(id) started")
        }
        await scanner.scan.waitForActiveScansToComplete()
        let deadline = ContinuousClock.now + .seconds(30)
        while !scanner.scan.postScanMaintenance.pendingSourceIDs.isDisjoint(with: sourceIDs), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        await library.waitForPendingIndex()
        _ = await library.persistIncrementalWithoutWaitingForTheModel()
    }

    /// 改动并成一份(同一首最后交的那一行、删掉的 id):中间提交在不在、分几次,看的是机器忙不忙,落地的结果一样。
    func merged(_ landing: Landing) -> (upserts: [Song], deletes: Set<String>) {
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

    func notes(_ landing: Landing) -> [String] {
        landing.notes.flatMap { note -> [String] in
            guard note.hasPrefix("removed ") || note.hasPrefix("content ") else { return [note] }
            let kind = note.hasPrefix("removed ") ? "removed" : "content"
            let body = note.dropFirst(kind.count + 1).components(separatedBy: " sources ").first ?? ""
            return body.split(separator: ",").map { "\(kind) \($0)" }
        }.sorted()
    }

    func assertSameScan(
        _ landings: [Landing], _ scanners: [Scanner], sourceIDs: [String], _ step: String,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        let expected = merged(landings[0])
        for index in 1..<landings.count {
            let name = index == 1 ? "released" : "never loaded"
            let actual = merged(landings[index])
            assertSameSongs(actual.upserts, expected.upserts, "\(step) \(name): rows written", file: file, line: line)
            XCTAssertEqual(actual.deletes, expected.deletes, "\(step) \(name): rows deleted", file: file, line: line)
            XCTAssertEqual(notes(landings[index]), notes(landings[0]), "\(step) \(name): notifications", file: file, line: line)
            XCTAssertEqual(landings[index].counts, landings[0].counts, "\(step) \(name): songs by source", file: file, line: line)
            for id in sourceIDs {
                XCTAssertEqual(scanners[index].store.source(id: id)?.songCount, scanners[0].store.source(id: id)?.songCount,
                               "\(step) \(name): \(id) card count", file: file, line: line)
                XCTAssertEqual(scanners[index].scan.syncStates[id]?.index.count, scanners[0].scan.syncStates[id]?.index.count,
                               "\(step) \(name): \(id) sync index", file: file, line: line)
                XCTAssertEqual(scanners[index].scan.scanStates[id]?.failureMessage == nil, scanners[0].scan.scanStates[id]?.failureMessage == nil,
                               "\(step) \(name): \(id) outcome", file: file, line: line)
            }
        }
    }

    /// 夹具:样例库,再加一个由装着的库真扫进来的文件源(及第二个源);一首在歌单里、会被删掉、有同名另一份的,一首喜欢了、
    /// 会被删掉的,最近播放过一首会被删掉的。
    func scanFixture(
        _ name: String, sources: [MusicSource], trees: [String: Tree], setup: (MusicLibrary) -> Void = { _ in }
    ) async throws -> URL {
        var songs = Self.fixture(prefix: name)
        songs.append(Self.row("\(name)-sibling", "Sibling Song", album: "Elsewhere", artist: "Someone", path: "/A/Sibling Song.flac"))
        let (library, storage) = try makeLaunchedTwin(name, songs: songs)
        let fixtureScanner = scanner("\(name)-fixture", sources: sources, trees: trees)
        try await runScans(fixtureScanner, sources.map(\.id), library: library)
        setup(library)
        await library.waitForPendingIndex()
        await assertShadowMatches(library, "\(name) fixture")
        library.markPortableSnapshotDirtyForTesting()
        guard case .success = await library.persistNowAndWait(materializePortableSnapshot: true) else {
            throw XCTSkip("the fixture did not persist")
        }
        await library.waitForCatalogMirror()
        await library.stopCatalogMirror()
        return storage
    }

    func nasSongID(_ library: MusicLibrary, path: String, source: String) -> String? {
        library.songs.first { $0.sourceID == source && $0.filePath == path }?.id
    }

    // MARK: - Tests

    func testAWholeFileWalkWhileTheModelIsOutLandsLikeTheLoadedLibrary() async throws {
        let name = "s7f-walk"
        let nas = Self.source("\(name)-nas")
        let phase0 = Self.tree(directories: 30, filesPerDirectory: 10, extra: ["/Music/D4/Sibling Song.flac", "/Music/D5/Lonely Tune.flac"])
        var playlistIDs: [String] = []
        let storage = try await scanFixture(name, sources: [nas], trees: [nas.id: phase0]) { library in
            let sibling = self.nasSongID(library, path: "/Music/D4/Sibling Song.flac", source: nas.id)!
            let lonely = self.nasSongID(library, path: "/Music/D5/Lonely Tune.flac", source: nas.id)!
            let kept = self.nasSongID(library, path: "/Music/D6/f1.flac", source: nas.id)!
            let removedLiked = self.nasSongID(library, path: "/Music/D1/f2.flac", source: nas.id)!
            let removedPlayed = self.nasSongID(library, path: "/Music/D1/f3.flac", source: nas.id)!
            playlistIDs = [sibling, lonely, kept, removedLiked, removedPlayed]
            _ = library.createPlaylist(name: "Road", songIDs: [sibling, kept, lonely])
            library.setLiked(songID: removedLiked, isLiked: true, propagatesServerMutation: false)
            library.recordPlayback(of: removedPlayed)
        }
        // 这一轮:D0 的文件都换了版本(内容变了),D1 少了五首,D2 多了十首,D3 的 f0 挪到了 D29,同名另一份那首与孤单的那首删了。
        var phase1 = phase0
        for file in 0..<10 { phase1["/Music/D0/f\(file).flac"] = (1_000 + Int64(file), "r2") }
        for file in 0..<5 { phase1["/Music/D1/f\(file).flac"] = nil }
        for file in 0..<10 { phase1["/Music/D2/new\(file).flac"] = (500, "r1") }
        phase1["/Music/D3/f0.flac"] = nil
        phase1["/Music/D29/moved.flac"] = (1_000, "r1")
        phase1["/Music/D4/Sibling Song.flac"] = nil
        phase1["/Music/D5/Lonely Tune.flac"] = nil

        let trio = try await launchTrio(storage, name)
        let scanners = trio.all.enumerated().map { scanner("\(name)-\($0.offset)", sources: [nas], trees: [nas.id: phase1]) }
        var landings: [Landing] = []
        for (library, scanner) in zip(trio.all, scanners) {
            landings.append(try await land(library) { try await self.runScans(scanner, [nas.id], library: library) })
        }
        assertSameScan(landings, scanners, sourceIDs: [nas.id], "walk")
        XCTAssertFalse(merged(landings[0]).deletes.isEmpty, "the walk removed rows")
        XCTAssertTrue(merged(landings[0]).upserts.contains { $0.filePath == "/Music/D29/moved.flac" })
        assertOutsideTheModel(trio, "walk")
        let loadedCatalog = try await catalogPicture(trio.loaded)
        for library in trio.outside {
            let picture = try await catalogPicture(library)
            XCTAssertEqual(picture, loadedCatalog, "walk: the catalog while out")
        }
        await settleLoadedCleanup(trio, songIDs: playlistIDs, "walk")
        for library in trio.outside {
            XCTAssertEqual(smallStatePicture(library, songIDs: playlistIDs), smallStatePicture(trio.loaded, songIDs: playlistIDs),
                           "walk: small state while out")
        }

        // 再扫一遍,什么都没变:没有改动,不删,也不装模型。
        var again: [Landing] = []
        for (library, scanner) in zip(trio.all, scanners) {
            again.append(try await land(library) { try await self.runScans(scanner, [nas.id], library: library) })
        }
        assertSameScan(again, scanners, sourceIDs: [nas.id], "unchanged rescan")
        assertOutsideTheModel(trio, "unchanged rescan")
        try await assertEverythingEqualAfterLoading(trio, songIDs: playlistIDs, "walk")
    }

    func testAScanEndPruneAboveTheMaterializationCapLandsLikeTheLoadedLibrary() async throws {
        let name = "s7f-prune"
        let nas = Self.source("\(name)-nas")
        let phase0 = Self.tree(directories: 60, filesPerDirectory: 100)
        var memberIDs: [String] = []
        let storage = try await scanFixture(name, sources: [nas], trees: [nas.id: phase0]) { library in
            memberIDs = ["/Music/D50/f1.flac", "/Music/D2/f3.flac"].compactMap { self.nasSongID(library, path: $0, source: nas.id) }
            _ = library.createPlaylist(name: "Mixed", songIDs: memberIDs)
        }
        // 只留 D0–D3:删掉 5,600 首(多过物化上限 5,000,分块读出,一次落地)。
        let phase1 = phase0.filter { path, _ in ["/Music/D0/", "/Music/D1/", "/Music/D2/", "/Music/D3/"].contains { path.hasPrefix($0) } }
        let trio = try await launchTrio(storage, name)
        let scanners = trio.all.enumerated().map { scanner("\(name)-\($0.offset)", sources: [nas], trees: [nas.id: phase1]) }
        var landings: [Landing] = []
        for (library, scanner) in zip(trio.all, scanners) {
            landings.append(try await land(library) { try await self.runScans(scanner, [nas.id], library: library) })
        }
        XCTAssertEqual(merged(landings[0]).deletes.count, 5_600)
        assertSameScan(landings, scanners, sourceIDs: [nas.id], "big prune")
        assertOutsideTheModel(trio, "big prune")
        await settleLoadedCleanup(trio, songIDs: memberIDs, "big prune")
        for library in trio.outside {
            XCTAssertEqual(smallStatePicture(library, songIDs: memberIDs), smallStatePicture(trio.loaded, songIDs: memberIDs))
        }
        try await assertEverythingEqualAfterLoading(trio, songIDs: memberIDs, "big prune")
    }

    /// 要删的多过一次能落地的上限：一批一批删，不退回在主线程上把整源要删的行一次读出来的那条路。
    func testAPruneAboveTheScanLimitRunsInBatchesAndLandsLikeTheLoadedLibrary() async throws {
        let name = "s7f-limit"
        let nas = Self.source("\(name)-nas")
        let phase0 = Self.tree(directories: 3, filesPerDirectory: 10)
        let storage = try await scanFixture(name, sources: [nas], trees: [nas.id: phase0])
        let phase1 = phase0.filter { !$0.key.hasPrefix("/Music/D2/") }
        let trio = try await launchTrio(storage, name)
        MusicLibrary.scanPruneRemovalLimitForTesting = 5
        ScanService.pagedCommitBatchSizeForTesting = 4
        var events: [String] = []
        ScanService.pagedCommitEventsForTesting = { events.append($0) }
        defer {
            ScanService.pagedCommitBatchSizeForTesting = nil
            ScanService.pagedCommitEventsForTesting = nil
        }
        let scanners = trio.all.enumerated().map { scanner("\(name)-\($0.offset)", sources: [nas], trees: [nas.id: phase1]) }
        var landings: [Landing] = []
        for (library, scanner) in zip(trio.all, scanners) {
            landings.append(try await land(library) { try await self.runScans(scanner, [nas.id], library: library) })
        }
        assertSameScan(landings, scanners, sourceIDs: [nas.id], "prune above the limit")
        let oneScan = ["removals 4", "removals 4", "removals 2", "final"]
        XCTAssertEqual(events, oneScan + oneScan + oneScan, "every library removed the rows in bounded batches")
        XCTAssertEqual(merged(landings[0]).deletes.count, 10)
        MusicLibrary.incomingRowsRefusalsForTesting = []
        assertOutsideTheModel(trio, "prune above the limit")
        try await assertEverythingEqualAfterLoading(trio, songIDs: [], "prune above the limit")
    }

    func testAnInterruptedScanResumesAndASecondSourceScansMeanwhileLikeTheLoadedLibrary() async throws {
        try await checkInterruptedScan(otherFinishesFirst: true)
    }

    func testAnInterruptedScanResumesWhenTheSecondSourceFinishesAfterTheInterruption() async throws {
        try await checkInterruptedScan(otherFinishesFirst: false)
    }

    private func checkInterruptedScan(otherFinishesFirst: Bool) async throws {
        let name = otherFinishesFirst ? "s7f-resume" : "s7f-resume-nas-first"
        let nas = Self.source("\(name)-nas")
        let other = Self.source("\(name)-other", root: "/Other")
        let nasTree = Self.tree(directories: 12, filesPerDirectory: 8)
        let otherTree = Self.tree(directories: 4, filesPerDirectory: 6, root: "/Other")
        let storage = try await scanFixture(name, sources: [nas, other], trees: [nas.id: nasTree, other.id: otherTree])
        var nasPhase = nasTree
        for file in 0..<8 { nasPhase["/Music/D9/f\(file).flac"] = nil }
        let nasAdditions = (0..<4).map { "/Music/D3/n\($0).flac" }
        for path in nasAdditions { nasPhase[path] = (300, "r1") }
        nasPhase["/Music/D7/f0.flac"] = (1_000, "r9")
        var otherPhase = otherTree
        for file in 0..<6 { otherPhase["/Other/D1/f\(file).flac"] = nil }
        let otherAddition = "/Other/D2/added.flac"
        otherPhase[otherAddition] = (10, "r1")

        let trio = try await launchTrio(storage, name)
        let scanners = trio.all.enumerated().map {
            scanner("\(name)-\($0.offset)", sources: [nas, other], trees: [nas.id: nasPhase, other.id: otherPhase])
        }
        // 第一轮:D7 列不出来(超时),这一轮按没走完收场,读到的行照样入库、不删;另一个源同时扫完、删掉 D1。
        // 新行按提交顺序追加。两源同时走查,只在读到新增文件前让后提交的源等另一源结束,
        // 使三个库经历相同的写入顺序。两种先后各跑一次。
        let nasBatch = (id: nas.id, directory: "/Music/D3", paths: nasAdditions)
        let otherBatch = (id: other.id, directory: "/Other/D2", paths: [otherAddition])
        let (first, second) = otherFinishesFirst ? (otherBatch, nasBatch) : (nasBatch, otherBatch)
        let expectedPaths = first.paths + second.paths
        for scanner in scanners {
            await scanner.connectors[nas.id]!.setFailing(["/Music/D7"])
            await scanner.connectors[first.id]!.beforeListing(first.directory) { [weak scan = scanner.scan] in
                XCTAssertNotNil(scan?.activeTasks[second.id], "both scans must be active")
            }
            await scanner.connectors[second.id]!.beforeListing(second.directory) { [weak scan = scanner.scan] in
                await scan?.activeTasks[first.id]?.value
            }
        }
        var landings: [Landing] = []
        for (library, scanner) in zip(trio.all, scanners) {
            landings.append(try await land(library) { try await self.runScans(scanner, [nas.id, other.id], library: library) })
        }
        assertSameScan(landings, scanners, sourceIDs: [nas.id, other.id], "interrupted + second source")
        for landing in landings {
            let additions = landing.changeSets.flatMap(\.upserts).map(\.filePath).filter(expectedPaths.contains)
            XCTAssertEqual(additions, expectedPaths, "new rows committed before resume")
        }
        // 停在超时上、断点还在:卡片上说的是暂停、过会儿接着扫,不再报扫描失败。
        XCTAssertNil(scanners[0].scan.scanStates[nas.id]?.failureMessage)
        XCTAssertNotNil(scanners[0].scan.scanStates[nas.id]?.pauseMessage, "the walk did not finish")
        XCTAssertFalse(merged(landings[0]).deletes.isEmpty, "the other source pruned")
        assertOutsideTheModel(trio, "interrupted + second source")
        // 续扫:D7 好了,从断点接着走完,这才删掉 D9。
        for scanner in scanners { await scanner.connectors[nas.id]!.setFailing([]) }
        var resumed: [Landing] = []
        for (library, scanner) in zip(trio.all, scanners) {
            resumed.append(try await land(library) { try await self.runScans(scanner, [nas.id], library: library) })
        }
        assertSameScan(resumed, scanners, sourceIDs: [nas.id], "resumed")
        XCTAssertEqual(merged(resumed[0]).deletes.count, 8, "the resumed walk removed D9")
        assertOutsideTheModel(trio, "resumed")
        try await assertEverythingEqualAfterLoading(trio, songIDs: [], "resume")
        XCTAssertEqual(trio.loaded.songs.suffix(expectedPaths.count).map(\.filePath), expectedPaths)
    }

    func testAScanWhoseCatalogCannotAnswerHoldsTheModelAtItsStartLikeBefore() async throws {
        let name = "s7f-cannot"
        let nas = Self.source("\(name)-nas")
        let phase0 = Self.tree(directories: 4, filesPerDirectory: 5)
        let storage = try await scanFixture(name, sources: [nas], trees: [nas.id: phase0])
        var phase1 = phase0
        phase1["/Music/D1/f1.flac"] = nil
        phase1["/Music/D2/new.flac"] = (1, "r1")
        let trio = try await launchTrio(storage, name)
        // 在途写入覆盖层被挂起答不了时:扫描安全中断退出,既不空库重扫覆盖已有行,也不再回退占住歌曲模型。
        for library in trio.outside { library.catalogHost?.pendingWrites.suspend() }
        let scanners = trio.outside.enumerated().map { scanner("\(name)-\($0.offset)", sources: [nas], trees: [nas.id: phase1]) }
        for (library, scanner) in zip(trio.outside, scanners) {
            library.persistedSongChangeSetsForTesting = []
            try await runScans(scanner, [nas.id], library: library)
            let changeSets = library.persistedSongChangeSetsForTesting ?? []
            XCTAssertTrue(changeSets.allSatisfy { $0.deletingIDs.isEmpty && $0.upserts.isEmpty }, "suspended catalog aborts without mutating songs")
        }
        MusicLibrary.incomingRowsRefusalsForTesting = []
    }

    // MARK: - Server catalogue scans & post-scan maintenance (S7g)

    private func waitUntilSmallStateIsWritable(_ trio: Trio) async throws {
        for library in trio.outside {
            for _ in 0..<250 where !library.appliesSmallStateWithoutTheModel { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertTrue(library.appliesSmallStateWithoutTheModel, "small state is writable without the model")
        }
    }

    func testPagedServerCatalogAndPostScanMaintenanceRunWithoutTheModel() async throws {
        let name = "s7g-paged"
        let server = MusicSource(id: "\(name)-nav", name: "Navidrome", type: .navidrome, host: "https://nav.example.com", username: "u")
        let initialItems: [PagedServerCatalogConnector.Entry] = (0..<12).map { index in
            .init(itemID: "tr-\(index)", title: "Song \(index)", album: "Album \(index / 4)", artist: "Artist \(index / 6)", rating: index == 2 ? 4 : nil)
        }
        func makePagedRig(_ label: String, items: [PagedServerCatalogConnector.Entry], playlistIDs: [String], library: MusicLibrary) throws -> (
            scan: ScanService, store: SourcesStore, manager: SourceManager, connector: PagedServerCatalogConnector, ratingSync: ServerRatingSyncService, defaults: UserDefaults, suite: String
        ) {
            let root = directory.appendingPathComponent("\(label)-paged-\(UUID().uuidString.prefix(6))", isDirectory: true)
            let store = SourcesStore(storageDirectoryURL: root.appendingPathComponent("sources"))
            store.add(server)
            let connector = PagedServerCatalogConnector(sourceID: server.id, entries: items, playlistTrackIDs: playlistIDs, pageWidth: 5)
            let manager = SourceManager(sourcesProvider: { [server] }, connectorFactory: { _ in connector })
            let suiteName = "s7g-rating-\(label)-\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
            let ratingSync = ServerRatingSyncService(sourceManager: manager, sourcesStore: store, library: library, defaults: defaults)
            let scan = ScanService(
                fileManager: ScanStateRootFileManager(root: root),
                connectorProvider: { _ in connector },
                diagnosticProvider: { src, _ in SourceDiagnosticReport(source: src, startedAt: Date(), checks: []) }
            )
            // 扫描收尾对账:服务端观察到的评分落地 + 续传(同 AppServices 里的接线)。
            scan.serverCatalogRemovalModeHandler = { _ in .immediate }
            scan.serverFavoriteSyncHandler = { [weak manager, weak ratingSync, weak library] src, fence in
                let model = ServerMirrorSongModelAccess(library: library)
                defer { model.end() }
                if let ratings = await manager?.takeObservedServerRatings(for: src), fence() {
                    await ratingSync?.serverRatingsObserved(source: src, ratings: ratings)
                }
                if fence() {
                    await ratingSync?.resumeInMirrorRound(sourceID: src.id) {
                        await model.acquire(step: "ratings", sourceID: src.id, reason: $0)
                    }
                }
            }
            return (scan, store, manager, connector, ratingSync, defaults, suiteName)
        }

        // 先用装着的库扫一遍初始分页目录作为夹具,并给第 0 首改个本机自定义标题检验合并保留。
        let (fixtureLib, storage) = try makeLaunchedTwin(name, songs: Self.fixture(prefix: name))
        let fixtureRig = try makePagedRig("\(name)-fix", items: initialItems, playlistIDs: ["tr-0", "tr-1", "tr-5"], library: fixtureLib)
        defer { fixtureRig.defaults.removePersistentDomain(forName: fixtureRig.suite) }
        XCTAssertTrue(fixtureRig.scan.scanSource(server, mode: .deep, sourceManager: fixtureRig.manager, library: fixtureLib,
                                                 sourceStore: fixtureRig.store, requestsContinuedProcessing: false))
        await fixtureRig.scan.waitForActiveScansToComplete()
        // 待办表存在 `UserDefaults.standard` 里,整个测试进程共用:别的用例留下的源永远不会被这里处理,
        // 等「整张表清空」在整套测试里会一直等到超时。只等这次扫描自己的源(下同)。
        while fixtureRig.scan.postScanMaintenance.pendingSourceIDs.contains(server.id) { try await Task.sleep(for: .milliseconds(20)) }
        if var customized = fixtureLib.songs.first(where: { $0.filePath == "/songs/tr-0.flac" }) {
            customized.title = "User Custom Title"
            customized.userMetadataEditedAt = Date(timeIntervalSince1970: 1_700_850_000)
            fixtureLib.replaceSong(customized)
        }
        await fixtureLib.waitForPendingIndex()
        fixtureLib.markPortableSnapshotDirtyForTesting()
        guard case .success = await fixtureLib.persistNowAndWait(materializePortableSnapshot: true) else {
            throw XCTSkip("paged fixture did not persist")
        }
        await fixtureLib.waitForCatalogMirror()
        await fixtureLib.stopCatalogMirror()

        // 第二阶段:删掉 tr-3、tr-4,改 tr-1 的歌名,新增 tr-12、tr-13,服务端给 tr-6 打了 5 星,服务端歌单更新。
        var nextItems = initialItems.filter { $0.itemID != "tr-3" && $0.itemID != "tr-4" }
        if let idx = nextItems.firstIndex(where: { $0.itemID == "tr-1" }) {
            nextItems[idx].title = "Song 1 Remastered"
        }
        if let idx = nextItems.firstIndex(where: { $0.itemID == "tr-6" }) {
            nextItems[idx].rating = 5
        }
        nextItems.append(.init(itemID: "tr-12", title: "Brand New 12", album: "Album 3", artist: "Artist 2", rating: nil))
        nextItems.append(.init(itemID: "tr-13", title: "Brand New 13", album: "Album 3", artist: "Artist 2", rating: 3))
        let nextPlaylistIDs = ["tr-0", "tr-1", "tr-12"]

        let trio = try await launchTrio(storage, name)
        try await waitUntilSmallStateIsWritable(trio)
        var rigs: [(scan: ScanService, store: SourcesStore, manager: SourceManager, connector: PagedServerCatalogConnector, ratingSync: ServerRatingSyncService, defaults: UserDefaults, suite: String)] = []
        for (index, library) in trio.all.enumerated() {
            rigs.append(try makePagedRig("\(name)-\(index)", items: nextItems, playlistIDs: nextPlaylistIDs, library: library))
        }
        defer { rigs.forEach { $0.defaults.removePersistentDomain(forName: $0.suite) } }

        var landings: [Landing] = []
        for (library, rig) in zip(trio.all, rigs) {
            landings.append(try await land(library) {
                XCTAssertTrue(rig.scan.scanSource(server, mode: .deep, sourceManager: rig.manager, library: library,
                                                  sourceStore: rig.store, requestsContinuedProcessing: false))
                await rig.scan.waitForActiveScansToComplete()
                let deadline = ContinuousClock.now + .seconds(30)
                while rig.scan.postScanMaintenance.pendingSourceIDs.contains(server.id), ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(20))
                }
                await library.waitForPendingIndex()
                _ = await library.persistIncrementalWithoutWaitingForTheModel()
            })
        }

        assertOutsideTheModel(trio, "paged server scan + post-scan maintenance")

        let expectedMerged = merged(landings[0])
        for index in 1..<landings.count {
            let label = index == 1 ? "released" : "never loaded"
            let actual = merged(landings[index])
            assertSameSongs(actual.upserts, expectedMerged.upserts, "\(label): paged upserts")
            XCTAssertEqual(actual.deletes, expectedMerged.deletes, "\(label): paged deletes")
            XCTAssertEqual(rigs[index].store.source(id: server.id)?.songCount, rigs[0].store.source(id: server.id)?.songCount)
            XCTAssertEqual(trio.all[index].allLibraryReviews.count, trio.loaded.allLibraryReviews.count, "\(label): observed server ratings")
        }
        XCTAssertEqual(expectedMerged.deletes.count, 2, "tr-3 and tr-4 pruned via catalog paged commit")
        XCTAssertGreaterThanOrEqual(trio.loaded.allLibraryReviews.count, 2, "observed server ratings recorded")
        let tr0ID = try XCTUnwrap(trio.loaded.songs.first { $0.filePath == "/songs/tr-0.flac" }?.id)
        XCTAssertEqual(trio.released.storedSong(id: tr0ID)?.title, "User Custom Title", "page & commit merge preserved user edit")
        XCTAssertEqual(trio.neverLoaded.storedSong(id: tr0ID)?.title, "User Custom Title")

        // 再扫一遍一点没变的分页目录:不重写、不删歌、收尾仍然零占用。
        for (library, rig) in zip(trio.all, rigs) {
            XCTAssertTrue(rig.scan.scanSource(server, mode: .deep, sourceManager: rig.manager, library: library,
                                              sourceStore: rig.store, requestsContinuedProcessing: false))
            await rig.scan.waitForActiveScansToComplete()
            while rig.scan.postScanMaintenance.pendingSourceIDs.contains(server.id) { try await Task.sleep(for: .milliseconds(20)) }
        }
        assertOutsideTheModel(trio, "unchanged paged rescan")
        try await assertEverythingEqualAfterLoading(trio, songIDs: [tr0ID], "paged server scan")
    }

    func testSongScanningConnectorAndFolderPlaylistPostScanRunWithoutTheModel() async throws {
        let name = "s7g-songscan"
        let fnSource = MusicSource(id: "\(name)-fn", name: "fnMusic", type: .fnMusic, host: "https://fn.example.com", username: "u")
        var webdavVar = Self.source("\(name)-dav")
        webdavVar.name = "WebDAV"
        let webdav = webdavVar
        let initialFN: [SongStreamServerConnector.Track] = (0..<8).map {
            .init(id: "\(name)-fn-track-\($0)", title: "FN \($0)", artist: "Singer", path: "/fn/\($0).flac", size: 2_000 + Int64($0))
        }
        let initialTree: Tree = [
            "/Music/Live/a1.flac": (1_000, "r1"),
            "/Music/Live/a2.flac": (1_001, "r1"),
            "/Music/Studio/s1.flac": (1_002, "r1")
        ]

        func makeComboScanner(_ label: String, fnTracks: [SongStreamServerConnector.Track], davTree: Tree) -> (
            scan: ScanService, store: SourcesStore, manager: SourceManager
        ) {
            let root = directory.appendingPathComponent("\(label)-combo-\(UUID().uuidString.prefix(6))", isDirectory: true)
            let store = SourcesStore(storageDirectoryURL: root.appendingPathComponent("sources"))
            store.add(fnSource)
            store.add(webdav)
            let fnConn = SongStreamServerConnector(sourceID: fnSource.id, tracks: fnTracks)
            let davConn = ScanTreeConnector(sourceID: webdav.id, tree: davTree)
            let provider: @Sendable (MusicSource) -> any MusicSourceConnector = { $0.id == fnSource.id ? fnConn : davConn }
            let scan = ScanService(
                fileManager: ScanStateRootFileManager(root: root),
                connectorProvider: provider,
                diagnosticProvider: { src, _ in SourceDiagnosticReport(source: src, startedAt: Date(), checks: []) }
            )
            return (scan, store, SourceManager(sourcesProvider: { [fnSource, webdav] }, connectorFactory: provider))
        }

        var folderPlaylistID = ""
        let (fixtureLib, storage) = try makeLaunchedTwin(name, songs: Self.fixture(prefix: name))
        let fixCombo = makeComboScanner("\(name)-fix", fnTracks: initialFN, davTree: initialTree)
        for src in [fnSource, webdav] {
            XCTAssertTrue(fixCombo.scan.scanSource(src, mode: .deep, sourceManager: fixCombo.manager, library: fixtureLib,
                                                   sourceStore: fixCombo.store, requestsContinuedProcessing: false))
            await fixCombo.scan.waitForActiveScansToComplete()
            while fixCombo.scan.postScanMaintenance.pendingSourceIDs.contains(src.id) { try await Task.sleep(for: .milliseconds(20)) }
        }
        let liveIDs = fixtureLib.songs.filter { $0.sourceID == webdav.id && $0.filePath.hasPrefix("/Music/Live/") }.map(\.id)
        let nodeID = LibraryFolderNodeID(sourceID: webdav.id, kind: .folder, normalizedRelativePath: "/music/live")
        folderPlaylistID = fixtureLib.createFolderPlaylist(name: "Live Folder", nodeID: nodeID, cloudAccountID: nil, songIDs: liveIDs).id
        await fixtureLib.waitForPendingIndex()
        fixtureLib.markPortableSnapshotDirtyForTesting()
        guard case .success = await fixtureLib.persistNowAndWait(materializePortableSnapshot: true) else {
            throw XCTSkip("combo fixture did not persist")
        }
        await fixtureLib.waitForCatalogMirror()
        await fixtureLib.stopCatalogMirror()

        // 第二阶段:fnMusic 删 2 首、改 1 首大小与标题、加 2 首;WebDAV `/Music/Live` 删 a2、加 sub/a3(验证文件夹歌单收尾刷新零占用)。
        var nextFN = initialFN.filter { !$0.id.hasSuffix("-2") && !$0.id.hasSuffix("-5") }
        nextFN[0] = .init(id: nextFN[0].id, title: "FN 0 Updated", artist: "Singer", path: nextFN[0].path, size: 9_999)
        nextFN.append(.init(id: "\(name)-fn-track-8", title: "FN 8", artist: "Singer", path: "/fn/8.flac", size: 3_000))
        nextFN.append(.init(id: "\(name)-fn-track-9", title: "FN 9", artist: "Singer", path: "/fn/9.flac", size: 3_001))
        let nextTree: Tree = [
            "/Music/Live/a1.flac": (1_000, "r1"),
            "/Music/Live/Sub/a3.flac": (1_005, "r1"),
            "/Music/Studio/s1.flac": (1_002, "r1")
        ]

        let trio = try await launchTrio(storage, name)
        try await waitUntilSmallStateIsWritable(trio)
        let combos = trio.all.enumerated().map { makeComboScanner("\(name)-\($0.offset)", fnTracks: nextFN, davTree: nextTree) }

        var landings: [Landing] = []
        for (library, combo) in zip(trio.all, combos) {
            landings.append(try await land(library) {
                for src in [fnSource, webdav] {
                    XCTAssertTrue(combo.scan.scanSource(src, mode: .deep, sourceManager: combo.manager, library: library,
                                                        sourceStore: combo.store, requestsContinuedProcessing: false))
                    await combo.scan.waitForActiveScansToComplete()
                    let deadline = ContinuousClock.now + .seconds(30)
                    while combo.scan.postScanMaintenance.pendingSourceIDs.contains(src.id), ContinuousClock.now < deadline {
                        try await Task.sleep(for: .milliseconds(20))
                    }
                }
                await library.waitForPendingIndex()
                _ = await library.persistIncrementalWithoutWaitingForTheModel()
            })
        }

        assertOutsideTheModel(trio, "SongScanningConnector + folder playlist")

        let expected = merged(landings[0])
        for index in 1..<trio.all.count {
            let label = index == 1 ? "released" : "never loaded"
            let actual = merged(landings[index])
            assertSameSongs(actual.upserts, expected.upserts, "\(label): combo upserts")
            XCTAssertEqual(actual.deletes, expected.deletes, "\(label): combo deletes")
            XCTAssertEqual(trio.all[index].rawSongIDs(forPlaylist: folderPlaylistID),
                           trio.loaded.rawSongIDs(forPlaylist: folderPlaylistID), "\(label): folder playlist membership")
        }
        XCTAssertEqual(trio.loaded.rawSongIDs(forPlaylist: folderPlaylistID).count, 2, "a1 and Sub/a3 in Live folder playlist")
        try await assertEverythingEqualAfterLoading(trio, songIDs: [nextFN[0].id], "SongScanningConnector + folder playlist")
    }
}

actor PagedServerCatalogConnector: ResumablePagedSongCatalogConnector, ServerPlaylistConnector, ServerRatingObservingConnector {
    struct Entry: Sendable {
        var itemID: String
        var title: String
        var album: String
        var artist: String
        var rating: Int?
    }

    let sourceID: String
    private let entries: [Entry]
    private let playlistTrackIDs: [String]
    private let pageWidth: Int
    private var observedRatings: [String: Int] = [:]

    init(sourceID: String, entries: [Entry], playlistTrackIDs: [String], pageWidth: Int) {
        self.sourceID = sourceID
        self.entries = entries
        self.playlistTrackIDs = playlistTrackIDs
        self.pageWidth = pageWidth
    }

    func connect() async throws {}
    func disconnect() async {}
    func listFiles(at path: String) async throws -> [RemoteFileItem] { [] }
    func localURL(for path: String) async throws -> URL { throw SourceError.fileNotFound(path) }
    func streamData(for path: String) async throws -> AsyncThrowingStream<Data, Error> { .init { $0.finish() } }
    func scanAudioFiles(from path: String) async throws -> AsyncThrowingStream<RemoteFileItem, Error> { .init { $0.finish() } }

    func preferredSongCatalogPageSize() async throws -> Int { pageWidth }
    func stableSongCatalogRevision() async throws -> String? {
        "rev-\(entries.map { "\($0.itemID):\($0.title)" }.joined(separator: ","))"
    }
    func expectedSongCatalogCount() async throws -> Int? { entries.count }

    func songCatalogPage(from path: String, offset: Int) async throws -> PagedSongCatalogPage {
        try await songCatalogPage(from: path, offset: offset, pageSize: pageWidth)
    }

    func songCatalogPage(from path: String, offset: Int, pageSize: Int) async throws -> PagedSongCatalogPage {
        guard offset < entries.count else {
            return PagedSongCatalogPage(songs: [], itemIDs: [], nextOffset: nil)
        }
        let slice = Array(entries[offset..<min(offset + pageSize, entries.count)])
        let scanned = slice.map { entry -> ConnectorScannedSong in
            if let rating = entry.rating { observedRatings[entry.itemID] = rating }
            var song = Song(
                id: "\(sourceID)-\(entry.itemID)", title: entry.title, albumTitle: entry.album,
                artistName: entry.artist, albumArtistName: entry.artist, duration: 200,
                fileFormat: .flac, filePath: "/songs/\(entry.itemID).flac", sourceID: sourceID
            )
            song.dateAdded = ConnectorScanner.dateAddedForNewRow()
            return ConnectorScannedSong(song: song, displayName: entry.title, titleMetadataInspected: true)
        }
        let nextOffset = offset + slice.count < entries.count ? offset + slice.count : nil
        return PagedSongCatalogPage(songs: scanned, itemIDs: slice.map(\.itemID), nextOffset: nextOffset)
    }

    func fetchServerPlaylists() async throws -> ServerPlaylistSnapshot {
        let playlist = ServerPlaylist(
            id: "pl-main", name: "Server Picks", trackIDs: playlistTrackIDs, reportedTrackCount: playlistTrackIDs.count
        )
        return ServerPlaylistSnapshot(playlists: [playlist])
    }

    func takeObservedServerRatings() async -> [String: Int] {
        defer { observedRatings.removeAll() }
        return observedRatings
    }
}

actor SongStreamServerConnector: SongScanningConnector {
    struct Track: Sendable {
        let id: String
        let title: String
        let artist: String
        let path: String
        let size: Int64
    }

    let sourceID: String
    private let tracks: [Track]

    init(sourceID: String, tracks: [Track]) {
        self.sourceID = sourceID
        self.tracks = tracks
    }

    func connect() async throws {}
    func disconnect() async {}
    func listFiles(at path: String) async throws -> [RemoteFileItem] { [] }
    func localURL(for path: String) async throws -> URL { throw SourceError.fileNotFound(path) }
    func streamData(for path: String) async throws -> AsyncThrowingStream<Data, Error> { .init { $0.finish() } }
    func scanAudioFiles(from path: String) async throws -> AsyncThrowingStream<RemoteFileItem, Error> { .init { $0.finish() } }

    func scanSongs(from path: String) async throws -> AsyncThrowingStream<ConnectorScannedSong, Error> {
        let items = tracks
        let sid = sourceID
        return AsyncThrowingStream { continuation in
            for item in items {
                var song = Song(
                    id: item.id, title: item.title, albumTitle: "FN Album", artistName: item.artist,
                    duration: 195, fileFormat: .flac, filePath: item.path, sourceID: sid, fileSize: item.size
                )
                song.dateAdded = ConnectorScanner.dateAddedForNewRow()
                continuation.yield(ConnectorScannedSong(song: song, displayName: item.title, titleMetadataInspected: true))
            }
            continuation.finish()
        }
    }
}

/// 一棵可改的文件树(路径 → 大小与版本),按目录列;`failing` 里的目录列的时候超时。
actor ScanTreeConnector: MusicSourceConnector {
    let sourceID: String
    private var tree: ScanWithoutTheModelTests.Tree
    private var failing: Set<String> = []
    private var listingHook: (path: String, action: @MainActor @Sendable () async -> Void)?

    init(sourceID: String, tree: ScanWithoutTheModelTests.Tree) {
        self.sourceID = sourceID
        self.tree = tree
    }

    func setTree(_ tree: ScanWithoutTheModelTests.Tree) { self.tree = tree }
    func setFailing(_ directories: Set<String>) { failing = directories }
    func beforeListing(_ path: String, perform action: @escaping @MainActor @Sendable () async -> Void) {
        listingHook = (path, action)
    }

    func connect() async throws {}
    func disconnect() async {}
    func listFiles(at path: String) async throws -> [RemoteFileItem] {
        if let hook = listingHook, hook.path == path {
            listingHook = nil
            await hook.action()
        }
        if failing.contains(path) { throw URLError(.timedOut) }
        let prefix = path.hasSuffix("/") ? path : path + "/"
        var directories = Set<String>()
        var items: [RemoteFileItem] = []
        for (filePath, file) in tree where filePath.hasPrefix(prefix) {
            let rest = filePath.dropFirst(prefix.count)
            if let slash = rest.firstIndex(of: "/") {
                directories.insert(prefix + rest[..<slash])
            } else {
                items.append(RemoteFileItem(name: String(rest), path: filePath, isDirectory: false, size: file.size,
                                            modifiedDate: nil, revision: file.revision, providerID: nil))
            }
        }
        items += directories.map { RemoteFileItem(name: ($0 as NSString).lastPathComponent, path: $0, isDirectory: true,
                                                   size: 0, modifiedDate: nil, revision: nil, providerID: nil) }
        return items.sorted { $0.path < $1.path }
    }
    func localURL(for path: String) async throws -> URL { throw SourceError.fileNotFound(path) }
    func streamData(for path: String) async throws -> AsyncThrowingStream<Data, Error> { .init { $0.finish() } }
    func scanAudioFiles(from path: String) async throws -> AsyncThrowingStream<RemoteFileItem, Error> { .init { $0.finish() } }
}

/// 把扫描服务的状态文件放进测试目录。
final class ScanStateRootFileManager: FileManager, @unchecked Sendable {
    let root: URL
    init(root: URL) { self.root = root; super.init() }
    override func urls(for directory: FileManager.SearchPathDirectory, in domainMask: FileManager.SearchPathDomainMask) -> [URL] {
        [root]
    }
}
