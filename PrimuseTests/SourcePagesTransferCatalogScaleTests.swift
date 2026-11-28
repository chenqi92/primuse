import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// U12:歌曲模型不在内存里时要走整个源的那几条目录查询 —— 设备互传发送一侧从目录建一个源(查找词空与 "a")、一组展开后的先后、
/// 接收一侧按歌词主干找歌,「下载整个文件夹」在源的根上挑歌(按页物化 + 同一套规则),文件页的按目录计数、一层文件的歌、
/// 「播放这个文件夹」的队列,元数据状态页按批算(计算本身用内存里的空账,只量读与算),CarPlay「添加内容」排序记住与没记住 ——
/// 在规模夹具上的耗时与内存。量法同 U11(`ReleaseCategoryBackfillProbe`):只开规模夹具旁边那份目录的副本;没有夹具时跳过。
final class SourcePagesTransferCatalogScaleTests: XCTestCase {
    private static func report(_ line: String) {
        plog(line)
        print(line)
    }

    func testSourcePagesAndTransferQueriesOnTheScaleCatalog() async throws {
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
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("u12-pages-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("library-catalog.sqlite").path
        try FileManager.default.copyItem(atPath: source.path, toPath: path)
        let lines = try await Task.detached(priority: .utility) { () throws -> [String] in
            try Self.measureAll(path: path)
        }.value
        for line in lines { Self.report("📏 U12 catalog " + line) }
    }

    private static func measureAll(path: String) throws -> [String] {
        typealias Probe = ReleaseCategoryBackfillProbe
        let catalog = try LibraryCatalog(path: path)
        let bySource = try catalog.songCountsBySource(.visible)
        var lines = [String(format: "songs=%d sources=%d", try catalog.rowList(.visible).rowids.count, bySource.count)]
        func measure(_ label: String, _ work: () throws -> Int) throws {
            lines.append(try Probe.measure(label, catalog: catalog, catalogPath: path, work: work))
        }
        guard let largest = bySource.max(by: { $0.value < $1.value }) else { return lines }
        let sourceID = largest.key
        lines.append("largest source: \(largest.value) songs")

        // 设备互传:从目录建一个源(整源按批物化一遍)、最大的一组按标题排、接收一侧按歌词主干找歌。
        var index: WiFiTransferCatalogIndex?
        try measure("transfer: catalog index of the largest source, no query") {
            index = try WiFiTransferCatalogIndex.build(sourceID: sourceID, sourceType: .smb, query: "", selected: [], catalog: catalog)
            return index?.songCount ?? 0
        }
        try measure("transfer: catalog index of the largest source, query \"a\"") {
            try WiFiTransferCatalogIndex.build(sourceID: sourceID, sourceType: .smb, query: "a", selected: [], catalog: catalog).songCount
        }
        if let index, let group = index.albums.max(by: { $0.count < $1.count }) {
            try measure("transfer: the largest group (\(group.count) songs) ordered by title") {
                try index.orderedSongIDs(in: group.id).count
            }
        }
        let stems: Set<String> = ["/nowhere/a", "/nowhere/b"]
        try measure("transfer: received lyrics by stem over the largest source") {
            try catalog.songIDs(sourceID: sourceID, wherePath: { stems.contains(URL(fileURLWithPath: $0).deletingPathExtension().path) }).count
        }

        // 「下载整个文件夹」在源的根上:整源按页物化,同一套规则挑(同计划里那一遍,索引那一步不在里面)。
        let source = MusicSource(id: sourceID, name: "scale", type: .webdav)
        try measure("folder download plan at the source root: every page materialized and filtered") {
            let rowids = try catalog.rowList(LibrarySongScope(sourceID: sourceID)).rowids
            var planned = 0
            var start = 0
            while start < rowids.count {
                let end = min(rowids.count, start + LibraryScale.maxMaterializedRows)
                for song in try catalog.songs(rowids: rowids[start..<end])
                where OfflineDownloadActionPolicy.allowsDownload(for: song, source: source) {
                    planned += 1
                }
                start = end
            }
            return planned
        }

        // 文件页:按目录计数、一层 200 个文件的歌、根与一个子目录的队列。
        try measure("file page: folder counts of the largest source") {
            try catalog.sourceFolderSongCounts(sourceID: sourceID).songCount(inFolder: "/")
        }
        var paths: [String] = []
        try catalog.forEachSongIdentity(LibrarySongScope(sourceID: sourceID)) { _, _, filePath in
            paths.append(filePath)
            return paths.count < 200
        }
        try measure("file page: the songs of 200 listed files") {
            try catalog.songs(sourceID: sourceID, filePaths: paths)?.count ?? -1
        }
        try measure("file page: play-folder queue at the root (stops past the limit)") {
            try catalog.sourceFolderQueueRowids(sourceID: sourceID, folder: "/")?.count ?? -1
        }
        if let first = paths.first {
            let folder = AlbumArtistInferencePolicy.directory(ofPath: first)
            try measure("file page: play-folder queue of one directory") {
                try catalog.sourceFolderQueueRowids(sourceID: sourceID, folder: folder)?.count ?? -1
            }
        }

        // 元数据状态页:整源按批物化 + 每批同一个计算(账用内存里的空账)。
        try measure("status page: the largest source in batches through computeRemainingCounts") {
            let store = MetadataBackfillMaintenanceStore(storage: .memory, log: { _ in })
            var listed = 0
            var batch: [Song] = []
            func flush() {
                guard !batch.isEmpty else { return }
                let result = MetadataBackfillService.computeRemainingCounts(.init(
                    sourceIDs: [sourceID], bareOnlySourceIDs: [], containerCodecOnlySourceIDs: [], songs: batch,
                    disabledSourceIDs: [], maintenance: store, sourceTransientFailureCounts: [:], isWaitingForWiFi: false,
                    spokenWordSongIDs: [], displaySourceID: sourceID, catalog: nil
                ))
                listed += result.displayItems.count
                batch.removeAll(keepingCapacity: true)
            }
            try catalog.forEachSong(.source(sourceID)) { _, song in
                batch.append(song)
                if batch.count >= LibraryScale.maxMaterializedRows { flush() }
                return true
            }
            flush()
            return listed
        }

        // CarPlay「添加内容」:第一次排、目录没变时第二次。
        let order = CarPlayPickerSongOrder()
        try measure("picker song order, first sort") { try order.songKeys(in: catalog).count }
        try measure("picker song order, remembered") { try order.songKeys(in: catalog).count }
        return lines
    }
}
