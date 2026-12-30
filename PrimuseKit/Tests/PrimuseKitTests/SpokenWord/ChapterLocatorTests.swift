import Testing
@testable import PrimuseKit

struct ChapterLocatorTests {
    private typealias Policy = SpokenWordContentsPolicy
    private typealias Row = SpokenWordContentsRow

    private func bookRows() -> [Row] {
        (1...12).map { index in
            Row(kind: .item, itemID: "part-\(index)", number: index, title: "Mist \(index)",
                duration: 60, state: .unplayed, isNested: false)
        }
    }

    @Test func locatorTracksNestedPlaybackByIdentity() {
        var rows = bookRows()
        rows[1].state = .current(fraction: 0.3)
        #expect(Policy.currentChapterLocatorID(in: rows) == rows[1].id)
        let chapter = Row(kind: .chapter(index: 3, startTime: 19), itemID: rows[1].itemID,
                          number: 4, title: "Moon", duration: 4, state: .current(fraction: 0.1), isNested: true)
        rows.insert(chapter, at: 2)
        #expect(Policy.currentChapterLocatorID(in: rows) == chapter.id)
        rows.removeFirst()
        #expect(Policy.currentChapterLocatorID(in: rows) == chapter.id)
        rows[0].state = .finished
        rows[1].state = .finished
        rows[2].state = .current(fraction: 0)
        #expect(Policy.currentChapterLocatorID(in: rows) == rows[2].id)
    }

    @Test func resumeFallbackStillWorksWithoutOfferingAnInactiveDestination() {
        var rows = bookRows()
        #expect(Policy.currentChapterLocatorID(in: rows) == nil)
        #expect(Policy.initialRowIndex(in: rows, resumeItemID: rows[5].itemID) == 5)
        #expect(Policy.initialRowIndex(in: rows, resumeItemID: nil) == 0)
        rows[0].state = .current(fraction: 0)
        #expect(Policy.currentChapterLocatorID(in: Array(rows.prefix(3))) == nil)
    }
}
