import Foundation
import Testing
@testable import PrimuseKit

@Suite("Album completion display")
struct AlbumCompletionDisplayPolicyTests {
    private func song(_ id: String, cover: String?) -> Song {
        Song(
            id: id,
            title: id,
            albumTitle: "Album",
            artistName: "Artist",
            fileFormat: .flac,
            filePath: "/items/\(id).flac",
            sourceID: "server",
            coverArtFileName: cover
        )
    }

    @Test("A completed track borrows the cover of the library song from the same album")
    func borrowsLibraryCover() {
        let library = song("favorite", cover: "https://server/Items/favorite/Images/Primary")
        let track = song("online", cover: "https://server/Items/online/Images/Primary")
        #expect(AlbumCompletionDisplayPolicy.artworkSong(for: track, libraryArtworkSong: library).id == "favorite")
    }

    @Test("Without a library cover reference the track keeps its own cover")
    func keepsOwnCoverWhenLibraryHasNone() {
        let library = song("favorite", cover: nil)
        let track = song("online", cover: "https://server/Items/online/Images/Primary")
        #expect(AlbumCompletionDisplayPolicy.artworkSong(for: track, libraryArtworkSong: library).id == "online")
        #expect(AlbumCompletionDisplayPolicy.artworkSong(for: track, libraryArtworkSong: song("blank", cover: "")).id == "online")
    }

    @Test("When neither has a cover reference the library song is still used for its embedded artwork")
    func prefersLibrarySongWhenNeitherHasReference() {
        let library = song("favorite", cover: nil)
        let track = song("online", cover: nil)
        #expect(AlbumCompletionDisplayPolicy.artworkSong(for: track, libraryArtworkSong: library).id == "favorite")
    }

    @Test("An album assembled from the catalog alone draws each track's own cover")
    func catalogAlbumDrawsOwnCover() {
        let track = song("online", cover: "https://server/Items/online/Images/Primary")
        #expect(AlbumCompletionDisplayPolicy.artworkSong(for: track, libraryArtworkSong: nil).id == "online")
    }
}
