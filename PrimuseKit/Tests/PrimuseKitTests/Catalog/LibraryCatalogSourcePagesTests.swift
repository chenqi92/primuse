import Foundation
import Testing
@testable import PrimuseKit

/// U10:音乐源概览页的专辑数、艺人数,与对这个源的可见歌曲数不同 `albumID`、`artistID` 的结果相同
/// (随机曲库,含停用的源、没有专辑或艺人 id 的歌、不存在的源)。
@Suite("Library catalog source pages")
struct LibraryCatalogSourcePagesTests {
    @Test("Album and artist counts of a source match the visible songs", arguments: [UInt64(8), 31])
    func sourceAlbumAndArtistCounts(seed: UInt64) throws {
        let disabled: Set<String> = ["src-webdav"]
        let temporary = try LibraryCatalogBrowseOrderTests.makeCatalog(seed: seed, count: 500, disabled: disabled)
        let catalog = temporary.catalog
        var sawSongs = false
        for sourceID in ["src-smb", "src-nas", "primuse.appleMusic.system", "src-サーバ", "src-webdav", "no-such-source"] {
            let rows = try catalog.rowList(LibrarySongScope(sourceID: sourceID)).rowids
            var songs: [Song] = []
            var start = 0
            while start < rows.count {
                let end = min(rows.count, start + LibraryScale.maxMaterializedRows)
                songs += try catalog.songs(rowids: Array(rows[start..<end]))
                start = end
            }
            sawSongs = sawSongs || !songs.isEmpty
            let counts = try catalog.sourceAlbumAndArtistCounts(sourceID: sourceID)
            #expect(counts.albums == Set(songs.compactMap(\.albumID)).count, "seed \(seed) \(sourceID): albums")
            #expect(counts.artists == Set(songs.compactMap(\.artistID)).count, "seed \(seed) \(sourceID): artists")
            if disabled.contains(sourceID) || sourceID == "no-such-source" {
                #expect(counts.albums == 0 && counts.artists == 0, "seed \(seed) \(sourceID): nothing visible")
            }
        }
        #expect(sawSongs)
    }
}
