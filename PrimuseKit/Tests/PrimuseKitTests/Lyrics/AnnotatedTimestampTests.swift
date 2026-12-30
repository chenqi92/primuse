import Testing
@testable import PrimuseKit

struct AnnotatedTimestampTests {
    @Test func earlierLabelsCannotDisableTimedPasteProtection() {
        let line = "[Section 3] [00:04.50] Silver arcs, copper hills! Small ships."
        let credits = "Composer: Cedar"
        let result = LyricsTextTools.splitIntoLines(credits + "\n" + line, dropCredits: true, sentenceSplitThreshold: 6)
        #expect(result.lines == [credits, line])
        #expect(result.droppedCreditLines.isEmpty)
    }

    @Test func scansPastBadBracketsAndLeavesUntimedMetadataAlone() {
        for line in ["[label][1:09] Mist", "[open [01:04.8] Fog", "[a][01:03:024] Rain",
                     "［０１：０３．５０］ Cloud", "[x:00] [120:05.500][121:00] Rain",
                     String(repeating: "[ann]", count: 4_096) + "[00:04]"] {
            #expect(LyricsTextTools.hasTimestamp(line))
        }
        for line in ["[title:Tomorrow]", "[00:1][x:00]", "00:02", "[03:01", "[1:234]", "[note][time:42]"] {
            #expect(!LyricsTextTools.hasTimestamp(line))
        }
    }
}
