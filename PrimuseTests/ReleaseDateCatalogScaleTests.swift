import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// U10:发行日期页、音乐源概览页在歌曲模型不在内存里时要走整张表的那几条目录查询,在规模夹具上的耗时与内存。
/// 量法同 C2 的 `CarPlayCatalogScaleTests`(RC-b 的 `ReleaseCategoryBackfillProbe`):只开规模夹具旁边那份目录的副本,
/// 不装曲库,一条一条量;没有夹具时跳过。
final class ReleaseDateCatalogScaleTests: XCTestCase {
    private static func report(_ line: String) {
        plog(line)
        print(line)
    }

    func testReleaseDateAndSourcePageQueriesOnTheScaleCatalog() async throws {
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
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("u10-release-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("library-catalog.sqlite").path
        try FileManager.default.copyItem(atPath: source.path, toPath: path)
        let lines = try await Task.detached(priority: .utility) { () throws -> [String] in
            try Self.measureAll(path: path)
        }.value
        for line in lines { Self.report("📏 U10 catalog " + line) }
    }

    private static func measureAll(path: String) throws -> [String] {
        typealias Probe = ReleaseCategoryBackfillProbe
        let catalog = try LibraryCatalog(path: path)
        let year = Calendar.current.component(.year, from: Date())
        let unknown = "Unknown Artist"
        let bySource = try catalog.songCountsBySource(.visible)
        var lines = [String(format: "songs=%d albums=%d sources=%d", try catalog.rowList(.visible).rowids.count,
                            try catalog.albumKeys(visibleOnly: true).keys.count, bySource.count)]
        func measure(_ label: String, _ work: () throws -> Int) throws {
            lines.append(try Probe.measure(label, catalog: catalog, catalogPath: path, work: work))
        }
        try measure("albumBrowseKeys(.artist) (Albums page, reference)") {
            try catalog.albumBrowseKeys(order: .artist, unknownArtistName: unknown, currentYear: year)?.keys.count ?? -1
        }
        try measure("releaseDateBrowseKeys (release-date page, cold)") {
            try catalog.releaseDateBrowseKeys(unknownArtistName: unknown, currentYear: year).keys.count
        }
        try measure("releaseDateBrowseKeys again (warm page cache)") {
            try catalog.releaseDateBrowseKeys(unknownArtistName: unknown, currentYear: year).keys.count
        }
        var outline = ReleaseDateBrowseOutline.empty
        try measure("ReleaseDateBrowseOutline from the year sections") {
            let keys = try catalog.releaseDateBrowseKeys(unknownArtistName: unknown, currentYear: year)
            outline = ReleaseDateBrowseOutline(sections: keys.sections, currentYear: year)
            return outline.decades.count
        }
        lines.append(String(format: "outline: decades=%d years=%d chartBars=%d albums=%d", outline.decades.count,
                            outline.decades.reduce(0) { $0 + $1.years.count }, outline.chartBars.count, outline.albumCount))
        for find in ["a", "zzz-nothing"] {
            let query = ReleaseDateCatalogQuery(unknownArtistName: unknown, currentYear: year, find: LibraryFindPolicy.query(find))
            try measure("release-date find \"\(find)\" (every album materialized in chunks)") {
                try query.fetchRows(catalog).ids.count
            }
        }
        if let largest = bySource.max(by: { $0.value < $1.value }) {
            try measure("sourceAlbumAndArtistCounts (largest source, \(largest.value) songs)") {
                let counts = try catalog.sourceAlbumAndArtistCounts(sourceID: largest.key)
                return counts.albums + counts.artists
            }
        }
        return lines
    }
}
