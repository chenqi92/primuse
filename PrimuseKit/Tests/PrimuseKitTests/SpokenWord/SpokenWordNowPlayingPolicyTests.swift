import Foundation
import Testing
@testable import PrimuseKit

@Suite("Spoken word now playing")
struct SpokenWordNowPlayingPolicyTests {
    @Test("关联的歌词文件在首次读取、断网失败和重试时都保留文字稿入口")
    func referencedTranscriptRemainsAccessible() {
        for pending in [true, false] {
            #expect(SpokenWordNowPlayingPolicy.offersTranscript(
                hasLoadedText: false, documentReference: "/ASMR/Evening rain.lrc",
                isResolving: pending, previouslyHadText: false
            ))
        }
        #expect(SpokenWordNowPlayingPolicy.offersTranscript(
            hasLoadedText: true, documentReference: nil, isResolving: false, previouslyHadText: false
        ))
        #expect(SpokenWordNowPlayingPolicy.offersTranscript(
            hasLoadedText: false, documentReference: nil, isResolving: true, previouslyHadText: true
        ))
        #expect(!SpokenWordNowPlayingPolicy.offersTranscript(
            hasLoadedText: false, documentReference: "  ", isResolving: false, previouslyHadText: true
        ))
        #expect(!SpokenWordNowPlayingPolicy.offersTranscript(
            hasLoadedText: false, documentReference: nil, isResolving: true, previouslyHadText: false
        ))
    }

    private func item(
        _ id: String,
        duration: TimeInterval = 600,
        position: TimeInterval? = nil,
        finished: Bool = false
    ) -> SpokenWordBookItem {
        SpokenWordBookItem(
            id: id,
            title: "Part \(id)",
            albumTitle: "Book",
            duration: duration,
            position: position,
            finishedAt: finished ? Date(timeIntervalSince1970: 1) : nil
        )
    }

    private func book(_ items: [SpokenWordBookItem]) -> SpokenWordBook {
        SpokenWordBook(
            id: "book",
            title: "Book",
            author: "Narrator",
            items: items,
            resumeItemID: items.first?.id,
            lastListenedAt: nil
        )
    }

    private let chapters = [
        MediaChapter(startTime: 0, title: "One"),
        MediaChapter(startTime: 100, title: "Two"),
        MediaChapter(startTime: 250, title: "Three"),
    ]

    // MARK: Summary

    @Test("A book of several files numbers its files and counts the live play head")
    func multiFileSummary() {
        let book = book([
            item("a", finished: true),
            item("b", position: 60),
            item("c"),
        ])
        let summary = SpokenWordNowPlayingPolicy.summary(
            book: book,
            currentItemID: "b",
            position: 300,
            duration: 600,
            chapterCount: 0,
            currentChapterIndex: nil
        )
        #expect(summary.partIndex == 2)
        #expect(summary.partCount == 3)
        #expect(!summary.partsAreChapterMarks)
        // 600 heard + 300 of 600 = 900 of 1800.
        #expect(abs(summary.bookFraction - 0.5) < 0.0001)
        #expect(summary.bookRemaining == 900)
    }

    @Test("A finished item heard again still counts whole")
    func playingFinishedItemStaysFinished() {
        let summary = SpokenWordNowPlayingPolicy.summary(
            book: book([item("a", finished: true), item("b")]),
            currentItemID: "a",
            position: 0,
            duration: 600,
            chapterCount: 0,
            currentChapterIndex: nil
        )
        #expect(abs(summary.bookFraction - 0.5) < 0.0001)
        #expect(summary.bookRemaining == 600)
    }

    @Test("A one-file book is numbered by its chapter marks")
    func oneFileChapters() {
        let summary = SpokenWordNowPlayingPolicy.summary(
            book: book([item("a", duration: 400)]),
            currentItemID: "a",
            position: 120,
            duration: 400,
            chapterCount: 3,
            currentChapterIndex: 1
        )
        #expect(summary.partIndex == 2)
        #expect(summary.partCount == 3)
        #expect(summary.partsAreChapterMarks)
        #expect(summary.bookRemaining == 280)
    }

    @Test("One file without marks has no part number")
    func oneFileNoMarks() {
        let summary = SpokenWordNowPlayingPolicy.summary(
            book: nil,
            currentItemID: "x",
            position: 10,
            duration: 100,
            chapterCount: 0,
            currentChapterIndex: nil
        )
        #expect(summary.partIndex == nil)
        #expect(summary.partCount == nil)
        #expect(summary.bookRemaining == 90)
    }

    @Test("The part position alone numbers parts the way the summary does")
    func partPositionMatchesSummary() {
        let parts = book([item("a"), item("b"), item("c")])
        let cases: [(SpokenWordBook?, String, Int, Int?)] = [
            (parts, "b", 0, nil),
            (parts, "b", 4, 2),
            (parts, "missing", 5, 3),
            (nil, "x", 6, nil),
            (nil, "x", 1, 0),
            (nil, "x", 0, nil),
        ]
        for (book, current, chapterCount, chapterIndex) in cases {
            let summary = SpokenWordNowPlayingPolicy.summary(
                book: book,
                currentItemID: current,
                position: 10,
                duration: 600,
                chapterCount: chapterCount,
                currentChapterIndex: chapterIndex
            )
            let part = SpokenWordNowPlayingPolicy.partPosition(
                bookItemIDs: book?.items.map(\.id),
                currentItemID: current,
                chapterCount: chapterCount,
                currentChapterIndex: chapterIndex
            )
            #expect(part?.index == summary.partIndex)
            #expect(part?.count == summary.partCount)
            #expect((part?.isChapterMark ?? false) == summary.partsAreChapterMarks)
        }
    }

    @Test("An unknown duration means no time left is shown, never a guess")
    func unknownDuration() {
        let summary = SpokenWordNowPlayingPolicy.summary(
            book: book([item("a"), item("b", duration: 0)]),
            currentItemID: "a",
            position: 10,
            duration: 600,
            chapterCount: 0,
            currentChapterIndex: nil
        )
        #expect(summary.bookRemaining == nil)
        #expect(summary.partCount == 2)
    }

    @Test("Listening time follows the speed")
    func listeningTime() {
        #expect(SpokenWordNowPlayingPolicy.listeningTime(forContent: 3600, rate: 1.5) == 2400)
        #expect(SpokenWordNowPlayingPolicy.listeningTime(forContent: 3600, rate: 1) == 3600)
        // Clamped like the engine: 4× plays at 3×.
        #expect(SpokenWordNowPlayingPolicy.listeningTime(forContent: 3600, rate: 4) == 1200)
        #expect(SpokenWordNowPlayingPolicy.listeningTime(forContent: .nan, rate: 1) == 0)
    }

    @Test("Time left in the part runs to the next mark, or to the end of the file")
    func partRemaining() {
        #expect(SpokenWordNowPlayingPolicy.partRemaining(
            position: 120, duration: 400, chapters: chapters, currentChapterIndex: 1
        ) == 130)
        #expect(SpokenWordNowPlayingPolicy.partRemaining(
            position: 300, duration: 400, chapters: chapters, currentChapterIndex: 2
        ) == 100)
        #expect(SpokenWordNowPlayingPolicy.partRemaining(
            position: 30, duration: 90, chapters: [], currentChapterIndex: nil
        ) == 60)
        #expect(SpokenWordNowPlayingPolicy.partRemaining(
            position: 30, duration: 0, chapters: [], currentChapterIndex: nil
        ) == nil)
    }

    @Test("Bookmark ticks are fractions of the item, sorted, and never past its end")
    func bookmarkFractions() {
        let marks = [300.0, 50, 900].map {
            SpokenWordBookmark(songID: "a", position: $0, title: "m")
        }
        #expect(SpokenWordNowPlayingPolicy.bookmarkFractions(marks, duration: 600) == [50.0 / 600, 0.5])
        #expect(SpokenWordNowPlayingPolicy.bookmarkFractions(marks, duration: 0).isEmpty)
    }

    // MARK: Contents

    @Test("整轨只有一章时目录采用章节名，保持文件跳转和进度")
    func singleMarkNamesThePlayingFile() {
        let rows = SpokenWordContentsPolicy.rows(
            book: book([item("a", finished: true), item("b"), item("c")]),
            currentItemID: "b", currentItemTitle: "002_纸塔 第2集 归途（预告）",
            position: 150, duration: 600,
            chapters: [.init(startTime: 0, title: "  第2集 归途  ")], currentChapterIndex: 0
        )
        #expect(rows.map(\.title) == ["Part a", "第2集 归途", "Part c"])
        #expect(rows.map(\.number) == [1, 2, 3])
        #expect(rows[1].kind == .item)
        #expect(rows[1].state == .current(fraction: 0.25))
        #expect(rows[1].id == "item:b")
    }

    @Test("无效章节标题不遮住标签名，多章文件只显示文件标题")
    func singleMarkFallbacks() {
        func rows(_ marks: [MediaChapter]) -> [SpokenWordContentsRow] {
            SpokenWordContentsPolicy.rows(
                book: book([item("a"), item("b")]), currentItemID: "a",
                position: 150, duration: 600, chapters: marks, currentChapterIndex: 0
            )
        }
        #expect(rows([.init(startTime: 0, title: "  \n ")]).first?.title == "Part a")
        #expect(rows([.init(startTime: 60, title: "插曲")]).first?.title == "Part a")
        #expect(rows([.init(startTime: 0, title: "片头", endTime: 12)]).first?.title == "Part a")
        #expect(rows(chapters).map(\.title) == ["Part a", "Part b"])
    }

    @Test("播放标签可以替换旧文件名，其他行读取已启用的本地章节，播客保留单集名")
    func localTitleOverrides() {
        let stored = SpokenWordBookItem(id: "a", title: "001_旧标题", duration: 600, fileName: "书/001_旧标题.mp3")
        let book = book([stored, item("b"), item("c")])
        let saved: [String: [MediaChapter]] = [
            "b": [.init(startTime: 0, title: "已改章节")], "c": chapters
        ]
        let rows = SpokenWordContentsPolicy.rows(
            book: book, currentItemID: "a", currentItemTitle: "标签标题", position: 30, duration: 600,
            chapters: [], currentChapterIndex: nil, server: .init(fileTitles: ["b": "服务器标题"]),
            savedChapters: { saved[$0] }
        )
        #expect(rows.map(\.title) == ["标签标题", "已改章节", "Part c"])
        let podcast = SpokenWordContentsPolicy.rows(
            book: nil, currentItemID: "episode", currentItemTitle: "节目名", position: 30, duration: 600,
            chapters: [.init(startTime: 0, title: "片头")], currentChapterIndex: 0, isPodcast: true
        )
        #expect(podcast.map(\.title) == ["节目名"])
    }

    @Test("A book of several files lists them with their states")
    func contentsOfFiles() {
        let rows = SpokenWordContentsPolicy.rows(
            book: book([item("a", finished: true), item("b"), item("c", position: 300)]),
            currentItemID: "b",
            position: 150,
            duration: 600,
            chapters: [],
            currentChapterIndex: nil
        )
        #expect(rows.map(\.itemID) == ["a", "b", "c"])
        #expect(rows.map(\.number) == [1, 2, 3])
        #expect(rows[0].state == .finished)
        #expect(rows[1].state == .current(fraction: 0.25))
        #expect(rows[2].state == .inProgress(fraction: 0.5))
        #expect(rows.allSatisfy { !$0.isNested })
    }

    @Test("A book of several files stays one row per file, whichever file with marks is playing")
    func marksNeverExpandABook() {
        let items = (1...158).map { item("\($0)", finished: $0 < 108) }
        let rows = SpokenWordContentsPolicy.rows(
            book: book(items), currentItemID: "108", position: 1_000, duration: 2_083,
            chapters: [.init(startTime: 0, title: "第107集 纸船"), .init(startTime: 1, title: "第108集 归途")],
            currentChapterIndex: 1
        )
        #expect(rows.map(\.itemID) == items.map(\.id))
        #expect(rows.map(\.number) == Array(1...158))
        #expect(rows.allSatisfy { $0.kind == .item && !$0.isNested })
        #expect(rows.filter(\.isCurrent).map(\.id) == ["item:108"])
        #expect(rows[107].state == .current(fraction: 1_000.0 / 2_083))
        #expect(rows[107].duration == 2_083)
        #expect(SpokenWordContentsPolicy.currentChapterLocatorID(in: rows) == "item:108")
        #expect(SpokenWordContentsPolicy.initialRowIndex(in: rows, resumeItemID: "1") == 107)
    }

    @Test("A podcast of several episodes lists the playing episode's marks under it")
    func nestedEpisodeChapters() {
        let rows = SpokenWordContentsPolicy.rows(
            book: book([item("a", duration: 400), item("b")]),
            currentItemID: "a",
            position: 120,
            duration: 400,
            chapters: chapters,
            currentChapterIndex: 1,
            isPodcast: true
        )
        #expect(rows.count == 5)
        #expect(rows[0].kind == .item)
        #expect(rows[1].kind == .chapter(index: 0, startTime: 0))
        #expect(rows[1].isNested)
        #expect(rows[1].state == .finished)
        #expect(rows[2].state == .current(fraction: 20.0 / 150))
        #expect(rows[3].duration == 150)
        #expect(rows[3].state == .unplayed)
        #expect(rows[4].itemID == "b")
    }

    @Test("A one-file book lists its marks, not the file")
    func oneFileContents() {
        let rows = SpokenWordContentsPolicy.rows(
            book: book([item("a", duration: 400)]),
            currentItemID: "a",
            position: 260,
            duration: 400,
            chapters: chapters,
            currentChapterIndex: 2
        )
        #expect(rows.map(\.title) == ["One", "Two", "Three"])
        #expect(rows.allSatisfy { !$0.isNested })
        #expect(rows[2].duration == 150)
        #expect(rows[2].isCurrent)
    }

    @Test("Without a book the playing item is listed on its own")
    func noBook() {
        let rows = SpokenWordContentsPolicy.rows(
            book: nil,
            currentItemID: "x",
            currentItemTitle: "Lecture",
            position: 10,
            duration: 100,
            chapters: [],
            currentChapterIndex: nil
        )
        #expect(rows.count == 1)
        #expect(rows[0].title == "Lecture")
        #expect(rows[0].isCurrent)
    }

    @Test("The list opens on the playing row, else where the book resumes")
    func initialRow() {
        let rows = SpokenWordContentsPolicy.rows(
            book: book([item("a"), item("b"), item("c")]),
            currentItemID: nil,
            position: 0,
            duration: 0,
            chapters: [],
            currentChapterIndex: nil
        )
        #expect(SpokenWordContentsPolicy.initialRowIndex(in: rows, resumeItemID: "c") == 2)
        #expect(SpokenWordContentsPolicy.initialRowIndex(in: rows, resumeItemID: nil) == 0)
        #expect(SpokenWordContentsPolicy.initialRowIndex(in: [], resumeItemID: nil) == nil)

        let playing = SpokenWordContentsPolicy.rows(
            book: book([item("a", duration: 400), item("b")]),
            currentItemID: "a",
            position: 120,
            duration: 400,
            chapters: chapters,
            currentChapterIndex: 1
        )
        #expect(SpokenWordContentsPolicy.initialRowIndex(in: playing, resumeItemID: "b") == 0)

        // A one-file book opens on the mark being heard.
        let single = SpokenWordContentsPolicy.rows(
            book: book([item("a", duration: 400)]), currentItemID: "a", position: 120, duration: 400,
            chapters: chapters, currentChapterIndex: 1
        )
        #expect(SpokenWordContentsPolicy.initialRowIndex(in: single, resumeItemID: "a") == 1)
    }

    // MARK: Bookmarks

    @Test("Bookmarks come in reading order and carry their part number")
    func bookmarkEntries() {
        let byItem: [String: [SpokenWordBookmark]] = [
            "b": [SpokenWordBookmark(songID: "b", position: 90, title: "late"),
                  SpokenWordBookmark(songID: "b", position: 10, title: "early")],
            "a": [SpokenWordBookmark(songID: "a", position: 500, title: "first")],
        ]
        let entries = SpokenWordBookBookmarkPolicy.entries(itemIDs: ["a", "b"]) { byItem[$0] ?? [] }
        #expect(entries.map(\.bookmark.title) == ["first", "early", "late"])
        #expect(entries.map(\.partNumber) == [1, 2, 2])

        let single = SpokenWordBookBookmarkPolicy.entries(itemIDs: ["a"]) { byItem[$0] ?? [] }
        #expect(single.map(\.partNumber) == [nil])
    }

    // MARK: Moving between parts

    @Test("Previous goes back to the start of the chapter, then to the previous one")
    func previousPart() {
        #expect(SpokenWordPartNavigationPolicy.previous(
            position: 130, chapters: chapters, currentChapterIndex: 1, hasPreviousItem: true
        ) == .seekToChapter(1))
        #expect(SpokenWordPartNavigationPolicy.previous(
            position: 101, chapters: chapters, currentChapterIndex: 1, hasPreviousItem: true
        ) == .seekToChapter(0))
        // At the first mark the previous file comes next.
        #expect(SpokenWordPartNavigationPolicy.previous(
            position: 1, chapters: chapters, currentChapterIndex: 0, hasPreviousItem: true
        ) == .previousItem)
        #expect(SpokenWordPartNavigationPolicy.previous(
            position: 1, chapters: chapters, currentChapterIndex: 0, hasPreviousItem: false
        ) == .restartItem)
        #expect(SpokenWordPartNavigationPolicy.previous(
            position: 40, chapters: [], currentChapterIndex: nil, hasPreviousItem: true
        ) == .restartItem)
        #expect(SpokenWordPartNavigationPolicy.previous(
            position: 2, chapters: [], currentChapterIndex: nil, hasPreviousItem: true
        ) == .previousItem)
    }

    @Test("Next moves through the marks, then to the next file")
    func nextPart() {
        #expect(SpokenWordPartNavigationPolicy.next(
            chapters: chapters, currentChapterIndex: 0, hasNextItem: true
        ) == .seekToChapter(1))
        #expect(SpokenWordPartNavigationPolicy.next(
            chapters: chapters, currentChapterIndex: nil, hasNextItem: true
        ) == .seekToChapter(0))
        #expect(SpokenWordPartNavigationPolicy.next(
            chapters: chapters, currentChapterIndex: 2, hasNextItem: true
        ) == .nextItem)
        #expect(SpokenWordPartNavigationPolicy.next(
            chapters: chapters, currentChapterIndex: 2, hasNextItem: false
        ) == .none)
        #expect(!SpokenWordPartNavigationPolicy.canGoNext(
            chapters: [], currentChapterIndex: nil, hasNextItem: false
        ))
    }
}

@Suite("Podcast queue navigation")
struct PodcastQueueNavigationPolicyTests {
    @Test func neighboursAcrossShowsAreEpisodes() {
        // 0、1、2 是不同节目的单集,3 是插进来的歌。
        let episodes = [true, true, true, false]
        let isEpisode: (Int) -> Bool = { episodes[$0] }
        #expect(PodcastQueueNavigationPolicy.adjacentEpisodeIndex(currentIndex: 1, offset: 1, count: 4, isEpisode: isEpisode) == 2)
        #expect(PodcastQueueNavigationPolicy.adjacentEpisodeIndex(currentIndex: 1, offset: -1, count: 4, isEpisode: isEpisode) == 0)
        #expect(PodcastQueueNavigationPolicy.adjacentEpisodeIndex(currentIndex: 2, offset: 1, count: 4, isEpisode: isEpisode) == nil)
        #expect(PodcastQueueNavigationPolicy.adjacentEpisodeIndex(currentIndex: 0, offset: -1, count: 4, isEpisode: isEpisode) == nil)
        #expect(PodcastQueueNavigationPolicy.adjacentEpisodeIndex(currentIndex: 1, offset: 0, count: 4, isEpisode: isEpisode) == nil)
        // 位置已经不在队列里(队列刚被清掉)。
        #expect(PodcastQueueNavigationPolicy.adjacentEpisodeIndex(currentIndex: 5, offset: 1, count: 4, isEpisode: isEpisode) == nil)
    }

    @Test func sideButtonsSayChapterUntilTheLastOne() {
        #expect(PodcastQueueNavigationPolicy.backwardUnit(chapterCount: 0) == .episode)
        #expect(PodcastQueueNavigationPolicy.backwardUnit(chapterCount: 4) == .chapter)
        #expect(PodcastQueueNavigationPolicy.forwardUnit(chapterCount: 0, currentChapterIndex: nil) == .episode)
        #expect(PodcastQueueNavigationPolicy.forwardUnit(chapterCount: 4, currentChapterIndex: nil) == .chapter)
        #expect(PodcastQueueNavigationPolicy.forwardUnit(chapterCount: 4, currentChapterIndex: 2) == .chapter)
        #expect(PodcastQueueNavigationPolicy.forwardUnit(chapterCount: 4, currentChapterIndex: 3) == .episode)
    }
}
