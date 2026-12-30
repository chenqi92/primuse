import Foundation
import Testing
@testable import PrimuseKit

struct PlaylistCSVScalarTests {
    @Test func punctuationWithCombiningMarksRemainsInsideTheField() {
        let first = "Lake,\u{301}Fog"
        let second = "Luna\"\u{FE0F}River"
        let third = "  Cafe\u{301}  "
        let line = PlaylistCSVExport.line([first, second, third])
        let expected = "\"Lake,\u{301}Fog\",\"Luna\"\"\u{FE0F}River\",  Cafe\u{301}  \r\n"
        #expect(line.utf8.elementsEqual(expected.utf8))
    }

    @Test func quotesAreDoubledEvenWhenAnotherDelimiterForcesQuoting() {
        let field = PlaylistCSVExport.field("Dawn\"\u{20DD}\u{301}\r\n\"Light\"")
        #expect(field.utf8.elementsEqual("\"Dawn\"\"\u{20DD}\u{301}\r\n\"\"Light\"\"\"".utf8))
        #expect(PlaylistCSVExport.field("Evening，Rain") == "Evening，Rain")
    }
}
