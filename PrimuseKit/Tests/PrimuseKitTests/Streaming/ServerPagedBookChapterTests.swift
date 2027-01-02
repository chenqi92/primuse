import Foundation
import Testing
@testable import PrimuseKit

@Suite("Server paged audiobook entries and chapter queries")
struct ServerPagedBookChapterTests {
    @Test("Book catalog entry and on-demand chapter tracks share the same serverBookKey")
    func sharedBookGroupingIdentity() throws {
        let minified = try #require(AudiobookshelfCatalogItem(json: [
            "id": "li_long_novel",
            "libraryId": "lib-1",
            "mediaType": "book",
            "addedAt": 1_700_000_000_000,
            "updatedAt": 1_700_086_400_000,
            "media": [
                "duration": 180_000.0,
                "numTracks": 2_400,
                "coverPath": "/covers/novel.jpg",
                "metadata": [
                    "title": "凡人长卷",
                    "authors": [["id": "au_1", "name": "忘试"]],
                    "narrators": ["风测"],
                ],
            ] as [String: Any],
        ]))
        let library = AudiobookshelfLibrary(id: "lib-1", name: "有声书", mediaType: .book)
        let signature = minified.catalogSignature(in: library)
        let catalogSongs = minified.catalogBookEntries(sourceID: "src-abs", libraryID: library.id, signature: signature)
        #expect(catalogSongs.count == 1)
        let bookEntry = catalogSongs[0]
        #expect(!SongContentMetadata.needsInspection(bookEntry))
        #expect(bookEntry.contentMetadata?.embeddedChapterCount == 2_400)
        #expect(bookEntry.contentMetadata?.isFileInspectionComplete == true)
        #expect(AudiobookshelfAPIProtocol.trackReference(from: bookEntry.filePath) == nil)
        #expect(AudiobookshelfAPIProtocol.catalogEntryReference(from: bookEntry.filePath) == .init(itemID: "li_long_novel", kind: .book))

        let shelfBook = try #require(SpokenWordBookGrouping.books(from: [SpokenWordBookItem(song: bookEntry)]).first)
        #expect(shelfBook.id == "audiobookshelf:src-abs:li_long_novel")
        #expect(ServerPagedBookReference.catalogOnlyReference(for: shelfBook)
            == .init(provider: .audiobookshelf, sourceID: "src-abs", itemID: "li_long_novel", isPodcast: false))

        let trackSong = Song(
            id: AudiobookshelfAPIProtocol.songID(sourceID: "src-abs", itemID: "li_long_novel", kind: .file(ino: "101")),
            title: "第101集",
            albumID: "li_long_novel",
            albumTitle: "凡人长卷",
            artistName: "风测",
            albumArtistName: "忘试",
            trackNumber: 101,
            duration: 900,
            fileFormat: .mp3,
            filePath: AudiobookshelfAPIProtocol.trackPath(itemID: "li_long_novel", kind: .file(ino: "101"), fileExtension: "mp3"),
            sourceID: "src-abs"
        )
        #expect(SpokenWordBookGrouping.bookID(for: SpokenWordBookItem(song: trackSong)) == shelfBook.id)
    }

    @Test("Audiobookshelf chapterPage materializes only the requested page and locates resume target")
    func audiobookshelfChapterPaging() throws {
        let files: [[String: Any]] = (0..<250).map { i in
            [
                "ino": "ino-\(i)",
                "index": i + 1,
                "duration": 600.0,
                "metadata": ["filename": String(format: "%03d.mp3", i + 1), "ext": ".mp3", "size": 5_000_000],
            ]
        }
        let expanded = try #require(AudiobookshelfCatalogItem(json: [
            "id": "li_250",
            "libraryId": "lib-1",
            "mediaType": "book",
            "media": [
                "duration": 150_000.0,
                "numTracks": 250,
                "audioFiles": files,
                "metadata": ["title": "长篇测试"],
            ] as [String: Any],
        ]))
        let progress = AudiobookshelfMediaProgress(
            libraryItemID: "li_250",
            episodeID: nil,
            currentTime: 135 * 600 + 120,
            duration: 150_000,
            isFinished: false,
            lastUpdate: Date(timeIntervalSince1970: 1_750_000_000)
        )
        let firstPage = expanded.chapterPage(sourceID: "src", offset: 0, limit: 100, progressRecords: [progress])
        #expect(firstPage.songs.count == 100)
        #expect(firstPage.totalCount == 250)
        #expect(firstPage.nextOffset == 100)
        #expect(firstPage.songs.first?.trackNumber == 1)
        #expect(firstPage.songs.last?.trackNumber == 100)
        #expect(firstPage.resumeChapterIndex == 135)
        #expect(firstPage.resumeSongID == AudiobookshelfAPIProtocol.songID(sourceID: "src", itemID: "li_250", kind: .file(ino: "ino-135")))

        let lastPage = expanded.chapterPage(sourceID: "src", offset: 200, limit: 100, progressRecords: [progress])
        #expect(lastPage.songs.count == 50)
        #expect(lastPage.nextOffset == nil)
        #expect(lastPage.songs.first?.trackNumber == 201)
        #expect(lastPage.songs.last?.trackNumber == 250)

        let ranges = ServerBookChapterPage.pageRanges(totalCount: 250, pageSize: 100)
        #expect(ranges.map(\.label) == ["1–100", "101–200", "201–250"])

        let middlePage = expanded.chapterPage(sourceID: "src", offset: 100, limit: 100, progressRecords: [progress])
        let stored = Dictionary(uniqueKeysWithValues: firstPage.progressRecords.map { record in
            (record.songID, SpokenWordItemProgress(
                knownDuration: record.duration, position: record.isFinished ? nil : record.position,
                positionUpdatedAt: record.isFinished ? nil : record.updatedAt,
                finishedAt: record.isFinished ? record.updatedAt : nil
            ))
        })
        func state(_ id: String) -> SpokenWordItemProgress { stored[id] ?? .init() }
        var index = ServerPagedBookProgressIndex()
        for page in [firstPage, middlePage, lastPage, firstPage] {
            index.include(page, progress: state)
            #expect(index.firstUnfinishedIndex(totalCount: page.totalCount, progress: state) == 135)
            let window = try #require(SpokenWordBookGrouping.books(from: page.songs.map { song in
                SpokenWordBookItem(song: song).replacingProgress(state(song.id), songHasDuration: true)
            }).first)
            let book = index.project(
                window, offset: page.offset, totalCount: page.totalCount, totalDuration: page.totalDuration,
                catalog: .init(), anchor: nil, progress: state
            )
            #expect(book.chapterCount == 250)
            #expect(book.finishedCount == 135)
            #expect(book.totalDuration == 150_000)
            #expect(abs(book.fractionComplete - (135.2 / 250)) < 0.00001)
            #expect(book.canContinue && !book.isFinished)
            #expect(book.resumeItemID == middlePage.songs[35].id)
            #expect(book.pagedProgress?.resumeIndex == 135)
            #expect(book.pagedProgress?.needsPlaybackPage(targetID: book.resumeItemID, songs: page.songs) == (page.offset != 100))
            if page.offset == 100 {
                let live = SpokenWordNowPlayingPolicy.summary(
                    book: book, currentItemID: page.songs[35].id, position: 300, duration: 600,
                    chapterCount: 0, currentChapterIndex: nil
                )
                #expect(live.partIndex == 136 && live.partCount == 250)
                #expect(abs(live.bookFraction - (135.5 / 250)) < 0.00001)
                #expect(abs((live.bookRemaining ?? 0) - 68_700) < 0.001)
            }
        }
    }

    @Test("Ting Reader chapterPage issues a single paged HTTP request instead of walking all chapters")
    func tingReaderSinglePageFetch() async throws {
        actor RequestCounter {
            var queries: [String] = []
            func record(_ query: String) { queries.append(query) }
        }
        let counter = RequestCounter()
        let transport = TingReaderRequestTransport(
            data: { request in
                let url = try #require(request.url)
                if url.path.hasSuffix("/api/auth/login") {
                    let data = try JSONSerialization.data(withJSONObject: ["token": "tok-1"])
                    return (data, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
                }
                await counter.record(url.query ?? "")
                let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
                let offset = items.first { $0.name == "offset" }?.value.flatMap(Int.init) ?? 0
                let limit = items.first { $0.name == "limit" }?.value.flatMap(Int.init) ?? 100
                let total = 3_200
                let end = min(total, offset + limit)
                let rows: [[String: Any]] = (offset..<end).map { idx in
                    [
                        "id": "ch-\(idx + 1)",
                        "book_id": "source-book-9",
                        "title": "第\(idx + 1)章",
                        "path": "source://ep/\(idx + 1).mp3",
                        "duration": 900,
                        "chapter_index": idx + 1,
                        "is_extra": 0,
                    ]
                }
                let payload: [String: Any] = [
                    "chapters": rows,
                    "total": total,
                    "offset": offset,
                    "limit": limit,
                    "chapter_type": "all",
                ]
                let data = try JSONSerialization.data(withJSONObject: payload)
                return (data, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            },
            download: { _ in throw URLError(.unsupportedURL) }
        )
        let client = TingReaderServiceClient(
            sourceID: "src-tr",
            host: "tr.invalid",
            port: 3000,
            useSSL: false,
            basePath: nil,
            username: "reader",
            password: "secret",
            transport: transport
        )
        let book = TingReaderBook(
            id: "source-book-9",
            libraryID: "source-lib",
            title: "三千章长书",
            author: "作者甲",
            libraryType: "source",
            reportedChapterCount: 3_200
        )
        let entry = book.catalogBookEntrySong(sourceID: "src-tr")
        #expect(entry.contentMetadata?.embeddedChapterCount == 3_200)
        #expect(TingReaderAPIProtocol.bookID(fromPath: entry.filePath) == "source-book-9")

        let fetched = try await client.fetchChapterPage(book: book, sourceID: "src-tr", offset: 1_500, limit: 100)
        #expect(fetched.unpagedAllChapters == nil)
        #expect(fetched.page.totalCount == 3_200)
        #expect(fetched.page.offset == 1_500)
        #expect(fetched.page.nextOffset == 1_600)
        #expect(fetched.page.songs.count == 100)
        #expect(fetched.page.songs.first?.trackNumber == 1_501)
        #expect(fetched.page.songs.last?.trackNumber == 1_600)
        #expect(fetched.page.totalDuration == 0)
        let recorded = await counter.queries
        #expect(recorded.count == 1, "must fetch only the requested 100-chapter page, not all 32 pages")
    }

    @Test("A partial last page keeps global numbering and sparse completion, even after a manual change")
    func sparseProgressAndLastPage() throws {
        let book = TingReaderBook(id: "b1", libraryID: "lib", title: "远山", author: "甲", reportedChapterCount: 201)
        let chapter = try #require(TingReaderChapter(json: [
            "id": "c201", "book_id": "b1", "path": "/201.mp3", "duration": 200
        ]))
        let page = book.makeChapterPage(chaptersSlice: [chapter][...], offset: 200, limit: 100, totalCount: 201, sourceID: "s")
        let finished = try #require(TingReaderListeningProgress(json: [
            "chapter_id": "c2", "book_id": "b1", "position": 100, "duration": 100, "updated_at": "2026-12-28T11:00:00Z"
        ]))
        let merged = page.mergingTingReaderProgress([finished, finished], bookID: "b1", sourceID: "s")
        #expect(merged.progressRecords.count == 1)
        let other = try #require(merged.progressRecords.first).songID
        let last = try #require(page.songs.first)
        let window = try #require(SpokenWordBookGrouping.books(from: [SpokenWordBookItem(song: last)]).first)
        var stored = [other: SpokenWordItemProgress(finishedAt: Date())]
        var index = ServerPagedBookProgressIndex()
        index.include(merged) { stored[$0] ?? .init() }
        func project() -> SpokenWordBook {
            index.project(window, offset: 200, totalCount: 201, totalDuration: 0, catalog: .init(), anchor: nil) {
                stored[$0] ?? .init()
            }
        }
        let projected = project()
        #expect(projected.finishedCount == 1)
        #expect(projected.fractionComplete == 1.0 / 201)
        #expect(projected.remainingDuration == nil)
        #expect(projected.totalDuration == 0)
        #expect(ServerBookChapterPage.pageRanges(totalCount: 201).last?.label == "201")
        #expect(SpokenWordWidgetPolicy.partPosition(of: last.id, in: projected)?.index == 201)
        let rows = SpokenWordContentsPolicy.rows(
            book: projected, currentItemID: last.id, position: 20, duration: 200,
            chapters: [], currentChapterIndex: nil
        )
        #expect(rows.first?.number == 201)
        // 手里这一页只有一章，书却有 201 章：文件自带的标记不能当成整本书的目录。
        let marked = SpokenWordContentsPolicy.rows(
            book: projected, currentItemID: last.id, position: 20, duration: 200,
            chapters: [.init(startTime: 0, title: "上"), .init(startTime: 90, title: "下")], currentChapterIndex: 0
        )
        #expect(marked.map(\.id) == rows.map(\.id))
        stored[last.id] = .init(finishedAt: Date())
        #expect(project().finishedCount == 2)
        stored[other] = nil
        #expect(project().finishedCount == 1)

        let stamp = Date()
        let anchor = ServerPagedBookResumeStore.Anchor(
            chapterSongID: other, chapterIndex: 1, updatedAt: stamp.timeIntervalSinceReferenceDate
        )
        stored[other] = .init(knownDuration: 100, position: 25, positionUpdatedAt: stamp)
        func outsidePage(_ catalog: SpokenWordItemProgress) -> SpokenWordBook {
            var fresh = ServerPagedBookProgressIndex()
            return fresh.project(window, offset: 200, totalCount: 201, totalDuration: 0, catalog: catalog, anchor: anchor) {
                stored[$0] ?? .init()
            }
        }
        let playing = outsidePage(.init())
        #expect(playing.fractionComplete == 1.25 / 201)
        #expect(playing.pagedProgress?.resumeIndex == 1)
        let replay = outsidePage(.init(finishedAt: stamp))
        #expect(replay.isFinished && replay.canContinue)
        #expect(replay.resumeItemID == other)
    }

    @Test("Finishing the first page selects the next chapter, not the start of the page being browsed")
    func completedPageContinuesAcrossBoundary() throws {
        let book = TingReaderBook(id: "b", libraryID: "lib", title: "渡口")
        let chapters = (0..<101).map { i in
            TingReaderChapter(id: "c\(i)", bookID: "b", title: "篇\(i)", path: "/\(i).mp3", duration: 60)
        }
        let page = book.makeChapterPage(
            chaptersSlice: chapters[..<100], offset: 0, limit: 100, totalCount: 101, totalDuration: 6060, sourceID: "s"
        )
        let window = try #require(SpokenWordBookGrouping.books(from: page.songs.map { SpokenWordBookItem(song: $0) }).first)
        var index = ServerPagedBookProgressIndex()
        let stamp = Date()
        let projected = index.project(
            window, offset: 0, totalCount: 101, totalDuration: 6060, catalog: .init(), anchor: nil
        ) { _ in .init(finishedAt: stamp) }
        #expect(projected.finishedCount == 100 && !projected.isFinished && projected.canContinue)
        #expect(projected.pagedProgress?.resumeIndex == 100)
        #expect(projected.pagedProgress?.needsPlaybackPage(targetID: projected.resumeItemID, songs: page.songs) == true)
        let end = book.makeChapterPage(
            chaptersSlice: chapters[100...], offset: 100, limit: 100, totalCount: 101, totalDuration: 6060, sourceID: "s"
        )
        let last = try #require(SpokenWordBookGrouping.books(from: end.songs.map { SpokenWordBookItem(song: $0) }).first)
        let completed = index.project(
            last, offset: 100, totalCount: 101, totalDuration: 6060, catalog: .init(), anchor: nil
        ) { _ in .init(finishedAt: stamp) }
        #expect(completed.isFinished && completed.fractionComplete == 1)
        #expect(completed.pagedProgress?.needsPlaybackPage(targetID: nil, songs: end.songs) == true)
    }
}
