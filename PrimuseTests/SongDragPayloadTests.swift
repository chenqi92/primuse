import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// 从歌曲列表拖出去的那段文字:认得出、认不出,上限,和拖的是哪几首。
@MainActor
final class SongDragPayloadTests: XCTestCase {
    private let list = (0..<8).map { "song-\($0)" }

    func testRoundTripAndForeignText() throws {
        let text = try XCTUnwrap(SongDragPayload.encode(["a", "b/c", "d\"e"]))
        XCTAssertTrue(text.hasPrefix(SongDragPayload.prefix))
        XCTAssertEqual(SongDragPayload.decode(text), ["a", "b/c", "d\"e"])
        XCTAssertEqual(SongDragPayload.decode(["hello", text]), ["a", "b/c", "d\"e"])
        // 别处拖来的文字、坏掉的内容、空的都不算。
        XCTAssertNil(SongDragPayload.decode("hello"))
        XCTAssertNil(SongDragPayload.decode(SongDragPayload.prefix + "not json"))
        XCTAssertNil(SongDragPayload.decode(SongDragPayload.prefix + "[]"))
        XCTAssertNil(SongDragPayload.encode([]))
    }

    func testMoreThanTheLimitCannotBeDragged() {
        let tooMany = (0...SongDragPayload.maxSongs).map { "s\($0)" }
        XCTAssertNil(SongDragPayload.encode(tooMany))
        XCTAssertNotNil(SongDragPayload.encode(Array(tooMany.dropLast())))
    }

    func testDraggingASelectedSongTakesTheWholeSelectionInListOrder() {
        let selection = SongSelectionModel()
        // 没选中时只拖这一首。
        XCTAssertEqual(SongDragPayload.songIDs(dragging: "song-3", selection: selection, orderedIDs: { self.list }), ["song-3"])

        selection.activate()
        selection.selectAll(["song-5", "song-1", "song-3"])
        XCTAssertEqual(
            SongDragPayload.songIDs(dragging: "song-3", selection: selection, orderedIDs: { self.list }),
            ["song-1", "song-3", "song-5"]
        )
        // 拖的是没选中的那一首:只拖它。
        XCTAssertEqual(SongDragPayload.songIDs(dragging: "song-7", selection: selection, orderedIDs: { self.list }), ["song-7"])
        // 列表还没给全时照选中的拖,一首不少。
        XCTAssertEqual(
            Set(SongDragPayload.songIDs(dragging: "song-1", selection: selection, orderedIDs: { [] })),
            ["song-1", "song-3", "song-5"]
        )
    }
}
