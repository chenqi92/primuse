import Foundation
import Testing
@testable import PrimuseKit

@Suite("Library catalog fast literal search")
struct LibraryCatalogFastSearchTests {
    @Test("Name pages, artist-only results and literal search share visible album credits")
    func albumArtistSearch() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        func song(_ id: String, artist: String, credit: String, source: String = "A", names: [String]? = nil) -> Song {
            Song(id: id, title: "Track \(id)", albumTitle: "Album \(id)", artistName: artist,
                 albumArtistName: credit, fileFormat: .flac, filePath: "/\(id)/one.flac",
                 sourceID: source, sourceAlbumArtistNames: names)
        }
        let credits = [
            song("1", artist: "林俊杰", credit: "JJ Lin"),
            song("2", artist: "林俊杰", credit: "JJ Lin • Trio 100%", names: ["JJ Lin", "Trio 100%"]),
            song("3", artist: "林俊杰", credit: "林俊杰"),
            song("4", artist: "JJ Liner", credit: "JJ Liner"),
            song("5", artist: "JJ Lin", credit: "Hidden", source: "B"),
        ]
        try catalog.apply(upserts: credits)
        try catalog.setSourceEnabled(false, sourceID: "B")
        var ref: Int64 = 0
        var names: [String] = []
        for _ in 0...credits.count {
            let rows = try catalog.searchArtistNames(after: ref, limit: 1)
            guard let row = rows.first else { break }
            #expect(rows.count == 1 && row.reference > ref)
            ref = row.reference
            names.append(row.name)
        }
        #expect(names.sorted() == ["林俊杰", "JJ Lin", "Trio 100%", "JJ Liner"].sorted())
        let top = try catalog.literalSearchMatches(query: "jjlin", artistLimit: 1, albumLimit: 0, songLimit: 0)
        let artist = try #require(top.artists.first)
        #expect(artist.name == "JJ Lin" && artist.albumCount == 2 && artist.songCount == 2)
        #expect(try catalog.visibleArtist(id: artist.id) == nil)
        #expect(try catalog.artistSelectionRowList(artistID: artist.id).rowids.count == 2)
        #expect(try catalog.literalSearchMatches(query: "JJ Lin").artists.map(\.name) == ["JJ Lin", "JJ Liner"])
        #expect(try catalog.literalSearchMatches(query: "%").artists.map(\.name) == ["Trio 100%"])
        #expect(try catalog.literalSearchMatches(query: "Hidden").artists.isEmpty)
        try catalog.setSourceEnabled(true, sourceID: "B")
        let shared = try catalog.literalSearchMatches(query: "JJ Lin").artists.filter { $0.id == artist.id }
        #expect(shared.count == 1 && shared.first?.songCount == 1)
        #expect(try catalog.searchArtistNames(after: 0).filter { $0.id == artist.id }.count == 1)
    }

    @Test("Literal search matches exact/prefix artists, albums, compilation tracks, and server paths while hiding disabled sources")
    func literalSearchMatchesVisibleCatalogAndEscapesWildcards() throws {
        let temporary = try TemporaryCatalog()
        let songs = [
            Song(
                id: "s1",
                title: "Call of Arms",
                albumTitle: "World of Warcraft",
                artistName: "Jason Hayes",
                albumArtistName: "Jason Hayes",
                trackNumber: 1,
                discNumber: 1,
                duration: 210,
                fileFormat: .flac,
                filePath: "/Music/Jason Hayes/Call of Arms.flac",
                sourceID: "A"
            ),
            Song(
                id: "s2",
                title: "Jason Hayes Tribute",
                albumTitle: "Tribute Mix",
                artistName: "Other Composer",
                albumArtistName: "Other Composer",
                trackNumber: 2,
                discNumber: 1,
                duration: 180,
                fileFormat: .mp3,
                filePath: "/Music/Other/Tribute.mp3",
                sourceID: "A"
            ),
            Song(
                id: "s3",
                title: "Winterwind",
                albumTitle: "Symphony Collection",
                artistName: "Jason Hayes",
                albumArtistName: "Various Composers",
                trackNumber: 3,
                discNumber: 1,
                duration: 240,
                fileFormat: .flac,
                filePath: "/Music/Comp/Winterwind.flac",
                sourceID: "A"
            ),
            Song(
                id: "s4",
                title: "100% Pure",
                albumTitle: "Symbols_Test",
                artistName: "Signal",
                albumArtistName: "Signal",
                trackNumber: 1,
                discNumber: 1,
                duration: 120,
                fileFormat: .mp3,
                filePath: "/Music/Signal/100_pure.mp3",
                sourceID: "A",
                serverFilePath: "Studio/Archive_Room/Track.mp3"
            ),
            Song(
                id: "s5",
                title: "Hidden Song",
                albumTitle: "Hidden Album",
                artistName: "Jason Hayes",
                albumArtistName: "Jason Hayes",
                trackNumber: 1,
                discNumber: 1,
                duration: 190,
                fileFormat: .mp3,
                filePath: "/Music/Hidden/01.mp3",
                sourceID: "B"
            ),
        ]
        try temporary.catalog.apply(upserts: songs)
        try temporary.catalog.setSourceEnabled(false, sourceID: "B")

        let jason = try temporary.catalog.literalSearchMatches(query: "jason hayes")
        #expect(jason.artists.map(\.name) == ["Jason Hayes"])
        #expect(jason.albums.map(\.title) == ["World of Warcraft"])
        #expect(Set(jason.songs.map(\.id)) == Set(["s1", "s2", "s3"]))
        #expect(!jason.songs.contains { $0.id == "s5" })
        #expect(jason.compilationAlbums.contains { $0.songID == "s3" })

        let wildcardPercent = try temporary.catalog.literalSearchMatches(query: "100%")
        #expect(wildcardPercent.songs.map(\.id) == ["s4"])

        let pathHit = try temporary.catalog.literalSearchMatches(query: "Archive_Room")
        #expect(pathHit.songs.map(\.id) == ["s4"])
    }
}
