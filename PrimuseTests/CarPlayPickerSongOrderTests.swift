import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// U12:CarPlay 编辑器「添加内容」的歌曲候选,整份标题顺序按目录修订号记住 —— 目录没变时第二次(换查找词、重开)不再整列重排,
/// 给的就是同一份;目录一改(加歌、停用源)就重排,与当场排的相同。候选行(带查找、不带查找)与不记的时候逐行相同。
@MainActor
final class CarPlayPickerSongOrderTests: XCTestCase {
    #if os(iOS)
    func testTheSongOrderIsRememberedPerCatalogRevision() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("CarPlayPickerSongOrder-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let catalog = try LibraryCatalog(path: directory.appendingPathComponent("library-catalog.sqlite").path)
        let titles = ["Zebra", "apple", "Apple", "Track 10", "Track 2", "ｔｒａｃｋ 2", "雨", "", "Blue"]
        let songs = titles.enumerated().map { offset, title in
            Song(id: "order-\(offset)", title: title, fileFormat: .flac, filePath: "/Music/\(offset).flac",
                 sourceID: offset.isMultiple(of: 3) ? "b" : "a")
        }
        _ = try catalog.apply(upserts: songs)

        let order = CarPlayPickerSongOrder()
        let first = try order.songKeys(in: catalog)
        XCTAssertEqual(first, try catalog.songKeysByStandardTitle(), "the same order the picker sorted before")
        XCTAssertEqual(try order.songKeys(in: catalog), first)
        XCTAssertEqual(order.sorts, 1, "the catalog did not change: no second sort")

        for query in ["", "track", "APPLE", "zz-none"] {
            let remembered = try CarPlayPickerCatalogQuery(kind: .song, query: query, songOrder: order).fetchRows(catalog)
            let sorted = try CarPlayPickerCatalogQuery(kind: .song, query: query).fetchRows(catalog)
            XCTAssertEqual(remembered.ids, sorted.ids, "rows for '\(query)'")
            XCTAssertEqual(remembered.revision, sorted.revision)
        }
        XCTAssertEqual(order.sorts, 1, "finding re-reads titles, not the whole order")

        _ = try catalog.apply(upserts: [Song(id: "order-new", title: "Aardvark", fileFormat: .flac,
                                             filePath: "/Music/new.flac", sourceID: "a")])
        let afterAdd = try order.songKeys(in: catalog)
        XCTAssertEqual(afterAdd, try catalog.songKeysByStandardTitle())
        XCTAssertEqual(afterAdd.count, first.count + 1)
        XCTAssertEqual(order.sorts, 2, "a changed catalog sorts again")

        try catalog.setSourceEnabled(false, sourceID: "b")
        let afterDisable = try order.songKeys(in: catalog)
        XCTAssertEqual(afterDisable, try catalog.songKeysByStandardTitle(), "a disabled source drops out")
        XCTAssertLessThan(afterDisable.count, afterAdd.count)
        XCTAssertEqual(order.sorts, 3)
    }
    #endif
}
