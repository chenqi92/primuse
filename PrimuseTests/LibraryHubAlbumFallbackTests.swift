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

/// L2-U3:专辑、艺人卡片在 `body` 里不再同步读目录(那会在主线程上排连接池,大曲库手机上 528 个主线程采样里占了约 100 个)。
/// 同步那一步(`seededSong`)只看备忘里已有的答案;答案从异步那一步(`resolvedSong` / `alternateSong`,读在主线程外)来,
/// 挑的是 `scopedPreferredArtworkSong` / `scopedAlternateArtworkSong` 在同一份夹具上挑的那一首(含并列时按 id)。
@MainActor
final class ArtworkTileAsyncSongTests: LibraryReadyCatalogFixture {
    /// 同一张专辑、同一位艺人下两首并列(碟号、曲号都没有),各有自己的封面引用:谁先由 `artworkFallbackPrecedes` 的 id 比较定。
    private static func tieSongs(prefix: String) -> [Song] {
        ["tie-b", "tie-a"].map { name in
            Song(
                id: "\(prefix)-\(name)", title: name, albumTitle: "Tie Album", artistName: "Tie Artist",
                albumArtistName: "Tie Artist", trackNumber: nil, discNumber: nil, duration: 200, fileFormat: .flac,
                filePath: "/Music/Tie/\(name).flac", sourceID: sourceA, genre: "Pop", year: 2010,
                coverArtFileName: "\(name).jpg"
            )
        }
    }

    /// 一个答案的样子:没问出来、问明白了没有歌、或这一首。
    private func outcome(_ answer: ArtworkSongAnswer) -> String {
        switch answer {
        case .unknown: "unknown"
        case .known(let song): song.map { "song:\($0.id)" } ?? "empty"
        }
    }

    private func outcome(_ song: Song?) -> String { song.map { "song:\($0.id)" } ?? "empty" }

    private func makeTieLibrary(_ prefix: String) async throws -> (library: MusicLibrary, albumID: String, artistID: String, rows: LibraryRowCache) {
        let (library, _) = try makeLaunchedTwin(
            prefix, songs: Self.catalogFixture(prefix: prefix), extra: Self.tieSongs(prefix: prefix))
        await assertShadowMatches(library, "fixture")
        let albumID = try XCTUnwrap(library.visibleAlbums.first { $0.title == "Tie Album" }).id
        let artistID = try XCTUnwrap(library.visibleArtists.first { $0.name == "Tie Artist" }).id
        let rows = try XCTUnwrap(library.catalogHost?.reader.rowCache)
        return (library, albumID, artistID, rows)
    }

    func testSynchronousSeedReadsNothingAndTheAsyncAnswerIsTheSongTheScopedReadPicks() async throws {
        let prefix = "tile-async"
        let (library, albumID, artistID, rows) = try await makeTieLibrary(prefix)
        for owner in [ArtworkSongCatalogMemo.Owner.album(albumID), .artist(artistID)] {
            let memo = ArtworkSongCatalogMemo()
            rows.removeAll()
            let revision = library.artworkLookupToken(for: owner.lookupKey).revision
            XCTAssertNil(memo.seededSong(for: owner, library: library), "empty memo: nothing known yet")
            XCTAssertEqual(rows.count, 0, "\(owner): the tile's synchronous step, token included, reads no catalog row")

            // 对照:同步那条老路径会读出这一组歌(行缓存里多了行),证明上面数的是对的。
            let scoped: Song?
            switch owner {
            case .album(let id): scoped = library.scopedPreferredArtworkSong(forAlbumID: id)
            case .artist(let id): scoped = library.scopedPreferredArtworkSong(forArtistID: id)
            }
            XCTAssertGreaterThan(rows.count, 0, "\(owner): control, the old synchronous path does read rows")
            XCTAssertEqual(scoped?.id, "\(prefix)-tie-a", "\(owner): the tie is broken by id")

            rows.removeAll()
            let answer = await memo.resolvedSong(for: owner, revision: revision, library: library)
            XCTAssertEqual(outcome(answer), outcome(scoped), "\(owner): the asynchronous answer is the scoped pick")
            XCTAssertEqual(memo.seededSong(for: owner, library: library)?.id, scoped?.id,
                           "\(owner): a tile that scrolls back in is seeded at once")

            // 令牌推进之后:同步那一问先照旧答案给(不闪占位图),异步那一问不认旧版本、重新问。
            XCTAssertNil(memo.cachedSongID(for: owner, revision: revision + 1, library: library),
                         "\(owner): the answer of an older token revision does not count as the new one")
            let again = await memo.resolvedSong(for: owner, revision: revision + 1, library: library)
            XCTAssertEqual(outcome(again), outcome(scoped))
            XCTAssertEqual(memo.cachedSongID(for: owner, revision: revision + 1, library: library), scoped?.id,
                           "\(owner): asked again for the new revision")
        }
    }

    /// 卡片的状态:问来的歌只算在问的那个所有者名下;答不出来时保留手上的;答案没变就不动状态。
    func testTileStateBelongsToItsOwnerAndKeepsWhatItHasWhenTheCatalogCannotAnswer() async throws {
        let prefix = "tile-state"
        let (library, albumID, artistID, _) = try await makeTieLibrary(prefix)
        let identity: (Song) -> String = { "id:\($0.id)" }
        let failures = ArtworkFallbackAttempts()
        let memo = ArtworkSongCatalogMemo()
        let album = ArtworkSongCatalogMemo.Owner.album(albumID)
        var state = ArtworkTileSongs()
        let question = state.question(for: album, failures: failures, library: library, identity: identity)
        XCTAssertNil(question.alternate, "nothing failed: no alternate is asked for")
        let answered = await memo.tileSongs(answering: question, keeping: state, library: library)
        state = try XCTUnwrap(answered)
        XCTAssertEqual(
            state.song(for: album, failures: failures, library: library, identity: identity)?.id,
            library.scopedPreferredArtworkSong(forAlbumID: albumID)?.id)
        let unchanged = await memo.tileSongs(answering: question, keeping: state, library: library)
        XCTAssertNil(unchanged, "the same answer again leaves the tile's state alone")

        // 同一个视图换了所有者:上一个所有者的歌不算数(这里另一位所有者还没人问过,所以是 nil,不是专辑那一首)。
        let other = ArtworkSongCatalogMemo.Owner.artist("\(artistID)-nobody")
        XCTAssertNil(state.song(for: other, failures: failures, library: library, identity: identity))

        // 目录答不了(这里把它标成不可读):同一个所有者手上的保留,不当成「没有歌」。
        library.catalogHost?.mirror.setReadable(false)
        XCTAssertNil(library.catalogHost?.mirror.readableCatalog, "the state under test")
        let kept = await ArtworkSongCatalogMemo().tileSongs(
            answering: ArtworkTileSongs.Question(owner: album, revision: 99, generation: 0, readable: false, alternate: nil),
            keeping: state, library: library, attempts: 2, pause: .milliseconds(5))
        XCTAssertNil(kept, "an unknown answer changes nothing")
        XCTAssertNotNil(state.song(for: album, failures: failures, library: library, identity: identity))
    }

    func testAnOwnerOnlyCreditedAsAlbumArtistStillGetsTheSongTheScopedReadPicks() async throws {
        let prefix = "tile-various"
        let (library, _) = try makeLaunchedTwin(prefix, songs: Self.catalogFixture(prefix: prefix))
        await assertShadowMatches(library, "fixture")
        let artistID = try XCTUnwrap(LibraryCatalogReader.artistIDs(forNames: ["Various Artists"]).first)
        let expected = library.scopedPreferredArtworkSong(forArtistID: artistID)
        XCTAssertNotNil(expected, "the fixture credits Various Artists as album artist only")
        let memo = ArtworkSongCatalogMemo()
        let answer = await memo.resolvedSong(for: .artist(artistID), revision: 0, library: library)
        XCTAssertEqual(outcome(answer), outcome(expected), "the one-row question does not cover them; the exact read does")
    }

    func testAlternateIsTheScopedAlternateAndNothingLeftIsKnownEmpty() async throws {
        let prefix = "tile-alt"
        let (library, albumID, artistID, _) = try await makeTieLibrary(prefix)
        let first = AlternateRequestFixture(songIDs: ["\(prefix)-tie-a"], references: ["tie-a.jpg"])
        let everything = AlternateRequestFixture(
            songIDs: ["\(prefix)-tie-a", "\(prefix)-tie-b"], references: ["tie-a.jpg", "tie-b.jpg"])
        for owner in [ArtworkSongCatalogMemo.Owner.album(albumID), .artist(artistID)] {
            let memo = ArtworkSongCatalogMemo()
            func scoped(_ request: AlternateRequestFixture) -> Song? {
                switch owner {
                case .album(let id):
                    library.scopedAlternateArtworkSong(
                        forAlbumID: id, excludingSongIDs: request.songIDs, excludingReferences: request.references)
                case .artist(let id):
                    library.scopedAlternateArtworkSong(
                        forArtistID: id, excludingSongIDs: request.songIDs, excludingReferences: request.references)
                }
            }
            let alternate = await memo.alternateSong(for: owner, revision: 0, request: first.request, library: library)
            XCTAssertEqual(outcome(alternate), outcome(scoped(first)), "\(owner): same alternate as the scoped read")
            XCTAssertEqual(scoped(first)?.id, "\(prefix)-tie-b")
            let none = await memo.alternateSong(for: owner, revision: 0, request: everything.request, library: library)
            XCTAssertEqual(outcome(none), "empty", "\(owner): everything excluded is a known empty answer")
            XCTAssertNil(scoped(everything))
        }
    }

    func testAnUnavailableCatalogIsUnknownAndNeverRemembered() async throws {
        // 有歌的曲库,把目录标成不可读:这时问不出来,不是「名下没有歌」。
        let (library, albumID, _, _) = try await makeTieLibrary("tile-unavailable")
        library.catalogHost?.mirror.setReadable(false)
        XCTAssertNil(library.catalogHost?.mirror.readableCatalog, "the state under test")
        let memo = ArtworkSongCatalogMemo()
        let owner = ArtworkSongCatalogMemo.Owner.album(albumID)
        let request = ArtworkTileSongChoice.AlternateRequest(songIDs: ["x"], references: ["x.jpg"])
        let preferred = await memo.resolvedSong(for: owner, revision: 0, library: library)
        XCTAssertEqual(outcome(preferred), "unknown", "a catalog that cannot answer is not \"no song\"")
        let alternate = await memo.alternateSong(for: owner, revision: 0, request: request, library: library)
        XCTAssertEqual(outcome(alternate), "unknown")
        let retried = await memo.resolvedSongRetrying(
            for: owner, revision: 0, library: library, attempts: 2, pause: .milliseconds(5))
        XCTAssertEqual(outcome(retried), "unknown")
        XCTAssertEqual(memo.entryCount, 0, "a failed read is not remembered")
        XCTAssertNil(memo.cachedSongID(for: owner, library: library))
    }

    func testTileChoiceUsesTheAlternateOnlyWhenThePreferredOneFailedAndTheAlternateIsStillUntried() {
        func song(_ id: String, cover: String?) -> Song {
            Song(id: id, title: id, fileFormat: .flac, filePath: "/\(id).flac", sourceID: "s", coverArtFileName: cover)
        }
        let identity: (Song) -> String = { "id:\($0.id)" }
        let preferred = song("p", cover: "p.jpg")
        let alternate = song("a", cover: "a.jpg")
        var failures = ArtworkFallbackAttempts()
        XCTAssertEqual(
            ArtworkTileSongChoice.song(preferred: preferred, alternate: alternate, failures: failures, identity: identity)?.id,
            "p", "nothing failed: the preferred song, whatever the alternate state holds")
        XCTAssertNil(ArtworkTileSongChoice.alternateRequest(preferred: preferred, failures: failures, identity: identity))
        XCTAssertNil(ArtworkTileSongChoice.song(preferred: nil, alternate: alternate, failures: failures, identity: identity))

        failures.recordFailure(songID: "p", reference: "p.jpg", identity: identity(preferred))
        XCTAssertEqual(
            ArtworkTileSongChoice.alternateRequest(preferred: preferred, failures: failures, identity: identity),
            ArtworkTileSongChoice.AlternateRequest(songIDs: ["p"], references: ["p.jpg"]))
        XCTAssertEqual(
            ArtworkTileSongChoice.song(preferred: preferred, alternate: alternate, failures: failures, identity: identity)?.id,
            "a", "the preferred one failed: the alternate")
        XCTAssertEqual(
            ArtworkTileSongChoice.song(preferred: preferred, alternate: nil, failures: failures, identity: identity)?.id,
            "p", "no alternate answered yet: the preferred song, same as when none exists")

        failures.recordFailure(songID: "a", reference: "a.jpg", identity: identity(alternate))
        XCTAssertEqual(
            ArtworkTileSongChoice.song(preferred: preferred, alternate: alternate, failures: failures, identity: identity)?.id,
            "p", "a stale alternate that has itself failed is not used again")
    }

    /// 令牌建出来、曲库变了之后推进,都不读目录(以前两处都在主线程上读整张专辑、整个艺人)。
    func testTokensAreCreatedAndAdvancedWithoutReadingTheCatalog() async throws {
        let prefix = "tile-token"
        let (library, albumID, artistID, rows) = try await makeTieLibrary(prefix)
        rows.removeAll()
        let album = library.artworkLookupToken(for: .album(albumID))
        let artist = library.artworkLookupToken(for: .artist(artistID))
        XCTAssertEqual(rows.count, 0, "creating a token reads no catalog row")
        let before = (album: album.revision, artist: artist.revision)

        library.songReplacementToken = UUID()
        for _ in 0..<200 where album.revision == before.album {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertGreaterThan(album.revision, before.album, "a library change advances every token")
        XCTAssertGreaterThan(artist.revision, before.artist)
        XCTAssertEqual(rows.count, 0, "advancing the tokens reads no catalog row")
    }
}

private struct AlternateRequestFixture {
    let songIDs: Set<String>
    let references: Set<String>
    var request: ArtworkTileSongChoice.AlternateRequest {
        ArtworkTileSongChoice.AlternateRequest(songIDs: songIDs, references: references)
    }
}
