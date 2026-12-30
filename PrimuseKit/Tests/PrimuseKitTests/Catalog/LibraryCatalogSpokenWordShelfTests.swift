import Foundation
import XCTest
@testable import PrimuseKit

final class LibraryCatalogSpokenWordShelfTests: XCTestCase {
    func testRescanningServerBookRefreshesShelfAndStartupTotalWithoutExpandingChapters() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        try catalog.setGroupingConfiguration(.init(unknownArtist: LibraryGroupingDifferentialTests.unknownArtist))
        var originalStructure: SpokenWordShelfStartupSnapshot.Structure?
        for count in [50, 338] {
            let row = try XCTUnwrap(AudiobookshelfCatalogItem(json: [
                "id": "novel", "mediaType": "book",
                "media": ["metadata": ["title": "星塔"], "duration": 36_000.0, "numTracks": count] as [String: Any]
            ]))
            var song = row.catalogBookEntrySong(sourceID: "abs", libraryID: "books")
            song.genre = "Audiobook"
            try catalog.apply(upserts: [song])
            var index = try catalog.spokenWordShelf().index
            XCTAssertEqual(index.books.count, 1)
            XCTAssertEqual(index.books, SpokenWordBookGrouping.books(from: [.init(song: song)]))
            index.update([song.id: .init(position: 3_600, duration: 36_000, updatedAt: Date())])
            let book = try XCTUnwrap(index.books.first)
            XCTAssertEqual(book.catalogChapterCount, count)
            XCTAssertEqual(book.items.count, 1)
            XCTAssertEqual(book.fractionComplete, 0.1, accuracy: 0.0001)
            XCTAssertTrue(book.canContinue)
            let snapshot = SpokenWordShelfStartupSnapshot(
                sourceIDs: ["abs"], books: [.init(book: book, isArchived: false, cover: .init(song: song))]
            )
            if let originalStructure { XCTAssertNotEqual(snapshot.structure, originalStructure) }
            originalStructure = snapshot.structure
            let restored = try XCTUnwrap(SpokenWordShelfStartupSnapshot.decode(snapshot.encoded())?.books.first?.makeBook())
            XCTAssertEqual(restored.catalogChapterCount, count)
            XCTAssertEqual(restored.items.count, 1)
            index.update([song.id: .init(finishedAt: Date())])
            XCTAssertTrue(index.books.first?.isFinished == true)
        }
    }

    func testEditedTitleSurvivesFilenameNumberingAndServerOverlay() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        try catalog.setGroupingConfiguration(.init(unknownArtist: LibraryGroupingDifferentialTests.unknownArtist))
        let edited = Song(id: "one", title: "第11集 手动命名", albumTitle: "纸塔", trackNumber: 1,
                          duration: 60, fileFormat: .mp3, filePath: "/Books/纸塔/第1集 旧名.mp3",
                          sourceID: "books", genre: "Audiobook", userMetadataEditedAt: Date())
        let next = Song(id: "two", title: "第2集 重逢", albumTitle: "纸塔", trackNumber: 2,
                        duration: 60, fileFormat: .mp3, filePath: "/Books/纸塔/第2集 重逢.mp3",
                        sourceID: "books", genre: "Audiobook")
        try catalog.apply(upserts: [edited, next])
        let books = try catalog.spokenWordBooks(kind: .spokenWord)
        XCTAssertEqual(books, SpokenWordBookGrouping.books(from: [edited, next].map { .init(song: $0) }))
        let book = try XCTUnwrap(books.first)
        let rows = SpokenWordContentsPolicy.rows(
            book: book, currentItemID: next.id, position: 0, duration: 60,
            chapters: [], currentChapterIndex: nil, server: .init(fileTitles: [edited.id: "服务器旧名"])
        )
        XCTAssertEqual(rows.map(\.title), [edited.title, next.title])
    }

    func testCatalogSpokenWordShelfMatchesReferenceGroupingAcrossComplexRulesAndRandomSeeds() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        let configuration = LibraryGroupingConfiguration(unknownArtist: LibraryGroupingDifferentialTests.unknownArtist)
        try catalog.setGroupingConfiguration(configuration)

        let fixedSongs: [Song] = [
            Song(
                id: "b1-c1",
                title: "第1章 启程",
                albumTitle: "纸灯记",
                artistName: "演播甲",
                albumArtistName: "刘示文",
                trackNumber: 1,
                discNumber: nil,
                duration: 1_200,
                fileFormat: .m4a,
                filePath: "/Books/纸灯记/CD 1/01.m4b",
                sourceID: "src-local",
                genre: "Audiobook",
                coverArtFileName: "cover-b1"
            ),
            Song(
                id: "b1-c2",
                title: "第2章 河岸来信",
                albumTitle: nil,
                artistName: "演播乙",
                albumArtistName: nil,
                trackNumber: 2,
                discNumber: nil,
                duration: 1_500,
                fileFormat: .m4a,
                filePath: "/Books/纸灯记/CD 1/02.m4b",
                sourceID: "src-local",
                genre: "Audiobook"
            ),
            Song(
                id: "b1-c3",
                title: "第1章 远湾星图序",
                albumTitle: "纸灯记",
                artistName: "演播甲",
                albumArtistName: "刘示文",
                trackNumber: 1,
                discNumber: nil,
                duration: 0,
                fileFormat: .m4a,
                filePath: "/Books/纸灯记/CD 2/01.m4b",
                sourceID: "src-local",
                genre: "Audiobook"
            ),
            Song(
                id: "b2-c1",
                title: "第4969集 旧标",
                albumTitle: "别的专辑",
                artistName: "关试之",
                albumArtistName: "关试之",
                trackNumber: 4969,
                discNumber: 1,
                duration: 900,
                fileFormat: .mp3,
                filePath: "/Books/灯窗记/关试之 - 第1集 灯影_HQ.mp3",
                sourceID: "src-local",
                genre: "Audiobook"
            ),
            Song(
                id: "b2-c2",
                title: "第2集 纸面",
                albumTitle: "灯窗记",
                artistName: "关试之",
                albumArtistName: "蒲试龄",
                trackNumber: 2,
                discNumber: 1,
                duration: 950,
                fileFormat: .mp3,
                filePath: "/Books/灯窗记/第2集 纸面.mp3",
                sourceID: "src-local",
                genre: "Audiobook"
            ),
            Song(
                id: "b2-c3",
                title: "第3集 林小样",
                albumTitle: "灯窗记",
                artistName: "关试之",
                albumArtistName: "蒲试龄",
                trackNumber: 3,
                discNumber: 1,
                duration: 980,
                fileFormat: .mp3,
                filePath: "/Books/灯窗记/第3集 林小样.mp3",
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
        var streamed: [SpokenWordBook] = []
        try catalog.forEachSpokenWordBook(kind: .spokenWord, progress: progress) { streamed.append($0) }
        XCTAssertEqual(streamed.sorted(by: SpokenWordBookGrouping.shelfOrder), expectedIndex.books)

        for expectedBook in expectedIndex.books {
            let details = try catalog.spokenWordBookDetails(id: expectedBook.id, kind: .spokenWord, progress: progress)
            XCTAssertEqual(details, expectedBook)
            XCTAssertNil(try catalog.spokenWordBookDetails(id: expectedBook.id, kind: .podcast))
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
                var streamed: [SpokenWordBook] = []
                try fuzzCatalog.forEachSpokenWordBook(kind: kind) { streamed.append($0) }
                XCTAssertEqual(streamed.sorted(by: SpokenWordBookGrouping.shelfOrder), refBooks, "seed=\(seed) kind=\(kind)")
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

    func testCountsOverviewNonMusicSnapshotAndEmbeddedChaptersMatchReference() throws {
        var rng = CatalogTestRandom(seed: 109)
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        let configuration = LibraryGroupingConfiguration(unknownArtist: LibraryGroupingDifferentialTests.unknownArtist)
        try catalog.setGroupingConfiguration(configuration)

        var items = (0..<240).map {
            LibraryGroupingDifferentialTests.makeSong(&rng, serial: $0, configuration: configuration)
        }
        var multiChapterBook = Song(
            id: "embedded-m4b-1",
            title: "全本合集",
            albumTitle: "合集书",
            artistName: "朗读者",
            albumArtistName: "原作者",
            trackNumber: 1,
            duration: 7_200,
            fileFormat: .m4a,
            filePath: "/Books/合集书/full.m4b",
            sourceID: "src-books",
            genre: "Audiobook",
            contentMetadata: SongContentMetadata(
                iTunesAdvisory: 1,
                copyright: "Test Notice",
                isFileInspectionComplete: true,
                releaseType: "audiobook",
                embeddedChapterCount: 6,
                comment: "multi-chapter file"
            )
        )
        multiChapterBook.replayGainTrackGain = -3.5
        items.append(multiChapterBook)
        try catalog.apply(upserts: items)

        func verifyParity() throws {
            XCTAssertEqual(try catalog.albumCount(visibleOnly: true), try catalog.albumKeys(visibleOnly: true).count)
            XCTAssertEqual(try catalog.albumCount(visibleOnly: false), try catalog.albumKeys(visibleOnly: false).count)
            XCTAssertEqual(try catalog.artistCount(visibleOnly: true), try catalog.artistKeys(visibleOnly: true).count)
            XCTAssertEqual(try catalog.artistCount(visibleOnly: false), try catalog.artistKeys(visibleOnly: false).count)
            XCTAssertEqual(try catalog.genreCount(), try catalog.genres().count)

            let overview = try catalog.countsOverview()
            let totalsFirst = try catalog.spokenWordTotals()
            let totalsCached = try catalog.spokenWordTotals()
            XCTAssertEqual(totalsFirst.books, totalsCached.books)
            XCTAssertEqual(totalsFirst.chapters, totalsCached.chapters)
            XCTAssertEqual(overview.musicCount, try catalog.songCount(.visibleMusic))
            XCTAssertEqual(overview.visibleSongCount, try catalog.songCount(.visible))
            XCTAssertEqual(overview.albumCount, try catalog.albumKeys(visibleOnly: true).count)
            XCTAssertEqual(overview.artistCount, try catalog.artistKeys(visibleOnly: true).count)
            XCTAssertEqual(overview.genreCount, try catalog.genres().count)
            XCTAssertEqual(overview.ambientCount, try catalog.songCount(LibrarySongScope(kinds: [.ambient])))
            XCTAssertEqual(overview.podcastEpisodeCount, try catalog.songCount(LibrarySongScope(kinds: [.podcast])))
            XCTAssertEqual(overview.podcastShowCount, try catalog.podcastShowCount())
            XCTAssertEqual(overview.spokenWordBookCount, totalsFirst.books)
            XCTAssertEqual(overview.spokenWordChapterCount, totalsFirst.chapters)
            XCTAssertEqual(overview.musicVideoCount, try catalog.musicVideoSongCount())
            XCTAssertEqual(overview.visibleCountBySource, try catalog.songCountsBySource(.visible))
            XCTAssertEqual(overview.hasPlayableVisibleSong, try catalog.containsSongs(LibrarySongScope(playableOnly: true)))

            let nonMusic = try catalog.nonMusicClassificationSnapshot()
            XCTAssertEqual(nonMusic.spokenOnlyIDs, try catalog.songIDSet(LibrarySongScope(kinds: [.spokenWord])))
            XCTAssertEqual(nonMusic.podcastOnlyIDs, try catalog.songIDSet(LibrarySongScope(kinds: [.podcast])))
            XCTAssertEqual(nonMusic.ambientIDs, try catalog.songIDSet(LibrarySongScope(kinds: [.ambient])))
            XCTAssertEqual(nonMusic.spokenWordBookCount, totalsFirst.books)
            XCTAssertEqual(nonMusic.spokenWordChapterCount, totalsFirst.chapters)
            XCTAssertEqual(nonMusic.podcastShowCount, overview.podcastShowCount)
            XCTAssertEqual(nonMusic.musicVideoCount, overview.musicVideoCount)
        }

        try verifyParity()
        let beforeDisable = try catalog.spokenWordTotals()
        try catalog.setSourceEnabled(false, sourceID: "src-books")
        let afterDisable = try catalog.spokenWordTotals()
        XCTAssertEqual(afterDisable.chapters, beforeDisable.chapters - 6)
        try verifyParity()
    }

    /// 音乐源卡片上的「几本书、几章」：按源分开数，内嵌章节按章节数算，音乐不算；停用的源不归书，没有这一项。
    func testCountsOverviewCountsBooksAndChaptersPerSource() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        try catalog.setGroupingConfiguration(
            LibraryGroupingConfiguration(unknownArtist: LibraryGroupingDifferentialTests.unknownArtist)
        )
        func chapter(_ id: String, book: String, track: Int, source: String, embedded: Int? = nil) -> Song {
            Song(
                id: id,
                title: "第\(track)章",
                albumTitle: book,
                artistName: "朗读者",
                albumArtistName: "作者",
                trackNumber: track,
                duration: 600,
                fileFormat: .m4a,
                filePath: "/Books/\(book)/\(track).m4b",
                sourceID: source,
                genre: "Audiobook",
                contentMetadata: embedded.map {
                    SongContentMetadata(isFileInspectionComplete: true, releaseType: "audiobook", embeddedChapterCount: $0)
                }
            )
        }
        try catalog.apply(upserts: [
            chapter("abs-a1", book: "甲书", track: 1, source: "src-abs"),
            chapter("abs-a2", book: "甲书", track: 2, source: "src-abs"),
            chapter("abs-b1", book: "乙书", track: 1, source: "src-abs", embedded: 6),
            chapter("local-c1", book: "丙书", track: 1, source: "src-local"),
            Song(
                id: "local-song",
                title: "一首歌",
                albumTitle: "专辑",
                artistName: "歌手",
                duration: 200,
                fileFormat: .mp3,
                filePath: "/Music/1.mp3",
                sourceID: "src-local"
            )
        ])

        let counts = try catalog.countsOverview().spokenWordCountsBySource
        XCTAssertEqual(counts["src-abs"], LibraryCatalogSpokenWordSourceCounts(books: 2, chapters: 8))
        XCTAssertEqual(counts["src-local"], LibraryCatalogSpokenWordSourceCounts(books: 1, chapters: 1))

        try catalog.setSourceEnabled(false, sourceID: "src-abs")
        let afterDisable = try catalog.countsOverview()
        XCTAssertNil(afterDisable.spokenWordCountsBySource["src-abs"])
        XCTAssertEqual(afterDisable.spokenWordCountsBySource["src-local"], LibraryCatalogSpokenWordSourceCounts(books: 1, chapters: 1))
        XCTAssertEqual(afterDisable.spokenWordBookCount, 1)
        XCTAssertEqual(afterDisable.spokenWordChapterCount, 1)
    }
}
