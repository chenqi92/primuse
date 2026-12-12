import Foundation
import Testing
@testable import PrimuseKit

/// U11:挑内容用的清单(CarPlay 编辑器的候选与预览、收藏编辑页的候选)与内存里那几份数组排出来的相同 ——
/// 可见歌曲按资料库歌曲页「按标题」的先后(`SongListSnapshotBuilder` 的 `.title`);可见专辑(专辑墙的先后)、
/// 可见艺人(艺人列表的先后)按 `localizedStandardCompare` 稳定地排;按标题筛与逐个看标题相同;
/// 按 id 找键、按第一署名取歌与物化出来的对得上。
/// 随机曲库,加上只差大小写、全半角、数字位数的标题,有停用的源与没有停用的源两种。
@Suite("Library catalog picker lists")
struct LibraryCatalogPickerListsTests {
    private static func makeCatalog(seed: UInt64, disabled: Set<String>) throws -> TemporaryCatalog {
        let temporary = try LibraryCatalogBrowseOrderTests.makeCatalog(seed: seed, count: 400, disabled: disabled)
        var extra: [Song] = []
        for (offset, title) in ["Apple", "apple", "Track 2", "Track 10", "ｔｒａｃｋ 2", "Ápple", "", "Zebra", "zebra"].enumerated() {
            var song = Song(
                id: "tie-\(seed)-\(offset)", title: title, albumTitle: title.isEmpty ? nil : title,
                artistName: offset.isMultiple(of: 2) ? "Ada" : "ada", fileFormat: .flac,
                filePath: "/Music/Ties/\(offset).flac", sourceID: offset < 5 ? "src-smb" : "src-nas"
            )
            song.dateAdded = Date(timeIntervalSince1970: 1_700_000_000 + Double(offset))
            extra.append(song)
        }
        try temporary.catalog.apply(upserts: extra)
        return temporary
    }

    private static func visibleSongs(_ catalog: LibraryCatalog) throws -> [(rowid: Int32, song: Song)] {
        let rowids = try catalog.rowList(.visible).rowids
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

    private static func standardOrder(_ lhs: String, _ rhs: String) -> Bool {
        lhs.localizedStandardCompare(rhs) == .orderedAscending
    }

    @Test("Songs in the song page's title order; albums and artists in localizedStandardCompare order", arguments: [UInt64(3), 19])
    func standardOrders(seed: UInt64) throws {
        for disabled in [Set<String>(), ["src-webdav"]] {
            let temporary = try Self.makeCatalog(seed: seed, disabled: disabled)
            let catalog = temporary.catalog
            let context = "seed \(seed) disabled \(disabled.sorted())"

            let songs = try Self.visibleSongs(catalog)
            #expect(songs.count > 100, "\(context): the fixture needs songs")
            let rowidByID = Dictionary(songs.map { ($0.song.id, $0.rowid) }, uniquingKeysWith: { first, _ in first })
            let expectedSongs = SongListSnapshotBuilder.build(songs: songs.map(\.song), order: .title).orderedSongIDs
                .compactMap { rowidByID[$0] }
            #expect(expectedSongs.count == songs.count, "\(context): every visible song once")
            let songKeys = try catalog.songKeysByTitle()
            #expect(Array(songKeys.keys) == expectedSongs, "\(context): songs")
            #expect(Array(try catalog.songKeysByTitle(limit: 60).keys) == Array(expectedSongs.prefix(60)), "\(context): first 60 songs")
            #expect(try catalog.songKeysByTitle(limit: 0).keys.isEmpty, "\(context): no songs asked")

            let albumKeys = try catalog.albumKeys(visibleOnly: true).keys
            let albums = try catalog.albums(keys: albumKeys, visibleCounts: true)
            let expectedAlbums = zip(albumKeys, albums).sorted { Self.standardOrder($0.1.title, $1.1.title) }.map(\.0)
            #expect(Array(try catalog.albumKeysByStandardTitle().keys) == expectedAlbums, "\(context): albums")
            #expect(Array(try catalog.albumKeysByStandardTitle(limit: 60).keys) == Array(expectedAlbums.prefix(60)), "\(context): first 60 albums")

            let artistKeys = try catalog.artistKeys(visibleOnly: true).keys
            let artists = try catalog.artists(keys: artistKeys, visibleCounts: true)
            let expectedArtists = zip(artistKeys, artists).sorted { Self.standardOrder($0.1.name, $1.1.name) }.map(\.0)
            #expect(Array(try catalog.artistKeysByStandardName().keys) == expectedArtists, "\(context): artists")
            #expect(Array(try catalog.artistKeysByStandardName(limit: 60).keys) == Array(expectedArtists.prefix(60)), "\(context): first 60 artists")

            // 按标题筛:与逐个看物化出来的标题相同,先后不变。
            for query in ["apple", "track 2", "a", "zz-none", "ｔ", ""] {
                let matches: (String) -> Bool = { query.isEmpty || $0.localizedStandardContains(query) }
                let titleByRowid = Dictionary(songs.map { ($0.rowid, $0.song.title) }, uniquingKeysWith: { first, _ in first })
                #expect(
                    Array(try catalog.songRowids(songKeys.keys, whereTitle: matches))
                        == songKeys.keys.filter { matches(titleByRowid[$0] ?? "") },
                    "\(context): songs matching '\(query)'"
                )
                let titleByKey = Dictionary(zip(albumKeys, albums.map(\.title)), uniquingKeysWith: { first, _ in first })
                #expect(
                    Array(try catalog.albumKeys(albumKeys, whereTitle: matches)) == albumKeys.filter { matches(titleByKey[$0] ?? "") },
                    "\(context): albums matching '\(query)'"
                )
            }

            // 按 id 找键;按第一署名取歌(库内顺序,至多 limit 首)。
            let someAlbums = Array(zip(albumKeys, albums).prefix(7))
            #expect(try catalog.albumKeys(forIDs: someAlbums.map(\.1.id) + ["no-such-album"]) == Set(someAlbums.map(\.0)), "\(context): album keys")
            let someArtists = Array(zip(artistKeys, artists).prefix(7))
            #expect(try catalog.artistKeys(forIDs: someArtists.map(\.1.id) + ["no-such-artist"]) == Set(someArtists.map(\.0)), "\(context): artist keys")
            for artist in artists.prefix(12) {
                let expected = songs.filter { $0.song.artistID == artist.id }.map(\.rowid)
                for limit in [1, 3, 60] {
                    #expect(
                        Array(try catalog.visibleSongRowids(artistID: artist.id, limit: limit)) == Array(expected.prefix(limit)),
                        "\(context): songs of \(artist.name) limit \(limit)"
                    )
                }
            }
            #expect(try catalog.visibleSongRowids(artistID: "no-such-artist", limit: 60).isEmpty)
        }
    }
}
