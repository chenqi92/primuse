import Foundation
import Testing
@testable import PrimuseKit

@Suite("Book progress without regrouping the library")
struct SpokenWordBookProgressIndexTests {
    private func chapter(_ id: String, book: String, track: Int, duration: Double = 600) -> SpokenWordBookItem {
        .init(id: id, title: "Chapter \(track)", albumTitle: book, trackNumber: track,
              duration: duration, fileName: "/\(book)/\(track).mp3", sourceID: "fixture")
    }

    @Test("Progress, completion, replay and reset match a fresh grouping")
    func matchesFreshGrouping() {
        let items = [chapter("a1", book: "Book A", track: 1), chapter("a2", book: "Book A", track: 2, duration: 0),
                     chapter("b1", book: "Book B", track: 1)]
        let date = Date(timeIntervalSince1970: 1_000)
        let states: [[String: SpokenWordBookProgressIndex.Progress]] = [
            ["a1": .init(position: 30, duration: 900, updatedAt: date)],
            ["a1": .init(finishedAt: date), "a2": .init(position: 60, duration: 300, updatedAt: date.addingTimeInterval(15))],
            ["a1": .init(finishedAt: date), "a2": .init(finishedAt: date.addingTimeInterval(30))],
            ["a1": .init(position: 15, updatedAt: date.addingTimeInterval(45), finishedAt: date),
             "a2": .init(finishedAt: date.addingTimeInterval(30)), "b1": .init(position: 40, updatedAt: date)],
            [:]
        ]
        var index = SpokenWordBookProgressIndex(items: items)
        for state in states {
            index.update(state)
            let expected = SpokenWordBookGrouping.books(from: items.map { item in
                var updated = item
                updated.position = state[item.id]?.position
                updated.positionUpdatedAt = state[item.id]?.updatedAt
                updated.finishedAt = state[item.id]?.finishedAt
                if item.duration <= 0 { updated.duration = state[item.id]?.duration ?? 0 }
                return updated
            })
            #expect(index.books == expected)
            #expect(index.update(state) == 0)
        }
    }

    @Test("Repeated single-chapter updates only rebuild its book")
    func largeLibraryUpdatesOneBook() {
        let items = (0..<10_000).map { chapter("item-\($0)", book: "Book \($0 / 100)", track: $0 % 100 + 1) }
        var index = SpokenWordBookProgressIndex(items: items)
        let unaffected = index.books.first { $0.items.first?.id == "item-100" }
        for tick in 1...80 {
            #expect(index.update(["item-0": .init(position: Double(tick * 15),
                        updatedAt: Date(timeIntervalSince1970: Double(tick * 15)))]) == 1)
        }
        #expect(index.books.first { $0.id == unaffected?.id } == unaffected)
        #expect(index.books.first?.resumeItemID == "item-0")
    }

    @Test("Unrelated podcast or removed chapter progress does not touch the books")
    func ignoresForeignProgress() {
        var index = SpokenWordBookProgressIndex(items: [chapter("a1", book: "Book A", track: 1)])
        #expect(index.update(["podcast": .init(position: 30, updatedAt: Date())]) == 0)
        #expect(index.books.first?.lastListenedAt == nil)
        #expect(index.update([:]) == 0)
    }
}

@Suite("Spoken word bookmarks")
struct SpokenWordBookmarkPolicyTests {
    private func mark(_ position: TimeInterval, at created: Date = Date()) -> SpokenWordBookmark {
        SpokenWordBookmark(songID: "s", position: position, title: "m", createdAt: created)
    }

    @Test("Bookmarks stay ordered by position")
    func ordered() {
        var list: [SpokenWordBookmark] = []
        list = SpokenWordBookmarkPolicy.inserting(mark(120), into: list)
        list = SpokenWordBookmarkPolicy.inserting(mark(30), into: list)
        list = SpokenWordBookmarkPolicy.inserting(mark(600), into: list)
        #expect(list.map(\.position) == [30, 120, 600])
    }

    @Test("A press within two seconds of an existing mark is the same mark")
    func duplicateCollapsed() {
        var list = SpokenWordBookmarkPolicy.inserting(mark(100), into: [])
        list = SpokenWordBookmarkPolicy.inserting(mark(101.5), into: list)
        #expect(list.count == 1)
        list = SpokenWordBookmarkPolicy.inserting(mark(103), into: list)
        #expect(list.count == 2)
    }

    @Test("Invalid positions are ignored")
    func invalidIgnored() {
        #expect(SpokenWordBookmarkPolicy.inserting(mark(-1), into: []).isEmpty)
        #expect(SpokenWordBookmarkPolicy.inserting(mark(.nan), into: []).isEmpty)
    }

    @Test("Past the cap the oldest mark goes, not the earliest position")
    func capDropsOldest() {
        var list: [SpokenWordBookmark] = []
        let base = Date(timeIntervalSince1970: 1_000)
        for index in 0..<SpokenWordBookmarkPolicy.maximumPerItem {
            // Later positions were created earlier, so the cap must remove the
            // largest position rather than the smallest.
            let created = base.addingTimeInterval(TimeInterval(-index))
            list = SpokenWordBookmarkPolicy.inserting(mark(TimeInterval(index * 10), at: created), into: list)
        }
        let newest = mark(9_999, at: base.addingTimeInterval(10))
        list = SpokenWordBookmarkPolicy.inserting(newest, into: list)
        #expect(list.count == SpokenWordBookmarkPolicy.maximumPerItem)
        #expect(list.contains { $0.id == newest.id })
        let droppedPosition = TimeInterval((SpokenWordBookmarkPolicy.maximumPerItem - 1) * 10)
        #expect(!list.contains { $0.position == droppedPosition })
    }
}

@Suite("Spoken word playback rate")
struct SpokenWordPlaybackRatePolicyTests {
    @Test("The spoken-word rate applies only to spoken word")
    func rateFollowsItem() {
        #expect(SpokenWordPlaybackRatePolicy.effectiveRate(
            isSpokenWord: true, musicRate: 1, spokenWordRate: 1.5, rateAllowed: true) == 1.5)
        #expect(SpokenWordPlaybackRatePolicy.effectiveRate(
            isSpokenWord: false, musicRate: 1, spokenWordRate: 1.5, rateAllowed: true) == 1)
        #expect(SpokenWordPlaybackRatePolicy.effectiveRate(
            isSpokenWord: false, musicRate: 0.75, spokenWordRate: 1.5, rateAllowed: true) == 0.75)
    }

    @Test("Passthrough output plays everything at 1×")
    func passthrough() {
        #expect(SpokenWordPlaybackRatePolicy.effectiveRate(
            isSpokenWord: true, musicRate: 1, spokenWordRate: 2, rateAllowed: false) == 1)
    }

    @Test("Rates are clamped to what the time-pitch unit handles well")
    func clamped() {
        #expect(SpokenWordPlaybackRatePolicy.clamped(4) == 3)
        #expect(SpokenWordPlaybackRatePolicy.clamped(3) == 3)
        #expect(SpokenWordPlaybackRatePolicy.clamped(0.1) == 0.5)
        #expect(SpokenWordPlaybackRatePolicy.clamped(.nan) == 1)
        #expect(SpokenWordPlaybackRatePolicy.clamped(1.25) == 1.25)
        #expect(SpokenWordPlaybackRatePolicy.clampedEngineRate(2.75, isSpokenWord: true) == 2.75)
        #expect(SpokenWordPlaybackRatePolicy.clampedEngineRate(2.75, isSpokenWord: false) == 2.0)
    }

    @Test("Labels drop trailing zeros")
    func labels() {
        #expect(SpokenWordPlaybackRatePolicy.label(for: 1) == "1×")
        #expect(SpokenWordPlaybackRatePolicy.label(for: 1.5) == "1.5×")
        #expect(SpokenWordPlaybackRatePolicy.label(for: 1.25) == "1.25×")
        #expect(SpokenWordPlaybackRatePolicy.label(for: 2) == "2×")
        #expect(SpokenWordPlaybackRatePolicy.label(for: 3) == "3×")
    }

    @Test("Stepping moves one preset at a time and stops at the ends")
    func adjacentPresets() {
        #expect(SpokenWordPlaybackRatePolicy.adjacentPreset(to: 1, faster: true) == 1.25)
        #expect(SpokenWordPlaybackRatePolicy.adjacentPreset(to: 1, faster: false) == 0.75)
        #expect(SpokenWordPlaybackRatePolicy.adjacentPreset(to: 2, faster: true) == 2.5)
        #expect(SpokenWordPlaybackRatePolicy.adjacentPreset(to: 3, faster: true) == nil)
        #expect(SpokenWordPlaybackRatePolicy.adjacentPreset(to: 0.75, faster: false) == nil)
        // 不在档位上的值落到相邻档。
        #expect(SpokenWordPlaybackRatePolicy.adjacentPreset(to: 1.1, faster: true) == 1.25)
        #expect(SpokenWordPlaybackRatePolicy.adjacentPreset(to: 1.1, faster: false) == 1.0)
        #expect(SpokenWordPlaybackRatePolicy.adjacentPreset(to: 0.5, faster: false) == nil)
        #expect(SpokenWordPlaybackRatePolicy.adjacentPreset(to: 0.5, faster: true) == 0.75)
        // 浮点误差不算换档。
        #expect(SpokenWordPlaybackRatePolicy.adjacentPreset(to: 1.2500001, faster: true) == 1.5)
    }

    @Test("Non-linear slider stops provide fine 0.05x precision in the speech sweet spot up to 3x")
    func sliderStopsAndFineStepping() {
        let stops = SpokenWordPlaybackRatePolicy.sliderStops
        #expect(stops.first == 0.5)
        #expect(stops.last == 3.0)
        for pair in zip(stops, stops.dropFirst()) {
            #expect(pair.0 < pair.1)
        }
        #expect(SpokenWordPlaybackRatePolicy.adjacentSliderStop(to: 1.0, faster: true) == 1.05)
        #expect(SpokenWordPlaybackRatePolicy.adjacentSliderStop(to: 1.0, faster: false) == 0.95)
        #expect(SpokenWordPlaybackRatePolicy.adjacentSliderStop(to: 1.5, faster: true) == 1.6)
        #expect(SpokenWordPlaybackRatePolicy.adjacentSliderStop(to: 2.0, faster: true) == 2.25)
        #expect(SpokenWordPlaybackRatePolicy.adjacentSliderStop(to: 3.0, faster: true) == nil)
        #expect(SpokenWordPlaybackRatePolicy.adjacentSliderStop(to: 0.5, faster: false) == nil)

        let idx = SpokenWordPlaybackRatePolicy.nearestSliderIndex(for: 1.16)
        #expect(SpokenWordPlaybackRatePolicy.rate(forSliderIndex: idx) == 1.15)
        #expect(SpokenWordPlaybackRatePolicy.rate(forSliderIndex: -5) == 0.5)
        #expect(SpokenWordPlaybackRatePolicy.rate(forSliderIndex: 999) == 3.0)
    }

    @Test("The car's rate button walks every preset and wraps from the fastest to the slowest")
    func cycledPresets() {
        #expect(SpokenWordPlaybackRatePolicy.cycledPreset(after: 1) == 1.25)
        #expect(SpokenWordPlaybackRatePolicy.cycledPreset(after: 3) == 0.75)
        #expect(SpokenWordPlaybackRatePolicy.cycledPreset(after: 1.1) == 1.25)
        #expect(SpokenWordPlaybackRatePolicy.cycledPreset(after: 0.5) == 0.75)
        #expect(SpokenWordPlaybackRatePolicy.cycledPreset(after: .nan) == 1.25)
        var rate: Float = 0.75
        var visited: [Float] = []
        for _ in SpokenWordPlaybackRatePolicy.presets {
            visited.append(rate)
            rate = SpokenWordPlaybackRatePolicy.cycledPreset(after: rate)
        }
        #expect(visited == SpokenWordPlaybackRatePolicy.presets)
        #expect(rate == 0.75)
    }
}

@Suite("Spoken word skip intervals")
struct SpokenWordSkipIntervalTests {
    @Test("Stored values snap to an interval that has a glyph")
    func snapping() {
        #expect(SpokenWordSkipPolicy.clampedInterval(15) == 15)
        #expect(SpokenWordSkipPolicy.clampedInterval(20) == 15)
        #expect(SpokenWordSkipPolicy.clampedInterval(25) == 30)
        #expect(SpokenWordSkipPolicy.clampedInterval(0) == 5)
        #expect(SpokenWordSkipPolicy.clampedInterval(500) == 90)
    }

    @Test("Symbol names match SF Symbols")
    func symbols() {
        #expect(SpokenWordSkipPolicy.symbolName(forward: true, interval: 30) == "goforward.30")
        #expect(SpokenWordSkipPolicy.symbolName(forward: false, interval: 15) == "gobackward.15")
        #expect(SpokenWordSkipPolicy.symbolName(forward: false, interval: 12) == "gobackward.10")
    }
}

@Suite("Sleep at chapter end")
struct SpokenWordChapterSleepPolicyTests {
    @Test("Stops once the head moves past the armed chapter")
    func stopsForward() {
        #expect(!SpokenWordChapterSleepPolicy.shouldStop(lockedChapterIndex: 3, currentChapterIndex: 3))
        #expect(SpokenWordChapterSleepPolicy.shouldStop(lockedChapterIndex: 3, currentChapterIndex: 4))
        #expect(SpokenWordChapterSleepPolicy.shouldStop(lockedChapterIndex: 3, currentChapterIndex: 6))
    }

    @Test("Rewinding into an earlier chapter keeps the timer armed")
    func rewindKeepsArmed() {
        #expect(!SpokenWordChapterSleepPolicy.shouldStop(lockedChapterIndex: 3, currentChapterIndex: 2))
        #expect(!SpokenWordChapterSleepPolicy.shouldStop(lockedChapterIndex: 3, currentChapterIndex: nil))
    }
}

@Suite("Spoken word books")
struct SpokenWordBookGroupingTests {
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    private func chapter(
        _ id: String,
        album: String? = "Dustmere",
        author: String? = "Frank Testwood",
        disc: Int? = nil,
        track: Int?,
        duration: TimeInterval = 3600,
        file: String = "",
        position: TimeInterval? = nil,
        updated: TimeInterval? = nil,
        finished: TimeInterval? = nil
    ) -> SpokenWordBookItem {
        SpokenWordBookItem(
            id: id,
            title: "Chapter " + id,
            albumTitle: album,
            albumArtist: author,
            discNumber: disc,
            trackNumber: track,
            duration: duration,
            fileName: file.isEmpty ? id + ".m4b" : file,
            position: position,
            positionUpdatedAt: updated.map { t0.addingTimeInterval($0) },
            finishedAt: finished.map { t0.addingTimeInterval($0) }
        )
    }

    @Test("Items sharing an album and author form one book in track order")
    func groupsByAlbum() {
        let books = SpokenWordBookGrouping.books(from: [
            chapter("c", track: 3),
            chapter("a", track: 1),
            chapter("b", track: 2),
        ])
        #expect(books.count == 1)
        #expect(books[0].title == "Dustmere")
        #expect(books[0].author == "Frank Testwood")
        #expect(books[0].items.map(\.id) == ["a", "b", "c"])
    }

    @Test("An open book is found again after its first tags rename it")
    func followsBookAcrossFirstTagRead() {
        func file(_ number: Int, album: String? = nil) -> SpokenWordBookItem {
            SpokenWordBookItem(
                id: "c\(number)", title: "Chapter-\(number)", albumTitle: album, duration: 30,
                fileName: "/Books/Novel/Chapter-\(number).mp3", sourceID: "s"
            )
        }
        let untagged = SpokenWordBookGrouping.books(from: (1...4).map { file($0) })
        #expect(untagged.count == 1)
        let opened = untagged[0]
        let chapters = Set(opened.items.map(\.id))

        // The backfill reads chapter 1 first: the folder's untagged files join its album.
        let regrouped = SpokenWordBookGrouping.books(from: [file(1, album: "QA Book")] + (2...4).map { file($0) })
        #expect(regrouped.count == 1)
        #expect(regrouped[0].id != opened.id)
        #expect(SpokenWordBookGrouping.bookID(holdingMostOf: chapters, among: regrouped) == regrouped[0].id)

        let other = SpokenWordBookGrouping.books(from: [chapter("x", album: "Other", track: 1)])
        #expect(SpokenWordBookGrouping.bookID(holdingMostOf: chapters, among: other + regrouped) == regrouped[0].id)
        #expect(SpokenWordBookGrouping.bookID(holdingMostOf: chapters, among: other) == nil)
        #expect(SpokenWordBookGrouping.bookID(holdingMostOf: [], among: regrouped) == nil)
    }

    @Test("Album matching ignores case, width and surrounding space")
    func albumMatchingIsLenient() {
        let books = SpokenWordBookGrouping.books(from: [
            chapter("a", album: "dustmere ", track: 1),
            chapter("b", album: "DUSTMERE", track: 2),
        ])
        #expect(books.count == 1)
    }

    @Test("Different authors with the same album title are different books")
    func authorSeparates() {
        let books = SpokenWordBookGrouping.books(from: [
            chapter("a", author: "Reader One", track: 1),
            chapter("b", author: "Reader Two", track: 1),
        ])
        #expect(books.count == 2)
    }

    @Test("An item without an album is its own book, titled by the item")
    func loneItem() {
        let books = SpokenWordBookGrouping.books(from: [
            chapter("solo", album: nil, track: nil),
        ])
        #expect(books.count == 1)
        #expect(books[0].title == "Chapter solo")
        #expect(books[0].items.count == 1)
    }

    @Test("Discs order before tracks, and file names break ties")
    func discThenTrackThenFile() {
        // Names without numbers leave the order to the tags.
        let books = SpokenWordBookGrouping.books(from: [
            chapter("d2t1", disc: 2, track: 1, file: "Mor'Vane.m4b"),
            chapter("d1t2", disc: 1, track: 2, file: "Arvenhold.m4b"),
            chapter("d1t1", disc: 1, track: 1, file: "Atholmere.m4b"),
            chapter("f10", track: nil, file: "Part 10.mp3"),
            chapter("f2", track: nil, file: "Part 2.mp3"),
        ])
        #expect(books[0].items.map(\.id) == ["d1t1", "d1t2", "f2", "f10", "d2t1"])
    }

    @Test("A chapter missing its track goes by the names when every name is numbered")
    func numberedNamesOrderWhenATrackIsMissing() {
        // A server reports track 0 as none: "0-1" would sink below the rest.
        let books = SpokenWordBookGrouping.books(from: [
            chapter("b", track: 1, file: "1-5.mp3"),
            chapter("c", track: 3, file: "3-6.mp3"),
            chapter("a", track: nil, file: "0-1.mp3"),
            chapter("d", track: 1, file: "1-12.mp3"),
        ])
        #expect(books[0].items.map(\.id) == ["a", "b", "d", "c"])
    }

    @Test("Tracks two chapters share give way to the numbered names")
    func numberedNamesOrderWhenTracksRepeat() {
        let books = SpokenWordBookGrouping.books(from: [
            chapter("143", track: 1, file: "第143集.mp3"),
            chapter("001", track: 1, file: "第001集.mp3"),
            chapter("016", track: 2, file: "第016集.mp3"),
        ])
        #expect(books[0].items.map(\.id) == ["001", "016", "143"])
    }

    @Test("Compound numbers in names order part by part, as numbers")
    func compoundNumberedNamesOrderNaturally() {
        let books = SpokenWordBookGrouping.books(from: [
            chapter("10-1", track: nil, file: "10-1.mp3"),
            chapter("2-1", track: nil, file: "2-1.mp3"),
            chapter("1-10", track: nil, file: "1-10.mp3"),
            chapter("1-2", track: nil, file: "1-2.mp3"),
            chapter("1-1", track: nil, file: "1-1.mp3"),
        ])
        #expect(books[0].items.map(\.id) == ["1-1", "1-2", "1-10", "2-1", "10-1"])
    }

    @Test("Dotted compound numbers order the same way")
    func dottedNumberedNamesOrderNaturally() {
        let books = SpokenWordBookGrouping.books(from: [
            chapter("10.1", track: nil, file: "10.1 尾声.mp3"),
            chapter("1.10", track: nil, file: "1.10 夜航.mp3"),
            chapter("2.1", track: nil, file: "2.1 归途.mp3"),
            chapter("1.2", track: nil, file: "1.2 风起.mp3"),
            chapter("1.1", track: nil, file: "1.1 序章.mp3"),
        ])
        #expect(books[0].items.map(\.id) == ["1.1", "1.2", "1.10", "2.1", "10.1"])
    }

    @Test("Tracks restarting in every part give way to the compound names")
    func compoundNamesOrderWhenTracksRestart() {
        let books = SpokenWordBookGrouping.books(from: [
            chapter("10-1", track: 1, file: "10-1.mp3"),
            chapter("2-1", track: 1, file: "2-1.mp3"),
            chapter("1-2", track: 2, file: "1-2.mp3"),
            chapter("1-1", track: 1, file: "1-1.mp3"),
        ])
        #expect(books[0].items.map(\.id) == ["1-1", "1-2", "2-1", "10-1"])
    }

    @Test("Tracks that place every chapter keep deciding")
    func completeTracksStillDecide() {
        let books = SpokenWordBookGrouping.books(from: [
            chapter("b", track: 1, file: "Part 2.mp3"),
            chapter("a", track: 2, file: "Part 1.mp3"),
        ])
        #expect(books[0].items.map(\.id) == ["b", "a"])
    }

    @Test("Names without a number for every chapter leave the tags in charge")
    func unnumberedNamesKeepTagOrder() {
        let books = SpokenWordBookGrouping.books(from: [
            chapter("intro", track: nil, file: "Introduction.mp3"),
            chapter("two", track: 2, file: "02.mp3"),
            chapter("one", track: 1, file: "01.mp3"),
        ])
        #expect(books[0].items.map(\.id) == ["one", "two", "intro"])
    }

    @Test("Continue picks the most recently heard unfinished chapter")
    func resumeMostRecent() {
        let books = SpokenWordBookGrouping.books(from: [
            chapter("1", track: 1, finished: 10),
            chapter("2", track: 2, position: 600, updated: 50),
            chapter("3", track: 3, position: 100, updated: 20),
        ])
        let book = books[0]
        #expect(book.resumeItemID == "2")
        #expect(book.isInProgress)
        #expect(book.finishedCount == 1)
        #expect(book.lastListenedAt == t0.addingTimeInterval(50))
    }

    @Test("With nothing part-heard, continue is the first unfinished chapter")
    func resumeFirstUnfinished() {
        let books = SpokenWordBookGrouping.books(from: [
            chapter("1", track: 1, finished: 10),
            chapter("2", track: 2, finished: 20),
            chapter("3", track: 3),
            chapter("4", track: 4),
        ])
        #expect(books[0].resumeItemID == "3")
        #expect(books[0].isInProgress)
    }

    @Test("A finished book has no resume item and leaves the continue shelf")
    func finishedBook() {
        let books = SpokenWordBookGrouping.books(from: [
            chapter("1", track: 1, finished: 10),
            chapter("2", track: 2, finished: 20),
        ])
        #expect(books[0].resumeItemID == nil)
        #expect(books[0].isFinished)
        #expect(!books[0].isInProgress)
        #expect(!books[0].canContinue)
        #expect(books[0].fractionComplete == 1)
    }

    @Test("Archived books leave the car, the widget and Siri's continue")
    func archivedBooksLeaveContinueSurfaces() throws {
        let books = SpokenWordBookGrouping.books(from: [
            chapter("a1", track: 1, position: 100, updated: 50),
            chapter("b1", album: "Emma", author: "Jane Testwell", track: 1, position: 100, updated: 40),
        ])
        let archivedID = try #require(books.first { $0.items.contains { $0.id == "a1" } }).id
        let archived: Set<String> = [archivedID]

        let car = SpokenWordCarPlayShelfPolicy.sections(from: books, archivedBookIDs: archived, limit: 10)
            .flatMap(\.books)
        #expect(car.count == 1)
        #expect(!car.contains { $0.id == archivedID })
        #expect(!SpokenWordWidgetPolicy.shelfBooks(from: books, archivedBookIDs: archived).contains { $0.id == archivedID })
        #expect(SiriListeningCatalog.bookToContinue(books)?.id == archivedID)
        #expect(SiriListeningCatalog.bookToContinue(books, archivedBookIDs: archived)?.id != archivedID)
        #expect(!SiriListeningCatalog.shortcutBooks(books, archivedBookIDs: archived).contains { $0.id == archivedID })
    }

    @Test("A finished book heard again stays finished and continues from the replay")
    func finishedBookHeardAgain() {
        let books = SpokenWordBookGrouping.books(from: [
            chapter("1", track: 1, finished: 10),
            chapter("2", track: 2, position: 300, updated: 40, finished: 20),
        ])
        let book = books[0]
        #expect(book.isFinished)
        #expect(!book.isInProgress)
        #expect(book.canContinue)
        #expect(book.resumeItemID == "2")
        #expect(book.fractionComplete == 1)
        #expect(SpokenWordCarPlayShelfPolicy.startItemID(for: book) == "2")
        let sections = SpokenWordCarPlayShelfPolicy.sections(from: books, limit: 10)
        #expect(sections.map(\.section) == [.finished])
    }

    @Test("An untouched book is not in progress and starts at chapter one")
    func untouchedBook() {
        let books = SpokenWordBookGrouping.books(from: [
            chapter("1", track: 1),
            chapter("2", track: 2),
        ])
        #expect(!books[0].isInProgress)
        #expect(books[0].resumeItemID == "1")
        #expect(books[0].fractionComplete == 0)
        #expect(books[0].remainingDuration == 7200)
    }

    @Test("Progress weighs chapters by duration")
    func durationWeightedProgress() {
        let books = SpokenWordBookGrouping.books(from: [
            chapter("1", track: 1, duration: 100, finished: 1),
            chapter("2", track: 2, duration: 300, position: 150, updated: 2),
        ])
        // 100 finished + 150 of 300 = 250 of 400.
        #expect(abs(books[0].fractionComplete - 0.625) < 0.0001)
        #expect(books[0].remainingDuration == 150)
    }

    @Test("Books in progress come first, most recent first, then by title")
    func shelfOrder() {
        let books = SpokenWordBookGrouping.books(from: [
            chapter("z1", album: "Zeta", track: 1),
            chapter("a1", album: "Alpha", track: 1),
            chapter("m1", album: "Middle", track: 1, position: 60, updated: 10),
            chapter("n1", album: "Newest", track: 1, position: 60, updated: 99),
            chapter("f1", album: "Finished", track: 1, finished: 200),
        ])
        #expect(books.map(\.title) == ["Newest", "Middle", "Alpha", "Finished", "Zeta"])
    }
}

@Suite("Spoken word on CarPlay")
struct SpokenWordCarPlayShelfPolicyTests {
    private let base = Date(timeIntervalSince1970: 10_000)

    private func books() -> [SpokenWordBook] {
        SpokenWordBookGrouping.books(from: [
            // Heard an hour ago, part way.
            .init(id: "a1", title: "1", albumTitle: "Older", trackNumber: 1, duration: 600,
                  position: 100, positionUpdatedAt: base.addingTimeInterval(-3600)),
            .init(id: "a2", title: "2", albumTitle: "Older", trackNumber: 2, duration: 600),
            // Heard a minute ago, chapter 1 done, chapter 2 started.
            .init(id: "b1", title: "1", albumTitle: "Recent", trackNumber: 1, duration: 600,
                  finishedAt: base.addingTimeInterval(-600)),
            .init(id: "b2", title: "2", albumTitle: "Recent", trackNumber: 2, duration: 600,
                  position: 30, positionUpdatedAt: base.addingTimeInterval(-60)),
            // Never started.
            .init(id: "c1", title: "1", albumTitle: "Untouched", trackNumber: 1, duration: 600),
            // Finished.
            .init(id: "d1", title: "1", albumTitle: "Done", trackNumber: 1, duration: 600,
                  finishedAt: base.addingTimeInterval(-7200)),
        ])
    }

    @Test("In progress first, most recent first; then the shelf; then finished")
    func order() {
        let sections = SpokenWordCarPlayShelfPolicy.sections(from: books(), limit: 12)
        #expect(sections.map(\.section) == [.continueListening, .shelf, .finished])
        #expect(sections[0].books.map(\.title) == ["Recent", "Older"])
        #expect(sections[1].books.map(\.title) == ["Untouched"])
        #expect(sections[2].books.map(\.title) == ["Done"])
    }

    @Test("The row limit cuts from the end, never the book being listened to")
    func limit() {
        let sections = SpokenWordCarPlayShelfPolicy.sections(from: books(), limit: 3)
        #expect(sections.map(\.section) == [.continueListening, .shelf])
        #expect(sections.flatMap(\.books).map(\.title) == ["Recent", "Older", "Untouched"])
        #expect(SpokenWordCarPlayShelfPolicy.sections(from: books(), limit: 0).isEmpty)
        #expect(SpokenWordCarPlayShelfPolicy.sections(from: [], limit: 10).isEmpty)
    }

    @Test("Playing a book resumes where it was left, or honours the chapter asked for")
    func start() {
        let recent = books().first { $0.title == "Recent" }!
        #expect(SpokenWordCarPlayShelfPolicy.startItemID(for: recent) == "b2")
        #expect(SpokenWordCarPlayShelfPolicy.startItemID(for: recent, requested: "b1") == "b1")
        #expect(SpokenWordCarPlayShelfPolicy.startItemID(for: recent, requested: "nope") == "b2")
        let untouched = books().first { $0.title == "Untouched" }!
        #expect(SpokenWordCarPlayShelfPolicy.startItemID(for: untouched) == "c1")
    }
}

@Suite("Spoken word now listening")
struct SpokenWordNowListeningPolicyTests {
    private let base = Date(timeIntervalSince1970: 10_000)

    private func books() -> [SpokenWordBook] {
        SpokenWordBookGrouping.books(from: [
            .init(id: "a1", title: "1", albumTitle: "Older", trackNumber: 1, duration: 600,
                  position: 100, positionUpdatedAt: base.addingTimeInterval(-3600)),
            .init(id: "a2", title: "2", albumTitle: "Older", trackNumber: 2, duration: 600),
            .init(id: "b1", title: "1", albumTitle: "Recent", trackNumber: 1, duration: 600,
                  position: 30, positionUpdatedAt: base.addingTimeInterval(-60)),
            .init(id: "b2", title: "2", albumTitle: "Recent", trackNumber: 2, duration: 600),
            .init(id: "c1", title: "1", albumTitle: "Untouched", trackNumber: 1, duration: 600),
            .init(id: "d1", title: "1", albumTitle: "Done", trackNumber: 1, duration: 600,
                  finishedAt: base.addingTimeInterval(-7200)),
        ])
    }

    private func id(_ title: String) -> String {
        books().first { $0.title == title }!.id
    }

    @Test("Nothing spoken playing keeps the books in progress as they are")
    func nothingPlaying() {
        let row = SpokenWordNowListeningPolicy.row(books(), playingBookID: nil)
        #expect(Set(row.map(\.title)) == ["Older", "Recent"])
        #expect(SpokenWordNowListeningPolicy.row(books(), playingBookID: "missing").count == 2)
    }

    @Test("The book playing leads the row before it has any progress")
    func playingWithoutProgress() {
        let row = SpokenWordNowListeningPolicy.row(books(), playingBookID: id("Untouched"))
        #expect(row.first?.title == "Untouched")
        #expect(row.count == 3)
    }

    @Test("The book playing moves to the front once, and a finished one heard again joins")
    func playingInProgressOrFinished() {
        let inProgress = SpokenWordNowListeningPolicy.row(books(), playingBookID: id("Older"))
        #expect(inProgress.map(\.title).first == "Older")
        #expect(inProgress.filter { $0.title == "Older" }.count == 1)
        let finished = SpokenWordNowListeningPolicy.row(books(), playingBookID: id("Done"))
        #expect(finished.first?.title == "Done")
    }

    @Test("The card names the chapter playing, else where Continue starts")
    func chapter() {
        let recent = books().first { $0.title == "Recent" }!
        #expect(SpokenWordNowListeningPolicy.chapterItemID(of: recent, playingItemID: nil) == "b1")
        #expect(SpokenWordNowListeningPolicy.chapterItemID(of: recent, playingItemID: "b2") == "b2")
        #expect(SpokenWordNowListeningPolicy.chapterItemID(of: recent, playingItemID: "a1") == "b1")
    }
}
