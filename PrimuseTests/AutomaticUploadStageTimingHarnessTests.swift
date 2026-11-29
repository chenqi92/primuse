import CryptoKit
import Darwin
import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// DL7 的量法:自动上传各段在规模夹具上要多久、占多少盘、接着做的整理峰值多少(没有夹具时跳过)。
/// 夹具是 20g / DL4 用的那份(`PRIMUSE_SCALE_DIR`,目录夹具在它旁边的 `-catalog`);复制品放在 `PRIMUSE_DL7_WORK_DIR`
/// (构建机的外置盘上,不放进模拟器的临时目录),用完删掉。
/// - 导出:装着模型从内存导、真放掉之后从目录导(2 GiB 上限,整库都编);把导出写成留着的那份要多久。
/// - 整理:一口气(DL4,2 GiB 上限把整库整理完)与按检查点(第一遍中间、第一遍末尾、第二遍中间各停一次再接着做)各跑一遍:
///   总耗时、每页最长与平均、每次存检查点与接着做的耗时、检查点占的盘、整理期间的峰值,两份字节相同。
/// - 1k / 10k:同一份导出只取前 N 首(小状态照旧),整理照上面各跑一遍;导出的耗时按 10 万首的线性换算。
///   TEST_RUNNER_PRIMUSE_SCALE_DIR=…/scale-100k TEST_RUNNER_PRIMUSE_DL7_WORK_DIR=/Volumes/od/… xcodebuild test …
///     -only-testing:PrimuseTests/AutomaticUploadStageTimingHarnessTests
@MainActor
final class AutomaticUploadStageTimingHarnessTests: XCTestCase {
    func testAutomaticUploadStageTimingsOnTheScaleFixture() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let scale = environment["PRIMUSE_SCALE_DIR"].map({ URL(fileURLWithPath: $0) }),
              let work = environment["PRIMUSE_DL7_WORK_DIR"].map({ URL(fileURLWithPath: $0, isDirectory: true) }) else {
            throw XCTSkip("Set PRIMUSE_SCALE_DIR and PRIMUSE_DL7_WORK_DIR")
        }
        let fixture = scale.deletingLastPathComponent().appendingPathComponent(scale.lastPathComponent + "-catalog")
        guard FileManager.default.fileExists(atPath: fixture.appendingPathComponent("library-catalog.sqlite").path) else {
            throw XCTSkip("Build the scale catalog fixture first (testBuildScaleCatalogFixture)")
        }
        let root = work.appendingPathComponent("dl7-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("library")
        try FileManager.default.copyItem(at: fixture, to: directory)
        let library = MusicLibrary.makePreparing(storageDirectory: directory, catalogMirroring: .enabled(startDelay: .zero))
        library.publish(await MusicLibrary.prepareStartup(storageDirectory: directory))
        await library.waitForPendingIndex()
        await library.waitForCatalogMirror()
        let host = try XCTUnwrap(library.catalogHost)
        for _ in 0..<1_500 where !host.revisions.isReadable || !host.mirror.releaseCategoriesComplete {
            try await Task.sleep(for: .milliseconds(200))
        }
        let songCount = library.songs.count
        let isLarge = songCount > 150_000
        Self.report("📏 dl7 fixture songs=\(songCount) load=\(Self.loadAverage())")

        // Exports.
        var started = ContinuousClock.now
        guard case .snapshot(let loadedExport) = await library.portableSnapshotIncludingSongs(byteLimit: 2 << 30) else {
            return XCTFail("the loaded export")
        }
        let loadedMs = Self.ms(since: started)
        started = ContinuousClock.now
        let keptURL = root.appendingPathComponent("export.json")
        try loadedExport.write(to: keptURL, options: .atomic)
        let writeMs = Self.ms(since: started)
        Self.report("📏 dl7 export loaded bytes=\(loadedExport.count) ms=\(loadedMs) keep(write)ms=\(writeMs)")
        library.applySongModelResidencySettings(.init(isEnabled: true, foregroundHold: false, playbackBlocksRelease: true))
        var outcome = await library.releaseSongModelIfIdle(trigger: "dl7 harness")
        for _ in 0..<120 where outcome == .skipped("catalog shadow verification in flight") {
            try await Task.sleep(for: .seconds(1))
            outcome = await library.releaseSongModelIfIdle(trigger: "dl7 harness")
        }
        guard case .released = outcome else { return XCTFail("not released: \(outcome)") }
        await library.songModelReleaseDidReclaimMemory()
        await library.releaseDatabaseMemoryAndWait()
        host.reader.rowCache.removeAll()
        started = ContinuousClock.now
        guard case .snapshot(let catalogExport) = await library.portableSnapshotIncludingSongs(byteLimit: 2 << 30) else {
            return XCTFail("the released export")
        }
        let catalogMs = Self.ms(since: started)
        Self.report("📏 dl7 export from the catalog bytes=\(catalogExport.count) ms=\(catalogMs) sameBytes=\(catalogExport == loadedExport)")
        await library.stopCatalogMirror()

        // Preparations: 1k and 10k (sliced, only on the 100k fixture), then the whole fixture.
        let wholeLibrary = MusicLibrary.PortableSnapshotSizeLimits(encodedBytes: 2 << 30, withoutArtworkBytes: 2 << 30)
        let cloud = [
            MusicSource(id: "scale-server-source", name: "Scale Navidrome", type: .navidrome),
            MusicSource(id: "scale-second-source", name: "Scale second", type: .navidrome),
        ]
        var inputs: [(name: String, songs: Int, data: Data)] = []
        if !isLarge {
            for count in [1_000, 10_000] { inputs.append(("\(count / 1_000)k", count, try Self.slice(catalogExport, songs: count))) }
        }
        inputs.append((isLarge ? "500k" : "100k", songCount, catalogExport))
        for input in inputs {
            let exportScaled = Double(catalogMs) * Double(input.data.count) / Double(catalogExport.count)
            var line = String(format: "📏 dl7 prepare %@ input=%d exportFromCatalogMs≈%.0f", input.name, input.data.count, exportScaled)
            var plainFingerprint: String?
            if !isLarge {
                _ = try await settle()
                started = ContinuousClock.now
                let plain = await MusicLibrary.preparePortableSnapshotPageByPage(
                    input.data, cloudSources: cloud, excludedSourceIDs: [], assetStore: .shared,
                    maximumArtworkBytes: MusicLibrary.portableArtworkBudgetBytes, limits: wholeLibrary
                )
                line += " | plain ms=\(Self.ms(since: started)) bytes=\(plain?.data.count ?? -1)"
                plainFingerprint = plain.map { Self.fingerprint($0.data) }
            }
            // Resumable: stop at the middle and end of pass 1 and the middle of pass 2, then finish.
            let pages = (input.songs + 999) / 1_000
            let stops = [pages / 2, pages + 1, pages + 1 + pages / 2]
            let store = PortableSnapshotPreparationStore(
                directory: root.appendingPathComponent("preparation-\(input.name)"), exportIdentity: "harness"
            )
            let boundary = HarnessBoundaryCounter()
            var result: MusicLibrary.PortableSnapshotTransferData?
            var totalMs = 0
            var runs = 0
            let before = try await settle()
            let sampler = Sampler(before)
            await sampler.measure {
                while runs < 10 {
                    runs += 1
                    let runStarted = ContinuousClock.now
                    let resumable = PortableSnapshotPreparationRun.Resumable(
                        store: store,
                        shouldStop: { _, _ in stops.contains(boundary.next()) ? "harness stop" : nil },
                        outputURL: root.appendingPathComponent("payload-\(input.name).json")
                    )
                    guard let (runOutcome, timing) = await PortableSnapshotPreparationRun.prepare(
                        data: input.data, cloudSources: cloud, excludedSourceIDs: [], assetStore: .shared,
                        maximumArtworkBytes: MusicLibrary.portableArtworkBudgetBytes, limits: wholeLibrary,
                        pageSize: 1_000, resumable: resumable
                    ) else { break }
                    let runMs = Self.ms(since: runStarted)
                    totalMs += runMs
                    let avg = timing.songsRead > 0 ? Double(timing.workMilliseconds) / Double(max(1, timing.songsRead / 1_000)) : 0
                    line += String(format: " | run%d ms=%d restoreMs=%d pageMsMax=%d pageMsAvg≈%.0f", runs, runMs,
                                   timing.restoreMilliseconds ?? 0, timing.pageMillisecondsMax, avg)
                    switch runOutcome {
                    case .stopped(_, let saved):
                        line += " stopped pass=\(timing.pass) songs=\(timing.songsRead) checkpointMs=\(timing.checkpointMilliseconds ?? -1)"
                            + " saved=\(saved) disk=\(timing.checkpointBytes)"
                    case .finished(let prepared):
                        line += " finished finishMs=\(timing.finishMilliseconds ?? -1)"
                        result = prepared
                    }
                    if case .finished = runOutcome { break }
                }
            }
            line += String(format: " | resumable total ms=%d runs=%d bytes=%d before footprint=%.1fMB malloc=%.1fMB peak footprint=%.1fMB malloc=%.1fMB",
                           totalMs, runs, result?.data.count ?? -1, Self.mb(before.footprint), Self.mb(before.malloc),
                           Self.mb(sampler.peak.footprint), Self.mb(sampler.peak.malloc))
            if let plainFingerprint {
                let same = result.map { Self.fingerprint($0.data) } == plainFingerprint
                line += " sameBytes=\(same)"
                XCTAssertTrue(same, "\(input.name): the resumed preparation gives the same bytes")
            }
            store.discard()
            Self.report(line)
        }
        XCTAssertEqual(library.songModelResidencyStatistics.loads, 0, "no load after the release")
    }

    /// 同一份导出只留前 `songs` 首(小状态不动)。
    private static func slice(_ data: Data, songs: Int) throws -> Data {
        let reader = try TopLevelJSONArrayReader(data: data, key: "songs")
        var pages = reader.pages(maximumCount: songs)
        let page = try XCTUnwrap(try pages.next())
        var sliced = Data(data[data.startIndex..<(data.startIndex + reader.arrayRange.lowerBound)])
        sliced.append(page)
        sliced.append(data[(data.startIndex + reader.arrayRange.upperBound)...])
        return sliced
    }

    // MARK: - Measuring

    private struct Reading {
        var footprint: UInt64
        var malloc: UInt64
    }

    private final class Sampler: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Reading
        init(_ start: Reading) { value = start }
        var peak: Reading { lock.withLock { value } }
        func note(_ reading: Reading) {
            lock.withLock {
                value.footprint = max(value.footprint, reading.footprint)
                value.malloc = max(value.malloc, reading.malloc)
            }
        }

        /// 主线程外每 5 ms 量一次。
        @MainActor
        func measure(_ body: @MainActor () async -> Void) async {
            let sampling = Task.detached(priority: .high) { [self] in
                while !Task.isCancelled {
                    note(AutomaticUploadStageTimingHarnessTests.reading())
                    try? await Task.sleep(for: .milliseconds(5))
                }
            }
            await body()
            sampling.cancel()
            note(AutomaticUploadStageTimingHarnessTests.reading())
        }
    }

    private func settle() async throws -> Reading {
        await MusicLibrary.drainDisplacedArraysForMeasurement()
        try await Task.sleep(for: .milliseconds(500))
        await MusicLibrary.returnFreedMemoryToSystem()
        try await Task.sleep(for: .seconds(1))
        return Self.reading()
    }

    nonisolated private static func reading() -> Reading {
        var statistics = malloc_statistics_t()
        malloc_zone_statistics(nil, &statistics)
        return Reading(footprint: MusicLibrary.residencyFootprintBytes() ?? 0, malloc: UInt64(statistics.size_in_use))
    }

    private static func fingerprint(_ data: Data) -> String {
        "\(data.count)-" + SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func ms(since start: ContinuousClock.Instant) -> Int {
        Int((ContinuousClock.now - start) / .milliseconds(1))
    }

    nonisolated private static func mb(_ bytes: UInt64) -> Double { Double(bytes) / 1_048_576 }

    private static func loadAverage() -> String {
        var loads = [Double](repeating: 0, count: 3)
        return getloadavg(&loads, 3) == 3 ? String(format: "%.0f/%.0f/%.0f", loads[0], loads[1], loads[2]) : "?"
    }

    private static func report(_ line: String) {
        plog(line)
        print(line)
    }
}

/// 整理每问一次「停不停」数一下。
private final class HarnessBoundaryCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    func next() -> Int {
        lock.withLock {
            defer { value += 1 }
            return value
        }
    }
}
