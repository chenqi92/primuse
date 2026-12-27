import Foundation
import Testing
@testable import PrimuseKit

@Suite("Ting Reader")
struct TingReaderServiceTests {
    @Test("Recent progress is fetched independently of catalog and chapter snapshots")
    func recentProgress() async throws {
        let fixture = TingReaderFixture()
        let client = fixture.client()
        let records = try await client.recentProgress()
        #expect(records.count == 2)
        #expect(records[0].bookID == "book-1")
        #expect(records[0].chapterID == "ch-1")
        #expect(records[0].progress.position == 120)
        #expect(records[0].progress.duration == 1800)
        #expect(records[1].progress.isFinished)
        #expect(records[1].progress.position == 1800)
        _ = try await client.recentProgress()
        let requests = await fixture.requests
        #expect(requests.filter { $0.url?.path == "/ting/api/progress/recent" }.count == 2)
        #expect(!requests.contains { $0.url?.path.contains("/books") == true })
        #expect(TingReaderListeningProgress(json: ["book_id": "b", "chapter_id": "c", "position": 0]) == nil)
        #expect(TingReaderListeningProgress(json: ["book_id": "b", "chapter_id": "c", "position": -1,
                                                  "updated_at": "2026-10-14T01:00:00Z"]) == nil)
    }

    @Test("Server endpoints keep the prefix; track and cover references round-trip")
    func protocolReferences() throws {
        let base = try #require(TingReaderAPIProtocol.serverBaseURL(
            host: "nas.example.com",
            port: 3000,
            useSSL: false,
            basePath: "/ting"
        ))
        #expect(base.absoluteString == "http://nas.example.com:3000/ting")
        #expect(TingReaderAPIProtocol.endpointURL(serverBaseURL: base, path: "/api/books")?.path == "/ting/api/books")
        #expect(TingReaderAPIProtocol.streamURL(serverBaseURL: base, chapterID: "c 1")?.absoluteString
            == "http://nas.example.com:3000/ting/api/stream/c%201")
        let unicodePrefix = try #require(TingReaderAPIProtocol.serverBaseURL(
            host: "nas.example.com", port: nil, useSSL: true, basePath: "听书"
        ))
        let books = try #require(TingReaderAPIProtocol.endpointURL(serverBaseURL: unicodePrefix, path: "/api/books"))
        #expect(books.absoluteString == "https://nas.example.com/%E5%90%AC%E4%B9%A6/api/books")

        let path = TingReaderAPIProtocol.trackPath(bookID: "book-1", chapterID: "chap-9", fileExtension: ".M4A")
        #expect(path == "/tingreader/books/book-1/chapters/chap-9.m4a")
        let reference = try #require(TingReaderAPIProtocol.trackReference(from: path))
        #expect(reference == .init(bookID: "book-1", chapterID: "chap-9", fileExtension: "m4a"))
        #expect(TingReaderAPIProtocol.trackReference(from: "/tingreader/books/book-1/other/chap-9.mp3") == nil)
        // 播放页按同目录规则拼的歌词路径不是这一章(#304:曾把整章音频当歌词读出来)。
        for sidecar in ["lrc", "ttml", "vtt", "srt", "jpg", "txt"] {
            #expect(TingReaderAPIProtocol.trackReference(from: "/tingreader/books/book-1/chapters/chap-9.\(sidecar)") == nil)
        }
        #expect(TingReaderAPIProtocol.trackReference(from: "/tingreader/books/book-1/chapters/chap-9.bin") != nil)
        #expect(TingReaderAPIProtocol.trackReference(from: "/audiobookshelf/items/li_1/files/42.m4b") == nil)

        for cover in ["/app/storage/纸塔/cover.jpg", "https://imagev2.example.com/a.jpg#referer=https://example.com"] {
            let encoded = TingReaderAPIProtocol.coverReference(bookID: "book-1", libraryID: "lib:1", coverPath: cover)
            #expect(!encoded.contains("/"))
            let decoded = try #require(TingReaderAPIProtocol.coverReference(from: encoded))
            #expect(decoded == .init(bookID: "book-1", libraryID: "lib:1", path: cover))
        }
        #expect(TingReaderAPIProtocol.coverReference(from: "audiobookshelf:cover:li_1:0") == nil)
        #expect(TingReaderAPIProtocol.coverReference(from: "tingreader:cover:book-1:lib:") == nil)
    }

    @Test("Audio suffixes come from the server path; notes and unknown suffixes become bin")
    func audioFileExtensions() {
        #expect(TingReaderAPIProtocol.audioFileExtension(forServerPath: "/app/storage/书/01 第一章.MP3") == "mp3")
        #expect(TingReaderAPIProtocol.audioFileExtension(forServerPath: "/dav/books/a.m4b") == "m4b")
        #expect(TingReaderAPIProtocol.audioFileExtension(forServerPath: "https://cdn.example.com/ep1.mp3?sign=x") == "mp3")
        #expect(TingReaderAPIProtocol.audioFileExtension(forServerPath: "/app/storage/book/01.strm") == "bin")
        #expect(TingReaderAPIProtocol.audioFileExtension(forServerPath: "/app/storage/book/01") == "bin")
        #expect(TingReaderAPIProtocol.audioFileExtension(forServerPath: "/app/storage/v1.2 final/chapter") == "bin")
        #expect(TingReaderAPIProtocol.audioFileExtension(forServerPath: "C:\\books\\01.flac") == "flac")
    }

    @Test("Server timestamps parse with nanoseconds, offsets and SQLite's format")
    func timestamps() throws {
        let nanos = try #require(tingReaderDate("2026-10-09T12:34:56.123456789+00:00"))
        #expect(abs(nanos.timeIntervalSince1970 - 1_791_549_296.123) < 0.001)
        let offset = try #require(tingReaderDate("2026-10-09T20:34:56+08:00"))
        #expect(offset.timeIntervalSince1970 == 1_791_549_296)
        let sqlite = try #require(tingReaderDate("2026-10-09 12:34:56"))
        #expect(sqlite.timeIntervalSince1970 == 1_791_549_296)
        #expect(tingReaderDate("yesterday") == nil)
    }

    @Test("Books and chapters parse; chapters become songs grouped under the book")
    func catalogueMapping() throws {
        let book = try #require(TingReaderBook(json: try Self.object(Self.bookJSON)))
        #expect(book.title == "纸塔")
        #expect(book.author == "刘试欣")
        #expect(book.narrator == "冯测松")
        #expect(book.year == 2008)
        #expect(book.createdAt != nil)
        #expect(book.skip == .off)
        #expect(TingReaderBook(json: ["id": "b", "skip_intro": 45, "skip_outro": "20"])?.skip
            == SpokenWordIntroOutro(introSeconds: 45, outroSeconds: 20))
        #expect(TingReaderBook(json: ["id": "b", "title": " ", "path": "/app/storage/夜航记/"])?.title == "夜航记")
        #expect(TingReaderBook(json: ["id": "b"])?.title == "b")
        let chapters = try Self.array(Self.chaptersJSON).compactMap(TingReaderChapter.init(json:))
        #expect(chapters.count == 3)
        #expect(chapters[2].isExtra)
        #expect(chapters[0].duration == 1800)
        #expect(chapters[0].progressPosition == 1790.5)

        let catalogBook = TingReaderCatalogBook(book: book, chapters: chapters)
        let songs = catalogBook.makeSongs(sourceID: "src")
        #expect(songs.map(\.title) == ["第一章 试验边界", "02 船长和守灯人", "番外 1"])
        #expect(songs.map(\.trackNumber) == [1, 2, 3])
        #expect(songs.allSatisfy { $0.albumTitle == "纸塔" && $0.albumID == "book-1" })
        #expect(songs.allSatisfy { $0.artistName == "冯测松" && $0.albumArtistName == "刘试欣" })
        #expect(songs.allSatisfy { $0.serverLibraryID == "lib-1" && $0.sourceID == "src" })
        #expect(songs[0].filePath == "/tingreader/books/book-1/chapters/ch-1.mp3")
        #expect(songs[0].serverFilePath == chapters[0].path)
        #expect(songs[1].fileFormat == .m4a)
        #expect(songs[2].filePath.hasSuffix(".bin"))
        let cover = try #require(songs[0].coverArtFileName.flatMap(TingReaderAPIProtocol.coverReference(from:)))
        #expect(cover.path == "/app/storage/纸塔/cover.jpg")
        #expect(cover.libraryID == "lib-1")

        // 章节挪到别的书(合并书籍)时歌曲 id 不变,进度跟着走。
        let moved = TingReaderCatalogBook(
            book: TingReaderBook(id: "book-2", libraryID: "lib-1", title: "Other"),
            chapters: [chapters[0]]
        )
        #expect(moved.makeSongs(sourceID: "src")[0].id == songs[0].id)
        #expect(moved.makeSongs(sourceID: "src")[0].title == "Other")
        #expect(TingReaderCatalogBook(book: book, chapters: chapters).makeSongs(sourceID: "other")[0].id != songs[0].id)
    }

    @Test("macOS resource forks and folder files are not chapters")
    func systemSidecars() {
        let sidecar = TingReaderChapter(id: "x", bookID: "b", path: "/app/storage/书/._01 第一章.mp3", duration: 0)
        let store = TingReaderChapter(id: "y", bookID: "b", path: "/dav/book/.DS_Store", duration: 0)
        let audio = TingReaderChapter(id: "z", bookID: "b", path: "/app/storage/书/01 第一章.mp3", duration: 180)
        let hidden = TingReaderChapter(id: "w", bookID: "b", path: "/app/storage/书/.intro.mp3", duration: 30)
        #expect(sidecar.isSystemSidecar)
        #expect(store.isSystemSidecar)
        #expect(!audio.isSystemSidecar)
        #expect(!hidden.isSystemSidecar)
        #expect(TingReaderChapter(id: "v", bookID: "b", path: "C:\\books\\._02.m4a", duration: 0).isSystemSidecar)
    }

    @Test("A chapter counts as finished only near its end and past half way")
    func progressPolicy() throws {
        #expect(TingReaderProgressPolicy.isFinished(position: 1790, duration: 1800))
        #expect(!TingReaderProgressPolicy.isFinished(position: 1700, duration: 1800))
        #expect(!TingReaderProgressPolicy.isFinished(position: 3, duration: 20))
        #expect(TingReaderProgressPolicy.isFinished(position: 15, duration: 20))
        #expect(!TingReaderProgressPolicy.isFinished(position: 0, duration: 0))
        #expect(TingReaderProgressPolicy.reportedPosition(position: 100, duration: 1800, isFinished: true) == 1800)
        #expect(TingReaderProgressPolicy.reportedPosition(position: 2000, duration: 1800, isFinished: false) == 1800)
        #expect(TingReaderProgressPolicy.reportedPosition(position: -3, duration: 0, isFinished: false) == 0)

        let chapters = try Self.array(Self.chaptersJSON).compactMap(TingReaderChapter.init(json:))
        let finished = try #require(TingReaderProgressPolicy.progress(for: chapters[0]))
        #expect(finished.isFinished)
        #expect(finished.position == 1800)
        let partial = try #require(TingReaderProgressPolicy.progress(for: chapters[1]))
        #expect(!partial.isFinished)
        #expect(partial.position == 600)
        #expect(TingReaderProgressPolicy.progress(for: chapters[2]) == nil)
    }

    @Test("The public stats fingerprint the catalogue")
    func stats() throws {
        let stats = try #require(TingReaderCatalogStats(json: try Self.object(
            #"{"total_books":12,"total_chapters":340,"total_duration":98765,"last_scan_time":"2026-10-09 12:00:00"}"#
        )))
        #expect(stats.contentRevision == "12:340:98765")
        #expect(stats.lastScanAt != nil)
        #expect(TingReaderCatalogStats(json: ["status": "ok"]) == nil)
        let libraries = try Self.array(#"[{"id":"a","name":"书库","library_type":"local"},{"id":"b","name":"播客","library_type":"rss"}]"#)
            .compactMap(TingReaderLibrary.init(json:))
        #expect(libraries.map(\.descriptor.kind) == [.audiobooks, .podcasts])
    }

    @Test("Login once, list the catalogue, and sign in again after a rejected token")
    func clientCatalogue() async throws {
        let fixture = TingReaderFixture(mode: .expireFirstToken)
        let client = fixture.client()
        let libraries = try await client.libraries()
        #expect(libraries.map(\.id) == ["lib-1"])
        let books = try await client.books()
        #expect(books.map(\.id) == ["book-1", "gone"])

        var walked: [String] = []
        try await TingReaderCatalogWalk.forEachBook(books, client: client) { walked.append($0.book.id) }
        #expect(walked == ["book-1"])

        let requests = await fixture.requests
        let logins = requests.filter { $0.url?.path == "/ting/api/auth/login" }
        #expect(logins.count == 2)
        let body = try #require(logins.first?.httpBody)
        #expect(try Self.object(String(decoding: body, as: UTF8.self))["username"] as? String == "reader")
        #expect(requests.last?.value(forHTTPHeaderField: "Authorization") == "Bearer token-2")
    }

    @Test("A chapter list lost to one timeout is asked for again, the walk does not start over")
    func chapterListIsAskedForAgain() async throws {
        let fixture = TingReaderFixture(mode: .chaptersTimeOutOnce)
        let client = fixture.client()
        let books = try await client.books()
        var walked: [String] = []
        try await TingReaderCatalogWalk.forEachBook(books, client: client) { walked.append($0.book.id) }
        #expect(walked == ["book-1"])
        let paths = await fixture.requests.compactMap { $0.url?.path }
        #expect(paths.filter { $0 == "/ting/api/books/book-1/chapters" }.count == 2)
        #expect(paths.filter { $0 == "/ting/api/books" }.count == 1)
    }

    @Test("Ranges, covers, progress and stats hit the right endpoints")
    func clientMedia() async throws {
        let fixture = TingReaderFixture()
        let client = fixture.client()
        let path = "/tingreader/books/book-1/chapters/ch-1.mp3"
        let bytes = try await client.fetchRange(trackPath: path, offset: 0, length: 2)
        #expect(bytes == Data([0x49, 0x44]))
        await #expect(throws: TingReaderServiceError.rangeNotSupported) {
            try await client.fetchRange(trackPath: "/tingreader/books/book-1/chapters/feed.mp3", offset: 0, length: 2)
        }

        let reference = TingReaderAPIProtocol.coverReference(bookID: "book-1", libraryID: "lib-1", coverPath: "/app/storage/纸塔/cover.jpg")
        let cover = try await client.coverData(reference: reference, maximumBytes: 1_000)
        #expect(cover == Data([0xFF, 0xD8]))
        #expect(try await client.coverData(reference: reference, maximumBytes: 1) == nil)

        try await client.updateProgress(bookID: "book-1", chapterID: "ch-1", position: 42.5, duration: 1800)
        let stats = try await client.catalogStats()
        #expect(stats.totalChapters == 3)

        #expect(try await client.contentLength(trackPath: path) == 1000)

        let stream = try await client.resolvedStream(trackPath: path)
        #expect(stream.url.path == "/ting/api/stream/ch-1")
        #expect(URLComponents(url: stream.url, resolvingAgainstBaseURL: false)?.queryItems?.contains(URLQueryItem(name: "proxy", value: "true")) == true)
        #expect(stream.headers["Authorization"] == "Bearer token-1")

        let downloaded = try await client.downloadTrack(trackPath: path)
        defer { try? FileManager.default.removeItem(at: downloaded) }
        #expect(try Data(contentsOf: downloaded) == Data([0x49, 0x44]))

        let requests = await fixture.requests
        let coverRequest = try #require(requests.first { $0.url?.path == "/ting/api/proxy/cover" })
        let query = URLComponents(url: try #require(coverRequest.url), resolvingAgainstBaseURL: false)?.queryItems ?? []
        #expect(query.first { $0.name == "path" }?.value == "/app/storage/纸塔/cover.jpg")
        #expect(query.first { $0.name == "library_id" }?.value == "lib-1")
        #expect(query.first { $0.name == "book_id" }?.value == "book-1")

        let progress = try #require(requests.first { $0.url?.path == "/ting/api/progress" })
        #expect(progress.httpMethod == "POST")
        let payload = try Self.object(String(decoding: try #require(progress.httpBody), as: UTF8.self))
        #expect(payload["book_id"] as? String == "book-1")
        #expect(payload["chapter_id"] as? String == "ch-1")
        #expect(payload["position"] as? Double == 42.5)

        let statsRequest = try #require(requests.first { $0.url?.path == "/ting/api/stats" })
        #expect(statsRequest.value(forHTTPHeaderField: "Authorization") == nil)

        let downloadRequest = try #require(requests.last { $0.url?.path == "/ting/api/stream/ch-1" })
        let downloadQuery = URLComponents(url: try #require(downloadRequest.url), resolvingAgainstBaseURL: false)?.queryItems ?? []
        #expect(downloadQuery.contains(URLQueryItem(name: "download", value: "true")))
    }

    @Test("Online book sources paginate chapters, stop on repeated tail pages, fall back on legacy servers and retry audio via proxy")
    func onlineBookSourceAndAccessControls() async throws {
        let fixture = TingReaderFixture(mode: .onlineSourceAndAccessControls)
        let client = fixture.client()
        let libraries = try await client.libraries()
        let sourceLib = try #require(libraries.first { $0.libraryType == "source" })
        #expect(sourceLib.descriptor.kind == .audiobooks)

        let books = try await client.books()
        let sourceBook = try #require(books.first { $0.id == "source-book-1" })
        #expect(sourceBook.isSourceBook)
        #expect(sourceBook.libraryType == "source")

        // 走查同时涵盖:本地书(无分页)、在线书源(100 章分页 + 末页回退防死循环 + 过滤 ._ 附带文件)、404 与 403 单书跳过。
        var walkedByBook: [String: [String]] = [:]
        try await TingReaderCatalogWalk.forEachBook(books, client: client) { catalogBook in
            walkedByBook[catalogBook.book.id] = catalogBook.chapters.map(\.id)
        }
        #expect(walkedByBook["book-1"] == ["ch-1", "ch-2", "ch-3"])
        #expect(walkedByBook["source-book-1"]?.count == 102)
        #expect(walkedByBook["source-book-1"]?.first == "src-ch-1")
        #expect(walkedByBook["source-book-1"]?.last == "src-ch-102")
        #expect(walkedByBook["gone"] == nil)
        #expect(walkedByBook["denied-book"] == nil)

        // 单书详情、组合查询与封面遇到 v2.1.0 的 403 访问控制时均按无权跳过,不抛错中断。
        #expect(try await client.book(id: "denied-book") == nil)
        #expect(try await client.catalogBook(id: "denied-book") == nil)
        let deniedCover = TingReaderAPIProtocol.coverReference(bookID: "denied-book", libraryID: "lib-1", coverPath: "/app/storage/secret/cover.jpg")
        #expect(try await client.coverData(reference: deniedCover, maximumBytes: 1_000) == nil)

        // 旧版服务端忽略分页参数直接返回裸数组时,单次请求即收尾,不会继续翻页。
        let legacyChapters = try await client.chapters(bookID: "source-legacy")
        #expect(legacyChapters.map(\.id) == ["leg-1", "leg-2"])

        // 在线书源直连 302 到外部地址失败(如上游 403 / 502,或明文 http 重定向被外层传输层拦下)时,自动回退 `?proxy=true` 由服务端代取。
        let sourceTrack = TingReaderAPIProtocol.trackPath(bookID: "source-book-1", chapterID: "src-ch-1", fileExtension: "bin")
        #expect(try await client.fetchRange(trackPath: sourceTrack, offset: 0, length: 2) == Data([0xFF, 0xFB]))
        #expect(try await client.contentLength(trackPath: sourceTrack, timeoutInterval: 4) == 2048)

        let cleartextRedirectTrack = TingReaderAPIProtocol.trackPath(bookID: "source-book-1", chapterID: "src-ch-cleartext", fileExtension: "bin")
        #expect(try await client.fetchRange(trackPath: cleartextRedirectTrack, offset: 0, length: 2) == Data([0x49, 0x44]))
        #expect(try await client.contentLength(trackPath: cleartextRedirectTrack, timeoutInterval: 4) == 4096)

        // 普通存储库遇到外部明文信任拦截时保持原错误上抛(需由界面询问信任),不静默改写请求。
        let localBlockedTrack = TingReaderAPIProtocol.trackPath(bookID: "book-1", chapterID: "ch-cleartext", fileExtension: "mp3")
        await #expect(throws: ExternalCleartextBlockedError.self) {
            _ = try await client.fetchRange(trackPath: localBlockedTrack, offset: 0, length: 2)
        }

        // RSS 播客库(UUID bookID, library_type == "rss")冷启动直接按单章探测或播放时:
        // HEAD 未返回 Content-Length 自动改走 2 字节 Range 取 Content-Range 总长,且遇到上游 403 / 明文跳转拦截时改走 `?proxy=true`。
        let freshClient = fixture.client()
        let rssPodcastTrack = TingReaderAPIProtocol.trackPath(
            bookID: "70826b33-4044-43aa-b93a-b07b9c3aca32",
            chapterID: "rss-ch-1",
            fileExtension: "m4a"
        )
        #expect(try await freshClient.contentLength(trackPath: rssPodcastTrack, timeoutInterval: 4) == 28_940_288)
        #expect(try await freshClient.fetchRange(trackPath: rssPodcastTrack, offset: 0, length: 2) == Data([0x00, 0x00]))
        let rssDownloaded = try await freshClient.downloadTrack(trackPath: rssPodcastTrack)
        defer { try? FileManager.default.removeItem(at: rssDownloaded) }
        #expect(try Data(contentsOf: rssDownloaded) == Data([0x00, 0x00, 0x00, 0x1C]))

        let requests = await fixture.requests
        let localChapterRequests = requests.filter { $0.url?.path == "/ting/api/books/book-1/chapters" }
        #expect(localChapterRequests.count == 1)
        #expect(localChapterRequests.first?.url?.query == nil)

        let pagedRequests = requests.filter { $0.url?.path == "/ting/api/books/source-book-1/chapters" }
        #expect(pagedRequests.count == 2)
        let firstQuery = URLComponents(url: try #require(pagedRequests.first?.url), resolvingAgainstBaseURL: false)?.queryItems ?? []
        #expect(firstQuery.contains(URLQueryItem(name: "offset", value: "0")))
        #expect(firstQuery.contains(URLQueryItem(name: "limit", value: "100")))
        #expect(firstQuery.contains(URLQueryItem(name: "chapter_type", value: "all")))

        let legacyRequests = requests.filter { $0.url?.path == "/ting/api/books/source-legacy/chapters" }
        #expect(legacyRequests.count == 1)

        let streamRequests = requests.filter { $0.url?.path == "/ting/api/stream/src-ch-1" && $0.httpMethod != "HEAD" }
        #expect(streamRequests.count == 2)
        #expect(streamRequests.first?.url?.query == nil)
        #expect(streamRequests.last?.url?.query == "proxy=true")

        let headRequests = requests.filter { $0.url?.path == "/ting/api/stream/src-ch-cleartext" && $0.httpMethod == "HEAD" }
        #expect(headRequests.count == 2)
        #expect(headRequests.last?.url?.query == "proxy=true")
        #expect(headRequests.last?.timeoutInterval == 4)
    }

    @Test("Playback sizing policy keeps short lossy chapters on direct download and probes long, lossless or unknown tracks")
    func playbackSizingPolicy() {
        let shortMP3 = TingReaderAPIProtocol.trackPath(bookID: "book-1", chapterID: "ch-1", fileExtension: "mp3")
        let shortM4B = TingReaderAPIProtocol.trackPath(bookID: "book-1", chapterID: "ch-2", fileExtension: "m4b")
        let shortFLAC = TingReaderAPIProtocol.trackPath(bookID: "book-1", chapterID: "ch-3", fileExtension: "flac")
        let shortOpaque = TingReaderAPIProtocol.trackPath(bookID: "source-1", chapterID: "ch-4", fileExtension: "bin")

        #expect(!TingReaderPlaybackSizingPolicy.prefersRangeSizeProbe(
            fileSize: 0, duration: 180, filePath: shortMP3, fileFormat: .mp3
        ))
        #expect(!TingReaderPlaybackSizingPolicy.prefersRangeSizeProbe(
            fileSize: 0, duration: 300, filePath: shortM4B, fileFormat: .m4a
        ))
        #expect(TingReaderPlaybackSizingPolicy.prefersRangeSizeProbe(
            fileSize: 0, duration: 301, filePath: shortMP3, fileFormat: .mp3
        ))
        #expect(TingReaderPlaybackSizingPolicy.prefersRangeSizeProbe(
            fileSize: 0, duration: 2400, filePath: shortM4B, fileFormat: .m4a
        ))
        #expect(TingReaderPlaybackSizingPolicy.prefersRangeSizeProbe(
            fileSize: 0, duration: 0, filePath: shortMP3, fileFormat: .mp3
        ))
        #expect(TingReaderPlaybackSizingPolicy.prefersRangeSizeProbe(
            fileSize: 0, duration: 120, filePath: shortFLAC, fileFormat: .flac
        ))
        #expect(TingReaderPlaybackSizingPolicy.prefersRangeSizeProbe(
            fileSize: 0, duration: 120, filePath: shortOpaque, fileFormat: .mp3
        ))
        #expect(!TingReaderPlaybackSizingPolicy.prefersRangeSizeProbe(
            fileSize: 1_048_576, duration: 2400, filePath: shortMP3, fileFormat: .mp3
        ))
    }

    @Test("Booklists and favorites read and write the account's own lists")
    func clientPlaylistsAndFavorites() async throws {
        let fixture = TingReaderFixture()
        let client = fixture.client()
        let playlists = try await client.playlists()
        #expect(playlists == [
            TingReaderPlaylist(id: "pl-1", title: "通勤", bookIDs: ["book-1", "book-2"]),
            TingReaderPlaylist(id: "pl-2", title: "", bookIDs: ["book-3"]),
        ])
        #expect(try await client.favoriteBookIDs() == ["book-1"])
        try await client.setFavorite(bookID: "book-1", isFavorite: false)
        try await client.setFavorite(bookID: "book 2", isFavorite: true)
        let writes = await fixture.requests.filter { $0.url?.path.hasPrefix("/ting/api/favorites/") == true }
        #expect(writes.map { $0.httpMethod ?? "" } == ["DELETE", "POST"])
        #expect(writes.last?.url?.absoluteString == "http://nas.example.com:3000/ting/api/favorites/book%202")

        // 书单镜像按章节 id 对回本机的歌:和歌曲路径末段读出来的一致。
        let path = TingReaderAPIProtocol.trackPath(bookID: "book-1", chapterID: "ch 1", fileExtension: "mp3")
        #expect(ServerPlaylistIdentity.serverItemID(fromFilePath: path) == TingReaderAPIProtocol.serverItemID(chapterID: "ch 1"))
    }

    @Test("Missing or rejected credentials surface as sign-in errors")
    func credentialErrors() async {
        let missing = TingReaderServiceClient(
            sourceID: "x", host: "nas.example.com", port: 3000, useSSL: false, basePath: nil,
            username: "", password: ""
        )
        await #expect(throws: TingReaderServiceError.missingCredential) { try await missing.libraries() }

        let fixture = TingReaderFixture(mode: .wrongPassword)
        await #expect(throws: TingReaderServiceError.authenticationFailed) { try await fixture.client().libraries() }
        #expect(TingReaderServiceClient.token(fromLoginPayload: ["user": ["id": "1"], "token": "jwt"]) == "jwt")
        #expect(TingReaderServiceClient.token(fromLoginPayload: ["user": ["id": "1"]]) == nil)
    }

    // MARK: - Fixtures

    static let bookJSON = #"""
    {"id":"book-1","library_id":"lib-1","title":"纸塔","author":"刘试欣","narrator":"冯测松",
     "cover_url":"/app/storage/纸塔/cover.jpg","genre":"科幻","year":2008,"skip_intro":0,"skip_outro":0,
     "path":"/app/storage/纸塔","hash":"h","tags":null,"created_at":"2026-01-02 03:04:05","library_type":"local",
     "is_favorite":false,"progress_percent":40.0,"manual_corrected":false}
    """#

    static let chaptersJSON = #"""
    [{"id":"ch-1","book_id":"book-1","title":"第一章 试验边界","path":"/app/storage/纸塔/01.mp3","duration":1800,
      "chapter_index":1,"is_extra":0,"created_at":"2026-01-02 03:04:05","progress_position":1790.5,
      "progress_updated_at":"2026-10-09T12:34:56.123456789+00:00"},
     {"id":"ch-2","book_id":"book-1","title":null,"path":"/app/storage/纸塔/02 船长和守灯人.m4a","duration":1800,
      "chapter_index":2,"is_extra":0,"created_at":"2026-01-02 03:04:05","progress_position":600,
      "progress_updated_at":"2026-10-09T12:00:00+00:00"},
     {"id":"ch-3","book_id":"book-1","title":"番外 1","path":"/app/storage/纸塔/extra.strm","duration":300,
      "chapter_index":1,"is_extra":1,"created_at":"2026-01-02 03:04:05","progress_position":null,
      "progress_updated_at":null}]
    """#

    static func object(_ json: String) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
    }

    static func array(_ json: String) throws -> [[String: Any]] {
        try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [[String: Any]])
    }
}

private actor TingReaderFixture {
    enum Mode { case normal, expireFirstToken, wrongPassword, chaptersTimeOutOnce, onlineSourceAndAccessControls }
    let mode: Mode
    var requests: [URLRequest] = []
    private var logins = 0

    init(mode: Mode = .normal) { self.mode = mode }

    nonisolated func client() -> TingReaderServiceClient {
        TingReaderServiceClient(
            source: MusicSource(id: "src", name: "Ting", type: .tingReader, host: "nas.example.com",
                                port: 3000, useSsl: false, username: "reader", basePath: "/ting"),
            credential: SourceCredential(username: "reader", password: "secret"),
            transport: TingReaderRequestTransport(data: { try await self.reply($0) }, download: { request in
                let (data, response) = try await self.reply(request)
                let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                try data.write(to: file)
                return (file, response)
            })
        )
    }

    func reply(_ request: URLRequest) async throws -> (Data, URLResponse) {
        requests.append(request)
        let url = try #require(request.url)
        let path = String(url.path.dropFirst("/ting".count))
        if path == "/api/auth/login" {
            if mode == .wrongPassword { return response(url, status: 401, json: #"{"error":"AuthenticationError"}"#) }
            logins += 1
            return response(url, json: #"{"user":{"id":"u1","username":"reader","role":"user"},"token":"token-\#(logins)"}"#)
        }
        if path == "/api/stats" {
            return response(url, json: #"{"total_books":1,"total_chapters":3,"total_duration":3900,"last_scan_time":null}"#)
        }
        let authorization = request.value(forHTTPHeaderField: "Authorization")
        if mode == .expireFirstToken, authorization == "Bearer token-1" {
            return response(url, status: 401, json: #"{"error":"AuthenticationError"}"#)
        }
        guard authorization?.hasPrefix("Bearer token-") == true else { return response(url, status: 401, json: "{}") }
        switch path {
        case "/api/progress/recent":
            return response(url, json: #"""
            [{"book_id":"book-1","chapter_id":"ch-1","position":120,"duration":0,
              "chapter_duration":1800,"updated_at":"2026-10-14T01:00:00.123456789Z"},
             {"book_id":"book-1","chapter_id":"ch-2","position":1795,"duration":1800,
              "updated_at":"2026-10-14T00:00:00Z"},
             {"book_id":"book-1","chapter_id":null,"position":42,"updated_at":"invalid"}]
            """#)
        case "/api/libraries":
            if mode == .onlineSourceAndAccessControls {
                return response(url, json: #"""
                [{"id":"lib-1","name":"书库","library_type":"local","url":"/app/storage","root_path":"/"},
                 {"id":"source-lib-1","name":"在线书架","library_type":"source","url":"plugin://demo","root_path":"/"},
                 {"id":"rss-lib-1","name":"极乐鸟冥想","library_type":"rss","url":"https://feed.example.com/rss.xml","root_path":"/"}]
                """#)
            }
            return response(url, json: #"[{"id":"lib-1","name":"书库","library_type":"local","url":"/app/storage","root_path":"/"}]"#)
        case "/api/books":
            if mode == .onlineSourceAndAccessControls {
                return response(url, json: #"""
                [\#(TingReaderServiceTests.bookJSON),
                 {"id":"gone","library_id":"lib-1","title":"Gone"},
                 {"id":"denied-book","library_id":"lib-1","title":"Restricted"},
                 {"id":"source-book-1","library_id":"source-lib-1","library_type":"source","title":"远岸电台","author":"周虚构","path":"ext-1001"}]
                """#)
            }
            return response(url, json: "[\(TingReaderServiceTests.bookJSON),{\"id\":\"gone\",\"library_id\":\"lib-1\",\"title\":\"Gone\"}]")
        case "/api/books/denied-book", "/api/books/denied-book/chapters":
            return response(url, status: 403, json: #"{"error":"AccessDenied"}"#)
        case "/api/books/book-1":
            return response(url, json: TingReaderServiceTests.bookJSON)
        case "/api/books/70826b33-4044-43aa-b93a-b07b9c3aca32":
            return response(url, json: #"""
            {"id":"70826b33-4044-43aa-b93a-b07b9c3aca32","library_id":"rss-lib-1","title":"极乐鸟冥想"}
            """#)
        case "/api/books/book-1/chapters":
            if mode == .chaptersTimeOutOnce, requests.filter({ $0.url == url }).count == 1 { throw URLError(.timedOut) }
            return response(url, json: TingReaderServiceTests.chaptersJSON)
        case "/api/books/source-book-1/chapters":
            return sourceChaptersPage(url: url)
        case "/api/books/source-legacy/chapters":
            return response(url, json: #"""
            [{"id":"leg-1","book_id":"source-legacy","title":"引子","path":"ref://1","duration":120,"chapter_index":1,"is_extra":0},
             {"id":"leg-2","book_id":"source-legacy","title":"尾声","path":"ref://2","duration":150,"chapter_index":2,"is_extra":0}]
            """#)
        case "/api/books/gone/chapters":
            return response(url, status: 404, json: #"{"error":"NotFound"}"#)
        case "/api/stream/src-ch-1" where request.httpMethod == "HEAD":
            let isProxy = url.query?.contains("proxy=true") == true
            guard isProxy else { return response(url, status: 502, json: #"{"error":"UpstreamRejected"}"#) }
            return (Data(), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: [
                "Content-Type": "audio/mpeg", "Content-Length": "2048",
            ])!)
        case "/api/stream/src-ch-1":
            let isProxy = url.query?.contains("proxy=true") == true
            guard isProxy else { return response(url, status: 403, json: #"{"error":"CDNForbidden"}"#) }
            return (Data([0xFF, 0xFB]), HTTPURLResponse(url: url, statusCode: 206, httpVersion: nil, headerFields: [
                "Content-Type": "audio/mpeg", "Content-Length": "2", "Content-Range": "bytes 0-1/2048",
            ])!)
        case "/api/stream/src-ch-cleartext" where request.httpMethod == "HEAD":
            guard url.query?.contains("proxy=true") == true else { throw ExternalCleartextBlockedError() }
            return (Data(), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: [
                "Content-Type": "audio/mpeg", "Content-Length": "4096",
            ])!)
        case "/api/stream/src-ch-cleartext":
            guard url.query?.contains("proxy=true") == true else { throw ExternalCleartextBlockedError() }
            return (Data([0x49, 0x44]), HTTPURLResponse(url: url, statusCode: 206, httpVersion: nil, headerFields: [
                "Content-Type": "audio/mpeg", "Content-Length": "2", "Content-Range": "bytes 0-1/4096",
            ])!)
        case "/api/stream/ch-cleartext":
            throw ExternalCleartextBlockedError()
        case "/api/stream/rss-ch-1" where request.httpMethod == "HEAD":
            guard url.query?.contains("proxy=true") == true else { return response(url, status: 403, json: #"{"error":"CDNForbidden"}"#) }
            return (Data(), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: [
                "Content-Type": "audio/mp4",
            ])!)
        case "/api/stream/rss-ch-1":
            guard url.query?.contains("proxy=true") == true else { throw ExternalCleartextBlockedError() }
            if url.query?.contains("download=true") == true {
                return (Data([0x00, 0x00, 0x00, 0x1C]), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: [
                    "Content-Type": "audio/mp4",
                ])!)
            }
            return (Data([0x00, 0x00]), HTTPURLResponse(url: url, statusCode: 206, httpVersion: nil, headerFields: [
                "Content-Type": "audio/mp4", "Content-Length": "2", "Content-Range": "bytes 0-1/28940288",
            ])!)
        case "/api/stream/ch-1" where request.httpMethod == "HEAD":
            return (Data(), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: [
                "Content-Type": "audio/mpeg", "Content-Length": "1000",
            ])!)
        case "/api/stream/ch-1":
            return (Data([0x49, 0x44]), HTTPURLResponse(url: url, statusCode: 206, httpVersion: nil, headerFields: [
                "Content-Type": "audio/mpeg", "Content-Length": "2", "Content-Range": "bytes 0-1/1000",
            ])!)
        case "/api/stream/feed":
            return (Data(repeating: 0, count: 8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: [
                "Content-Type": "audio/mpeg",
            ])!)
        case "/api/proxy/cover":
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            if query.first(where: { $0.name == "book_id" })?.value == "denied-book" {
                return response(url, status: 403, json: #"{"error":"AccessDenied"}"#)
            }
            return (Data([0xFF, 0xD8]), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: [
                "Content-Type": "image/jpeg",
            ])!)
        case "/api/playlists":
            return response(url, json: #"""
            [{"id":"pl-1","title":"通勤","book_ids":["book-1","book-2","book-1"],"books":[],"items":[]},
             {"id":"pl-2","title":null,"books":[{"id":"book-3"}],"items":[]},
             {"title":"broken"}]
            """#)
        case "/api/favorites":
            return response(url, json: "[\(TingReaderServiceTests.bookJSON)]")
        case "/api/favorites/book-1", "/api/favorites/book 2":
            return response(url, status: request.httpMethod == "POST" ? 201 : 200, json: #"{"message":"ok"}"#)
        case "/api/progress":
            return response(url, json: #"{"id":"p1","book_id":"book-1","chapter_id":"ch-1","position":42.5}"#)
        default:
            throw URLError(.unsupportedURL)
        }
    }

    private func sourceChaptersPage(url: URL) -> (Data, URLResponse) {
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let requestedOffset = query.first { $0.name == "offset" }?.value.flatMap(Int.init) ?? 0
        let limit = query.first { $0.name == "limit" }?.value.flatMap(Int.init) ?? 100
        // 模拟服务端 103 条原始记录(含 1 条 ._ 附带文件)及 `offset >= total` 时回退最后一页的行为。
        let total = 103
        let actualOffset = requestedOffset >= total ? ((total - 1) / limit) * limit : requestedOffset
        let end = min(total, actualOffset + limit)
        let items: [String] = (actualOffset..<end).map { idx in
            if idx == 102 {
                return #"{"id":"src-sidecar","book_id":"source-book-1","title":null,"path":"/cache/._102.mp3","duration":0,"chapter_index":103,"is_extra":0}"#
            }
            let n = idx + 1
            return #"{"id":"src-ch-\#(n)","book_id":"source-book-1","title":"第 \#(n) 章","path":"source://ep/\#(n)","duration":900,"chapter_index":\#(n),"is_extra":0}"#
        }
        let body = #"{"chapters":[\#(items.joined(separator: ","))],"total":\#(total),"main_total":\#(total),"extra_total":0,"offset":\#(actualOffset),"limit":\#(limit),"chapter_type":"all","order":"asc"}"#
        return response(url, json: body)
    }

    private func response(_ url: URL, status: Int = 200, json: String) -> (Data, URLResponse) {
        (Data(json.utf8), HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!)
    }
}

private struct ExternalCleartextBlockedError: Error, Equatable {}
