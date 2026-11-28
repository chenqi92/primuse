import Foundation
import Testing
@testable import PrimuseKit

/// U12:设备互传问曲库目录的几样与在整库歌曲上逐首看的相同 —— 按文件名主干找歌(同接收一侧在 `songs` 整库上筛,
/// 停用的源也算,库内顺序;怪路径:空、`a//b`、相对路径、网址)、按行号取 (id, 标题)、已勾的歌在哪些源。
@Suite("Library catalog transfer queries")
struct LibraryCatalogTransferTests {
    private static func allSongs(_ catalog: LibraryCatalog) throws -> [(rowid: Int32, song: Song)] {
        let rowids = try catalog.rowList(.everything).rowids
        var result: [(rowid: Int32, song: Song)] = []
        var start = 0
        while start < rowids.count {
            let end = min(rowids.count, start + LibraryScale.maxMaterializedRows)
            let chunk = Array(rowids[start..<end])
            let byRowid = try catalog.songsByRowid(chunk)
            result += chunk.compactMap { rowid in byRowid[rowid].map { (rowid, $0) } }
            start = end
        }
        return result
    }

    private static func stem(_ path: String) -> String {
        URL(fileURLWithPath: path).deletingPathExtension().path
    }

    @Test("Songs by lyrics stem, ids and titles by rowid, sources of ids", arguments: [UInt64(2), 31])
    func matchesTheSongs(seed: UInt64) throws {
        for disabled in [Set<String>(), ["src-nas"]] {
            let temporary = try LibraryCatalogBrowseOrderTests.makeCatalog(seed: seed, count: 400, disabled: disabled)
            let catalog = temporary.catalog
            let songs = try Self.allSongs(catalog)
            let context = "seed \(seed) disabled \(disabled.sorted())"
            #expect(songs.count > 300, "\(context): the fixture needs songs")

            // 歌词主干:取一部分歌的主干,外加几条对不上的;每个源各比一次(停用的源也算)。
            var stems = Set(songs.enumerated().filter { $0.offset % 4 == 0 }.map { Self.stem($0.element.song.filePath) })
            stems.formUnion(["/nowhere/song", "", "relative/none"])
            for sourceID in ["src-smb", "src-nas", "src-webdav", "primuse.appleMusic.system", "no-such-source"] {
                let expected = songs.filter { $0.song.sourceID == sourceID && stems.contains(Self.stem($0.song.filePath)) }
                    .map(\.song.id)
                let actual = try catalog.songIDs(sourceID: sourceID, wherePath: { stems.contains(Self.stem($0)) })
                #expect(actual == expected, "\(context): \(sourceID) by stem")
                if sourceID != "no-such-source", disabled.isEmpty { #expect(!expected.isEmpty, "\(context): \(sourceID) matches") }
            }

            // 按行号取 (id, 标题):与物化出来的相同,先后同输入,删掉的行没有。
            let picked = songs.enumerated().filter { $0.offset % 3 == 1 }.map(\.element)
            let deleted = try #require(picked.first)
            _ = try catalog.apply(upserts: [], deletingIDs: [deleted.song.id])
            let rowids = picked.map(\.rowid)
            let titles = try catalog.songTitles(rowids: rowids.reversed())
            #expect(titles.map(\.rowid) == Array(picked.dropFirst().map(\.rowid).reversed()), "\(context): title rows in input order")
            for row in titles {
                let song = try #require(picked.first { $0.rowid == row.rowid }?.song)
                #expect(row.id == song.id && row.title == LibraryCatalogDerivedFields.columnText(song.title), "\(context): title")
            }

            // 已勾的歌在哪些源:只算可见范围里的(停用的源不算),不认识的 id 不算。
            let remaining = songs.filter { $0.song.id != deleted.song.id }
            let chosen = remaining.enumerated().filter { $0.offset % 7 == 0 }.map(\.element.song)
            let expectedSources = Set(chosen.filter { !disabled.contains($0.sourceID) }.map(\.sourceID))
            #expect(try catalog.sourceIDs(ofSongIDs: chosen.map(\.id) + ["no-such-song"], inScope: .visible) == expectedSources,
                    "\(context): sources of the selection")
            #expect(try catalog.sourceIDs(ofSongIDs: [String](), inScope: .visible).isEmpty)
        }
    }
}
