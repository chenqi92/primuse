import Darwin
import Foundation
import Testing
@testable import PrimuseKit

/// 补读计数、判定专辑艺术家、按路径归类这些整库遍历一趟就是全部歌曲。内存高峰以一批为界:
/// 逐首留下的临时对象、收着等判定的歌要是攒到整趟结束,高峰就跟着歌曲数涨(85 万首的手机上到过 4 GB)。
extension LibraryCatalogScaleTests {
    @Test("Scale gate: whole-library passes peak at one batch, not at the library")
    func wholePassPeaks() throws {
        let songCount = Self.songCount
        let library = LibraryCatalogSyntheticLibrary(songCount: songCount)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("catalog-passes-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let catalog = try LibraryCatalog(path: directory.appendingPathComponent("library-catalog.sqlite").path)
        defer { catalog.close() }
        try catalog.beginBulkLoad()
        for start in stride(from: 0, to: songCount, by: LibraryScale.importBatchSize) {
            try autoreleasepool {
                try catalog.bulkInsert((start..<min(start + LibraryScale.importBatchSize, songCount)).map { index in
                    // 没人标专辑艺术家、歌手写法各不相同:每张专辑都要收齐了逐首判。
                    var song = library.song(at: index)
                    song.albumTitle = "Album \(index / 12)"
                    song.albumArtistName = nil
                    song.artistName = "\(song.artistName ?? "") \(index % 9)"
                    return song
                })
            }
        }
        try catalog.finishBulkLoad()
        catalog.releaseMemory()

        let budget = LibraryCatalogScaleBudgets.scaled(
            LibraryCatalogScaleBudgets.wholePassPeakGrowthMiB, songCount: songCount,
            floor: LibraryCatalogScaleBudgets.wholePassPeakGrowthFloorMiB
        )
        var failures: [String] = []
        func measure(_ name: String, _ pass: () throws -> Int) throws {
            malloc_zone_pressure_relief(nil, 0)
            let baseline = Self.footprint().current
            let sampler = PeakSampler()
            let (rows, milliseconds) = try Self.time(pass)
            let growth = Self.mib(sampler.stop()) - Self.mib(baseline)
            let line = String(format: "📏 catalog-scale pass.%@ rows=%d ms=%.0f peakGrowth=%.1fMiB (budget %.0f)",
                              name, rows, milliseconds, growth, budget)
            print(line)
            #expect(rows == songCount, "\(name)")
            if growth > budget { failures.append(line) }
        }
        /// 真实的几趟都会对每首做的事:拆路径、去扩展名、折叠大小写与重音。
        func normalizedStem(_ path: String) -> Int {
            let name = (path as NSString).lastPathComponent
            return ((name as NSString).deletingPathExtension as NSString)
                .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil).count
        }

        try measure("maintenance") {
            var rows = 0
            try catalog.forEachSongMaintenance(.everything) { _, song, _ in
                rows += normalizedStem(song.filePath) > 0 ? 1 : 0
                return true
            }
            return rows
        }
        try measure("titleAndPath") {
            var rows = 0
            try catalog.forEachSongTitleAndPath(.everything) { _, _, path in
                rows += normalizedStem(path) > 0 ? 1 : 0
                return true
            }
            return rows
        }
        // 「散开」:同一张专辑的歌散在整个曲库里,走到最后一轮才收得齐(服务器按歌名给出来的列表就是这样);
        // 「同名」:整个曲库都是「未知专辑」;「合唱」:八分之一的曲库挤在一个专辑名下,每首都是不一样的合唱署名,两两比对会跑不完。
        for shape in ["", "Scattered", "OneTitle", "Duets"] {
            try measure("albumArtists" + shape) {
                var rows = 0
                var streamError: Error?
                let unconfirmed = AlbumArtistInferencePolicy.unconfirmedAlbumArtistTrackIDs(streaming: { (body: (Song) -> Void) -> Bool in
                    rows = 0
                    do {
                        try catalog.forEachSong(.everything) { _, song in
                            var song = song
                            if shape == "Scattered" { song.albumTitle = "Album \(rows % (songCount / 12))" }
                            if shape == "OneTitle" { (song.albumTitle, song.artistName) = ("[Unknown Album]", "Artist \(rows % 9_000)") }
                            if shape == "Duets", rows.isMultiple(of: 8) {
                                (song.albumTitle, song.albumArtistName) = ("[Unknown Album]", nil)
                                song.artistName = rows.isMultiple(of: 16) ? "Guest \(rows) & Singer \(rows)" : "Star \(rows % 7) & Guest \(rows)"
                            }
                            rows += 1
                            body(song)
                            return true
                        }
                    } catch {
                        streamError = error
                    }
                    return streamError == nil
                }, credit: { (song: Song) in
                    .init(sourceID: song.sourceID, albumTitle: song.albumTitle, albumArtistName: song.albumArtistName,
                          trackArtistName: song.artistName)
                }, track: { (song: Song) in
                    .init(song: song, directory: AlbumArtistInferencePolicy.directory(ofPath: song.filePath))
                })
                if let streamError { throw streamError }
                #expect((unconfirmed?.count ?? 0) > songCount / 2)
                return rows
            }
        }
        #expect(failures.isEmpty, "\(failures.joined(separator: "\n"))")
    }
}
