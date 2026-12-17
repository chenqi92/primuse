import Foundation
import Testing
@testable import PrimuseKit

struct ServerCatalogAlbumIdentityTests {
    @Test func roundTripsEncodedSourceAndAlbumIdentifiers() {
        let id = ServerCatalogAlbumIdentity.albumID(
            sourceID: "emby:source/1",
            serverAlbumID: "ncm:album/98765?v=1"
        )
        #expect(ServerCatalogAlbumIdentity.isServerCatalogAlbum(id))
        let parsed = ServerCatalogAlbumIdentity.parse(id)
        #expect(parsed?.sourceID == "emby:source/1")
        #expect(parsed?.serverAlbumID == "ncm:album/98765?v=1")
        #expect(!ServerCatalogAlbumIdentity.isServerCatalogAlbum("ordinary-local-album"))
    }

    @Test func extractsServerAlbumIdentifierFromCatalogReferenceOrFallbackAlbumID() {
        let withRef = Song(
            id: "s1",
            title: "某首歌",
            albumID: "local-group-id",
            albumTitle: "某张专辑",
            fileFormat: .mp3,
            filePath: "/items/101.mp3",
            sourceID: "emby-1",
            serverCatalogAlbum: ServerCatalogAlbumReference(id: "alb-777", taggedArtist: "陈试声")
        )
        #expect(ServerCatalogAlbumIdentity.serverAlbumID(for: withRef) == "alb-777")

        let fallbackOnly = Song(
            id: "s2",
            title: "某一首歌",
            albumID: "alb-888",
            albumTitle: "某张专辑",
            fileFormat: .mp3,
            filePath: "/songs/102.mp3",
            sourceID: "sub-1"
        )
        #expect(ServerCatalogAlbumIdentity.serverAlbumID(for: fallbackOnly) == "alb-888")
    }
}
