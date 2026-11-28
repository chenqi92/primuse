import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// U11:歌曲模型不在内存里时要走整张表的那几条目录查询 —— 音乐源卡片「全部下载」的按钮与要下的歌(计划、按页物化)、
/// CarPlay 编辑器「添加内容」的整份候选(按 `localizedStandardCompare` 排、按标题查找)与预览的前 60 项、收藏编辑页的候选 ——
/// 在规模夹具上的耗时与内存。量法同 U10 的 `ReleaseDateCatalogScaleTests`(RC-b 的 `ReleaseCategoryBackfillProbe`):
/// 只开规模夹具旁边那份目录的副本,不装曲库,一条一条量;没有夹具时跳过。
final class PageFunctionGapsCatalogScaleTests: XCTestCase {
    private static func report(_ line: String) {
        plog(line)
        print(line)
    }

    func testPageFunctionGapQueriesOnTheScaleCatalog() async throws {
        guard let scale = ProcessInfo.processInfo.environment["PRIMUSE_SCALE_DIR"] else {
            throw XCTSkip("Set PRIMUSE_SCALE_DIR to the scale fixture (its -catalog sibling holds the catalog)")
        }
        let fixture = URL(fileURLWithPath: scale, isDirectory: true)
        let source = fixture.deletingLastPathComponent()
            .appendingPathComponent(fixture.lastPathComponent + "-catalog", isDirectory: true)
            .appendingPathComponent("library-catalog.sqlite")
        guard FileManager.default.fileExists(atPath: source.path) else {
            throw XCTSkip("Build the scale catalog fixture first (testBuildScaleCatalogFixture)")
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("u11-gaps-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("library-catalog.sqlite").path
        try FileManager.default.copyItem(atPath: source.path, toPath: path)
        let lines = try await Task.detached(priority: .utility) { () throws -> [String] in
            try Self.measureAll(path: path)
        }.value
        for line in lines { Self.report("📏 U11 catalog " + line) }
    }

    private static func measureAll(path: String) throws -> [String] {
        typealias Probe = ReleaseCategoryBackfillProbe
        let catalog = try LibraryCatalog(path: path)
        let bySource = try catalog.songCountsBySource(.visible)
        var lines = [String(format: "songs=%d albums=%d artists=%d sources=%d", try catalog.rowList(.visible).rowids.count,
                            try catalog.albumKeys(visibleOnly: true).keys.count,
                            try catalog.artistKeys(visibleOnly: true).keys.count, bySource.count)]
        func measure(_ label: String, _ work: () throws -> Int) throws {
            lines.append(try Probe.measure(label, catalog: catalog, catalogPath: path, work: work))
        }
        // 音乐源卡片:按钮(每个源可播歌曲的首数)、点下去的计划(行号)、估算与下载按页读的那些页。
        try measure("songCountsBySource(playable) (source cards: the download-all button)") {
            try catalog.songCountsBySource(LibrarySongScope(playableOnly: true)).count
        }
        if let largest = bySource.max(by: { $0.value < $1.value }) {
            let scope = OfflineSourceCachePages.scope(largest.key)
            var rowids = ContiguousArray<Int32>()
            try measure("source cache plan: playable rowids of the largest source (\(largest.value) songs)") {
                rowids = try catalog.rowList(scope).rowids
                return rowids.count
            }
            try measure("source cache pages: every page materialized (5,000 a page), as the estimate reads them") {
                var count = 0
                var start = 0
                while start < rowids.count {
                    let end = min(rowids.count, start + LibraryScale.maxMaterializedRows)
                    count += try catalog.songs(rowids: rowids[start..<end]).count
                    start = end
                }
                return count
            }
        }
        // CarPlay 编辑器:整份候选(没有索引,逐对比较)、预览的前 60 项、按标题查找。
        var songKeys = ContiguousArray<Int32>()
        try measure("songKeysByStandardTitle (picker songs, whole list)") {
            songKeys = try catalog.songKeysByStandardTitle().keys
            return songKeys.count
        }
        try measure("songKeysByStandardTitle(limit: 60) (preview Songs tab)") {
            try catalog.songKeysByStandardTitle(limit: 60).keys.count
        }
        for query in ["a", "zzz-nothing"] {
            try measure("picker song find \"\(query)\" (titles read in chunks)") {
                try catalog.songRowids(songKeys) { $0.localizedStandardContains(query) }.count
            }
        }
        try measure("albumKeysByStandardTitle (picker albums, whole list)") {
            try catalog.albumKeysByStandardTitle().keys.count
        }
        try measure("artistKeysByStandardName(limit: 60) (preview Artists tab)") {
            try catalog.artistKeysByStandardName(limit: 60).keys.count
        }
        // 收藏编辑页:候选(只看键)、搜索(分批物化)。
        for (kind, label) in [(FavoriteCandidateCatalogQuery.Kind.albums, "albums"), (.artists, "artists")] {
            for query in ["", "a"] {
                let candidates = FavoriteCandidateCatalogQuery(kind: kind, pinnedIDs: [], query: query)
                try measure("favorites editor \(label) \"\(query)\"") { try candidates.fetchRows(catalog).ids.count }
            }
        }
        return lines
    }
}
