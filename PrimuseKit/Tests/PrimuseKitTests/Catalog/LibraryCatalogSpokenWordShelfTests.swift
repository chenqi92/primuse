import Foundation
import XCTest
@testable import PrimuseKit

final class LibraryCatalogSpokenWordShelfTests: XCTestCase {
    func testCatalogSpokenWordShelfMatchesReferenceGroupingAcrossComplexRulesAndRandomSeeds() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        let configuration = LibraryGroupingConfiguration(unknownArtist: LibraryGroupingDifferentialTests.unknownArtist)
        try catalog.setGroupingConfiguration(configuration)

        let fixedSongs: [Song] = [
            Song(
                id: "b1-c1",
                title: "第1章 启程",
                albumTitle: "三体",
                artistName: "演播甲",
                albumArtistName: "刘慈欣",
                trackNumber: 1,
                discNumber: nil,
                duration: 1_200,
                fileFormat: .m4a,
                filePath: "/Books/三体/CD 1/01.m4b",
                sourceID: "src-local",
                genre: "Audiobook",
                coverArtFileName: "cover-b1"
            ),
            Song(
                id: "b1-c2",
                title: "第2章 幽灵倒计时",
                albumTitle: nil,
                artistName: "演播乙",
                albumArtistName: nil,
                trackNumber: 2,
                discNumber: nil,
                duration: 1_500,
                fileFormat: .m4a,
                filePath: "/Books/三体/CD 1/02.m4b",
                sourceID: "src-local",
                genre: "Audiobook"
            ),
            Song(
                id: "b1-c3",
                title: "第1章 黑暗森林序",
                albumTitle: "三体",
                artistName: "演播甲",
                albumArtistName: "刘慈欣",
                trackNumber: 1,
                discNumber: nil,
                duration: 0,
                fileFormat: .m4a,
                filePath: "/Books/三体/CD 2/01.m4b",
                sourceID: "src-local",
                genre: "Audiobook"
            ),
            Song(
                id: "b2-c1",
                title: "第4969集 旧标",
                albumTitle: "别的专辑",
                artistName: "关彦之",
                albumArtistName: "关彦之",
                trackNumber: 4969,
                discNumber: 1,
                duration: 900,
                fileFormat: .mp3,
                filePath: "/Books/聊斋/关彦之 - 第1集 狐女_HQ.mp3",
                sourceID: "src-local",
                genre: "Audiobook"
            ),
            Song(
                id: "b2-c2",
                title: "第2集 画皮",
                albumTitle: "聊斋",
                artistName: "关彦之",
                albumArtistName: "蒲松龄",
                trackNumber: 2,
                discNumber: 1,
                duration: 950,
                fileFormat: .mp3,
                filePath: "/Books/聊斋/第2集 画皮.mp3",
                sourceID: "src-local",
                genre: "Audiobook"
            ),
            Song(
                id: "b2-c3",
                title: "第3集 聂小倩",
                albumTitle: "聊斋",
                artistName: "关彦之",
                albumArtistName: "蒲松龄",
                trackNumber: 3,
                discNumber: 1,
                duration: 980,
                fileFormat: .mp3,
                filePath: "/Books/聊斋/第3集 聂小倩.mp3",
                sourceID: "src-local",
                genre: "Audiobook"
            ),
            Song(
                id: "disabled-c1",
                title: "Hidden Chapter",
                albumTitle: "Hidden Book",
                artistName: "Nobody",
                trackNumber: 1,
                discNumber: 1,
                duration: 600,
                fileFormat: .mp3,
                filePath: "/Books/Hidden/01.mp3",
                sourceID: "src-disabled",
                genre: "Audiobook"
            ),
        ]
        try catalog.apply(upserts: fixedSongs)
        try catalog.setSourceEnabled(false, sourceID: "src-disabled")

        let now = Date(timeIntervalSince1970: 1_700_500_000)
        let progress: [String: SpokenWordBookProgressIndex.Progress] = [
            "b1-c1": .init(position: nil, duration: 1_200, updatedAt: now.addingTimeInterval(-300), finishedAt: now.addingTimeInterval(-300)),
            "b1-c2": .init(position: 450, duration: 1_500, updatedAt: now, finishedAt: nil),
            "b1-c3": .init(position: nil, duration: 1_100, updatedAt: nil, finishedAt: nil),
        ]

        var visibleSpoken: [Song] = []
        try catalog.forEachSong(LibrarySongScope(kinds: [.spokenWord])) { _, song in
            visibleSpoken.append(song)
            return true
        }
        var expectedIndex = SpokenWordBookProgressIndex(items: visibleSpoken.map { SpokenWordBookItem(song: $0) })
        expectedIndex.update(progress)

        let shelf = try catalog.spokenWordShelf(kind: .spokenWord, progress: progress)
        XCTAssertEqual(shelf.index.books, expectedIndex.books)
        let booksOnly = try catalog.spokenWordBooks(kind: .spokenWord, progress: progress)
        XCTAssertEqual(booksOnly, expectedIndex.books)

        for expectedBook in expectedIndex.books {
            guard let single = try catalog.spokenWordBook(id: expectedBook.id, kind: .spokenWord, progress: progress) else {
                XCTFail("Missing single book \(expectedBook.id)")
                continue
            }
            XCTAssertEqual(single.book, expectedBook)
            XCTAssertEqual(single.songs.map { $0.id }, expectedBook.items.map { $0.id })
            XCTAssertNotNil(shelf.coverSongsByBookID[expectedBook.id])
            let songIDs = try catalog.spokenWordBookSongIDs(id: expectedBook.id, kind: .spokenWord)
            XCTAssertEqual(Set(songIDs), Set(expectedBook.items.map { $0.id }))
        }

        let totals = try catalog.spokenWordTotals()
        XCTAssertEqual(totals.books, expectedIndex.books.count)
        XCTAssertEqual(totals.chapters, visibleSpoken.count)

        // Differential fuzz check across generated library items
        for seed: UInt64 in [7, 19] {
            var rng = CatalogTestRandom(seed: seed)
            let fuzzTemp = try TemporaryCatalog()
            let fuzzCatalog = fuzzTemp.catalog
            let fuzzConfig = LibraryGroupingConfiguration(unknownArtist: LibraryGroupingDifferentialTests.unknownArtist)
            try fuzzCatalog.setGroupingConfiguration(fuzzConfig)
            let generated = (0..<400).map {
                LibraryGroupingDifferentialTests.makeSong(&rng, serial: $0, configuration: fuzzConfig)
            }
            try fuzzCatalog.apply(upserts: generated)

            for kind in [LibraryCatalogContentKind.spokenWord, .podcast] {
                var refSongs: [Song] = []
                try fuzzCatalog.forEachSong(LibrarySongScope(kinds: [kind])) { _, song in
                    refSongs.append(song)
                    return true
                }
                let refBooks = SpokenWordBookGrouping.books(from: refSongs.map { SpokenWordBookItem(song: $0) })
                let catBooks = try fuzzCatalog.spokenWordBooks(kind: kind)
                XCTAssertEqual(catBooks, refBooks, "seed=\(seed) kind=\(kind)")
            }
        }
    }

    func testServerCatalogRefreshPolicySkipsSongCountMismatchForAudiobookshelfSeed() {
        let scannedAt = Date(timeIntervalSince1970: 1_700_000_000)
        XCTAssertEqual(
            ServerCatalogRefreshPolicy.decision(
                serverIsScanning: false,
                lastAppliedServerScanAt: nil,
                lastAppliedItemCount: nil,
                serverLastScanAt: nil,
                serverItemCount: 1_806,
                localLastScannedAt: scannedAt,
                localSongCount: 627_177,
                serverItemCountMatchesLocalSongs: ServerCatalogAutoRefreshPolicy.statusItemCountMatchesLocalSongs(.audiobookshelf)
            ),
            .noChanges
        )
        XCTAssertEqual(
            ServerCatalogRefreshPolicy.decision(
                serverIsScanning: false,
                lastAppliedServerScanAt: nil,
                lastAppliedItemCount: 1_806,
                serverLastScanAt: nil,
                serverItemCount: 1_807,
                localLastScannedAt: scannedAt,
                localSongCount: 627_177,
                serverItemCountMatchesLocalSongs: ServerCatalogAutoRefreshPolicy.statusItemCountMatchesLocalSongs(.audiobookshelf)
            ),
            .refresh
        )
    }
}
