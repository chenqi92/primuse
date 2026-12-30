import Testing
@testable import PrimuseKit

struct PodcastClockTests {
    @Test func durationAndChapterStartAgreeOnSpacedTimestamps() {
        for (clock, seconds) in [(" 1 : 02 : 03.75 ", 3723.75), (" 83:\t45 ", 5025), (" 5.25 ", 5.25)] {
            #expect(PodcastFeedParser.duration(from: clock) == seconds)
            #expect(PodcastFeedParser.chapterStart(from: clock) == seconds)
        }
        #expect(PodcastFeedParser.duration(from: "0:0:0") == nil)
        #expect(PodcastFeedParser.chapterStart(from: "0:0:0") == 0)
    }

    @Test func rejectsTotalsThatOverflowAsWellAsMalformedFields() {
        for clock in ["1e308:00", "2:1e308:10", "0::2", "-1:52", "1:2:3:4", "1:NaN", " inf ", ""] {
            #expect(PodcastFeedParser.duration(from: clock) == nil)
            #expect(PodcastFeedParser.chapterStart(from: clock) == nil)
        }
    }
}
