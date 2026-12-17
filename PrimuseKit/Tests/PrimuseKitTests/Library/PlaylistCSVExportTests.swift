import Foundation
import Testing
@testable import PrimuseKit

@Suite("Playlist CSV export")
struct PlaylistCSVExportTests {
    @Test func plainFieldsStayAsTheyAre() {
        #expect(PlaylistCSVExport.field("某首歌") == "某首歌")
        #expect(PlaylistCSVExport.field("") == "")
        #expect(PlaylistCSVExport.field(" leading and trailing ") == " leading and trailing ")
    }

    @Test func specialCharactersAreQuotedPerRFC4180() {
        #expect(PlaylistCSVExport.field("Hello, World") == "\"Hello, World\"")
        #expect(PlaylistCSVExport.field("12\" Remix") == "\"12\"\" Remix\"")
        #expect(PlaylistCSVExport.field("line\nbreak") == "\"line\nbreak\"")
        #expect(PlaylistCSVExport.field("carriage\rreturn") == "\"carriage\rreturn\"")
        #expect(PlaylistCSVExport.field("crlf\r\ninside") == "\"crlf\r\ninside\"")
        #expect(PlaylistCSVExport.field("\"") == "\"\"\"\"")
    }

    @Test func rowsHaveFiveColumnsAndCRLF() {
        let row = PlaylistCSVExport.Row(title: "Song, Part 2", artist: "A / B", album: nil, duration: 201.6, isrc: "USRC17607839")
        #expect(PlaylistCSVExport.line(for: row) == "\"Song, Part 2\",A / B,,202,USRC17607839\r\n")
        let unknown = PlaylistCSVExport.Row(title: "T", artist: nil, album: "Album", duration: nil)
        #expect(PlaylistCSVExport.line(for: unknown) == "T,,Album,,\r\n")
        #expect(PlaylistCSVExport.Row(title: "T", artist: nil, album: nil, duration: .infinity).durationSeconds == nil)
        #expect(PlaylistCSVExport.Row(title: "T", artist: nil, album: nil, duration: -3).durationSeconds == nil)
        #expect(PlaylistCSVExport.headerLine == "Title,Artist,Album,Duration,ISRC\r\n")
    }

    @Test func documentStartsWithTheUTF8ByteOrderMark() throws {
        let data = PlaylistCSVExport.document([
            .init(title: "某首歌", artist: "陈试声", album: "某张专辑", duration: 269),
            .init(title: "He said \"hi\"", artist: "X", album: nil, duration: 60),
        ])
        #expect(data.prefix(3) == Data([0xEF, 0xBB, 0xBF]))
        let text = try #require(String(data: data.dropFirst(3), encoding: .utf8))
        #expect(text == "Title,Artist,Album,Duration,ISRC\r\n某首歌,陈试声,某张专辑,269,\r\n\"He said \"\"hi\"\"\",X,,60,\r\n")
        // 只有表头的空歌单也是一份合法的表格。
        #expect(PlaylistCSVExport.document([]) == PlaylistCSVExport.byteOrderMark + Data("Title,Artist,Album,Duration,ISRC\r\n".utf8))
    }
}
