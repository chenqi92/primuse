import Foundation
import Testing
@testable import PrimuseKit

@Suite("Library catalog fast literal search")
struct LibraryCatalogFastSearchTests {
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
