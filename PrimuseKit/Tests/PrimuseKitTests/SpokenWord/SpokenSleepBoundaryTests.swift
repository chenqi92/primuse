import Foundation
import Testing
@testable import PrimuseKit

struct SpokenSleepBoundaryTests {
    @Test func choicesSkipInvalidMarksAndStopAtTheFollowingChapter() {
        let choices = SpokenWordSleepChapter.choices(songID: "s", title: "Harbor", chapters: [
            .init(startTime: 30, title: "Blue", endTime: .infinity),
            .init(startTime: -1, title: "Invalid"),
            .init(startTime: .nan, title: "Unknown"),
            .init(startTime: 0, title: "Dawn", endTime: 12),
            .init(startTime: 10, title: "Bridge", endTime: 18),
            .init(startTime: 10, title: "Duplicate"),
            .init(startTime: 20, title: "Hill", endTime: 19),
        ])
        #expect(choices.map(\.title) == ["Dawn", "Bridge", "Hill", "Blue"])
        #expect(choices.map(\.endTime) == [10, 18, 30, nil])
        #expect(Set(choices.map(\.id)).count == choices.count)
    }

    @Test func naturalEndAndLaterItemRemainAvailableOnlyForValidClocks() throws {
        let choices = SpokenWordSleepChapter.choices(songID: "next", title: "Harbor", chapters: [
            .init(startTime: .infinity, title: "Missing"),
        ])
        #expect(choices == [SpokenWordSleepChapter(songID: "next", title: "Harbor")])
        let choice = try #require(choices.first)
        func select(_ position: Double, _ chapter: SpokenWordSleepChapter) -> SpokenWordSleepSelection? {
            SpokenWordSleepSelection(chapter: chapter, orderedSongIDs: ["now", "next"],
                                     currentSongID: "now", position: position, chapterRevision: nil)
        }
        #expect(select(.nan, choice) == nil)
        #expect(select(-1, choice) == nil)
        #expect(select(100, .init(songID: "next", title: "Blue", startTime: .nan)) == nil)
        #expect(select(100, .init(songID: "next", title: "Blue", endTime: 5)) != nil)
        #expect(select(100, .init(songID: "now", title: "Blue", endTime: 100)) == nil)
        #expect(select(100, choice)?.shouldStop(songID: "next", position: 200) == false)
    }
}
