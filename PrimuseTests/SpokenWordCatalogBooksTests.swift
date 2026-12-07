import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// 播放器从目录问来的归书按那一首所在源的令牌作废:别的源一批批入库时照旧有效(迷你条、播放页不再每批在主线程上
/// 重问),那个源动过、不知道源的变化、整库失效时作废。
@MainActor
final class SpokenWordCatalogBooksTests: XCTestCase {
    private static func change(
        sources: Set<String>?, everything: Bool = false, deleted: ContiguousArray<Int32> = []
    ) -> LibraryCatalogChange {
        LibraryCatalogChange(
            insertedRowids: [], updatedRowids: [1, 2], deletedRowids: deleted, touchedSourceIDs: sources,
            invalidatesEverything: everything, catalogRevision: 0
        )
    }

    func testPlacementsSurviveWritesToOtherSourcesOnly() {
        let revisions = LibraryCatalogRevisions()
        var books = SpokenWordCatalogBooks()
        let placement = SpokenWordCatalogBooks.Placement(bookID: "book-1", kind: .spokenWord)
        books.remember(placement, forSongID: "chapter", sourceToken: revisions.token(forSourceID: "abs"))
        books.remember(nil, forSongID: "song", sourceToken: revisions.token(forSourceID: "abs"))

        // 别的源扫描入库:一批一批提交,令牌不变,答案照旧(没有归书的那条也照旧)。
        for _ in 0..<5 { revisions.apply(Self.change(sources: ["navidrome"])) }
        XCTAssertEqual(books.placement(forSongID: "chapter", sourceToken: revisions.token(forSourceID: "abs")), placement)
        XCTAssertEqual(books.placement(forSongID: "song", sourceToken: revisions.token(forSourceID: "abs")), .some(nil))
        XCTAssertNil(books.placement(forSongID: "never-asked", sourceToken: revisions.token(forSourceID: "abs")))

        // 那个源自己动了:作废。
        revisions.apply(Self.change(sources: ["abs"]))
        XCTAssertNil(books.placement(forSongID: "chapter", sourceToken: revisions.token(forSourceID: "abs")))

        // 不知道源的变化(删除)、整库失效:作废。
        books.remember(placement, forSongID: "chapter", sourceToken: revisions.token(forSourceID: "abs"))
        revisions.apply(Self.change(sources: nil, deleted: [3]))
        XCTAssertNil(books.placement(forSongID: "chapter", sourceToken: revisions.token(forSourceID: "abs")))
        books.remember(placement, forSongID: "chapter", sourceToken: revisions.token(forSourceID: "abs"))
        revisions.apply(Self.change(sources: nil, everything: true))
        XCTAssertNil(books.placement(forSongID: "chapter", sourceToken: revisions.token(forSourceID: "abs")))
    }

    func testRememberedPlacementsStayBounded() {
        var books = SpokenWordCatalogBooks()
        let placement = SpokenWordCatalogBooks.Placement(bookID: "book", kind: .spokenWord)
        for index in 0..<(SpokenWordCatalogBooks.placementLimit + 10) {
            books.remember(placement, forSongID: "s\(index)", sourceToken: 1)
        }
        XCTAssertLessThanOrEqual(books.placements.count, SpokenWordCatalogBooks.placementLimit)
        // 再记一次已经记着的那一首不腾空。
        let before = books.placements.count
        books.remember(nil, forSongID: "s\(SpokenWordCatalogBooks.placementLimit + 9)", sourceToken: 2)
        XCTAssertEqual(books.placements.count, before)
    }
}
