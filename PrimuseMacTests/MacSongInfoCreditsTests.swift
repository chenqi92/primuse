import AppKit
import SwiftUI
import XCTest
import PrimuseKit
@testable import Primuse

@MainActor
final class MacSongInfoCreditsTests: XCTestCase {
    func testSongInfoSheetShowsComposerAndLyricistOnlyWhenPresentAndDeduplicated() throws {
        var populated = Song(
            id: "mac-credits-populated",
            title: "Harbor Signal",
            albumTitle: "Coastal Routes",
            artistName: "Harbor Band",
            duration: 215,
            fileFormat: .flac,
            filePath: "/music/harbor-signal.flac",
            sourceID: "local"
        )
        populated.lyricist = " Artist 5 ; Artist 6 ; artist 5 "
        populated.composer = " Artist 3 ; Artist 4 ; ARTIST 3 "

        let (window, host) = hostMacAuditView(
            SongInfoSheet(song: populated).applyPrimuseEnvironments(),
            size: NSSize(width: 560, height: 640)
        )
        defer { window.close() }

        let nodes = macAuditAccessibilityDescendants(of: host)
        let lyricistRow = try XCTUnwrap(nodes.first { $0.identifier == "songInfo.row.lyricist" })
        let composerRow = try XCTUnwrap(nodes.first { $0.identifier == "songInfo.row.composer" })
        XCTAssertEqual((lyricistRow.value as? String) ?? lyricistRow.valueDescription, "Artist 5, Artist 6")
        XCTAssertEqual((composerRow.value as? String) ?? composerRow.valueDescription, "Artist 3, Artist 4")

        var blank = populated
        blank.id = "mac-credits-blank"
        blank.lyricist = "   ; ,  "
        blank.composer = "   "

        let (blankWindow, blankHost) = hostMacAuditView(
            SongInfoSheet(song: blank).applyPrimuseEnvironments(),
            size: NSSize(width: 560, height: 640)
        )
        defer { blankWindow.close() }

        let blankIDs = Set(macAuditAccessibilityDescendants(of: blankHost).map(\.identifier))
        XCTAssertFalse(blankIDs.contains("songInfo.row.lyricist"))
        XCTAssertFalse(blankIDs.contains("songInfo.row.composer"))
    }
}
