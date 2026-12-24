import AppKit
import XCTest
@testable import Primuse

@MainActor
final class MacSongOrdinalCellTests: XCTestCase {
    /// 同一个图标视图既是「正在播」的波形，也是别的行悬停时的播放键；格子会复用，两种图标不能串。
    func testReusedCellNeverMixesTheCurrentMarkWithTheHoverPlayButton() throws {
        let cell = MacSongOrdinalCellView(frame: NSRect(x: 0, y: 0, width: 40, height: 32))
        let icon = try XCTUnwrap(cell.subviews.compactMap { $0 as? NSImageView }.first)

        cell.configure(ordinalText: "7", isCurrent: false, isCompact: false, showsPlayButton: true)
        XCTAssertFalse(icon.isHidden)
        let playButton = try XCTUnwrap(icon.image)

        cell.configure(ordinalText: "7", isCurrent: true, isCompact: false)
        XCTAssertFalse(icon.isHidden)
        let currentMark = try XCTUnwrap(icon.image)
        XCTAssertFalse(currentMark === playButton)
        cell.setPlayButtonShown(true)
        XCTAssertTrue(icon.image === currentMark, "Hovering the current row keeps its mark")
        cell.setPlayButtonShown(false)
        XCTAssertFalse(icon.isHidden)

        cell.configure(ordinalText: "8", isCurrent: false, isCompact: true)
        XCTAssertTrue(icon.isHidden)
        cell.setPlayButtonShown(true)
        XCTAssertFalse(icon.isHidden)
        XCTAssertTrue(icon.image === playButton)
    }
}
