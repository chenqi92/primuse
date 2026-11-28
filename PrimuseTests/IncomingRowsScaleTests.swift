import Darwin
import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// S7a 在规模夹具上(10 万 / 50 万首,带目录的那一份的拷贝):一个新源的首次扫描按 500 次、每次 200 首的中间提交交进来
/// (与 `ScanService` 一样每次先在后台准备派生字段,再交给 `addSongs`,不等前一次写完),装着模型与真放掉之后各量一遍:
/// 总耗时、每次提交在主线程上的时间(中位数、p95、最大)、目录跟上最后一次提交要多久、phys_footprint(之前 → 峰值 → 之后,
/// 主线程外每 5 ms 量一次)。两条腿最后各量一次剪枝(这个源少了 1,000 首):装着的走 `addSongs`,放掉的走 Apple Music 那一路
/// (主线程外在一个版本里读这个源的 id 与要删的行,主线程上落地)。没有夹具时跳过。
final class IncomingRowsScaleTests: XCTestCase {
    private static let scanSource = "s7a-scale-scan"
    private static let flushCount = 500
    private static let flushSize = 200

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

    private static func distribution(_ samples: [Double]) -> String {
        guard !samples.isEmpty else { return "n=0" }
        let sorted = samples.sorted()
        func at(_ fraction: Double) -> Double { sorted[min(sorted.count - 1, Int(Double(sorted.count) * fraction))] }
        return String(format: "median=%.1fms p95=%.1fms max=%.1fms total=%.0fms",
                      at(0.5), at(0.95), sorted[sorted.count - 1], sorted.reduce(0, +))
    }

    private static func milliseconds(since start: ContinuousClock.Instant) -> Double {
        Double((ContinuousClock.now - start) / .microseconds(1)) / 1_000
    }

    /// 一首新源里的歌:第 `flush` 次提交的第 `index` 首,每 12 首一张专辑、每 40 首一位艺人(同规模夹具的分组代价)。
    private static func scannedSong(_ flush: Int, _ index: Int) -> Song {
        let n = flush * flushSize + index
        var song = Song(
            id: "s7a-scale-\(n)", title: "Scanned \(n)", albumTitle: "Scan Album \(n / 12)", artistName: "Scan Artist \(n / 40)",
            trackNumber: n % 12 + 1, duration: 180 + Double(n % 120), fileFormat: .flac,
            filePath: "/Scan/Artist \(n / 40)/Album \(n / 12)/\(n).flac", sourceID: scanSource, genre: "Genre \(n % 17)",
            year: 1990 + n % 30
        )
        song.fileSize = Int64(4_000_000 + n)
        song.dateAdded = Date(timeIntervalSince1970: 1_700_000_000 + Double(n))
        return song
    }

    /// 两条腿各是一个测试方法,脚本各起一次进程跑,前一条腿留下的内存不算进后一条。
    @MainActor
    func testScanFlushesOnTheScaleFixtureWithTheModelLoaded() async throws {
        try await measureScan(try Self.catalogFixture(), released: false)
    }

    @MainActor
    func testScanFlushesOnTheScaleFixtureWithoutTheModel() async throws {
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
        // 拷贝放在夹具旁边(构建机的外置盘),不放进模拟器的临时目录:50 万首的一份有几 GB,内置盘放不下;失败也删掉。
        let directory = fixture.deletingLastPathComponent().appendingPathComponent("s7a-scale-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.copyItem(at: fixture, to: directory)
        let leg = released ? "released" : "loaded"
        let library = MusicLibrary.makePreparing(storageDirectory: directory, catalogMirroring: .enabled(startDelay: .zero))
        do {
            // 准备好的整份歌曲只在这一段里活着:留到函数末尾,放掉之后量到的「之前」里还算着它。
            let prepared = await MusicLibrary.prepareStartup(storageDirectory: directory)
            library.publish(prepared)
        }
        await library.waitForPendingIndex()
        await library.waitForCatalogMirror()
        let host = try XCTUnwrap(library.catalogHost)
        for _ in 0..<3_000 where !host.mirror.releaseCategoriesComplete { try await Task.sleep(for: .milliseconds(20)) }
        let startingSongs = library.songs.count
        if released {
            library.applySongModelResidencySettings(.init(isEnabled: true, foregroundHold: false, playbackBlocksRelease: true))
            var outcome = await library.releaseSongModelIfIdle(trigger: "s7a scale")
            for _ in 0..<120 where outcome == .skipped("catalog shadow verification in flight") {
                try await Task.sleep(for: .seconds(1))
                outcome = await library.releaseSongModelIfIdle(trigger: "s7a scale")
            }
            guard case .released = outcome else { return XCTFail("not released: \(outcome)") }
            await library.songModelReleaseDidReclaimMemory()
        }
        // 歌单成员与最近播放的整遍核对单独量一次(模型不在时按 id 问目录;核对过之后各次提交就跳过它),第一次提交的时间
        // 才看得出别的开销。
        let cleanupStarted = ContinuousClock.now
        library.cleanPlaylistAndHistoryEntriesForTesting()
        let cleanupMs = Self.milliseconds(since: cleanupStarted)
        // 放掉的数组由回收队列在后台释放:等它放完再量,不然「之前」里还算着装着的模型,第一次提交也会碰上它的释放。
        await MusicLibrary.drainDisplacedArraysForMeasurement()
        try await Task.sleep(for: .milliseconds(500))
        await MusicLibrary.returnFreedMemoryToSystem()
        try await Task.sleep(for: .seconds(1))
        let statisticsBefore = library.songModelResidencyStatistics
        let before = Self.footprint()
        let sampler = PeakSampler(before)
        let sampling = Task.detached(priority: .high) {
            while !Task.isCancelled {
                sampler.note(MusicLibrary.residencyFootprintBytes() ?? 0)
                try? await Task.sleep(for: .milliseconds(5))
            }
        }
        var mainActorMs: [Double] = []
        mainActorMs.reserveCapacity(Self.flushCount)
        let started = ContinuousClock.now
        for flush in 0..<Self.flushCount {
            let rows = (0..<Self.flushSize).map { Self.scannedSong(flush, $0) }
            let prepared = await library.prepareIncomingSongsOffMain(rows)
            let commit = ContinuousClock.now
            library.addSongs(prepared, affectedSourceIDs: [Self.scanSource], mergeServerCatalogRows: false,
                             indexMaintenance: flush == Self.flushCount - 1 ? .immediate : .deferredIncremental)
            mainActorMs.append(Self.milliseconds(since: commit))
        }
        let flushesMs = Self.milliseconds(since: started)
        let catchUp = ContinuousClock.now
        await library.waitForCatalogMirror()
        let acknowledged = await host.pendingWrites.waitUntilAcknowledged(through: host.pendingWrites.lastSequence, timeout: .seconds(600))
        XCTAssertTrue(acknowledged)
        let catchUpMs = Self.milliseconds(since: catchUp)
        sampling.cancel()
        sampler.note(Self.footprint())
        await MusicLibrary.returnFreedMemoryToSystem()
        try await Task.sleep(for: .seconds(1))
        let after = Self.footprint()
        let counts = library.songCountsBySourceID()
        XCTAssertEqual(counts[Self.scanSource], Self.flushCount * Self.flushSize, "\(leg): every scanned song landed")
        if released {
            XCTAssertFalse(library.isReady, "released: still out")
            XCTAssertEqual(library.deferredMutationCountForTesting, 0, "released: nothing queued")
            XCTAssertEqual(library.songModelResidencyStatistics.loads, statisticsBefore.loads, "released: no load")
            XCTAssertEqual(library.songModelResidencyStatistics.arrayReadsWhileUnloaded, statisticsBefore.arrayReadsWhileUnloaded,
                           "released: no array read")
        }
        let slowest = mainActorMs.indices.max { mainActorMs[$0] < mainActorMs[$1] } ?? 0
        Self.report("📏 S7a scale scan leg=\(leg) library=\(startingSongs) flushes=\(Self.flushCount)x\(Self.flushSize) "
                    + "wall=\(Int(flushesMs))ms mainActor[\(Self.distribution(mainActorMs))] first=\(Int(mainActorMs.first ?? 0))ms "
                    + "slowest=#\(slowest) cleanupFullPass=\(Int(cleanupMs))ms catalogCatchUp=\(Int(catchUpMs))ms "
                    + "footprint=\(Self.megabytes(before))→\(Self.megabytes(sampler.peak))→\(Self.megabytes(after))MB")

        // 剪枝:这个源少了 1,000 首(前 1,000 首不再交来)。
        let keptRows = (1_000..<(Self.flushCount * Self.flushSize)).map { Self.scannedSong($0 / Self.flushSize, $0 % Self.flushSize) }
        let preparedPrune = await library.prepareIncomingSongsOffMain(keptRows)
        let pruneSampler = PeakSampler(Self.footprint())
        let pruneSampling = Task.detached(priority: .high) {
            while !Task.isCancelled {
                pruneSampler.note(MusicLibrary.residencyFootprintBytes() ?? 0)
                try? await Task.sleep(for: .milliseconds(5))
            }
        }
        let pruneBefore = Self.footprint()
        let pruneStarted = ContinuousClock.now
        var prepareMs = 0.0
        var applyMs = 0.0
        if released {
            let preparation = await library.prepareIncomingSongsWithoutTheModel(
                preparedPrune, affectedSourceIDs: [Self.scanSource], notifyRemovals: true, pruneMissingSongs: true,
                mergeServerCatalogRows: false, indexMaintenance: .immediate
            )
            prepareMs = Self.milliseconds(since: pruneStarted)
            let unwrapped = try XCTUnwrap(preparation, "the prune was prepared: \(MusicLibrary.incomingRowsRefusalsForTesting ?? [])")
            XCTAssertEqual(unwrapped.removedRowCount, 1_000)
            let apply = ContinuousClock.now
            XCTAssertTrue(library.applyPreparedIncomingSongs(unwrapped))
            applyMs = Self.milliseconds(since: apply)
        } else {
            let apply = ContinuousClock.now
            library.addSongs(preparedPrune, affectedSourceIDs: [Self.scanSource], notifyRemovals: true, pruneMissingSongs: true,
                             mergeServerCatalogRows: false, indexMaintenance: .immediate)
            applyMs = Self.milliseconds(since: apply)
        }
        await library.waitForCatalogMirror()
        _ = await host.pendingWrites.waitUntilAcknowledged(through: host.pendingWrites.lastSequence, timeout: .seconds(600))
        let pruneWallMs = Self.milliseconds(since: pruneStarted)
        pruneSampling.cancel()
        pruneSampler.note(Self.footprint())
        XCTAssertEqual(library.songCountsBySourceID()[Self.scanSource], Self.flushCount * Self.flushSize - 1_000, "\(leg): pruned")
        if released {
            XCTAssertEqual(library.songModelResidencyStatistics.loads, statisticsBefore.loads, "released prune: no load")
        }
        Self.report("📏 S7a scale prune leg=\(leg) kept=\(keptRows.count) removed=1000 prepareOffMain=\(Int(prepareMs))ms "
                    + "applyOnMain=\(Int(applyMs))ms wallUntilCaughtUp=\(Int(pruneWallMs))ms "
                    + "footprint=\(Self.megabytes(pruneBefore))→\(Self.megabytes(pruneSampler.peak))MB")
        await library.stopCatalogMirror()
    }
}
