import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// C3:搜索索引从曲库目录准备在规模夹具上的耗时与内存(10 万 / 50 万首)。只开夹具旁那份目录的副本,不装曲库;
/// 搜索库建在临时目录里,歌词库是空的(夹具的歌没有歌词文件)。依次量:
/// 1. 从空索引整库对账(每一行都要写,含拼音转写;页与页之间照装着时那样按 `SearchIndexWorkPacing` 让出);
/// 2. 索引已经齐了、什么都没变的整库对账(被杀后流水接不上时的那一种:逐页读、逐首算指纹,不写);
/// 3. 按变更流水补(上一次做完记下了位置,之后改了 3 首);
/// 另量一样纯读:逐页读完整个目录(只读不比)。2、3 两步里都含删行那一步的在库检查(索引的每一行问一遍)。没有夹具时跳过。
final class SearchIndexCatalogScaleTests: XCTestCase {
    private static func report(_ line: String) {
        plog(line)
        print(line)
    }

    func testCatalogPreparationOnTheScaleCatalog() async throws {
        guard let scale = ProcessInfo.processInfo.environment["PRIMUSE_SCALE_DIR"] else {
            throw XCTSkip("Set PRIMUSE_SCALE_DIR to the scale fixture (its -catalog sibling holds the catalog)")
        }
        let fixture = URL(fileURLWithPath: scale, isDirectory: true)
        let original = fixture.deletingLastPathComponent()
            .appendingPathComponent(fixture.lastPathComponent + "-catalog", isDirectory: true)
            .appendingPathComponent("library-catalog.sqlite")
        guard FileManager.default.fileExists(atPath: original.path) else {
            throw XCTSkip("Build the scale catalog fixture first (testBuildScaleCatalogFixture)")
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("c3-search-scale-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("library-catalog.sqlite").path
        try FileManager.default.copyItem(atPath: original.path, toPath: path)
        let catalog = try LibraryCatalog(path: path)
        let source = LibrarySearchCatalogSource(
            catalog: { (catalog: catalog, spell: 0) }, acknowledgeWrites: { true }, isExcluded: nil
        )
        let store = MetadataAssetStore(storageDirectory: directory.appendingPathComponent("assets", isDirectory: true))
        let index = LibrarySearchIndex(storageDirectory: directory.appendingPathComponent("search", isDirectory: true),
                                       assetStore: store)
        let songCount = try catalog.songCount(.everything)
        Self.report("📏 C3 search catalog songs=\(songCount)")

        // 纯读:逐页读完整个目录(准备的读取那一半)。
        let readLine = try await Self.measure("read every page (512 songs a page)") {
            let rowids = try catalog.readingOneVersion { try $0.rowids(.everything) }.value
            var start = 0
            var songs = 0
            while start < rowids.count {
                let end = min(rowids.count, start + LibrarySearchIndex.metadataBatchSize)
                songs += try catalog.songs(rowids: rowids[start..<end]).count
                start = end
            }
            return "songs=\(songs)"
        }
        Self.report("📏 C3 search catalog " + readLine)

        LibrarySearchIndex.persistLibraryChangePending()
        let build = try await Self.measure("full reconciliation into an empty index (writes every row, paced)") {
            let outcome = await index.prepare(fromCatalog: source, sourceTypes: [:])
            return "\(outcome)"
        }
        Self.report("📏 C3 search catalog " + build)

        // 什么都没变的整库对账:去掉「结构已经齐了」的记号,流水那条就不走。
        LibrarySearchIndex.maintenanceDefaults.removeObject(forKey: LibrarySearchIndex.reportedPathsPreparedKey)
        LibrarySearchIndex.persistLibraryChangePending()
        let unchanged = try await Self.measure("full reconciliation, nothing changed (reads and compares, paced)") {
            let outcome = await index.prepare(fromCatalog: source, sourceTypes: [:])
            return "\(outcome)"
        }
        Self.report("📏 C3 search catalog " + unchanged)

        // 按流水补:改 3 首(一首改名、一首删、一首新加)。
        let rows = try catalog.readingOneVersion { try $0.rowids(.everything) }.value
        var changed = try catalog.songs(rowids: [rows[0], rows[rows.count / 2]])
        changed[0].title += " (edited)"
        var added = changed[1]
        added.id += "-c3-new"
        added.filePath += ".new.flac"
        try catalog.apply(upserts: [changed[0], added], deletingIDs: [changed[1].id])
        LibrarySearchIndex.persistLibraryChangePending()
        let feed = try await Self.measure("change-feed recovery, 3 changed songs") {
            let outcome = await index.prepare(fromCatalog: source, sourceTypes: [:])
            return "\(outcome)"
        }
        Self.report("📏 C3 search catalog " + feed)
        XCTAssertFalse(LibrarySearchIndex.hasPendingPreparation)
    }

    /// 量一段:耗时与 phys_footprint 的起点、峰值(另一条线程每 4 毫秒采一次)、终点。
    private static func measure(_ label: String, _ work: () async throws -> String) async throws -> String {
        let before = ReleaseCategoryBackfillProbe.Sample.now()
        let sampler = ReleaseCategoryBackfillProbe.Sampler(before)
        let started = ContinuousClock.now
        let result = try await work()
        let ms = Double((ContinuousClock.now - started) / .microseconds(1)) / 1_000
        let peak = sampler.stop()
        let after = ReleaseCategoryBackfillProbe.Sample.now()
        func mb(_ bytes: UInt64) -> Double { ReleaseCategoryBackfillProbe.megabytes(bytes) }
        return String(format: "%@: ms=%.0f %@ footprint %.1f→peak %.1f→after %.1fMB mallocInUse %.1f→peak %.1f→after %.1fMB",
                      label, ms, result, mb(before.footprint), mb(peak.footprint), mb(after.footprint),
                      mb(before.mallocInUse), mb(peak.mallocInUse), mb(after.mallocInUse))
    }
}
