import Foundation
import Testing
@testable import PrimuseKit

/// 专辑推荐的候选专辑表:在曲库目录上逐首建,与把同一份歌按库内顺序交给数组入口建的相同。
@Suite("Album candidates over the library catalog")
struct AlbumCandidateCatalogTests {
    @Test("Streaming the catalog builds the same candidate index", arguments: [1, 2, 3] as [UInt64])
    func catalogMatchesArrays(seed: UInt64) throws {
        var random = CatalogTestRandom(seed: seed)
        let catalog = try TemporaryCatalog()
        var songs: [Song] = []
        for index in 0..<360 {
            let album = random.chance(92) ? "Album \(random.int(0...40))" : nil
            let artist = random.pick(["Ada", "Ben", "陈试声", "Carla", "Duo、Trio", "  ", ""])
            var song = Song(
                id: "album-candidate-\(seed)-\(index)",
                title: "Song \(index)",
                albumID: album.map { "id-\($0)" },
                albumTitle: random.chance(95) ? album : "  ",
                artistName: artist,
                albumArtistName: random.chance(25) ? "Various Artists" : nil,
                trackNumber: random.int(1...12),
                duration: random.chance(5) ? 0 : Double(random.int(60...500)),
                fileFormat: random.chance(50) ? .flac : .mp3,
                filePath: random.chance(8) ? "" : "/Music/\(album ?? "x")/\(index).flac",
                sourceID: "src",
                genre: random.pick(["Jazz", "Rock", "Pop", "Classical", "电子", nil]),
                year: random.chance(80) ? random.int(1970...2026) : nil,
                coverArtFileName: random.chance(50) ? "cover.jpg" : nil
            )
            if random.chance(5) { song.cueSheetPath = "/Music/\(album ?? "x")/image.cue" }
            song.dateAdded = Date(timeIntervalSince1970: 1_700_000_000 + Double(random.int(0...10_000_000)))
            songs.append(song)
        }
        try catalog.catalog.apply(upserts: songs)
        var music: [Song] = []
        try catalog.catalog.forEachSong(.visibleMusic) { _, song in
            music.append(song)
            return true
        }
        let fromCatalog = try #require(try AlbumCandidateIndex.build(
            catalog: catalog.catalog, scope: .visibleMusic, libraryGeneration: 5
        ))
        let fromArray = try #require(AlbumCandidateIndex.build(librarySongs: music, libraryGeneration: 5))
        #expect(fromCatalog.candidates == fromArray.candidates)
        #expect(fromCatalog.libraryGeneration == 5)
        #expect(fromCatalog.candidates.count > 5)
        #expect(try AlbumCandidateIndex.build(
            catalog: catalog.catalog, scope: .visibleMusic, libraryGeneration: 5, isCancelled: { true }
        ) == nil)
    }

    @Test("Stopped between two batches and gone on with, the candidates are the same and each song is read once")
    func indexGoesOnWhereItStopped() throws {
        let temporary = try TemporaryCatalog()
        let artists = ["Ada", "Ben", "陈试声"]
        let songs = (0..<2_600).map { index -> Song in
            // 每张专辑的歌散在前后几批里。
            let album = index % 130
            return Song(
                id: "meadow-\(index)", title: "Song \(index)", albumID: "id-\(album)", albumTitle: "Album \(album)",
                artistName: artists[album % 3], trackNumber: index / 130 + 1, duration: 200, fileFormat: .flac,
                filePath: "/Music/\(album)/\(index).flac", sourceID: "src", genre: album % 2 == 0 ? "Jazz" : "Rock",
                dateAdded: Date(timeIntervalSince1970: 1_700_000_000 + Double(index))
            )
        }
        try temporary.catalog.apply(upserts: songs)
        let whole = try #require(try AlbumCandidateIndex.build(catalog: temporary.catalog, scope: .visibleMusic, libraryGeneration: 5))
        let walk = AlbumCandidateIndex.walk(scope: .visibleMusic, libraryGeneration: 5)
        var stops = 0
        var resumed: AlbumCandidateIndex?
        while resumed == nil, stops < 20 {
            stops += 1
            var asked = 0
            resumed = try walk.advance(in: temporary.catalog) {
                asked += 1
                return asked > 1
            }
        }
        #expect(stops >= 3)
        #expect(walk.rowsRead == songs.count)
        #expect(resumed?.candidates == whole.candidates)
        #expect(whole.candidates.count > 5)
    }

    @Test("Saved candidate index round-trips from disk and invalidates on catalog revision or source changes")
    func savedCandidateIndexRoundTripAndInvalidation() throws {
        let temporary = try TemporaryCatalog()
        let songs = (0..<24).map { index in
            Song(
                id: "cached-\(index)", title: "Track \(index)", albumID: "alb-\(index / 6)",
                albumTitle: "Album \(index / 6)", artistName: "Artist \(index / 6)",
                trackNumber: index % 6 + 1, duration: 180, fileFormat: .flac,
                filePath: "/Music/\(index).flac", sourceID: "src-a", genre: "Jazz",
                year: 2020,
                dateAdded: Date(timeIntervalSince1970: 1_710_000_000 + Double(index)),
                coverArtFileName: "c.jpg"
            )
        }
        try temporary.catalog.apply(upserts: songs)
        let revision = try temporary.catalog.revision()
        let built = try #require(try AlbumCandidateIndex.build(
            catalog: temporary.catalog, scope: .visibleMusic, libraryGeneration: 9
        ))
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("SavedAlbumCandidates-\(UUID().uuidString).plist")
        defer { try? FileManager.default.removeItem(at: url) }

        let builtAt = Date(timeIntervalSince1970: 1_720_000_000)
        SavedAlbumCandidateIndex.save(
            index: built,
            catalogRevision: revision,
            disabledSourceIDs: ["disabled-1"],
            builtAt: builtAt,
            to: url
        )

        let loaded = try #require(SavedAlbumCandidateIndex.load(
            from: url,
            catalogRevision: revision,
            disabledSourceIDs: ["disabled-1"],
            libraryGeneration: 42
        ))
        #expect(loaded.index.candidates == built.candidates)
        #expect(loaded.index.libraryGeneration == 42)
        #expect(loaded.builtAt == builtAt)

        #expect(SavedAlbumCandidateIndex.load(
            from: url, catalogRevision: revision + 1, disabledSourceIDs: ["disabled-1"], libraryGeneration: 42
        ) == nil)
        #expect(SavedAlbumCandidateIndex.load(
            from: url, catalogRevision: revision, disabledSourceIDs: [], libraryGeneration: 42
        ) == nil)
    }
}
