import Foundation
import GRDB
import Testing
@testable import PrimuseKit

/// 曲库目录里的专辑版本(#35):同名同艺人、版本不同的分成几张,版本只差大小写与空白的仍是一张,
/// 没有版本的专辑与原来逐字节相同;上一版建的目录打开时补上专辑版本列,照常读。
@Suite("Library catalog album versions", .serialized)
struct LibraryCatalogAlbumVersionTests {
    static let unknownArtist = "Unknown Artist"

    static func song(_ id: String, album: String = "纸船夜航", artist: String = "王试宏", version: String? = nil,
                     path: String? = nil, track: Int? = nil) -> Song {
        var song = Song(id: id, title: "t\(id)", albumTitle: album, artistName: artist, albumArtistName: artist,
                        trackNumber: track, duration: 200, fileFormat: .flac,
                        filePath: path ?? "Music/\(album)/\(id).flac", sourceID: "nas")
        song.albumVersion = version
        LibraryGroupingReference.fillDerivedIDs(&song, unknownArtist: unknownArtist)
        return song
    }

    static func albums(_ catalog: LibraryCatalog) throws -> [Album] {
        try catalog.albums(keys: try catalog.albumKeys(visibleOnly: false).keys, visibleCounts: false)
    }

    static func summary(_ catalog: LibraryCatalog) throws -> [String] {
        try albums(catalog)
            .map { "\($0.title)|\($0.version ?? "-")|\($0.songCount)" }
            .sorted()
    }

    @Test("Artist short releases read visible type tags by effective album and preserve same-name versions")
    func shortReleasesByVersion() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        var single = Self.song("a", album: "Harbor - EP")
        single.contentMetadata = SongContentMetadata(releaseType: "Single; Live")
        var ep = Self.song("b", album: "Harbor - EP", version: "Studio")
        ep.contentMetadata?.releaseType = "EP"
        var hidden = Self.song("c", album: "Harbor - EP")
        hidden.sourceID = "cloud"
        hidden.contentMetadata = SongContentMetadata(releaseType: "EP")
        let byTitle = Self.song("d", album: "Wind - Single")
        try catalog.apply(upserts: [single, ep, hidden, byTitle])
        try catalog.setSourceEnabled(false, sourceID: "cloud")
        let revision = try catalog.groupingGeneration()
        let identifiers = try [ep, single, byTitle].map { song in try #require(song.albumID) }
        let albums = try catalog.albums(visibleIDs: identifiers)
        #expect(albums.map(\.id) == identifiers)
        let selection = try catalog.artistShortReleases(albums)
        #expect(selection.filters == [.all, .single, .ep])
        #expect(selection.albums(albums, showing: .single).map(\.id) == Array(identifiers.dropFirst()))
        #expect(selection.albums(albums, showing: .ep).map(\.id) == [identifiers[0]])
        #expect(try catalog.groupingGeneration() == revision)
        #expect(try catalog.albums(visibleIDs: identifiers) == albums)
    }

    @Test("Same title and album artist: one album per version; case and whitespace variants stay together")
    func versionsSplitAlbums() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        try catalog.setGroupingConfiguration(LibraryGroupingConfiguration(unknownArtist: Self.unknownArtist))
        let songs = [
            Self.song("a1", track: 1), Self.song("a2", track: 2),
            Self.song("b1", version: "豪华版", path: "Music/纸船夜航 豪华版/b1.flac"),
            Self.song("b2", version: "  豪华版 ", path: "Music/纸船夜航 豪华版/b2.flac"),
            Self.song("c1", version: "Vinyl", path: "Music/LP/c1.flac"),
            Self.song("c2", version: "VINYL", path: "Music/LP/c2.flac"),
            Self.song("c3", version: "vinyl ", path: "Music/LP/c3.flac"),
        ]
        // 一首一首写:增量维护。
        for song in songs { try catalog.apply(upserts: [song]) }
        let expected = ["纸船夜航|-|2", "纸船夜航|Vinyl|3", "纸船夜航|豪华版|2"]
        #expect(try Self.summary(catalog) == expected)

        // 每首歌入库时填的专辑 id 就是目录里它那张专辑的 id,专辑的歌数与这些 id 数得一样。
        let albumsByID = Dictionary(uniqueKeysWithValues: try Self.albums(catalog).map { ($0.id, $0) })
        var counted: [String: Int] = [:]
        for song in songs {
            let album = try #require(song.albumID.flatMap { albumsByID[$0] }, "\(song.id)")
            #expect(AlbumVersionPolicy.groupingKey(album.version) == AlbumVersionPolicy.groupingKey(song.albumVersion))
            counted[album.id, default: 0] += 1
        }
        #expect(counted == albumsByID.mapValues(\.songCount))

        // 整库重建:结果不变。
        try catalog.rebuildGrouping()
        #expect(try Self.summary(catalog) == expected)

        // 后来读到了版本:这首从普通版挪到豪华版;再去掉版本,又回来。
        try catalog.apply(upserts: [Self.song("a2", version: "豪华版", track: 2)])
        #expect(try Self.summary(catalog) == ["纸船夜航|-|1", "纸船夜航|Vinyl|3", "纸船夜航|豪华版|3"])
        try catalog.apply(upserts: [Self.song("a2", track: 2)])
        #expect(try Self.summary(catalog) == expected)
    }

    @Test("Albums without a version keep the ids and rows they had before versions existed")
    func noVersionUnchanged() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        try catalog.setGroupingConfiguration(LibraryGroupingConfiguration(unknownArtist: Self.unknownArtist))
        let songs = [Self.song("1"), Self.song("2", album: "Hits", artist: "Artist"), Self.song("3", album: "Hits", artist: "Artist")]
        try catalog.apply(upserts: songs)
        let albums = try Self.albums(catalog)
        #expect(Set(albums.map(\.id)) == [
            LibraryGroupingReference.hashID("王试宏:纸船夜航"), LibraryGroupingReference.hashID("Artist:Hits"),
        ])
        #expect(albums.allSatisfy { $0.version == nil && $0.displayTitle == $0.title })
        #expect(songs.map(\.albumID) == [
            LibraryGroupingReference.hashID("王试宏:纸船夜航"), LibraryGroupingReference.hashID("Artist:Hits"),
            LibraryGroupingReference.hashID("Artist:Hits"),
        ])
    }

    @Test("A song with a version round-trips through its catalog row, with and without other content")
    func rowRoundTrip() throws {
        let temporary = try TemporaryCatalog()
        var withComment = Self.song("x", version: "Deluxe")
        withComment.comment = "note"
        withComment.contentMetadata?.releaseType = "album"
        let versionOnly = Self.song("y", version: "限定盤")
        let none = Self.song("z")
        try temporary.catalog.apply(upserts: [withComment, versionOnly, none])
        #expect(try temporary.catalog.song(id: "x") == withComment)
        #expect(try temporary.catalog.song(id: "y") == versionOnly)
        #expect(try temporary.catalog.song(id: "y")?.albumVersion == "限定盤")
        #expect(try temporary.catalog.song(id: "z")?.contentMetadata == nil)
    }

    @Test("A catalog from the previous build gets the album version column at open, outside the migrator; old rows read")
    func migratesFromV4() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("catalog-v4-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("library-catalog.sqlite").path
        let configuration = LibraryGroupingConfiguration(unknownArtist: Self.unknownArtist)
        let oldSongs = [Self.song("1", track: 1), Self.song("2", track: 2)]
        do {
            let catalog = try LibraryCatalog(path: path)
            try catalog.setGroupingConfiguration(configuration)
            try catalog.apply(upserts: oldSongs)
            catalog.close()
        }
        // 退回上一版的样子:没有 `album.version`。
        do {
            let queue = try DatabaseQueue(path: path)
            try queue.write { db in
                try db.execute(sql: "ALTER TABLE album DROP COLUMN version")
            }
            let columns = try queue.read { db in try db.columns(in: "album").map(\.name) }
            #expect(!columns.contains("version"))
            try queue.close()
        }

        let catalog = try LibraryCatalog(path: path)
        defer { catalog.close() }
        try catalog.setGroupingConfiguration(configuration)
        let columns = try catalog.pool.read { db in try db.columns(in: "album").map(\.name) }
        #expect(columns.contains("version"))
        // 迁移器没有登记新的迁移,版本号不变:旧版打开这个文件时没有它不认识的迁移记录。
        let migrations = try catalog.pool.read { db in try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations") }
        #expect(Set(migrations) == [
            "catalog-v1", "catalog-v2-album-source-artists", "catalog-v3-maintenance", "catalog-v4-release-categories",
        ])
        let schemaVersion = try catalog.pool.read { db in try LibraryCatalog.metaValue("schemaVersion", in: db) }
        #expect(schemaVersion == String(LibraryCatalogSchema.schemaVersion))
        #expect(try catalog.groupingNeedsRebuild == false)
        #expect(try Self.summary(catalog) == ["纸船夜航|-|2"])
        #expect(try catalog.song(id: "1") == oldSongs[0])

        try catalog.apply(upserts: [Self.song("3", version: "豪华版", track: 1)])
        #expect(try Self.summary(catalog) == ["纸船夜航|-|2", "纸船夜航|豪华版|1"])
    }
}
