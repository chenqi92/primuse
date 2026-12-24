import Foundation
import Testing
@testable import PrimuseKit

/// 系统搜索收录什么：选歌与整首歌读出来再选的结果相同，流式过的专辑、艺人与分页取的是同一批。
@Suite("Library catalog system search", .serialized)
struct LibraryCatalogSystemSearchTests {
    private static func makeCatalog(seed: UInt64, disabled: Set<String>) throws -> TemporaryCatalog {
        let temporary = try TemporaryCatalog()
        var rng = CatalogTestRandom(seed: seed)
        var songs = (0..<400).map { CatalogSongFactory.randomSong(&rng, index: $0, exotic: false) }
        // 一批扫进来的歌加入时间相同。
        for index in songs.indices { songs[index].dateAdded = Date(timeIntervalSinceReferenceDate: Double(index / 9) * 60) }
        try temporary.catalog.apply(upserts: songs)
        for sourceID in disabled.sorted() { try temporary.catalog.setSourceEnabled(false, sourceID: sourceID) }
        return temporary
    }

    @Test("Songs: priority first, then the newest, ties by id", arguments: [Set<String>(), ["src-nas", "src-webdav"]])
    func selection(disabled: Set<String>) throws {
        let temporary = try Self.makeCatalog(seed: 11, disabled: disabled)
        let catalog = temporary.catalog
        let visible = try catalog.songs(rowids: catalog.songRowList(order: .title, scope: .visible).rowids)
        #expect(visible.count > 60)
        #expect(disabled.isEmpty || visible.count < 400)
        let hidden = try catalog.songs(rowids: catalog.songRowList(order: .title, scope: .everything).rowids)
            .map(\.id).filter { id in !visible.contains { $0.id == id } }
        let priority = [visible[7].id, "missing", visible[3].id, visible[7].id] + hidden.prefix(2) + [visible[40].id]
        for limit in [0, 2, 3, 4, 25, 50, visible.count, 10_000] {
            let chosen = [visible[7], visible[3], visible[40]].prefix(limit)
            let rest = visible.filter { song in !chosen.contains { $0.id == song.id } }.sorted {
                $0.dateAdded != $1.dateAdded ? $0.dateAdded > $1.dateAdded : $0.id < $1.id
            }
            let expected = chosen + rest.prefix(max(0, limit - chosen.count))
            let actual = try catalog.searchSelection(prioritySongIDs: priority, limit: limit)
            #expect(actual.songs.map(\.id) == expected.map(\.id), "limit \(limit)")
            #expect(actual.songs.map(\.title) == expected.map(\.title))
            #expect(actual.songs.map(\.albumID) == expected.map(\.albumID))
            #expect(actual.songs.map(\.isPlayable) == expected.map(\.isPlayable))
            #expect(actual.priorityCount == chosen.count)
            #expect(actual.visibleCount == visible.count)
            // 同一时刻的多拿几首就排一次，结果不变。
            let trimmed = try catalog.searchSelection(prioritySongIDs: priority, limit: limit, spareTies: 0)
            #expect(trimmed.songs == actual.songs, "limit \(limit)")
        }
    }

    @Test("A whole library added at the same moment is chosen by id", arguments: [0, 3, 1_000])
    func sameMoment(spareTies: Int) throws {
        let temporary = try TemporaryCatalog()
        let songs = (0..<LibraryScale.importBatchSize * 2 + 50).map { index in
            Song(id: String(format: "same-%05d", (index * 7_919) % 10_007), title: "t", duration: 100, fileFormat: .flac,
                 filePath: "\(index).flac", sourceID: "src", dateAdded: Date(timeIntervalSinceReferenceDate: 60))
        }
        try temporary.catalog.apply(upserts: songs)
        let actual = try temporary.catalog.searchSelection(prioritySongIDs: [songs[9].id], limit: 40, spareTies: spareTies)
        let expected = [songs[9].id] + songs.map(\.id).filter { $0 != songs[9].id }.sorted().prefix(39)
        #expect(actual.songs.map(\.id) == expected)
    }

    @Test("Albums and artists are the visible ones", arguments: [Set<String>(), ["src-nas", "src-webdav"]])
    func groups(disabled: Set<String>) throws {
        let temporary = try Self.makeCatalog(seed: 23, disabled: disabled)
        let catalog = temporary.catalog
        let albums = try catalog.albums(keys: catalog.albumKeys(visibleOnly: true).keys, visibleCounts: true)
        let artists = try catalog.artists(keys: catalog.artistKeys(visibleOnly: true).keys, visibleCounts: true)
        #expect(albums.count > 20 && artists.count > 5)
        try catalog.readingOneVersion { read in
            #expect(try !read.isRegrouping())
            var seenAlbums: [String: [String]] = [:]
            try read.forEachVisibleAlbum { album in
                let count = try read.visibleSongCount(of: album)
                seenAlbums[album.id] = [album.title, album.artistName, "\(count)"]
            }
            #expect(seenAlbums == Dictionary(uniqueKeysWithValues: albums.map { ($0.id, [$0.title, $0.artistName ?? "", "\($0.songCount)"]) }))
            var seenArtists: [String: String] = [:]
            try read.forEachVisibleArtist { seenArtists[$0] = $1 }
            #expect(seenArtists == Dictionary(uniqueKeysWithValues: artists.map { ($0.id, $0.name) }))
        }
    }

    @Test("A half-finished regroup or import is reported")
    func regrouping() throws {
        let temporary = try Self.makeCatalog(seed: 5, disabled: [])
        let catalog = temporary.catalog
        func isRegrouping() throws -> Bool { try catalog.readingOneVersion { try $0.isRegrouping() }.value }
        for (key, value) in [(LibraryCatalog.MetaKey.groupingRebuildPhase, "albums"), (LibraryCatalog.MetaKey.importState, "running")] {
            #expect(try !isRegrouping())
            try catalog.pool.write { try LibraryCatalog.setMeta(key, value, in: $0) }
            #expect(try isRegrouping())
            try catalog.pool.write { try $0.execute(sql: "DELETE FROM catalogMeta WHERE key = ?", arguments: [key]) }
        }
    }
}
