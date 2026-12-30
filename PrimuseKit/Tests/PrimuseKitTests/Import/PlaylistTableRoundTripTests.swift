import Foundation
import Testing
@testable import PrimuseKit

struct PlaylistTableRoundTripTests {
    @Test func reimportPreservesFieldBytesNextToPunctuation() {
        let rows = [
            ["North", "\u{301}Light", ""],
            ["Comma,\u{FE0F}", "\"\u{301}Echo", "First\r\nLast"],
            ["\u{301}Dawn, field", "Two \"\" stars", "e\u{301}"],
        ]
        let csv = rows.map { PlaylistCSVExport.line($0) }.joined()
        let imported = ExternalPlaylistFileParser.parseDelimited(csv, delimiter: ",")
        #expect(imported.map { $0.map { Data($0.utf8) } } == rows.map { $0.map { Data($0.utf8) } })
    }

    @Test func extraHeaderPunctuationDoesNotChooseTheDelimiter() throws {
        let csv = "Title;Artist;\"Note, version\tand \"\"mix\"\"\"\r\nBlue;Cloud;1\r\n"
        let table = try #require(ExternalPlaylistFileParser.delimitedTable(csv, fileName: "Sky", preferComma: true))
        #expect(table.tracks.count == 1)
        #expect(table.tracks.first?.title == "Blue")
        #expect(table.tracks.first?.artists == ["Cloud"])
    }

    @Test func declaredSeparatorAndBlankRows() throws {
        let csv = "sep=|\r\nTitle|Artist\r\n|\r\n\"Rain|Drops\"|\u{301}Sun\r\n"
        let table = try #require(ExternalPlaylistFileParser.delimitedTable(csv, fileName: "Sky", preferComma: true))
        #expect(table.tracks.count == 1)
        #expect(table.tracks.first?.title == "Rain|Drops")
        #expect(table.tracks.first?.artists == ["\u{301}Sun"])
    }
}
