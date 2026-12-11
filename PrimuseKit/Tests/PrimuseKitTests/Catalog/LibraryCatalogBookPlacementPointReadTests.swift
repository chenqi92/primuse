import Foundation
import Testing
@testable import PrimuseKit

/// 一首歌在哪本书里(`bookPlacementsAtPoint`,播放页、迷你条、Siri 在主线程上问正在放的那本书)走按 id 读专用的连接:
/// 连接池里的两条读连接都被整库遍历占着时照样马上答完,答案与逐首在池里问 `bookPlacement(songID:)` 的一样。
@Suite("Library catalog book placements by song id")
struct LibraryCatalogBookPlacementPointReadTests {
    private static func describe(
        _ placement: (bookID: String, kind: LibraryCatalogContentKind, displayTitle: String?)?
    ) -> String? {
        placement.map { "\($0.bookID)|\($0.kind.rawValue)|\($0.displayTitle ?? "-")" }
    }

    @Test("Book placements answer while both pooled readers are held, the same as the pooled lookup")
    func bookPlacementsDoNotWaitForThePool() throws {
        var rng = CatalogTestRandom(seed: 41)
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        let configuration = LibraryGroupingConfiguration(unknownArtist: LibraryGroupingDifferentialTests.unknownArtist)
        try catalog.setGroupingConfiguration(configuration)
        // 多于一句语句能放的 id(`pointReadStatementIDs`),跨过分句的边界。
        let songs = (0..<1_200).map {
            LibraryGroupingDifferentialTests.makeSong(&rng, serial: $0, configuration: configuration)
        }
        try catalog.apply(upserts: songs)
        let asked = songs.map(\.id) + ["missing-1", "missing-2"]

        var expected: [String: String] = [:]
        for id in asked {
            if let described = Self.describe(try catalog.bookPlacement(songID: id)) { expected[id] = described }
        }
        #expect(expected.count > 40, "the generator makes enough spoken-word and podcast items")
        #expect(expected.count < songs.count, "music has no book")

        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        for _ in 0..<LibraryScale.maximumReaderCount {
            DispatchQueue.global().async {
                try? catalog.forEachSongIdentity(.everything) { _, _, _ in
                    entered.signal()
                    release.wait()
                    return false
                }
            }
        }
        for _ in 0..<LibraryScale.maximumReaderCount { entered.wait() }
        // 看门狗:出了问题也在八秒后放开占着的连接,测试不会整个挂住。
        DispatchQueue.global().asyncAfter(deadline: .now() + 8) {
            for _ in 0..<LibraryScale.maximumReaderCount { release.signal() }
        }

        let started = ContinuousClock.now
        let placements = try catalog.bookPlacementsAtPoint(songIDs: asked)
        let first = try catalog.bookPlacementAtPoint(songID: expected.keys.sorted()[0])
        let missing = try catalog.bookPlacementAtPoint(songID: "missing-1")
        let elapsed = started.duration(to: .now)
        for _ in 0..<LibraryScale.maximumReaderCount { release.signal() }

        #expect(elapsed < .seconds(4), "the book placement waited for a pooled reader")
        #expect(placements.compactMapValues { Self.describe($0) } == expected)
        #expect(Self.describe(first) == expected[expected.keys.sorted()[0]])
        #expect(missing == nil)
        #expect(try catalog.bookPlacementsAtPoint(songIDs: []).isEmpty)
    }

    @Test("songsContentRevisionAtPoint and bookSongsAtPoint answer while both pooled readers are held")
    func pointRevisionAndBookSongsDoNotWaitForThePool() throws {
        var rng = CatalogTestRandom(seed: 73)
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        let configuration = LibraryGroupingConfiguration(unknownArtist: LibraryGroupingDifferentialTests.unknownArtist)
        try catalog.setGroupingConfiguration(configuration)
        let songs = (0..<300).map {
            LibraryGroupingDifferentialTests.makeSong(&rng, serial: $0, configuration: configuration)
        }
        try catalog.apply(upserts: songs)

        let expectedRevision = try catalog.songsContentRevision()
        let books = try catalog.spokenWordBooks(kind: .spokenWord)
        let sampleBook = try #require(books.first { $0.items.count >= 2 } ?? books.first)
        let expectedRows = try catalog.bookRowList(bookID: sampleBook.id)
        let expectedBookSongs = try catalog.songs(rowids: expectedRows.rowids)

        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        for _ in 0..<LibraryScale.maximumReaderCount {
            DispatchQueue.global().async {
                try? catalog.forEachSongIdentity(.everything) { _, _, _ in
                    entered.signal()
                    release.wait()
                    return false
                }
            }
        }
        for _ in 0..<LibraryScale.maximumReaderCount { entered.wait() }
        DispatchQueue.global().asyncAfter(deadline: .now() + 8) {
            for _ in 0..<LibraryScale.maximumReaderCount { release.signal() }
        }

        let started = ContinuousClock.now
        let pointRevision = try catalog.songsContentRevisionAtPoint()
        let pointBookSongs = try catalog.bookSongsAtPoint(bookID: sampleBook.id)
        let overLimitSongs = try catalog.bookSongsAtPoint(bookID: sampleBook.id, limit: max(0, expectedBookSongs.count - 1))
        let missingBookSongs = try catalog.bookSongsAtPoint(bookID: "non-existent-book-id")
        let elapsed = started.duration(to: .now)
        for _ in 0..<LibraryScale.maximumReaderCount { release.signal() }

        #expect(elapsed < .seconds(4), "point revision or book songs waited for a pooled reader")
        #expect(pointRevision == expectedRevision)
        #expect(pointBookSongs == expectedBookSongs)
        #expect(overLimitSongs == nil)
        #expect(missingBookSongs == [])
    }
}
