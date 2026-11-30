import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// U11:资料库总览「专辑」入口垫在封面底下的那首。模型在内存里时与以前相同(专辑的首选封面歌);不在内存里时不再读那张
/// 空表(以前记一次整库读、拿到 nil),上面那层专辑封面从曲库目录问的那首(`ArtworkSongCatalogMemo`)与模型在内存里时
/// 的首选封面歌是同一首 —— 画出来的是同一张封面。
@MainActor
final class LibraryHubAlbumFallbackTests: LibraryReadyCatalogFixture {
    func testHubAlbumFallbackWhileReleasedReadsNoArrayAndTheCardBorrowsTheSameSong() async throws {
        let prefix = "hub-fallback"
        let (library, _) = try makeLaunchedTwin(prefix, songs: Self.catalogFixture(prefix: prefix))
        await assertShadowMatches(library, "fixture")
        let albums = library.visibleAlbums
        var preferred: [String: String?] = [:]
        for album in albums {
            let song = library.preferredArtworkSong(forAlbumID: album.id)
            preferred[album.id] = song?.id
            XCTAssertEqual(LibraryHubAlbumFallback.songs(for: album, library: library), [],
                           "single-track: fallback is resolved by ArtworkSongCatalogMemo")
        }
        XCTAssertTrue(preferred.values.contains { $0 != nil }, "the fixture has cover songs")

        let before = try await releaseForReal(library)
        let memo = ArtworkSongCatalogMemo()
        for album in albums {
            XCTAssertEqual(LibraryHubAlbumFallback.songs(for: album, library: library), [], "released: the card layer answers")
            let borrowed = await memo.preferredSongID(for: .album(album.id), library: library)
            XCTAssertEqual(borrowed, preferred[album.id] ?? nil, "the card borrows the same song for \(album.title)")
        }
        assertNoLoadAndNoArrayRead(library, since: before, "released")
    }
}
