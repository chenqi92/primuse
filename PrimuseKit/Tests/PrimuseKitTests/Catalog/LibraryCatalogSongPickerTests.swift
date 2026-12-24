import Foundation
import Testing
@testable import PrimuseKit

/// 往歌单里加歌时点开专辑、艺人、歌单挑歌:列出来的歌与各自页面上的先后相同,只留范围内的(类别、单个源、启用着);
/// 一个源上的专辑、艺人与整库那两份逐个挑过的相同;「全选」拿到的每一行是哪首、在哪个源上不会错位。
@Suite("Library catalog song picker")
struct LibraryCatalogSongPickerTests {
    private static let source = "src-nas"

    private static func scopes() -> [LibrarySongScope] {
        [.visibleMusic, LibrarySongScope(kinds: [.music], sourceID: source)]
    }

    private static func makeCatalog(seed: UInt64, disabled: Set<String> = []) throws -> TemporaryCatalog {
        try LibraryCatalogBrowseOrderTests.makeCatalog(seed: seed, count: 500, disabled: disabled)
    }

    private static func ids(_ catalog: LibraryCatalog, _ rowids: some Collection<Int32>) throws -> [String] {
        try catalog.songs(rowids: rowids).map(\.id)
    }

    @Test("Albums and artists list the page's songs that are inside the scope", arguments: [UInt64(3), 21])
    func groupRows(seed: UInt64) throws {
        for disabled in [Set<String>(), ["src-webdav"]] {
            let temporary = try Self.makeCatalog(seed: seed, disabled: disabled)
            let catalog = temporary.catalog
            let albums = try catalog.albums(keys: catalog.albumKeys(visibleOnly: true).keys)
            let artists = try catalog.artists(keys: catalog.artistKeys(visibleOnly: true).keys)
            #expect(albums.count > 20 && artists.count > 5, "seed \(seed): the fixture needs albums and artists")
            for scope in Self.scopes() {
                let inScope = Set(try catalog.rowList(scope).rowids)
                #expect(!inScope.isEmpty)
                for album in albums {
                    let expected: [Int32] = try catalog.albumSongRowList(albumID: album.id).rowids.filter { inScope.contains($0) }
                    let listed = Array(try catalog.songPickerRowList(.album(album.id), scope: scope).rowids)
                    #expect(listed == expected, "seed \(seed) disabled \(disabled): \(album.title)")
                }
                for artist in artists {
                    let expected: [Int32] = try catalog.artistSongRowList(artistID: artist.id).rowids.filter { inScope.contains($0) }
                    let listed = Array(try catalog.songPickerRowList(.artist(artist.id), scope: scope).rowids)
                    #expect(listed == expected, "seed \(seed) disabled \(disabled): \(artist.name)")
                }
            }
            try catalog.setSourceEnabled(false, sourceID: Self.source)
            let serverScope = LibrarySongScope(kinds: [.music], sourceID: Self.source)
            for album in albums { #expect(try catalog.songPickerRowList(.album(album.id), scope: serverScope).isEmpty) }
            for artist in artists { #expect(try catalog.songPickerRowList(.artist(artist.id), scope: serverScope).isEmpty) }
            #expect(try catalog.albumKeys(withMusicFrom: Self.source).keys.isEmpty)
            #expect(try catalog.artistKeys(withMusicFrom: Self.source).keys.isEmpty)
        }
    }

    @Test("Albums and artists with music from one source keep the order of the whole library", arguments: [UInt64(3), 21])
    func keysOfOneSource(seed: UInt64) throws {
        for disabled in [Set<String>(), ["src-webdav"]] {
            let temporary = try Self.makeCatalog(seed: seed, disabled: disabled)
            let catalog = temporary.catalog
            let scope = LibrarySongScope(kinds: [.music], sourceID: Self.source)
            var albums: [Int32] = []
            for key in try catalog.albumKeys(visibleOnly: true).keys {
                let album = try #require(try catalog.albums(keys: [key]).first)
                let songs = try catalog.songPickerRowList(.album(album.id), scope: scope)
                if !songs.isEmpty { albums.append(key) }
            }
            var artists: [Int32] = []
            for key in try catalog.artistKeys(visibleOnly: true).keys {
                let artist = try #require(try catalog.artists(keys: [key]).first)
                let songs = try catalog.songPickerRowList(.artist(artist.id), scope: scope)
                if !songs.isEmpty { artists.append(key) }
            }
            #expect(!albums.isEmpty && !artists.isEmpty)
            #expect(Array(try catalog.albumKeys(withMusicFrom: Self.source).keys) == albums)
            #expect(Array(try catalog.artistKeys(withMusicFrom: Self.source).keys) == artists)
            #expect(try catalog.albumKeys(withMusicFrom: "no-such-source").keys.isEmpty)
        }
    }

    @Test("Playlist members become rows in the given order, without repeats or songs outside the scope", arguments: [UInt64(8), 34])
    func memberRows(seed: UInt64) throws {
        let temporary = try Self.makeCatalog(seed: seed, disabled: ["src-webdav"])
        let catalog = temporary.catalog
        var rng = CatalogTestRandom(seed: seed)
        var asked = try Self.ids(catalog, catalog.rowList(.everything).rowids).sorted()
        asked = asked.map { (rng.next(), $0) }.sorted { $0.0 < $1.0 }.map(\.1)
        asked += ["no-such-song"] + asked.prefix(9)
        for scope in Self.scopes() {
            let valid = try catalog.songIDs(asked, inScope: scope)
            #expect(!valid.isEmpty && valid.count < asked.count)
            var seen = Set<String>()
            let expected = asked.filter { valid.contains($0) && seen.insert($0).inserted }
            let rows = try catalog.songPickerRows(forIDs: asked, inScope: scope)
            #expect(try Self.ids(catalog, rows) == expected)
            #expect(try catalog.songPickerRowList(.rows(rows), scope: scope).rowids == rows)

            // 删掉的、停用的源上的,重查时就不再列。
            let gone = try #require(expected.first)
            try catalog.apply(upserts: [], deletingIDs: [gone])
            let left = try catalog.songIDs(expected, inScope: scope)
            #expect(!left.contains(gone))
            let listed = try Self.ids(catalog, catalog.songPickerRowList(.rows(rows), scope: scope).rowids)
            #expect(listed == expected.filter { left.contains($0) })
        }
        struct Stopped: Error {}
        #expect(throws: Stopped.self) {
            _ = try catalog.songPickerRows(forIDs: asked, inScope: .visibleMusic, check: { throw Stopped() })
        }
    }

    @Test("More members than one batch are resolved and picked in order")
    func manyMembers() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        let count = LibraryScale.maxMaterializedRows + 300
        try catalog.apply(upserts: (0..<count).map { index in
            Song(id: "s-\(index)", title: "Lantern \(index)", artistName: "Mock Harbor", fileFormat: .flac,
                 filePath: "/songs/\(index).flac", sourceID: index.isMultiple(of: 3) ? "cloud" : "files")
        })
        let asked = (0..<count).reversed().map { "s-\($0)" }
        let rows = try catalog.songPickerRows(forIDs: asked, inScope: .visibleMusic)
        #expect(rows.count == count)
        #expect(try catalog.songPickerRowList(.rows(rows), scope: .visibleMusic).rowids == rows)

        let picks = try catalog.songPicks(rowids: rows)
        #expect(picks.map(\.id) == asked)
        #expect(picks.allSatisfy { pick in
            pick.sourceID == (Int(pick.id.dropFirst(2))!.isMultiple(of: 3) ? "cloud" : "files")
        })
        let missing = (rows.max() ?? 0) + 10
        let some = try catalog.songPicks(rowids: [missing, rows[1], rows[0]])
        #expect(some.map(\.id) == [asked[1], asked[0]])
    }

    @Test("Finding inside a group matches the whole-table search", arguments: [UInt64(8), 34])
    func findInGroup(seed: UInt64) throws {
        let temporary = try Self.makeCatalog(seed: seed)
        let catalog = temporary.catalog
        let everything = try catalog.rowList(.visibleMusic)
        let group = LibraryRowList(rowids: ContiguousArray(everything.rowids.reversed().prefix(200)), revision: everything.revision)
        var hits = 0
        for text in ["love", "moon night", "testora", "陈", "zz-none"] {
            let query = try #require(LibraryFindPolicy.query(text))
            let found = try catalog.songPickerRowList(group, matching: query).rowids
            let expected = try catalog.songRowList(group, matching: query).rowids
            #expect(found == expected, "'\(text)'")
            hits += found.count
        }
        #expect(hits > 0)
    }
}
