import Darwin
import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// S7f 在规模夹具上(10 万 / 50 万首,带目录的那一份的拷贝):把夹具里最大的那个源(9.5 万 / 47.5 万首,路径按艺人 / 专辑分目录)
/// 当成一个 WebDAV 文件源整源走查一遍 —— 文件树就是目录里这些行(大小、版本、修改时间一样,走查认它们没变),其中 2,000 首
/// 换了版本(要提交),1 万首不在了(收尾剪掉)。装着模型与真放掉之后各量一遍:开始索引的读(目录一个版本,只留几样,
/// 耗时与常驻)、整轮扫描的墙钟时间与主线程上最长的一次卡顿、收尾之后目录跟上要多久、phys_footprint(之前 → 峰值 → 之后)。
/// 没有夹具时跳过。走查的影子校验(DEBUG 默认带整份终态快照比对)关掉,两条腿都按发布版的做法走。
final class ScanWithoutTheModelScaleTests: XCTestCase {
    private static let sourceID = "scale-server-source"
    private static let changedCount = 2_000
    private static let removedCount = 10_000

    private static func report(_ line: String) {
        plog(line)
        print(line)
    }

    private final class PeakSampler: @unchecked Sendable {
        private let lock = NSLock()
        private var value: UInt64
        init(_ value: UInt64) { self.value = value }
        func note(_ bytes: UInt64) { lock.withLock { value = max(value, bytes) } }
        var peak: UInt64 { lock.withLock { value } }
    }

    private static func megabytes(_ bytes: UInt64) -> String { String(format: "%.1f", Double(bytes) / 1_048_576) }
    private static func footprint() -> UInt64 { MusicLibrary.residencyFootprintBytes() ?? 0 }
    private static func milliseconds(since start: ContinuousClock.Instant) -> Double {
        Double((ContinuousClock.now - start) / .microseconds(1)) / 1_000
    }

    @MainActor
    func testAWholeFileWalkOnTheScaleFixtureWithTheModelLoaded() async throws {
        try await measureScan(try Self.catalogFixture(), released: false)
    }

    @MainActor
    func testAWholeFileWalkOnTheScaleFixtureWithoutTheModel() async throws {
        try await measureScan(try Self.catalogFixture(), released: true)
    }

    private static func catalogFixture() throws -> URL {
        guard let scale = ProcessInfo.processInfo.environment["PRIMUSE_SCALE_DIR"] else {
            throw XCTSkip("Set PRIMUSE_SCALE_DIR to the scale fixture (its -catalog sibling holds the catalog)")
        }
        let fixture = URL(fileURLWithPath: scale, isDirectory: true)
        let catalogFixture = fixture.deletingLastPathComponent()
            .appendingPathComponent(fixture.lastPathComponent + "-catalog", isDirectory: true)
        guard FileManager.default.fileExists(atPath: catalogFixture.appendingPathComponent("library-catalog.sqlite").path) else {
            throw XCTSkip("Build the scale catalog fixture first (testBuildScaleCatalogFixture)")
        }
        return catalogFixture
    }

    @MainActor
    private func measureScan(_ fixture: URL, released: Bool) async throws {
        let directory = fixture.deletingLastPathComponent().appendingPathComponent("s7f-scale-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.copyItem(at: fixture, to: directory)
        let leg = released ? "released" : "loaded"
        let library = MusicLibrary.makePreparing(storageDirectory: directory, catalogMirroring: .enabled(startDelay: .zero))
        do {
            let prepared = await MusicLibrary.prepareStartup(storageDirectory: directory)
            library.publish(prepared)
        }
        await library.waitForPendingIndex()
        await library.waitForCatalogMirror()
        let host = try XCTUnwrap(library.catalogHost)
        for _ in 0..<3_000 where !host.mirror.releaseCategoriesComplete { try await Task.sleep(for: .milliseconds(20)) }
        let catalog = try XCTUnwrap(host.mirror.caughtUpCatalog)

        // 文件树(测试的脚手架,不计时):目录里这个源的行按所在目录分好;每 k 首换一次版本、每 m 首去掉。
        var children: [String: [RemoteFileItem]] = [:]
        let sourceSongs = try catalog.songCount(.source(Self.sourceID))
        var removed = 0
        var changed = 0
        let removeEvery = max(2, sourceSongs / Self.removedCount)
        let changeEvery = max(3, sourceSongs / Self.changedCount)
        var index = 0
        var directories = Set<String>()
        try catalog.forEachSong(.source(Self.sourceID)) { _, song in
            defer { index += 1 }
            if index % removeEvery == removeEvery - 1, removed < Self.removedCount {
                removed += 1
                return true
            }
            var revision = song.revision
            if index % changeEvery == 1, changed < Self.changedCount {
                changed += 1
                revision = "changed-\(index)"
            }
            let parent = (song.filePath as NSString).deletingLastPathComponent
            children[parent, default: []].append(RemoteFileItem(
                name: (song.filePath as NSString).lastPathComponent, path: song.filePath, isDirectory: false,
                size: song.fileSize, modifiedDate: song.lastModified, revision: revision, providerID: nil
            ))
            var path = parent
            while path != "/music", path.count > 1, directories.insert(path).inserted {
                let up = (path as NSString).deletingLastPathComponent
                children[up, default: []].append(RemoteFileItem(
                    name: (path as NSString).lastPathComponent, path: path, isDirectory: true, size: 0, modifiedDate: nil
                ))
                path = up
            }
            return true
        }
        let connector = ScaleTreeConnector(sourceID: Self.sourceID, children: children)
        children = [:]

        if released {
            library.applySongModelResidencySettings(.init(isEnabled: true, foregroundHold: false, playbackBlocksRelease: true))
            var outcome = await library.releaseSongModelIfIdle(trigger: "s7f scale")
            for _ in 0..<120 where outcome == .skipped("catalog shadow verification in flight") {
                try await Task.sleep(for: .seconds(1))
                outcome = await library.releaseSongModelIfIdle(trigger: "s7f scale")
            }
            guard case .released = outcome else { return XCTFail("not released: \(outcome)") }
            await library.songModelReleaseDidReclaimMemory()
        }
        await MusicLibrary.drainDisplacedArraysForMeasurement()
        try await Task.sleep(for: .milliseconds(500))
        await MusicLibrary.returnFreedMemoryToSystem()
        try await Task.sleep(for: .seconds(1))

        // 开始索引的读,单独量一次(同 `fileWalkCatalogStart` 主线程外的那一下):耗时、握着它时多占的内存。
        let indexBefore = Self.footprint()
        let indexStarted = ContinuousClock.now
        let start = try ScanService.readScanStart(
            catalog: catalog, sourceID: Self.sourceID, pending: host.pendingWrites.pendingLookups(),
            resumeSongs: [], hiddenTracks: [], excluded: []
        )
        let indexMs = Self.milliseconds(since: indexStarted)
        let indexAfter = Self.footprint()
        let indexBytesPerSong = start.count > 0 ? Double(Int64(indexAfter) - Int64(indexBefore)) / Double(start.count) : 0
        XCTAssertEqual(start.count, sourceSongs)
        _ = start

        var editable = MusicSource(id: Self.sourceID, name: "Scale", type: .webdav)
        editable.extraConfig = MusicSource.encodeScannedDirectories(["/music"], into: nil, type: editable.type)
        let source = editable
        let root = directory.appendingPathComponent("scan-state", isDirectory: true)
        let store = SourcesStore(storageDirectoryURL: root.appendingPathComponent("sources"))
        store.add(source)
        let scan = ScanService(
            fileManager: ScanStateRootFileManager(root: root), connectorProvider: { _ in connector },
            diagnosticProvider: { source, _ in SourceDiagnosticReport(source: source, startedAt: Date(), checks: []) }
        )
        scan.fileWalkCommitShadowOverride = false
        let manager = SourceManager(sourcesProvider: { [source] })
        MusicLibrary.incomingRowsRefusalsForTesting = []
        defer { MusicLibrary.incomingRowsRefusalsForTesting = nil }
        let statisticsBefore = library.songModelResidencyStatistics

        let before = Self.footprint()
        let sampler = PeakSampler(before)
        let sampling = Task.detached(priority: .high) {
            while !Task.isCancelled {
                sampler.note(MusicLibrary.residencyFootprintBytes() ?? 0)
                try? await Task.sleep(for: .milliseconds(5))
            }
        }
        // 主线程上最长的一次卡顿:每 5 毫秒在主线程上打一次点,两次之间的最大间隔。
        let stall = PeakSampler(0)
        let ticker = Task { @MainActor in
            var last = ContinuousClock.now
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(5))
                let now = ContinuousClock.now
                stall.note(UInt64((now - last) / .microseconds(1)))
                last = now
            }
        }
        let started = ContinuousClock.now
        XCTAssertTrue(scan.scanSource(source, sourceManager: manager, library: library, sourceStore: store,
                                      requestsContinuedProcessing: false))
        await scan.waitForActiveScansToComplete()
        while scan.postScanMaintenance.pendingSourceIDs.contains(Self.sourceID) { try await Task.sleep(for: .milliseconds(20)) }
        let scanMs = Self.milliseconds(since: started)
        ticker.cancel()
        let catchUp = ContinuousClock.now
        await library.waitForCatalogMirror()
        let acknowledged = await host.pendingWrites.waitUntilAcknowledged(through: host.pendingWrites.lastSequence, timeout: .seconds(900))
        XCTAssertTrue(acknowledged)
        let catchUpMs = Self.milliseconds(since: catchUp)
        sampling.cancel()
        sampler.note(Self.footprint())
        await MusicLibrary.returnFreedMemoryToSystem()
        try await Task.sleep(for: .seconds(1))
        let after = Self.footprint()
        let finalCount = library.songCountsBySourceID()[Self.sourceID] ?? 0
        XCTAssertNil(scan.scanStates[Self.sourceID]?.failureMessage, "\(leg): the scan finished")
        XCTAssertEqual(finalCount, sourceSongs - removed, "\(leg): \(removed) rows pruned")
        if released {
            XCTAssertFalse(library.isReady, "released: still out")
            XCTAssertEqual(library.deferredMutationCountForTesting, 0, "released: nothing queued")
            XCTAssertEqual(library.songModelResidencyStatistics.loads, statisticsBefore.loads, "released: no load")
            XCTAssertEqual(library.songModelResidencyStatistics.arrayReadsWhileUnloaded, statisticsBefore.arrayReadsWhileUnloaded,
                           "released: no array read")
            XCTAssertEqual(MusicLibrary.incomingRowsRefusalsForTesting ?? [], [], "released: nothing refused")
        }
        Self.report("📏 S7f scale scan leg=\(leg) library=\(try catalog.songCount(.everything) + removed) source=\(sourceSongs) "
                    + "changed=\(changed) removed=\(removed) startIndex=\(Int(indexMs))ms "
                    + String(format: "%.0f", indexBytesPerSong) + "B/song "
                    + "scan=\(Int(scanMs))ms longestMainActorStall=\(stall.peak / 1_000)ms catalogCatchUp=\(Int(catchUpMs))ms "
                    + "footprint=\(Self.megabytes(before))→\(Self.megabytes(sampler.peak))→\(Self.megabytes(after))MB")
        await library.stopCatalogMirror()
    }
}

/// 规模探针的文件树:目录 → 子项(事先分好,列一个目录只取它自己的)。
actor ScaleTreeConnector: MusicSourceConnector {
    let sourceID: String
    private let children: [String: [RemoteFileItem]]

    init(sourceID: String, children: [String: [RemoteFileItem]]) {
        self.sourceID = sourceID
        self.children = children
    }

    func connect() async throws {}
    func disconnect() async {}
    func listFiles(at path: String) async throws -> [RemoteFileItem] { children[path] ?? [] }
    func localURL(for path: String) async throws -> URL { throw SourceError.fileNotFound(path) }
    func streamData(for path: String) async throws -> AsyncThrowingStream<Data, Error> { .init { $0.finish() } }
    func scanAudioFiles(from path: String) async throws -> AsyncThrowingStream<RemoteFileItem, Error> { .init { $0.finish() } }
}
