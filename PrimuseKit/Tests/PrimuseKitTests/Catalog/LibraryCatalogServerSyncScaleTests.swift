import Darwin
import Foundation
import Testing
@testable import PrimuseKit

/// S7e 在规模夹具的目录上(10 万 / 50 万首,`PRIMUSE_SCALE_CATALOG_DIR` 指向放 `library-catalog.sqlite` 的目录;先拷一份到
/// 它旁边,量完删掉):服务端同步在歌曲模型不在内存里时扫的几遍各要多久、内存涨多少 —— 一个源的 (id, 路径, CUE 标志)
/// 全扫一遍(评分的条目按 id 认不出时;拿整库当成一个源,是上限)、可见音乐的口味字段一遍(「曲库以外的新歌」)、
/// 专辑表分页读一遍并按喜欢的键筛(专辑收藏要推时)、书架的分书一遍。没有夹具时不跑。
@Suite("Library catalog streams for server sync on the scale fixture", .serialized)
struct LibraryCatalogServerSyncScaleTests {
    private static let fixture = ProcessInfo.processInfo.environment["PRIMUSE_SCALE_CATALOG_DIR"]

    private static func footprint() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return result == KERN_SUCCESS ? UInt64(info.phys_footprint) : 0
    }

    private static func measure(_ name: String, _ body: () throws -> String) rethrows {
        let before = footprint()
        let start = ContinuousClock.now
        let detail = try body()
        let elapsed = Double((ContinuousClock.now - start) / .microseconds(1)) / 1_000
        let after = footprint()
        print(String(format: "S7E_SCALE %@ ms=%.0f footprint_before=%.1fMB after=%.1fMB %@", name, elapsed,
                     Double(before) / 1_048_576, Double(after) / 1_048_576, detail))
    }

    @Test("Stream costs on the scale catalog", .enabled(if: fixture != nil))
    func streamCosts() throws {
        let source = URL(fileURLWithPath: try #require(Self.fixture), isDirectory: true)
        let copy = source.deletingLastPathComponent().appendingPathComponent("s7e-probe-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: copy, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: copy) }
        for name in ["library-catalog.sqlite", "library-catalog.sqlite-wal", "library-catalog.sqlite-shm"] {
            let file = source.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: file.path) {
                try FileManager.default.copyItem(at: file, to: copy.appendingPathComponent(name))
            }
        }
        let catalog = try LibraryCatalog(path: copy.appendingPathComponent("library-catalog.sqlite").path)
        let total = try catalog.songCount(.everything)
        print("S7E_SCALE fixture=\(source.lastPathComponent) songs=\(total)")

        try Self.measure("source-paths-and-cue-flags(all rows as one source)") {
            var rows = 0, cue = 0, matched = 0
            let wanted: Set<String> = ["no-such-item-1", "no-such-item-2"]
            try catalog.forEachSongPathAndCueFlag(.everything) { _, filePath, isCueTrack in
                rows += 1
                if isCueTrack { cue += 1 }
                if wanted.contains((filePath as NSString).lastPathComponent) { matched += 1 }
                return true
            }
            return "rows=\(rows) cue=\(cue) matched=\(matched)"
        }
        try Self.measure("visible-music-taste-fields") {
            var rows = 0, genres = Set<String>()
            _ = try catalog.forEachVisibleMusicTasteFields { _, _, _, genre, _ in
                rows += 1
                if let genre, genres.count < 1_000 { genres.insert(genre) }
            }
            return "rows=\(rows) genres≥\(genres.count)"
        }
        try Self.measure("album-keys-and-pages(collection favourites)") {
            let keys = try catalog.albumKeys(visibleOnly: true).keys
            var albums = 0, matched = 0
            let wanted = Set(["album-x", "album-y"].map { LibraryFavoriteKey.id(kind: .album, albumTitle: $0, artistName: "") })
            for start in stride(from: 0, to: keys.count, by: LibraryScale.maxMaterializedRows) {
                let page = keys[start..<min(keys.count, start + LibraryScale.maxMaterializedRows)]
                for album in try catalog.albums(keys: page, visibleCounts: true) {
                    albums += 1
                    let key = LibraryFavoriteKey.id(kind: .album, albumTitle: album.title, artistName: album.artistName ?? "")
                    if wanted.contains(key) { matched += 1 }
                }
            }
            return "albums=\(albums) matched=\(matched)"
        }
        try Self.measure("artist-keys-and-pages(collection favourites)") {
            let keys = try catalog.artistKeys(visibleOnly: true).keys
            var artists = 0
            for start in stride(from: 0, to: keys.count, by: LibraryScale.maxMaterializedRows) {
                let page = keys[start..<min(keys.count, start + LibraryScale.maxMaterializedRows)]
                artists += try catalog.artists(keys: page, visibleCounts: true).count
            }
            return "artists=\(artists)"
        }
        try Self.measure("spoken-word-shelf(every source)") {
            var rows = 0
            for id in try catalog.songCountsBySource().keys {
                try catalog.forEachSpokenWordBookAssignment(sourceID: id) { _, _ in
                    rows += 1
                    return true
                }
            }
            return "rows=\(rows)"
        }
    }
}
