import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// 收藏里的专辑与艺人从目录对的那一份,同一时刻只读一份:一份还在读时目录一批批提交(键每批都变),不再每批另起
/// 一份整表读排在连接池前面;读完按最新的键再读一次,最后交出来的就是此刻的那一份。
@MainActor
final class FavoriteCatalogLikesCoalescingTests: LibraryReadyCatalogFixture {
    override func tearDown() async throws {
        FavoriteCatalogLikes.readWillStartForTesting = nil
        try await super.tearDown()
    }

    func testSourceSwitchDropsTheInFlightAnswer() async throws {
        let (_, library) = try await launchWithoutTheSongModel("likes-disabled")
        let likes = LibraryFavoritesStore(fileURL: directory.appendingPathComponent("likes-disabled.json"))
        likes.setLiked(true, artistNamed: "Various Artists")
        let catalogLikes = FavoriteCatalogLikes()
        var held: CheckedContinuation<Void, Never>?
        var started = 0
        FavoriteCatalogLikes.readWillStartForTesting = {
            started += 1
            if started == 1 { await withCheckedContinuation { held = $0 } }
        }
        XCTAssertNil(catalogLikes.current(library: library, favorites: likes))
        try await waitUntil("reading") { held != nil }
        await library.updateDisabledSourceIDsInBackground([Self.sourceA, Self.sourceB])
        await library.waitForCatalogMirror()
        held?.resume()
        let answer = await catalogLikes.fresh(library: library, favorites: likes)
        XCTAssertEqual(answer?.key, FavoriteCatalogLikes.key(library: library, favorites: likes))
        XCTAssertEqual(answer?.artists, [])
        XCTAssertEqual(answer?.generation, 1, "only the answer for the new sources was published")
    }

    func testCatalogWritesDuringAReadDoNotStackFurtherReads() async throws {
        let (_, library) = try await launchWithoutTheSongModel("likes-coalesce")
        let likes = LibraryFavoritesStore(fileURL: directory.appendingPathComponent("likes-coalesce-likes.json"))
        likes.setLiked(true, artistNamed: "Various Artists")
        let catalogLikes = FavoriteCatalogLikes()

        var started = 0
        var held: CheckedContinuation<Void, Never>?
        FavoriteCatalogLikes.readWillStartForTesting = {
            started += 1
            guard started == 1 else { return }
            await withCheckedContinuation { held = $0 }
        }
        XCTAssertNil(catalogLikes.current(library: library, favorites: likes), "nothing read yet")
        try await waitUntil("first read started") { held != nil }

        // 第一份还停在「在读」时,目录一批批提交,视图每次重画都问一遍。
        for batch in 0..<5 {
            let before = FavoriteCatalogLikes.key(library: library, favorites: likes)
            var song = Song(
                id: "likes-coalesce-batch-\(batch)", title: "Batch \(batch)", albumTitle: "Batch Album \(batch)",
                artistName: "Batch Artist", albumArtistName: nil, trackNumber: 1, discNumber: 1, duration: 180,
                fileFormat: .flac, filePath: "/Music/Batch/\(batch).flac", sourceID: Self.sourceA, genre: "Pop",
                year: 2020, coverArtFileName: nil
            )
            song.dateAdded = Date(timeIntervalSince1970: 1_700_300_000 + Double(batch))
            library.addSongs([song], affectedSourceIDs: [Self.sourceA], pruneMissingSongs: false)
            try await waitUntil("batch \(batch) published") {
                FavoriteCatalogLikes.key(library: library, favorites: likes) != before
            }
            _ = catalogLikes.current(library: library, favorites: likes)
        }
        XCTAssertEqual(started, 1, "no further read is queued while the first one is still reading")

        held?.resume()
        let answer = await catalogLikes.fresh(library: library, favorites: likes)
        // 读完按最新的键再读一次(之后目录若还在收尾发布,至多再追一份),不是一批一份。
        XCTAssertLessThanOrEqual(started, 3, "one more read for the latest key, not one per batch")
        XCTAssertEqual(answer?.key, FavoriteCatalogLikes.key(library: library, favorites: likes))
        XCTAssertEqual(answer?.artists.contains { $0.name == "Various Artists" }, true)
    }
}
