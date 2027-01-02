import Foundation
import Testing
@testable import PrimuseKit

@Suite("Audiobookshelf")
struct AudiobookshelfServiceTests {
    @Test func catalogUsesBoundedLargePagesAndPreservesThePartialLastPage() async throws {
        let requests = AudiobookshelfPageRequests()
        let transport = AudiobookshelfRequestTransport(data: { request in
            let url = try #require(request.url)
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let limit = try #require(Int(query.first { $0.name == "limit" }?.value ?? ""))
            let page = try #require(Int(query.first { $0.name == "page" }?.value ?? ""))
            await requests.append(page: page, limit: limit)
            let start = page * limit
            let rows = (start..<min(start + limit, 501)).map { index -> [String: Any] in
                var book = Self.bookJSON
                book["id"] = "book-\(index)"
                return book
            }
            let data = try JSONSerialization.data(withJSONObject: ["results": rows, "total": 501, "page": page])
            return (data, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }, download: { _ in throw URLError(.unsupportedURL) })
        let client = AudiobookshelfServiceClient(sourceID: UUID().uuidString, host: "books.invalid",
            port: nil, useSSL: true, basePath: nil, username: "", secret: "fixture", authType: .apiKey, transport: transport)
        let first = try await client.libraryItemsPage(libraryID: "books", page: 0)
        let last = try await client.libraryItemsPage(libraryID: "books", page: 1)
        #expect(first.rawCount == 500)
        #expect(last.rawCount == 1)
        #expect((first.items + last.items).map(\.id) == (0..<501).map { "book-\($0)" })
        #expect(await requests.pages == [0, 1])
        #expect(await requests.limits == [500, 500])
    }

    @Test("Server endpoints keep the prefix; track and cover references round-trip")
    func protocolReferences() throws {
        let base = try #require(AudiobookshelfAPIProtocol.serverBaseURL(
            host: "books.example.com",
            port: 13378,
            useSSL: false,
            basePath: "/abs"
        ))
        #expect(base.absoluteString == "http://books.example.com:13378/abs")
        let libraries = try #require(AudiobookshelfAPIProtocol.endpointURL(serverBaseURL: base, path: "/api/libraries"))
        #expect(libraries.path == "/abs/api/libraries")
        let login = try #require(AudiobookshelfAPIProtocol.endpointURL(serverBaseURL: base, path: "/login"))
        #expect(login.path == "/abs/login")
        #expect(AudiobookshelfAPIProtocol.fileURL(serverBaseURL: base, itemID: "li_1", ino: "42")?.path
            == "/abs/api/items/li_1/file/42")
        // 转义过的 id 段不再被转第二遍(`%20` 曾经变成 `%2520`)。
        #expect(AudiobookshelfAPIProtocol.fileURL(serverBaseURL: base, itemID: "li 1", ino: "42")?.absoluteString
            == "http://books.example.com:13378/abs/api/items/li%201/file/42")

        let filePath = AudiobookshelfAPIProtocol.trackPath(itemID: "li_1", kind: .file(ino: "42"), fileExtension: "M4B")
        #expect(filePath == "/audiobookshelf/items/li_1/files/42.m4b")
        let file = try #require(AudiobookshelfAPIProtocol.trackReference(from: filePath))
        #expect(file.itemID == "li_1")
        #expect(file.kind == .file(ino: "42"))
        #expect(file.fileExtension == "m4b")

        let episodePath = AudiobookshelfAPIProtocol.trackPath(itemID: "li_2", kind: .episode(id: "ep_9"), fileExtension: "mp3")
        let episode = try #require(AudiobookshelfAPIProtocol.trackReference(from: episodePath))
        #expect(episode.kind == .episode(id: "ep_9"))
        #expect(AudiobookshelfAPIProtocol.trackReference(from: "/items/42.mp3") == nil)
        #expect(AudiobookshelfAPIProtocol.trackReference(from: "/audiobookshelf/items/li_1/other/1.mp3") == nil)
        #expect(AudiobookshelfAPIProtocol.trackReference(from: "/audiobookshelf/items/li_1/files/42.lrc") == nil)
        #expect(AudiobookshelfAPIProtocol.trackReference(from: "/audiobookshelf/items/li_2/episodes/ep_9.vtt") == nil)

        // 删除：书里的文件删文件本身，播客单集要带 hard=1 才连文件一起删。
        let fileDeletion = AudiobookshelfAPIProtocol.deletionEndpoint(for: file)
        #expect(fileDeletion.path == "/api/items/li_1/file/42")
        #expect(fileDeletion.queryItems.isEmpty)
        let episodeDeletion = AudiobookshelfAPIProtocol.deletionEndpoint(for: episode)
        #expect(episodeDeletion.path == "/api/podcasts/li_2/episode/ep_9")
        #expect(episodeDeletion.queryItems == [URLQueryItem(name: "hard", value: "1")])
        #expect(AudiobookshelfAPIProtocol.trackReference(from: "/audiobookshelf/items/li_1/files/42-cover.jpg") == nil)

        let cover = AudiobookshelfAPIProtocol.coverReference(itemID: "li_1", updatedAt: Date(timeIntervalSince1970: 1_700_000_000))
        #expect(AudiobookshelfAPIProtocol.coverItemID(fromReference: cover) == "li_1")
        #expect(AudiobookshelfAPIProtocol.coverItemID(fromReference: "songloft:cover:songs:1:x") == nil)
    }

    // 计算属性而不是静态常量:`[String: Any]` 不是 Sendable,严格并发下不能做全局常量。
    private static var bookJSON: [String: Any] { [
        "id": "li_book",
        "libraryId": "lib_books",
        "mediaType": "book",
        "addedAt": 1_700_000_000_000,
        "updatedAt": 1_700_000_500_000,
        "media": [
            "coverPath": "/metadata/items/li_book/cover.jpg",
            "duration": 180.0,
            "metadata": [
                "title": "The Long Walk",
                "authors": [["id": "au_1", "name": "Stephen King"]],
                "narrators": ["Kirby Heyborne"],
                "series": [["id": "se_1", "name": "Bachman", "sequence": "1"]],
                "genres": ["Fiction", "Thriller"],
                "publishedYear": "1979",
            ],
            "audioFiles": [
                ["ino": "11", "index": 1, "duration": 60.0, "metadata": ["filename": "01 - Part One.mp3", "path": "/books/Disc 1/01 - Part One.mp3", "ext": ".mp3", "size": 1000],
                 "metaTags": ["tagTitle": "Part One"], "trackNumFromMeta": 1, "bitRate": 128_000],
                ["ino": "12", "index": 2, "duration": 120.0, "metadata": ["filename": "02.mp3", "ext": ".mp3", "size": 2000]],
                ["ino": "13", "index": 3, "duration": 5.0, "exclude": true, "metadata": ["filename": "junk.mp3", "ext": ".mp3", "size": 1]],
            ],
            "chapters": [
                ["id": 0, "start": 0.0, "end": 30.0, "title": "Chapter 1"],
                ["id": 1, "start": 30.0, "end": 90.0, "title": "Chapter 2"],
                ["id": 2, "start": 90.0, "end": 180.0, "title": "Chapter 3"],
            ],
        ],
    ] }

    @Test("A book becomes one song per audio file, grouped as one album by its author")
    func bookSongs() throws {
        let item = try #require(AudiobookshelfCatalogItem(json: Self.bookJSON))
        #expect(item.mediaType == .book)
        #expect(item.audioFiles.map(\.ino) == ["11", "12"])
        #expect(item.mediaIsComplete)
        #expect(!item.needsExpandedFetch)
        let songs = item.makeSongs(sourceID: "src")
        #expect(songs.count == 2)
        let first = try #require(songs.first)
        #expect(first.title == "Part One")
        #expect(first.albumTitle == "The Long Walk")
        #expect(first.albumArtistName == "Stephen King")
        #expect(first.artistName == "Kirby Heyborne")
        #expect(first.trackNumber == 1)
        #expect(first.duration == 60)
        #expect(first.fileFormat == .mp3)
        #expect(first.filePath == "/audiobookshelf/items/li_book/files/11.mp3")
        #expect(first.serverFilePath == "/books/Disc 1/01 - Part One.mp3")
        #expect(songs[1].serverFilePath == "02.mp3")
        #expect(first.serverLibraryID == "lib_books")
        #expect(first.bitRate == 128)
        #expect(first.year == 1979)
        #expect(first.genre == "Fiction; Thriller")
        #expect(first.coverArtFileName.map { AudiobookshelfAPIProtocol.coverItemID(fromReference: $0) } == "li_book")
        #expect(songs[1].title == "02")
        #expect(songs[1].trackNumber == 2)
        // Stable ids: the same payload maps to the same song twice.
        #expect(item.makeSongs(sourceID: "src").map(\.id) == songs.map(\.id))
        #expect(first.id != songs[1].id)
    }

    @Test("Book-level chapters are cut onto each file's own timeline")
    func chaptersPerFile() throws {
        let item = try #require(AudiobookshelfCatalogItem(json: Self.bookJSON))
        #expect(item.tracks.map(\.startOffset) == [0, 60])
        let firstFile = item.chapters(forIno: "11")
        #expect(firstFile.map(\.startTime) == [0, 30])
        #expect(firstFile.map(\.title) == ["Chapter 1", "Chapter 2"])
        // Chapter 2 started at 30 s of the book and is still running when file two begins at 60 s.
        let secondFile = item.chapters(for: .file(ino: "12"))
        #expect(secondFile.map(\.startTime) == [0, 30])
        #expect(secondFile.map(\.title) == ["Chapter 2", "Chapter 3"])
        #expect(item.chapters(forIno: "99").isEmpty)
    }

    private func bookWithChapters(_ chapters: [[String: Any]]) throws -> AudiobookshelfCatalogItem {
        let files: [[String: Any]] = [
            ["ino": "b", "index": 2, "duration": 120, "metadata": ["filename": "002_纸塔 第2集 归途（预告）.mp3"]],
            ["ino": "a", "index": 1, "duration": 60, "metadata": ["filename": "001.mp3"],
             "metaTags": ["tagTitle": "旧标签"]],
        ]
        let media: [String: Any] = ["metadata": ["title": "纸塔"], "audioFiles": files, "chapters": chapters]
        return try #require(AudiobookshelfCatalogItem(json: ["id": "novel", "mediaType": "book", "media": media]))
    }

    @Test("服务端逐文件编辑的章节名按时间轴对应到标签和文件名不同的音轨")
    func alignedChapterNames() throws {
        let item = try bookWithChapters([
            ["start": 60.1, "end": 180, "title": "  第2集 归途 "],
            ["start": 0, "end": 60.1, "title": "第1集 纸船"],
        ])
        let songs = item.makeSongs(sourceID: "src")
        #expect(songs.map(\.title) == ["第1集 纸船", "第2集 归途"])
        #expect(songs.map(\.trackNumber) == [1, 2])
        #expect(songs[1].serverFilePath == "002_纸塔 第2集 归途（预告）.mp3")
        #expect(songs[1].title == item.chapters(forIno: "b").first?.title)
    }

    @Test("章节数相同但跨文件、文件内有多章或标题空白时保留音轨标题")
    func ambiguousChapterNames() throws {
        for chapters: [[String: Any]] in [
            [["start": 0, "end": 80, "title": "上"], ["start": 80, "end": 180, "title": "下"]],
            [["start": 0, "end": 30, "title": "引子"], ["start": 30, "end": 180, "title": "正文"]],
            [["start": 0, "end": 180, "title": "跨两轨"]],
            [["start": 0, "end": 60, "title": " "], ["start": 60, "end": 180, "title": ""]],
        ] {
            let item = try bookWithChapters(chapters)
            #expect(item.makeSongs(sourceID: "src").map(\.title) == ["旧标签", "002_纸塔 第2集 归途（预告）"])
            #expect(item.playbackChapters(for: .file(ino: "a"), sourceID: "src").fileTitles.isEmpty)
        }
    }

    @Test("旧书库在播放时按 ID 更新整书目录，兼容手动顺序、不同来源和电视短 ID")
    func previouslyScannedBook() throws {
        let item = try bookWithChapters([
            ["start": 0, "title": "第1集 初遇"], ["start": 60, "title": "第2集 重逢"],
        ])
        for isTV in [false, true] {
            let canonical: (String) -> String = { isTV ? TVScanPipelinePolicy.canonicalSongID($0) : $0 }
            let metadata = item.playbackChapters(for: .file(ino: "a"), sourceID: "src", songID: canonical)
            func oldItem(_ ino: String, source: String = "src") -> SpokenWordBookItem {
                let key = AudiobookshelfAPIProtocol.songID(sourceID: source, itemID: item.id, kind: .file(ino: ino))
                return .init(id: canonical(key), title: "文件_\(ino)", duration: ino == "a" ? 60 : 120, sourceID: source)
            }
            let items = [oldItem("b"), oldItem("a"), oldItem("b", source: "other")]
            let book = SpokenWordBook(id: "shelf", title: "纸塔", author: nil, items: items,
                                     resumeItemID: nil, lastListenedAt: nil)
            let rows = SpokenWordContentsPolicy.rows(
                book: book, currentItemID: items[1].id, position: 15, duration: 60,
                chapters: metadata.chapters, currentChapterIndex: 0, server: metadata
            )
            #expect(rows.map(\.title) == ["第2集 重逢", "第1集 初遇", "文件_b"])
            #expect(rows.map(\.itemID) == items.map(\.id))
            #expect(rows[1].state == .current(fraction: 0.25))
        }
    }

    @Test("千集旧目录保持顺序、选中行和播放进度，仅替换能对应到音轨的标题")
    func longBookContents() throws {
        let count = 2_421, current = 1_849
        var files: [[String: Any]] = [], chapters: [[String: Any]] = []
        var offset = 0.0
        for n in 1...count {
            let duration = n == current ? 440.0 : 420.2 + Double(n % 5)
            files.append(["ino": "\(n)", "index": n, "duration": duration,
                          "metadata": ["filename": "\(n)_纸塔 第\(n)集 灯下归人（预告）.mp3"]])
            chapters.append(["start": offset, "end": offset + duration, "title": "第\(n)集 灯下归人"])
            offset += duration
        }
        var media: [String: Any] = ["metadata": ["title": "纸塔"], "audioFiles": files]
        func catalogItem() throws -> AudiobookshelfCatalogItem {
            try #require(AudiobookshelfCatalogItem(json: ["id": "long", "mediaType": "book", "media": media]))
        }
        let items = try catalogItem().makeSongs(sourceID: "src").map { SpokenWordBookItem(song: $0) }
        let book = SpokenWordBook(id: "long", title: "纸塔", author: nil, items: items,
                                  resumeItemID: nil, lastListenedAt: nil)
        media["chapters"] = chapters
        let server = try catalogItem().playbackChapters(for: .file(ino: "\(current)"), sourceID: "src")
        let rows = SpokenWordContentsPolicy.rows(
            book: book, currentItemID: items[current - 1].id, position: 206, duration: 440,
            chapters: server.chapters, currentChapterIndex: 0, server: server
        )
        try #require(rows.count == count)
        #expect(SpokenWordContentsPolicy.initialRowIndex(in: rows, resumeItemID: nil) == current - 1)
        #expect(rows[1847...1849].map(\.title) == ["第1848集 灯下归人", "第1849集 灯下归人", "第1850集 灯下归人"])
        #expect(rows[current - 1].state == .current(fraction: 206.0 / 440))
        #expect(rows.last?.title == "第2421集 灯下归人")
    }

    /// 文件时长和章节起止各写各的书，章节号与文件号都从 1 起。
    private func driftingBook(
        durations: [Double], chapters: [(start: Double, end: Double, title: String)]
    ) throws -> AudiobookshelfCatalogItem {
        let files: [[String: Any]] = durations.enumerated().map { index, duration in
            ["ino": "\(index + 1)", "index": index + 1, "duration": duration,
             "metadata": ["filename": "\(index + 1).mp3"]]
        }
        let marks: [[String: Any]] = chapters.map { ["start": $0.start, "end": $0.end, "title": $0.title] }
        let media: [String: Any] = ["metadata": ["title": "纸塔"], "audioFiles": files, "chapters": marks]
        return try #require(AudiobookshelfCatalogItem(json: ["id": "drift", "mediaType": "book", "media": media]))
    }

    /// 一个接一个的章节，每章长度由 `lengths` 给。
    private func consecutive(_ lengths: [Double]) -> [(start: Double, end: Double, title: String)] {
        var start = 0.0
        return lengths.enumerated().map { index, length in
            defer { start += length }
            return (start, start + length, "第\(index + 1)集")
        }
    }

    @Test("一章一个文件的长书：累计时长差到几秒，每个文件仍只有自己那一章", arguments: [
        0.5, 1, 2, -0.5, -1, -2, 60, -60,
    ])
    func oneChapterPerFileSurvivesDurationDrift(total: Double) throws {
        let count = 158
        let durations = (1...count).map { 1_900.0 + Double($0 % 7) * 31.25 }
        let item = try driftingBook(durations: durations, chapters: consecutive(durations.map { $0 + total / Double(count) }))
        let expected = (1...count).map { "第\($0)集" }
        for n in 1...count {
            let marks = item.chapters(forIno: "\(n)")
            #expect(marks.map(\.title) == [expected[n - 1]], "file \(n)")
            #expect(marks.first?.startTime == 0, "file \(n)")
        }
        #expect(item.makeSongs(sourceID: "src").map(\.title) == expected)
        let server = item.playbackChapters(for: .file(ino: "108"), sourceID: "src")
        #expect(server.fileTitles.count == count)
        #expect(server.chapters.map(\.title) == ["第108集"])
        // 听书进度仍按文件时长换算，和服务端的时间轴一致。
        #expect(item.bookPosition(ino: "108", localPosition: 10) == durations.prefix(107).reduce(0, +) + 10)
    }

    @Test("章节按整秒记时、没有写结束时间，也按位置对应到文件")
    func wholeSecondChapterTimes() throws {
        let count = 130
        let lengths = (1...count).map { 600.0 + Double($0 % 3) }
        let chapters = consecutive(lengths).map { (start: $0.start, end: $0.start, title: $0.title) }
        let item = try driftingBook(durations: lengths.map { $0 + 0.96 }, chapters: chapters)
        #expect(item.makeSongs(sourceID: "src").map(\.title) == (1...count).map { "第\($0)集" })
        #expect(item.chapters(forIno: "130").map(\.title) == ["第130集"])
        #expect(item.chapters(forIno: "130").map(\.startTime) == [0])
    }

    @Test("每个文件几章的分卷书：累计差值不把上一卷的结尾带进来，卷内各章照旧", arguments: [2.0, -2.0])
    func volumesKeepTheirOwnChaptersWhileDrifting(total: Double) throws {
        let volumes = 124
        let step = total / Double(volumes)
        let item = try driftingBook(
            durations: Array(repeating: 900, count: volumes),
            chapters: consecutive((0..<volumes).flatMap { _ in [200, 300, 400 + step] })
        )
        for n in 1...volumes {
            let marks = item.chapters(forIno: "\(n)")
            let first = (n - 1) * 3
            #expect(marks.map(\.title) == [1, 2, 3].map { "第\(first + $0)集" }, "volume \(n)")
            for (mark, start) in zip(marks, [0.0, 200, 500]) {
                #expect(abs(mark.startTime - start) < 0.001, "volume \(n)")
            }
        }
        #expect(item.playbackChapters(for: .file(ino: "1"), sourceID: "src").fileTitles.isEmpty)
    }

    @Test("有差值的长书里真正跨文件的章节仍然保留，前后的文件照常对上章节名")
    func spanningChapterInADriftingBook() throws {
        let count = 130, step = 2.0 / 130
        // 第 60 章占第 60、61 两个文件，并多出 45 秒到第 62 个文件里；之后各章又各占一个文件。
        var lengths = Array(repeating: 600 + step, count: count)
        lengths[59] = 2 * (600 + step) + 45
        lengths[60] = 600 + step - 45
        lengths.removeLast()
        let item = try driftingBook(durations: Array(repeating: 600, count: count), chapters: consecutive(lengths))
        #expect(item.chapters(forIno: "59").map(\.title) == ["第59集"])
        #expect(item.chapters(forIno: "60").map(\.title) == ["第60集"])
        #expect(item.chapters(forIno: "61").map(\.title) == ["第60集"])
        let shared = item.chapters(forIno: "62")
        #expect(shared.map(\.title) == ["第60集", "第61集"])
        #expect(shared.first?.startTime == 0)
        #expect(abs((shared.last?.startTime ?? 0) - 45) <= 0.5)
        for n in 63...count { #expect(item.chapters(forIno: "\(n)").map(\.title) == ["第\(n - 1)集"], "file \(n)") }
        let titles = item.makeSongs(sourceID: "src").map(\.title)
        #expect(Array(titles[58...62]) == ["第59集", "60", "61", "62", "第62集"])
    }

    @Test("一章跨了好几个文件以后，差值走了几步也能重新对上后面的文件")
    func alignmentReturnsAfterAChapterAcrossSeveralFiles() throws {
        // 每个文件差 0.4 秒，第 2 章占三个文件：出来时已经差了 1.2 秒。
        let item = try driftingBook(
            durations: Array(repeating: 600, count: 9),
            chapters: consecutive([600.4, 1_801.2, 600.4, 600.4, 600.4, 600.4, 600.4])
        )
        #expect((1...9).map { item.chapters(forIno: "\($0)").map(\.title) }
            == [["第1集"], ["第2集"], ["第2集"], ["第2集"], ["第3集"], ["第4集"], ["第5集"], ["第6集"], ["第7集"]])
        #expect(item.makeSongs(sourceID: "src").map(\.title)
            == ["第1集", "2", "3", "4", "第3集", "第4集", "第5集", "第6集", "第7集"])
    }

    @Test("章节数和文件数相同、有一章多出半分钟时不按位置硬配")
    func equalCountsWithARealOverlapStayOnTheTimeline() throws {
        let item = try driftingBook(durations: [600, 600, 600], chapters: consecutive([630, 570, 600]))
        let second = item.chapters(forIno: "2")
        #expect(second.map(\.title) == ["第1集", "第2集"])
        #expect(second.map(\.startTime) == [0, 30])
        #expect(item.makeSongs(sourceID: "src").map(\.title) == ["1", "2", "第3集"])
        // 单个文件的书没有累计差值，章节时间一点都不动。
        let single = try driftingBook(durations: [900], chapters: [(0.3, 400, "上"), (400, 900, "下")])
        #expect(single.chapters(forIno: "1").map(\.startTime) == [0.3, 400])
    }

    @Test("Listening positions convert between a file and the whole book")
    func positions() throws {
        let item = try #require(AudiobookshelfCatalogItem(json: Self.bookJSON))
        #expect(item.bookPosition(ino: "12", localPosition: 15) == 75)
        #expect(item.bookPosition(ino: "11", localPosition: 999) == 60)
        let inSecond = try #require(item.filePosition(bookPosition: 75))
        #expect(inSecond.ino == "12")
        #expect(inSecond.localPosition == 15)
        let atStart = try #require(item.filePosition(bookPosition: 0))
        #expect(atStart.ino == "11")
        let pastEnd = try #require(item.filePosition(bookPosition: 10_000))
        #expect(pastEnd.ino == "12")
        #expect(pastEnd.localPosition == 120)
    }

    @Test("Server progress spreads over the book's files, and a file position folds back into one")
    func progressMapping() throws {
        let item = try #require(AudiobookshelfCatalogItem(json: Self.bookJSON))
        let midSecond = AudiobookshelfMediaProgress(libraryItemID: "li_book", episodeID: nil, currentTime: 75, duration: 180,
                                                    isFinished: false, lastUpdate: Date(timeIntervalSince1970: 1))
        let spread = item.trackProgress(from: midSecond)
        #expect(spread.count == 2)
        #expect(spread[0].kind == .file(ino: "11"))
        #expect(spread[0].isFinished)
        #expect(spread[1].kind == .file(ino: "12"))
        #expect(spread[1].position == 15)
        #expect(!spread[1].isFinished)
        #expect(spread[1].fileExtension == "mp3")

        let finished = AudiobookshelfMediaProgress(libraryItemID: "li_book", episodeID: nil, currentTime: 180, duration: 180,
                                                   isFinished: true, lastUpdate: nil)
        // 先存局部变量再断言:#expect 的宏展开装不下带 key path 的 allSatisfy。
        let allDone = item.trackProgress(from: finished).allSatisfy { $0.isFinished }
        #expect(allDone)
        #expect(item.trackProgress(from: finished).count == 2)
        #expect(item.trackProgress(from: AudiobookshelfMediaProgress(libraryItemID: "other", episodeID: nil, currentTime: 1,
                                                                     duration: 1, isFinished: false, lastUpdate: nil)).isEmpty)

        let back = try #require(item.serverProgress(for: .file(ino: "12"), position: 15, isFinished: false))
        #expect(back.episodeID == nil)
        #expect(back.currentTime == 75)
        #expect(back.duration == 180)
        #expect(!back.isFinished)
        // Finishing the first file is not finishing the book; finishing the last one is.
        let firstDone = try #require(item.serverProgress(for: .file(ino: "11"), position: 60, isFinished: true))
        #expect(firstDone.currentTime == 60)
        #expect(!firstDone.isFinished)
        let lastDone = try #require(item.serverProgress(for: .file(ino: "12"), position: 120, isFinished: true))
        #expect(lastDone.currentTime == 180)
        #expect(lastDone.isFinished)
        #expect(item.serverProgress(for: .file(ino: "99"), position: 1, isFinished: false) == nil)
    }

    @Test func bookPositionRoundTripsAcrossFilesAndExplicitZeroIsNotMissing() throws {
        let item = try #require(AudiobookshelfCatalogItem(json: Self.bookJSON))
        for seconds in [0.0, 2.5, 59.9, 60, 63, 75, 179.9] {
            let progress = try #require(AudiobookshelfMediaProgress(json: [
                "libraryItemId": "li_book", "currentTime": seconds, "duration": 180, "isFinished": false
            ]))
            let tracks = item.trackProgress(from: progress)
            let current = try #require(tracks.last)
            #expect(!current.isFinished)
            let previousFinished = tracks.dropLast().allSatisfy(\.isFinished)
            #expect(previousFinished)
            #expect(current.kind == .file(ino: seconds < 60 ? "11" : "12"))
            let back = try #require(item.serverProgress(for: current.kind, position: current.position, isFinished: false))
            #expect(back.currentTime == seconds)
        }
        #expect(AudiobookshelfMediaProgress(json: ["libraryItemId": "li_book"]) == nil)
        #expect(AudiobookshelfMediaProgress(json: ["libraryItemId": "li_book", "currentTime": -1]) == nil)
    }

    @Test func writesSameBookInOrderEvenWhenFirstResponseIsSlow() async throws {
        let events = AudiobookshelfExpansionRequests()
        let transport = AudiobookshelfRequestTransport(data: { request in
            let url = try #require(request.url)
            #expect(url.path == "/api/me/progress/book")
            #expect(request.httpMethod == "PATCH")
            let data = try #require(request.httpBody)
            let json = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            let seconds = try #require(json["currentTime"] as? Int)
            #expect(json["progress"] as? Double == Double(seconds) / 180)
            if seconds == 180 {
                #expect(json["isFinished"] as? Bool == true)
                #expect(json["markAsFinishedTimeRemaining"] == nil)
            } else {
                #expect(json["isFinished"] == nil)
                #expect(json["markAsFinishedTimeRemaining"] as? Int == 0)
            }
            await events.append("start \(seconds)")
            if seconds == 60 { try await Task.sleep(for: .milliseconds(100)) }
            await events.append("end \(seconds)")
            let response = try #require(HTTPURLResponse(url: url, statusCode: 204, httpVersion: nil, headerFields: nil))
            return (Data(), response)
        }, download: { _ in throw URLError(.unsupportedURL) })
        let client = AudiobookshelfServiceClient(sourceID: "test", host: "books.invalid",
            port: nil, useSSL: true, basePath: nil, username: "", secret: "fixture", authType: .apiKey, transport: transport)
        let first = Task { try await client.updateMediaProgress(itemID: "book", episodeID: nil,
            currentTime: 60, duration: 180, isFinished: false) }
        for _ in 0..<100 {
            if await !events.requests.isEmpty { break }
            try await Task.sleep(for: .milliseconds(2))
        }
        try await client.updateMediaProgress(itemID: "book", episodeID: nil, currentTime: 75, duration: 180, isFinished: false)
        try await first.value
        #expect(await events.requests == ["start 60", "end 60", "start 75", "end 75"])
        for seconds in [179.0, 180, 49, 0] {
            try await client.updateMediaProgress(itemID: "book", episodeID: nil, currentTime: seconds,
                                                 duration: 180, isFinished: seconds == 180)
        }
    }

    @Test func songIDMatchesCatalogItemAndRecentProgressFiltersAndBounds() throws {
        let bookItem = try #require(AudiobookshelfCatalogItem(json: Self.bookJSON))
        for song in bookItem.makeSongs(sourceID: "abs-1") {
            #expect(AudiobookshelfAPIProtocol.songID(sourceID: "abs-1", trackPath: song.filePath) == song.id)
        }

        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        let records = [
            AudiobookshelfMediaProgress(libraryItemID: "no_stamp", episodeID: nil, currentTime: 10, duration: 100, isFinished: false, lastUpdate: nil),
            AudiobookshelfMediaProgress(libraryItemID: "older", episodeID: nil, currentTime: 20, duration: 100, isFinished: false, lastUpdate: t0),
            AudiobookshelfMediaProgress(libraryItemID: "newest", episodeID: "ep1", currentTime: 30, duration: 100, isFinished: false, lastUpdate: t0.addingTimeInterval(300)),
            AudiobookshelfMediaProgress(libraryItemID: "newest", episodeID: "ep2", currentTime: 40, duration: 100, isFinished: false, lastUpdate: t0.addingTimeInterval(100)),
            AudiobookshelfMediaProgress(libraryItemID: "middle", episodeID: nil, currentTime: 50, duration: 100, isFinished: false, lastUpdate: t0.addingTimeInterval(200)),
        ]
        let bounded = AudiobookshelfAPIProtocol.recentProgressRecords(from: records, itemLimit: 2)
        #expect(bounded.map(\.libraryItemID) == ["newest", "middle", "newest"])
        #expect(bounded.compactMap(\.episodeID) == ["ep1", "ep2"])
    }

    @Test("A minified list row that reports files asks for the expanded item")
    func minifiedRow() throws {
        let json: [String: Any] = [
            "id": "li_min", "libraryId": "lib", "mediaType": "book",
            "media": [
                "metadata": ["title": "Short", "description": "Book synopsis from server"],
                "numAudioFiles": 3, "duration": 10.0,
            ],
        ]
        let item = try #require(AudiobookshelfCatalogItem(json: json))
        #expect(item.description == "Book synopsis from server")
        #expect(!item.mediaIsComplete)
        #expect(item.needsExpandedFetch)
        #expect(item.makeSongs(sourceID: "src").isEmpty)
        let empty: [String: Any] = [
            "id": "li_empty", "libraryId": "lib", "mediaType": "book",
            "media": ["metadata": ["title": "Ebook only"], "numAudioFiles": 0],
        ]
        #expect(AudiobookshelfCatalogItem(json: empty)?.needsExpandedFetch == false)
        for count in [0, 2] {
            let podcast: [String: Any] = ["id": "show", "mediaType": "podcast", "media": ["numEpisodes": count]]
            #expect(AudiobookshelfCatalogItem(json: podcast)?.needsExpandedFetch == (count > 0))
        }
    }

    @Test("Podcast episodes become songs under the podcast, newest last")
    func podcastSongs() throws {
        let json: [String: Any] = [
            "id": "li_pod", "libraryId": "lib_pods", "mediaType": "podcast",
            "media": [
                "coverPath": "/cover.jpg",
                "metadata": ["title": "Daily Show", "author": "Some Host", "genres": ["News"]],
                "episodes": [
                    ["id": "ep_2", "index": 2, "title": "Second", "publishedAt": 1_700_100_000_000, "season": 1, "episode": 2,
                     "description": "<p>Guests and links for episode two.</p>",
                     "chapters": [["start": 40, "title": "Guest"], ["start": 0, "title": "Welcome"]],
                     "audioFile": ["ino": "22", "index": 1, "duration": 1200.0, "metadata": ["filename": "two.mp3", "ext": ".mp3", "size": 50]]],
                    ["id": "ep_1", "index": 1, "title": "First", "publishedAt": 1_700_000_000_000,
                     "audioFile": ["ino": "21", "index": 1, "duration": 600.0, "metadata": ["filename": "one.mp3", "ext": ".mp3", "size": 40]]],
                ],
            ],
        ]
        let item = try #require(AudiobookshelfCatalogItem(json: json))
        #expect(item.mediaType == .podcast)
        let songs = item.makeSongs(sourceID: "src")
        #expect(songs.map(\.title) == ["First", "Second"])
        #expect(songs.map(\.filePath) == [
            "/audiobookshelf/items/li_pod/episodes/ep_1.mp3",
            "/audiobookshelf/items/li_pod/episodes/ep_2.mp3",
        ])
        #expect(songs[1].trackNumber == 2)
        #expect(songs[1].discNumber == 1)
        #expect(songs[0].albumTitle == "Daily Show")
        #expect(songs[0].artistName == "Some Host")
        #expect(songs[0].year == 2023)
        let second = item.chapters(for: .episode(id: "ep_2"))
        let episode = item.playbackChapters(for: .episode(id: "ep_2"), sourceID: "src")
        #expect(episode.chapters == second)
        #expect(episode.fileTitles.isEmpty)
        #expect(second.map(\.startTime) == [0, 40])
        #expect(second.map(\.title) == ["Welcome", "Guest"])
        #expect(item.chapters(for: .episode(id: "ep_1")).isEmpty)
        #expect(item.episodes.map(\.showNotes) == [nil, "<p>Guests and links for episode two.</p>"])
        let position = try #require(item.serverProgress(for: .episode(id: "ep_2"), position: 105, isFinished: false))
        #expect(position.episodeID == "ep_2")
        #expect(position.currentTime == 105)
        #expect(position.duration == 1200)
        let progress = AudiobookshelfMediaProgress(libraryItemID: "li_pod", episodeID: "ep_2", currentTime: 105,
                                                   duration: 1200, isFinished: false, lastUpdate: nil)
        #expect(item.trackProgress(from: progress).map(\.kind) == [.episode(id: "ep_2")])
    }

    @Test("Libraries, progress and login payloads parse in both the new and the legacy shape")
    func payloads() throws {
        let library = try #require(AudiobookshelfLibrary(json: ["id": "lib", "name": "Books", "mediaType": "book", "displayOrder": 2]))
        #expect(library.descriptor.kind == .audiobooks)
        #expect(library.descriptor.defaultsToSpokenWord)
        #expect(AudiobookshelfLibrary(json: ["id": "p", "name": "Pods", "mediaType": "podcast"])?.descriptor.kind == .podcasts)

        let progress = try #require(AudiobookshelfMediaProgress(json: [
            "libraryItemId": "li_book", "episodeId": NSNull(), "currentTime": 75.5, "duration": 180.0,
            "isFinished": false, "lastUpdate": 1_700_000_900_000,
        ]))
        #expect(progress.episodeID == nil)
        #expect(progress.currentTime == 75.5)
        #expect(progress.lastUpdate == Date(timeIntervalSince1970: 1_700_000_900))

        let jwt = try #require(AudiobookshelfServiceClient.bearerToken(fromLoginPayload: [
            "user": ["id": "u", "accessToken": "access", "refreshToken": "refresh", "token": "legacy"],
        ]))
        #expect(jwt.token == "access")
        #expect(jwt.refreshToken == "refresh")
        #expect(!jwt.isLegacy)
        let legacy = try #require(AudiobookshelfServiceClient.bearerToken(fromLoginPayload: ["user": ["token": "legacy"]]))
        #expect(legacy.token == "legacy")
        #expect(legacy.isLegacy)
        #expect(AudiobookshelfServiceClient.bearerToken(fromLoginPayload: ["user": ["id": "u"]]) == nil)
    }
}

@Suite("Audiobookshelf expanded items")
struct AudiobookshelfExpansionTests {
    private static func minifiedRow(_ id: String) -> [String: Any] {
        ["id": id, "libraryId": "lib_books", "mediaType": "book",
         "media": ["metadata": ["title": id], "numAudioFiles": 2, "duration": 180.0]]
    }

    private static func expandedRow(_ id: String) -> [String: Any] {
        ["id": id, "libraryId": "lib_books", "mediaType": "book",
         "media": ["metadata": ["title": id], "duration": 180.0,
                   "audioFiles": [["ino": "\(id)-1", "index": 1, "duration": 180.0,
                                   "metadata": ["filename": "01.mp3", "ext": ".mp3", "size": 1000]]]]]
    }

    private static func response(_ url: URL, status: Int = 200, json: Any) throws -> (Data, URLResponse) {
        (try JSONSerialization.data(withJSONObject: json),
         HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }

    @Test("Catalog checks notice episode downloads and replacements within a show and fall back on older servers")
    func podcastCatalogChanges() async throws {
        let recorder = AudiobookshelfExpansionRequests()
        let transport = AudiobookshelfRequestTransport(data: { request in
            let url = try #require(request.url)
            await recorder.append(url.path)
            switch url.path {
            case "/api/libraries/books/items", "/api/libraries/legacy/items":
                return try Self.response(url, json: ["total": 5])
            case "/api/libraries/legacy/stats":
                return try Self.response(url, status: 404, json: [:])
            case "/api/libraries/pods/stats":
                let pass = await recorder.requests.filter { $0 == url.path }.count
                let episodeCounts = [0, 4, 4]
                let sizes = [0, 1000, 1450]
                return try Self.response(url, json: ["totalItems": 2, "numAudioTracks": episodeCounts[pass - 1],
                                                     "totalSize": sizes[pass - 1]])
            default:
                throw URLError(.unsupportedURL)
            }
        }, download: { _ in throw URLError(.unsupportedURL) })
        let client = AudiobookshelfServiceClient(sourceID: UUID().uuidString, host: "books.invalid",
            port: nil, useSSL: true, basePath: nil, username: "", secret: "fixture", authType: .apiKey, transport: transport)
        let book = AudiobookshelfLibrary(id: "books", name: "Books", mediaType: .book)
        let pod = AudiobookshelfLibrary(id: "pods", name: "Podcasts", mediaType: .podcast)
        let first = try await client.catalogSnapshot(libraries: [book, pod])
        let added = try await client.catalogSnapshot(libraries: [book, pod])
        let replaced = try await client.catalogSnapshot(libraries: [book, pod])
        #expect(first.itemCount == 7)
        #expect(added.itemCount == 11)
        #expect(replaced.itemCount == added.itemCount)
        #expect(replaced.contentRevision != added.contentRevision)
        #expect(await recorder.requests.count == 6)
        let legacy = AudiobookshelfLibrary(id: "legacy", name: "Legacy", mediaType: .podcast)
        let fallback = try await client.catalogSnapshot(libraries: [legacy])
        #expect(fallback.itemCount == 5)
        #expect(fallback.contentRevision == nil)
        let empty = try await client.catalogSnapshot(libraries: [])
        #expect(empty.itemCount == 0)
        #expect(empty.contentRevision == nil)
    }

    private static func client(
        rows: [String],
        batch: @escaping @Sendable ([String]) throws -> (status: Int, json: Any),
        item: @escaping @Sendable (String) throws -> [String: Any],
        recorder: AudiobookshelfExpansionRequests
    ) -> AudiobookshelfServiceClient {
        let transport = AudiobookshelfRequestTransport(data: { request in
            let url = try #require(request.url)
            await recorder.append("\(request.httpMethod ?? "GET") \(url.path)")
            if url.path.hasSuffix("/items/batch/get") {
                let body = try #require(request.httpBody)
                let payload = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
                let ids = try #require(payload["libraryItemIds"] as? [String])
                let answer = try batch(ids)
                return try Self.response(url, status: answer.status, json: answer.json)
            }
            if url.path.contains("/api/items/") {
                return try Self.response(url, json: try item(url.lastPathComponent))
            }
            return try Self.response(url, json: ["results": rows.map(Self.minifiedRow), "total": rows.count, "page": 0])
        }, download: { _ in throw URLError(.unsupportedURL) })
        return AudiobookshelfServiceClient(sourceID: UUID().uuidString, host: "books.invalid",
            port: nil, useSSL: true, basePath: nil, username: "", secret: "fixture", authType: .apiKey, transport: transport)
    }

    @Test("Minified list rows are expanded with one batch request")
    func batchExpansion() async throws {
        let recorder = AudiobookshelfExpansionRequests()
        let client = Self.client(
            rows: ["a", "b", "c"],
            batch: { ids in (200, ["libraryItems": ids.map(Self.expandedRow)]) },
            item: { _ in throw URLError(.badServerResponse) },
            recorder: recorder
        )
        let page = try await client.libraryItemsPage(libraryID: "lib_books", page: 0)
        #expect(page.items.map(\.id) == ["a", "b", "c"])
        #expect(page.unexpandedItemCount == 0)
        let songCount = page.items.flatMap { $0.makeSongs(sourceID: "src") }.count
        #expect(songCount == 3)
        let requests = await recorder.requests
        #expect(requests == ["GET /api/libraries/lib_books/items", "POST /api/items/batch/get"])
    }

    @Test("Without the batch endpoint items load one by one, and one that times out is skipped")
    func perItemFallbackSkipsStalledItem() async throws {
        let recorder = AudiobookshelfExpansionRequests()
        let client = Self.client(
            rows: ["a", "slow", "c"],
            batch: { _ in (404, ["error": "Not Found"]) },
            item: { id in
                if id == "slow" { throw URLError(.timedOut) }
                return Self.expandedRow(id)
            },
            recorder: recorder
        )
        let first = try await client.libraryItemsPage(libraryID: "lib_books", page: 0)
        #expect(first.items.map(\.id) == ["a", "c"])
        #expect(first.unexpandedItemCount == 1)
        #expect(first.rawCount == 3)
        let slowAttempts = await recorder.requests.filter { $0 == "GET /api/items/slow" }.count
        #expect(slowAttempts == 2)

        // 批量接口不在,之后不再去试。
        _ = try await client.libraryItemsPage(libraryID: "lib_books", page: 0)
        let batchRequests = await recorder.requests.filter { $0.hasPrefix("POST") }.count
        #expect(batchRequests == 1)
    }

    @Test("A page whose items all fail to expand is an error, not an empty page")
    func wholePageFailureThrows() async throws {
        let recorder = AudiobookshelfExpansionRequests()
        let client = Self.client(
            rows: ["a", "b"],
            batch: { _ in throw URLError(.timedOut) },
            item: { _ in throw URLError(.timedOut) },
            recorder: recorder
        )
        await #expect(throws: URLError.self) {
            _ = try await client.libraryItemsPage(libraryID: "lib_books", page: 0)
        }
    }

    @Test("A batch that misses an item fills it in from the single-item endpoint")
    func batchGapFallsBackPerItem() async throws {
        let recorder = AudiobookshelfExpansionRequests()
        let client = Self.client(
            rows: ["a", "b"],
            batch: { _ in (200, ["libraryItems": [Self.expandedRow("a")]]) },
            item: { id in Self.expandedRow(id) },
            recorder: recorder
        )
        let page = try await client.libraryItemsPage(libraryID: "lib_books", page: 0)
        #expect(page.items.map(\.id) == ["a", "b"])
        #expect(page.unexpandedItemCount == 0)
        let singles = await recorder.requests.filter { $0.hasPrefix("GET /api/items/") }
        #expect(singles == ["GET /api/items/b"])
    }
}

private actor AudiobookshelfExpansionRequests {
    private(set) var requests: [String] = []
    func append(_ request: String) { requests.append(request) }
}

private actor AudiobookshelfPageRequests {
    var pages: [Int] = []
    var limits: [Int] = []
    func append(page: Int, limit: Int) {
        pages.append(page)
        limits.append(limit)
    }
}

@Suite("Audiobookshelf deletion")
struct AudiobookshelfDeletionTests {
    private static func client(status: Int, recorder: AudiobookshelfDeletionRequests) -> AudiobookshelfServiceClient {
        let transport = AudiobookshelfRequestTransport(data: { request in
            let url = try #require(request.url)
            await recorder.append(method: request.httpMethod ?? "GET", url: url)
            return (Data(), HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }, download: { _ in throw URLError(.unsupportedURL) })
        return AudiobookshelfServiceClient(sourceID: UUID().uuidString, host: "books.invalid",
            port: nil, useSSL: true, basePath: nil, username: "", secret: "fixture", authType: .apiKey, transport: transport)
    }

    @Test func bookFilesAndEpisodesAreDeletedWithTheirFiles() async throws {
        let recorder = AudiobookshelfDeletionRequests()
        let client = Self.client(status: 200, recorder: recorder)
        let file = try #require(AudiobookshelfAPIProtocol.trackReference(from: "/audiobookshelf/items/li_1/files/42.m4b"))
        let episode = try #require(AudiobookshelfAPIProtocol.trackReference(from: "/audiobookshelf/items/li_2/episodes/ep_9.mp3"))
        #expect(try await client.deleteTrack(reference: file) == .deleted)
        #expect(try await client.deleteTrack(reference: episode) == .deleted)
        let requests = await recorder.requests
        #expect(requests.map(\.method) == ["DELETE", "DELETE"])
        #expect(requests.map(\.url.path) == ["/api/items/li_1/file/42", "/api/podcasts/li_2/episode/ep_9"])
        #expect(requests.last?.url.query == "hard=1")
    }

    /// 403 是账号没有删除权限，不换 token 重试，交给界面说清楚去哪里开权限。
    @Test func forbiddenIsAPermissionRefusalNotAnExpiredSession() async throws {
        let recorder = AudiobookshelfDeletionRequests()
        let client = Self.client(status: 403, recorder: recorder)
        let file = try #require(AudiobookshelfAPIProtocol.trackReference(from: "/audiobookshelf/items/li_1/files/42.mp3"))
        #expect(try await client.deleteTrack(reference: file) == .notPermitted)
        #expect(await recorder.requests.count == 1)
    }

    /// 404 不当成「已经不在了」：地址或反向代理配错时也会这样回。
    @Test func missingItemIsAnErrorNotADeletion() async throws {
        let recorder = AudiobookshelfDeletionRequests()
        let client = Self.client(status: 404, recorder: recorder)
        let file = try #require(AudiobookshelfAPIProtocol.trackReference(from: "/audiobookshelf/items/li_1/files/42.mp3"))
        await #expect(throws: AudiobookshelfServiceError.badServerResponse(404)) {
            _ = try await client.deleteTrack(reference: file)
        }
    }

    /// 403 是权限不足而非会话过期，读接口也不应误判为认证失效或触发换 token 重试。
    @Test func forbiddenOnReadEndpointIsBadServerResponseNotAuthenticationFailure() async throws {
        let recorder = AudiobookshelfDeletionRequests()
        let client = Self.client(status: 403, recorder: recorder)
        await #expect(throws: AudiobookshelfServiceError.badServerResponse(403)) {
            _ = try await client.mediaProgress()
        }
        #expect(await recorder.requests.count == 1)
    }
}

private actor AudiobookshelfDeletionRequests {
    struct Request: Sendable {
        let method: String
        let url: URL
    }
    private(set) var requests: [Request] = []
    func append(method: String, url: URL) { requests.append(Request(method: method, url: url)) }
}
