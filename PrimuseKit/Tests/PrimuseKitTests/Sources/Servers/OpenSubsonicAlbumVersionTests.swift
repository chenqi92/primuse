import Foundation
import Testing
@testable import PrimuseKit

/// OpenSubsonic 专辑的 `version`(#35):专辑页、专辑列表与歌曲条目里有就用,写坏了当作没有。
@Suite("OpenSubsonic album version")
struct OpenSubsonicAlbumVersionTests {
    private struct AlbumID3: Decodable {
        let id: String
        let version: OpenSubsonicAlbumVersion?
    }

    @Test("AlbumID3 version decodes; blank, malformed or null values are dropped instead of failing the page")
    func decodesLeniently() throws {
        let json = #"""
            [{"id":"a","version":"Deluxe Edition"},{"id":"b"},{"id":"c","version":"  "},
             {"id":"d","version":3},{"id":"e","version":null},{"id":"f","version":" Vinyl "}]
            """#
        let albums = try JSONDecoder().decode([AlbumID3].self, from: Data(json.utf8))
        #expect(albums.map { $0.version?.value } == ["Deluxe Edition", nil, nil, nil, nil, "Vinyl"])
    }

    @Test("The album list cache carries the version to songs read without their album page")
    func catalogEnrichment() throws {
        let album = ServerCatalogAlbumMetadata(id: "al-1", artist: "Artist", created: nil, libraryID: nil, version: " Deluxe ")
        #expect(album.version == "Deluxe")
        let song = Song(id: "s", title: "t", albumTitle: "Hits", artistName: "Artist", fileFormat: .flac, filePath: "/s",
                        sourceID: "nav", serverCatalogAlbum: ServerCatalogAlbumReference(id: "al-1", taggedArtist: nil))
        let enriched = ServerCatalogEnrichment(albums: ["al-1": album]).applying(to: song)
        #expect(enriched.albumVersion == "Deluxe")
        let plain = ServerCatalogAlbumMetadata(id: "al-1", artist: "Artist", created: nil, libraryID: nil)
        #expect(ServerCatalogEnrichment(albums: ["al-1": plain]).applying(to: song).albumVersion == nil)

        // 旧版存下的专辑列表缓存没有这个键。
        let old = try JSONDecoder().decode(ServerCatalogAlbumMetadata.self, from: Data(#"{"id":"al-1","artist":"A"}"#.utf8))
        #expect(old.version == nil)
    }
}
