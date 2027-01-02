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

    @Test func locatorFollowsTheFileOfABookAndTheMarkOfAOneFileBook() {
        let marks = (0..<8).map { MediaChapter(startTime: Double($0) * 10, title: "Moon \($0)") }
        func rows(files: Int) -> [Row] {
            let items = (1...files).map { SpokenWordBookItem(id: "part-\($0)", title: "Mist \($0)", duration: 80) }
            let book = SpokenWordBook(id: "mist", title: "Mist", author: nil, items: items,
                                      resumeItemID: nil, lastListenedAt: nil)
            return Policy.rows(book: book, currentItemID: "part-1", position: 35, duration: 80,
                               chapters: marks, currentChapterIndex: 3)
        }
        #expect(Policy.currentChapterLocatorID(in: rows(files: 12)) == "item:part-1")
        #expect(Policy.currentChapterLocatorID(in: rows(files: 1)) == "chapter:part-1:3")
        // 目录只按文件数行，正在放的文件带多少标记都不会让一本短书多出定位按钮。
        #expect(Policy.currentChapterLocatorID(in: rows(files: 3)) == nil)
    }

    @Test func locatorTracksNestedEpisodeMarksByIdentity() {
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
