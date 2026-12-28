import Foundation
import PrimuseKit
import UIKit
import XCTest
@testable import Primuse

/// Ting Reader 服务端收听进度按记录里的章节算出歌曲 id(`TingReaderCatalogBook.songID`),只向曲库要这几首:
/// 一个源的章节多过 `LibraryScale.maxMaterializedRows` 时,排在源内列表上限之后的章节也对得上。
/// 以前按源取前 5,000 行再对,后面章节的进度悄悄丢掉(书架、继续收听与后台同步都看不到)。
@MainActor
final class TingReaderProgressResolutionTests: LibraryReleasedTwinTestCase {
    private static let chapterCount = LibraryScale.maxMaterializedRows + 1
    private static let stamp = ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: 1_800_000_000))
    private var cleanups: [() -> Void] = []

    override func tearDown() async throws {
        cleanups.reversed().forEach { $0() }
        cleanups = []
        try await super.tearDown()
    }

    /// 一个 Ting Reader 源里的各章,id 与路径照扫描时的规则(`TingReaderCatalogBook.makeSongs`)。
    private static func chapters() -> [Song] {
        (0..<Self.chapterCount).map { Self.chapter($0, sourceID: Self.sourceA) }
    }

    private static func chapter(_ index: Int, sourceID: String) -> Song {
        let chapterID = "chapter-\(index)"
        return Song(
            id: TingReaderCatalogBook.songID(sourceID: sourceID, chapterID: chapterID),
            title: "Chapter \(index + 1)", albumTitle: "Book \(index / 500)", artistName: "Narrator",
            albumArtistName: "Author", trackNumber: index % 500 + 1, duration: 3_600, fileFormat: .mp3,
            filePath: TingReaderAPIProtocol.trackPath(
                bookID: "book-\(index / 500)", chapterID: chapterID, fileExtension: "mp3"
            ),
            sourceID: sourceID, genre: "Audiobook"
        )
    }

    private func record(for chapter: Song, position: Double = 600) throws -> TingReaderListeningProgress {
        let reference = try XCTUnwrap(TingReaderAPIProtocol.trackReference(from: chapter.filePath))
        return try XCTUnwrap(TingReaderListeningProgress(json: [
            "book_id": reference.bookID, "chapter_id": reference.chapterID, "position": position,
            "duration": 3_600, "updated_at": Self.stamp,
        ]))
    }

    private func makeDefaults() throws -> UserDefaults {
        let suite = "ting-progress-resolution-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        cleanups.append { defaults.removePersistentDomain(forName: suite) }
        return defaults
    }

    /// 服务端只报了排在源内列表(库内顺序,至多 5,000 行)之外的那一章:照样对上,且只向曲库要这一章。
    /// 源内列表里的一章(一般是第 1 章)做对照;以前的取法(整个源的前 5,000 行)对不上那一章。
    func testServerProgressForAChapterPastTheFirstFiveThousandRowsIsAdopted() async throws {
        let chapters = Self.chapters()
        let (library, _) = try makeTwin("ting-progress", songs: chapters)
        await library.waitForCatalogMirror()
        try await waitUntilReady(library)
        XCTAssertTrue(library.isUsable)
        let listed = Set(library.sourceVisibleSongs(Self.sourceA).map(\.id))
        XCTAssertEqual(listed.count, LibraryScale.maxMaterializedRows)
        let late = try XCTUnwrap(chapters.first { !listed.contains($0.id) }, "the chapter at row 5,001")
        let early = try XCTUnwrap(chapters.first { listed.contains($0.id) })
        XCTAssertEqual(library.sourceVisibleSongs(Self.sourceA, ids: [late.id])?.map(\.id), [late.id])
        XCTAssertEqual(library.sourceVisibleSongs(Self.sourceB, ids: [late.id])?.count, 0, "a disabled source shows nothing")
        XCTAssertEqual(library.sourceVisibleSongs("another-source", ids: [late.id])?.count, 0)

        let store = SpokenWordStore(storeURL: directory.appendingPathComponent("progress.json"))
        let defaults = try makeDefaults()
        let source = MusicSource(id: Self.sourceA, name: "Ting", type: .tingReader)
        @MainActor final class Server { var records: [TingReaderListeningProgress] = [] }
        let server = Server()
        server.records = try [record(for: late)]

        // 以前的取法:整个源的前 5,000 行里没有这一章,进度丢掉。
        var adoptedFromTheList: [String] = []
        let fromTheList = ServerSpokenWordProgressSyncCoordinator(
            defaults: defaults, store: store, sources: { [source] },
            songs: { sourceID, _ in library.sourceVisibleSongs(sourceID) },
            fetch: { _ in server.records }, protectedSongID: { nil },
            didAdopt: { adoptedFromTheList.append($0.id) }
        )
        await fromTheList.refresh(manual: true)
        XCTAssertEqual(adoptedFromTheList, [])
        XCTAssertNil(store.position(forSongID: late.id))

        var requested: [[String]] = []
        var adopted: [String] = []
        let sync = ServerSpokenWordProgressSyncCoordinator(
            defaults: defaults, store: store, sources: { [source] },
            songs: { sourceID, ids in
                requested.append(ids)
                return library.sourceVisibleSongs(sourceID, ids: ids)
            },
            fetch: { _ in server.records }, protectedSongID: { nil },
            didAdopt: { adopted.append($0.id) }
        )
        let lateBookID = TingReaderAPIProtocol.catalogEntrySongID(sourceID: Self.sourceA, bookID: "book-\((Self.chapterCount - 1) / 500)")
        let earlyReference = try XCTUnwrap(TingReaderAPIProtocol.trackReference(from: early.filePath))
        let earlyBookID = TingReaderAPIProtocol.catalogEntrySongID(sourceID: Self.sourceA, bookID: earlyReference.bookID)
        await sync.refresh(manual: true)
        XCTAssertEqual(requested, [[late.id, lateBookID]], "only the reported chapter and its book entry are read, not the whole source")
        XCTAssertEqual(adopted, [late.id])
        XCTAssertEqual(store.position(forSongID: late.id)?.position, 600)
        XCTAssertNil(store.position(forSongID: early.id))

        server.records = try [record(for: early, position: 900)]
        await sync.refresh(manual: true)
        XCTAssertEqual(requested.last, [early.id, earlyBookID])
        XCTAssertEqual(adopted, [late.id, early.id])
        XCTAssertEqual(store.position(forSongID: early.id)?.position, 900)
        XCTAssertEqual(store.position(forSongID: late.id)?.position, 600)
    }

    /// 记录多过一批时分批要:每批至多 5,000 个 id,同一章报了两次只要一次。有一批答不了:整轮一首也不对,
    /// 也不进冷却(下一次自动刷新照常去取),答得了之后照常对上。
    func testReportedChaptersAreReadInBoundedBatchesAndAnUnansweredBatchSkipsTheRound() async throws {
        let chapters = Self.chapters()
        let first = chapters[0]
        let last = chapters[chapters.count - 1]
        let records = try chapters.map { try record(for: $0) } + [record(for: first)]
        let store = SpokenWordStore(storeURL: directory.appendingPathComponent("progress.json"))
        let source = MusicSource(id: Self.sourceA, name: "Ting", type: .tingReader)
        var batches: [Int] = []
        @MainActor final class LibraryState { var answersEveryBatch = false }
        let library = LibraryState()
        var requests = 0
        var adopted: [String] = []
        let sync = ServerSpokenWordProgressSyncCoordinator(
            defaults: try makeDefaults(), store: store, sources: { [source] },
            songs: { _, ids in
                batches.append(ids.count)
                // 曲库里只有头尾两章;第一轮的第二批答不了。
                guard library.answersEveryBatch || batches.count == 1 else { return nil }
                return [first, last].filter { ids.contains($0.id) }
            },
            fetch: { _ in requests += 1; return records }, protectedSongID: { nil },
            didAdopt: { adopted.append($0.id) }
        )
        let distinctBookCount = Set((0..<Self.chapterCount).map { $0 / 500 }).count
        await sync.refresh()
        XCTAssertEqual(requests, 1)
        XCTAssertEqual(batches, [LibraryScale.maxMaterializedRows, 1 + distinctBookCount], "a chapter reported twice is read once")
        XCTAssertEqual(adopted, [], "nothing is adopted from a round the library could not fully answer")
        XCTAssertNil(store.position(forSongID: first.id))

        library.answersEveryBatch = true
        batches = []
        await sync.refresh()
        XCTAssertEqual(requests, 2, "the unanswered round did not start the cooldown")
        XCTAssertEqual(batches, [LibraryScale.maxMaterializedRows, 1 + distinctBookCount])
        XCTAssertEqual(adopted, [first.id, last.id])
        XCTAssertEqual(store.position(forSongID: last.id)?.position, 600)
    }

    /// 后台同步按 id 读曲库改在主线程外(`sourceVisibleSongsOffTheMain`):答案与主线程上那一份(`sourceVisibleSongs(_:ids:)`)
    /// 相同 —— 按给的顺序、没有的 id 不给、别的源与停用源的不给,多过一批(目录那一边每批 2,500 个)也一样;
    /// 协调器接上它照样对上进度。
    func testTheOffTheMainReadAnswersLikeTheMainThreadReadAndProgressIsAdopted() async throws {
        let chapters = Self.chapters()
        let disabled = Self.chapter(0, sourceID: Self.sourceB)
        let (library, _) = try makeTwin("ting-progress-off-main", songs: chapters, extra: [disabled])
        await library.waitForCatalogMirror()
        try await waitUntilReady(library)
        XCTAssertTrue(library.isUsable)

        let asked = chapters.reversed().map(\.id) + ["missing-chapter", disabled.id]
        let offTheMain = await library.sourceVisibleSongsOffTheMain(Self.sourceA, ids: asked)
        let onTheMain = library.sourceVisibleSongs(Self.sourceA, ids: asked)
        XCTAssertEqual(offTheMain?.map(\.id), chapters.reversed().map(\.id), "in the order asked; missing and other sources left out")
        XCTAssertEqual(offTheMain, onTheMain)
        let fromTheDisabledSource = await library.sourceVisibleSongsOffTheMain(Self.sourceB, ids: [disabled.id])
        XCTAssertEqual(fromTheDisabledSource?.count, 0, "a disabled source shows nothing")
        XCTAssertEqual(library.sourceVisibleSongs(Self.sourceB, ids: [disabled.id])?.count, 0)

        let late = try XCTUnwrap(chapters.last)
        let records = try [record(for: late)]
        let store = SpokenWordStore(storeURL: directory.appendingPathComponent("progress.json"))
        let source = MusicSource(id: Self.sourceA, name: "Ting", type: .tingReader)
        var adopted: [String] = []
        let sync = ServerSpokenWordProgressSyncCoordinator(
            defaults: try makeDefaults(), store: store, sources: { [source] },
            songs: { await library.sourceVisibleSongsOffTheMain($0, ids: $1) },
            fetch: { _ in records }, protectedSongID: { nil },
            didAdopt: { adopted.append($0.id) }
        )
        await sync.refresh(manual: true)
        XCTAssertEqual(adopted, [late.id])
        XCTAssertEqual(store.position(forSongID: late.id)?.position, 600)
    }

    /// 读曲库时让出了主线程:读的途中这个源关掉了自动同步,读回来的进度不再写;再打开后下一轮照常对上。
    func testProgressIsNotAdoptedWhenTheSourceChangedWhileTheLibraryWasRead() async throws {
        let chapter = Self.chapter(0, sourceID: Self.sourceA)
        let records = try [record(for: chapter)]
        let store = SpokenWordStore(storeURL: directory.appendingPathComponent("progress.json"))
        let source = MusicSource(id: Self.sourceA, name: "Ting", type: .tingReader)
        var coordinator: ServerSpokenWordProgressSyncCoordinator?
        var reads = 0
        var adopted: [String] = []
        let sync = ServerSpokenWordProgressSyncCoordinator(
            defaults: try makeDefaults(), store: store, sources: { [source] },
            songs: { _, ids in
                reads += 1
                // 第一次读的途中,用户在源详情页关掉了这个源的自动同步。
                if reads == 1 { coordinator?.setEnabled(false, for: source.id) }
                await Task.yield()
                return [chapter].filter { ids.contains($0.id) }
            },
            fetch: { _ in records }, protectedSongID: { nil },
            didAdopt: { adopted.append($0.id) }
        )
        coordinator = sync
        await sync.refresh()
        XCTAssertEqual(reads, 1)
        XCTAssertEqual(adopted, [], "the source was switched off while the library was read")
        XCTAssertNil(store.position(forSongID: chapter.id))

        sync.setEnabled(true, for: source.id)
        await sync.refresh()
        XCTAssertEqual(reads, 2)
        XCTAssertEqual(adopted, [chapter.id])
        XCTAssertEqual(store.position(forSongID: chapter.id)?.position, 600)
    }
}

/// Ting Reader 扫描只读取书籍列表(`/api/books`)、不在扫描阶段拉取章节接口；章节在打开详情页或播放时按页拉取。
@MainActor
final class TingReaderRescanTests: IncomingRowsTwinTestCase {
    private actor Shelf {
        private var title = "纸塔"
        private var folder = "/books/纸塔"
        private var seconds = [1_800, 900]
        private var cover: String? = "/books/纸塔/cover.jpg"
        private(set) var chapterRequests = 0

        func edit(title: String, folder: String, seconds: [Int]) {
            self.title = title
            self.folder = folder
            self.seconds = seconds
            cover = nil
        }

        func respond(to request: URLRequest) throws -> (Data, URLResponse) {
            let url = try XCTUnwrap(request.url)
            let body: Any
            switch url.path {
            case "/api/auth/login":
                body = ["token": "fixture"]
            case "/api/libraries":
                body = [["id": "lib", "name": "有声书", "library_type": "local"]]
            case "/api/books":
                var book: [String: Any] = [
                    "id": "b1", "library_id": "lib", "title": title, "author": "刘试欣", "narrator": "冯测松",
                    "chapter_count": seconds.count, "total_duration": seconds.reduce(0, +),
                ]
                if let cover { book["cover_url"] = cover }
                body = [book]
            case "/api/books/b1":
                var book: [String: Any] = [
                    "id": "b1", "library_id": "lib", "title": title, "author": "刘试欣", "narrator": "冯测松",
                ]
                if let cover { book["cover_url"] = cover }
                body = book
            case "/api/books/b1/chapters":
                chapterRequests += 1
                body = seconds.enumerated().map { index, length -> [String: Any] in
                    ["id": "c\(index)", "book_id": "b1", "title": "第\(index + 1)章", "chapter_index": index + 1,
                     "path": "\(folder)/\(index + 1).mp3", "duration": length]
                }
            case "/api/progress/recent":
                body = [Any]()
            default:
                body = [String: Any]()
            }
            return (try JSONSerialization.data(withJSONObject: body),
                    HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
    }

    func testScanReadsOnlyBooksAndFetchesChaptersOnDemand() async throws {
        let shelf = Shelf()
        let source = MusicSource(id: "ting-edited", name: "Ting Reader", type: .tingReader, host: "ting.invalid")
        let (library, _) = try makeLaunchedTwin("ting-edited", songs: Self.fixture(prefix: "ting"))
        let root = directory.appendingPathComponent("ting-scan", isDirectory: true)
        let sources = SourcesStore(storageDirectoryURL: root.appendingPathComponent("sources"))
        sources.add(source)
        let connector = TingReaderSource(
            sourceID: source.id, host: "ting.invalid", port: nil, useSSL: true, basePath: nil,
            username: "listener", password: "fixture",
            transport: TingReaderRequestTransport(
                data: { try await shelf.respond(to: $0) }, download: { _ in throw URLError(.unsupportedURL) }
            )
        )
        let scan = ScanService(
            fileManager: ScanStateRootFileManager(root: root),
            connectorProvider: { _ in connector },
            diagnosticProvider: { src, _ in SourceDiagnosticReport(source: src, startedAt: Date(), checks: []) }
        )
        let manager = SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in connector })
        func refresh() async throws {
            XCTAssertTrue(scan.scanSource(
                source, sourceManager: manager, library: library, sourceStore: sources, requestsContinuedProcessing: false
            ))
            await scan.waitForActiveScansToComplete()
            let deadline = ContinuousClock.now + .seconds(30)
            while scan.postScanMaintenance.pendingSourceIDs.contains(source.id), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            await library.waitForPendingIndex()
            _ = await library.persistIncrementalWithoutWaitingForTheModel()
            XCTAssertNil(scan.scanStates[source.id]?.failureMessage)
        }

        try await refresh()
        let chapterReqsDuringScan = await shelf.chapterRequests
        XCTAssertEqual(chapterReqsDuringScan, 0, "scanning Ting Reader must not request per-book chapters")
        XCTAssertEqual(library.songCountsBySourceID()[source.id], 1)

        let bookSongID = TingReaderAPIProtocol.catalogEntrySongID(sourceID: source.id, bookID: "b1")
        var stored = try XCTUnwrap(library.storedSong(id: bookSongID))
        XCTAssertEqual(stored.title, "纸塔")
        XCTAssertEqual(stored.contentMetadata?.embeddedChapterCount, 2)
        stored.genre = "悬疑"
        stored.year = 2008
        library.replaceSong(stored)
        await library.waitForPendingIndex()
        await library.waitForCatalogMirror()

        await shelf.edit(title: "纸塔 (全本)", folder: "/books/第一部/纸塔", seconds: [1_800, 1_260])
        try await refresh()
        let updated = try XCTUnwrap(library.storedSong(id: bookSongID))
        XCTAssertEqual(updated.title, "纸塔 (全本)")
        XCTAssertEqual(updated.genre, "悬疑")
        XCTAssertNil(updated.coverArtFileName)

        let reference = ServerPagedBookReference(provider: .tingReader, sourceID: source.id, itemID: "b1")
        let page = try await manager.fetchBookChapterPage(reference: reference, offset: 0, limit: 100)
        XCTAssertEqual(page.songs.count, 2)
        XCTAssertEqual(page.songs.map(\.duration), [1_800, 1_260])
        let chapterReqsAfterDetail = await shelf.chapterRequests
        XCTAssertEqual(chapterReqsAfterDetail, 1)
    }
}
