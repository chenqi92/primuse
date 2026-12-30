import Testing
@testable import PrimuseKit

struct SpokenSentenceSpacingTests {
    typealias Policy = LyricTranslationSentenceMergePolicy

    @Test func emptyCuesCannotOwnOrConnectSentences() {
        let words = ["Open the door", " \n ", "The ferry", "left.", "Wait!"]
        let cues = words.enumerated().map {
            LyricTranslationCandidate(id: String($0.offset), text: $0.element, sourceLanguageCode: "en")
        }
        let merged = Policy.merged(cues, targetLanguageCode: "fr")
        #expect(merged.candidates.map(\.text) == ["Open the door", " \n ", "The ferry left.", "Wait!"])
        #expect(merged.mergedLineIDs == ["2": ["3"]])
    }

    @Test func speechPunctuationAndQuotesStayAttached() {
        #expect(Policy.joined(["Bus (", "line", "seven", ")", ",", "here", "!"]) == "Bus (line seven), here!")
        #expect(Policy.joined(["“", "River", "gate", "”", "is", "closed."]) == "“River gate” is closed.")
        #expect(Policy.joined(["下个", "路口", "。"]) == "下个路口。")
        #expect(Policy.endsSentence("By noon!  ”  ) \n"))
        #expect(!Policy.endsSentence("An open gate )"))
    }
}
