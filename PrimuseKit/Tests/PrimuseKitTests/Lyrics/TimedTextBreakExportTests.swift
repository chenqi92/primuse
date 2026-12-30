import Foundation
import Testing
@testable import PrimuseKit

struct TimedTextBreakExportTests {
    @Test func preservesPastedBreaksAndEscapesOnlyOnce() {
        let text = "\r\nBlue & <fog>\r\r\nGlass\t&copy;\n"
        let xml = TTMLLyricsSerializer.serialize([LyricLine(timestamp: 1, text: text)])
        #expect(xml.contains("><br/>Blue &amp; &lt;fog&gt;<br/><br/>Glass\t&amp;copy;<br/></p>"))
        #expect(XMLParser(data: Data(xml.utf8)).parse())
    }

    @Test func stripsIllegalScalarsInsideTimedWords() {
        let syllable = LyricSyllable(text: "e\u{301}\u{0}🪷\r\nA\u{B}B\u{FFFE}C\u{FFFF}D", start: 3, end: 4)
        let line = LyricLine(timestamp: 3, text: "Dew", syllables: [syllable], languageCode: "e\u{7}n")
        let xml = TTMLLyricsSerializer.serialize([line])
        #expect(XMLParser(data: Data(xml.utf8)).parse())
        #expect(xml.contains("e\u{301}🪷<br/>ABCD</span>"))
        #expect(xml.contains("end=\"00:00:04.000\""))
    }
}
