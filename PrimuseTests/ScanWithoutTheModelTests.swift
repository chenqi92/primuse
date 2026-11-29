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
        ConnectorScanner.dateAddedForNewRowsForTesting = nil
        try await super.tearDown()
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
        let outside = Set(trio.outside.map(ObjectIdentifier.init))
        XCTAssertFalse((MusicLibrary.songModelHoldRequestsForTesting ?? []).contains { outside.contains($0.library) },
                       "nobody asked for the song model of the two without it")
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

    func testAPruneAboveTheScanLimitWaitsForTheModelAndLandsLikeTheLoadedLibrary() async throws {
        let name = "s7f-limit"
        let nas = Self.source("\(name)-nas")
        let phase0 = Self.tree(directories: 3, filesPerDirectory: 10)
        let storage = try await scanFixture(name, sources: [nas], trees: [nas.id: phase0])
        let phase1 = phase0.filter { !$0.key.hasPrefix("/Music/D2/") }
        let trio = try await launchTrio(storage, name)
        MusicLibrary.scanPruneRemovalLimitForTesting = 5
        let scanners = trio.all.enumerated().map { scanner("\(name)-\($0.offset)", sources: [nas], trees: [nas.id: phase1]) }
        var landings: [Landing] = []
        for (library, scanner) in zip(trio.all, scanners) {
            landings.append(try await land(library) { try await self.runScans(scanner, [nas.id], library: library) })
        }
        assertSameScan(landings, scanners, sourceIDs: [nas.id], "prune above the limit")
        XCTAssertEqual(merged(landings[0]).deletes.count, 10)
        for library in trio.outside {
            XCTAssertTrue(library.isReady, "ten removals above a limit of five: the end waited for the model")
        }
        XCTAssertTrue((MusicLibrary.incomingRowsRefusalsForTesting ?? []).contains { $0.contains("more rows than the cap") || $0.contains("read failed") },
                      "\(MusicLibrary.incomingRowsRefusalsForTesting ?? [])")
        MusicLibrary.incomingRowsRefusalsForTesting = []
        try await assertEverythingEqualAfterLoading(trio, songIDs: [], "prune above the limit")
    }

    func testAnInterruptedScanResumesAndASecondSourceScansMeanwhileLikeTheLoadedLibrary() async throws {
        let name = "s7f-resume"
        let nas = Self.source("\(name)-nas")
        let other = Self.source("\(name)-other", root: "/Other")
        let nasTree = Self.tree(directories: 12, filesPerDirectory: 8)
        let otherTree = Self.tree(directories: 4, filesPerDirectory: 6, root: "/Other")
        let storage = try await scanFixture(name, sources: [nas, other], trees: [nas.id: nasTree, other.id: otherTree])
        var nasPhase = nasTree
        for file in 0..<8 { nasPhase["/Music/D9/f\(file).flac"] = nil }
        for file in 0..<4 { nasPhase["/Music/D3/n\(file).flac"] = (300, "r1") }
        nasPhase["/Music/D7/f0.flac"] = (1_000, "r9")
        var otherPhase = otherTree
        for file in 0..<6 { otherPhase["/Other/D1/f\(file).flac"] = nil }
        otherPhase["/Other/D2/added.flac"] = (10, "r1")

        let trio = try await launchTrio(storage, name)
        let scanners = trio.all.enumerated().map {
            scanner("\(name)-\($0.offset)", sources: [nas, other], trees: [nas.id: nasPhase, other.id: otherPhase])
        }
        // 第一轮:D7 列不出来(超时),这一轮按没走完收场,读到的行照样入库、不删;另一个源同时扫完、删掉 D1。
        for scanner in scanners { await scanner.connectors[nas.id]!.setFailing(["/Music/D7"]) }
        var landings: [Landing] = []
        for (library, scanner) in zip(trio.all, scanners) {
            landings.append(try await land(library) { try await self.runScans(scanner, [nas.id, other.id], library: library) })
        }
        assertSameScan(landings, scanners, sourceIDs: [nas.id, other.id], "interrupted + second source")
        XCTAssertNotNil(scanners[0].scan.scanStates[nas.id]?.failureMessage, "the walk did not finish")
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
        // 目录停止跟写:答不了,扫描开头把模型占回来,照装着时那样扫(不是读空数组、把每个文件当新的)。
        for library in trio.outside { library.catalogHost?.pendingWrites.suspend() }
        let scanners = trio.all.enumerated().map { scanner("\(name)-\($0.offset)", sources: [nas], trees: [nas.id: phase1]) }
        var landings: [Landing] = []
        for (library, scanner) in zip(trio.all, scanners) {
            landings.append(try await land(library) { try await self.runScans(scanner, [nas.id], library: library) })
        }
        assertSameScan(landings, scanners, sourceIDs: [nas.id], "catalog cannot answer")
        for library in trio.outside {
            XCTAssertTrue(library.isReady, "the scan brought the model back")
            assertSameSongs(library.songs, trio.loaded.songs, "catalog cannot answer: the songs after the scan")
        }
        XCTAssertTrue((MusicLibrary.songModelHoldRequestsForTesting ?? []).contains { $0.reason == .scan })
        MusicLibrary.incomingRowsRefusalsForTesting = []
    }
}

/// 一棵可改的文件树(路径 → 大小与版本),按目录列;`failing` 里的目录列的时候超时。
actor ScanTreeConnector: MusicSourceConnector {
    let sourceID: String
    private var tree: ScanWithoutTheModelTests.Tree
    private var failing: Set<String> = []

    init(sourceID: String, tree: ScanWithoutTheModelTests.Tree) {
        self.sourceID = sourceID
        self.tree = tree
    }

    func setTree(_ tree: ScanWithoutTheModelTests.Tree) { self.tree = tree }
    func setFailing(_ directories: Set<String>) { failing = directories }

    func connect() async throws {}
    func disconnect() async {}
    func listFiles(at path: String) async throws -> [RemoteFileItem] {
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
