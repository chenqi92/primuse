import Foundation
import Testing
@testable import PrimuseKit

struct CommentFileNameTests {
    @Test func filenameBudgetIncludesExtensionAndWholeGraphemes() {
        let cluster = "\u{1F469}\u{200D}\u{1F4BB}"
        let title = String(repeating: cluster, count: 80)
        let name = LyricLineCommentsExport.fileName(title: title)
        #expect(name.utf8.count <= 255)
        #expect(name == String(repeating: cluster, count: 252 / cluster.utf8.count) + ".md")
        #expect(LyricLineCommentsExport.fileName(title: String(repeating: "雨", count: 90)) == String(repeating: "雨", count: 80) + ".md")
    }

    @Test func oversizedCombiningCharacterDoesNotProduceAnEmptyStem() {
        let enormous = "e" + String(repeating: "\u{301}", count: 180)
        #expect(LyricLineCommentsExport.fileName(title: enormous) == "Lyrics.md")
        #expect(LyricLineCommentsExport.fileName(title: "Night. " + enormous) == "Night.md")
        #expect(LyricLineCommentsExport.fileName(title: "Green / Blue") == "Green - Blue.md")
    }
}
