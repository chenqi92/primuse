import Darwin
import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// S7b 在规模夹具上(10 万 / 50 万首,带目录的那一份的拷贝):补读按它真实的批量(每批 64 首,`replaceSongsPreparedOffMain`,
/// 延后维护)给 10 万首各补一次专辑标题(每首都换专辑:分组输入变了),装着模型与真放掉之后各量一遍 —— 每批的耗时(中位数、
/// p95、最大;放掉时就是主线程上的时间,装着时含主线程外的准备)、总耗时、等目录跟上的批数、目录跟上最后一批要多久、
/// phys_footprint(之前 → 峰值 → 之后)。再量一次同步的一批 500 首(`replaceSongs`,按目录兄弟推断)。没有夹具时跳过。
final class RegroupedRowsScaleTests: XCTestCase {
    private static let songCount = 100_000
    private static let batchSize = MetadataBackfillExecutionPolicy.publishBatchSize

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

    private static func retagged(_ song: Song, _ suffix: String) -> Song {
        var song = song
        song.albumTitle = (song.albumTitle ?? "Untitled") + suffix
        return song
    }

    @MainActor
    func testABackfillThatRegroupsOnTheScaleFixtureWithTheModelLoaded() async throws {
        try await measureBackfill(try Self.catalogFixture(), released: false)
    }

    @MainActor
    func testABackfillThatRegroupsOnTheScaleFixtureWithoutTheModel() async throws {
        try await measureBackfill(try Self.catalogFixture(), released: true)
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
    private func measureBackfill(_ fixture: URL, released: Bool) async throws {
        // 拷贝放在夹具旁边(构建机的外置盘),不放进模拟器的临时目录;失败也删掉。
        let directory = fixture.deletingLastPathComponent().appendingPathComponent("s7b-scale-\(UUID().uuidString)")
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
        let startingSongs = library.songs.count
        // 要补的 10 万首(库内顺序的前 10 万首)的 id 从目录取,两条腿相同;只是测试的脚手架,不计时。
        var ids: [String] = []
        ids.reserveCapacity(Self.songCount)
        try XCTUnwrap(host.mirror.caughtUpCatalog).forEachSongIdentity(.everything) { _, id, _ in
            ids.append(id)
            return ids.count < Self.songCount
        }
        if released {
            library.applySongModelResidencySettings(.init(isEnabled: true, foregroundHold: false, playbackBlocksRelease: true))
            var outcome = await library.releaseSongModelIfIdle(trigger: "s7b scale")
            for _ in 0..<120 where outcome == .skipped("catalog shadow verification in flight") {
                try await Task.sleep(for: .seconds(1))
                outcome = await library.releaseSongModelIfIdle(trigger: "s7b scale")
            }
            guard case .released = outcome else { return XCTFail("not released: \(outcome)") }
            await library.songModelReleaseDidReclaimMemory()
        }
        // 歌单成员与最近播放的整遍核对(模型不在时按 id 问在不在,没有本机移除的歌时只读 id)单独量一次。
        let cleanupStarted = ContinuousClock.now
        library.cleanPlaylistAndHistoryEntriesForTesting()
        let cleanupMs = Self.milliseconds(since: cleanupStarted)
        await MusicLibrary.drainDisplacedArraysForMeasurement()
        try await Task.sleep(for: .milliseconds(500))
        await MusicLibrary.returnFreedMemoryToSystem()
        try await Task.sleep(for: .seconds(1))
        // 再量一次(放掉之后的回收、目录的影子校验都过去了),再单独量「这些成员在不在」那一问(只读 id 的那条路)。
        let settledCleanupStarted = ContinuousClock.now
        library.cleanPlaylistAndHistoryEntriesForTesting()
        let settledCleanupMs = Self.milliseconds(since: settledCleanupStarted)
        let members = Array(Set(library.allPlaylists.flatMap { library.rawSongIDs(forPlaylist: $0.id) }))
        let presenceStarted = ContinuousClock.now
        let present = released ? library.presentSongIDsOutsideTheModel(members) : nil
        let presenceMs = Self.milliseconds(since: presenceStarted)
        MusicLibrary.regroupedRowsRefusalsForTesting = []
        defer { MusicLibrary.regroupedRowsRefusalsForTesting = nil }
        let statisticsBefore = library.songModelResidencyStatistics
        let before = Self.footprint()
        let sampler = PeakSampler(before)
        let sampling = Task.detached(priority: .high) {
            while !Task.isCancelled {
                sampler.note(MusicLibrary.residencyFootprintBytes() ?? 0)
                try? await Task.sleep(for: .milliseconds(5))
            }
        }
        // 两份分布:路上的写没过上限的那几批(放掉时整批都在主线程上,这就是主线程上的时间)与先等了目录的那几批(含等待)。
        var batchMs: [Double] = []
        var settledMs: [Double] = []
        let started = ContinuousClock.now
        for start in stride(from: 0, to: ids.count, by: Self.batchSize) {
            let rows = ids[start..<min(ids.count, start + Self.batchSize)].compactMap { library.storedSong(id: $0) }
                .map { Self.retagged($0, " (Remaster)") }
            let settles = released && host.pendingWrites.pendingCount > MusicLibrary.regroupInFlightBound
            let batch = ContinuousClock.now
            await library.replaceSongsPreparedOffMain(rows, maintenance: .deferred)
            if settles { settledMs.append(Self.milliseconds(since: batch)) } else { batchMs.append(Self.milliseconds(since: batch)) }
        }
        let backfillMs = Self.milliseconds(since: started)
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
        let lastID = try XCTUnwrap(ids.last)
        XCTAssertTrue(library.storedSong(id: lastID)?.albumTitle?.hasSuffix(" (Remaster)") == true, "\(leg): the last batch landed")
        if released {
            XCTAssertFalse(library.isReady, "released: still out")
            XCTAssertEqual(library.deferredMutationCountForTesting, 0, "released: nothing queued")
            XCTAssertEqual(library.songModelResidencyStatistics.loads, statisticsBefore.loads, "released: no load")
            XCTAssertEqual(library.songModelResidencyStatistics.arrayReadsWhileUnloaded, statisticsBefore.arrayReadsWhileUnloaded,
                           "released: no array read")
            XCTAssertEqual(MusicLibrary.regroupedRowsRefusalsForTesting ?? [], [], "released: nothing refused")
        }
        Self.report("📏 S7b scale backfill leg=\(leg) library=\(startingSongs) songs=\(ids.count) batches=\(batchMs.count + settledMs.count)x\(Self.batchSize) "
                    + "wall=\(Int(backfillMs))ms batch[\(Self.distribution(batchMs))] settled[\(Self.distribution(settledMs))] "
                    + "cleanupFullPass=\(Int(cleanupMs))ms settled=\(Int(settledCleanupMs))ms "
                    + "presenceByID=\(present.map { "\($0.count)/\(members.count) in \(Int(presenceMs))ms" } ?? "-") "
                    + "catalogCatchUp=\(Int(catchUpMs))ms footprint=\(Self.megabytes(before))→\(Self.megabytes(sampler.peak))→\(Self.megabytes(after))MB")

        // 同步的一批 500 首(标签批量编辑、iCloud 收到的手改那样):按目录兄弟推断,主线程上的时间。
        let syncRows = ids.prefix(500).compactMap { library.storedSong(id: $0) }.map { Self.retagged($0, " II") }
        let syncSampler = PeakSampler(Self.footprint())
        let syncStarted = ContinuousClock.now
        library.replaceSongs(syncRows)
        let syncMs = Self.milliseconds(since: syncStarted)
        syncSampler.note(Self.footprint())
        await library.waitForCatalogMirror()
        _ = await host.pendingWrites.waitUntilAcknowledged(through: host.pendingWrites.lastSequence, timeout: .seconds(300))
        if released {
            XCTAssertEqual(library.songModelResidencyStatistics.loads, statisticsBefore.loads, "released sync batch: no load")
            XCTAssertEqual(MusicLibrary.regroupedRowsRefusalsForTesting ?? [], [], "released sync batch: nothing refused")
        }
        Self.report("📏 S7b scale sync batch leg=\(leg) songs=\(syncRows.count) mainActor=\(Int(syncMs))ms "
                    + "footprintAfter=\(Self.megabytes(syncSampler.peak))MB")
        await library.stopCatalogMirror()
    }
}
