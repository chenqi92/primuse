import Foundation
import PrimuseKit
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
        (0..<Self.chapterCount).map { index in
            let chapterID = "chapter-\(index)"
            return Song(
                id: TingReaderCatalogBook.songID(sourceID: Self.sourceA, chapterID: chapterID),
                title: "Chapter \(index + 1)", albumTitle: "Book \(index / 500)", artistName: "Narrator",
                albumArtistName: "Author", trackNumber: index % 500 + 1, duration: 3_600, fileFormat: .mp3,
                filePath: TingReaderAPIProtocol.trackPath(
                    bookID: "book-\(index / 500)", chapterID: chapterID, fileExtension: "mp3"
                ),
                sourceID: Self.sourceA, genre: "Audiobook"
            )
        }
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
        var records = try [record(for: late)]

        // 以前的取法:整个源的前 5,000 行里没有这一章,进度丢掉。
        var adoptedFromTheList: [String] = []
        let fromTheList = ServerSpokenWordProgressSyncCoordinator(
            defaults: defaults, store: store, sources: { [source] },
            songs: { sourceID, _ in library.sourceVisibleSongs(sourceID) },
            fetch: { _ in records }, protectedSongID: { nil },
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
            fetch: { _ in records }, protectedSongID: { nil },
            didAdopt: { adopted.append($0.id) }
        )
        await sync.refresh(manual: true)
        XCTAssertEqual(requested, [[late.id]], "only the reported chapter is read, not the whole source")
        XCTAssertEqual(adopted, [late.id])
        XCTAssertEqual(store.position(forSongID: late.id)?.position, 600)
        XCTAssertNil(store.position(forSongID: early.id))

        records = try [record(for: early, position: 900)]
        await sync.refresh(manual: true)
        XCTAssertEqual(requested.last, [early.id])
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
        var answersEveryBatch = false
        var requests = 0
        var adopted: [String] = []
        let sync = ServerSpokenWordProgressSyncCoordinator(
            defaults: try makeDefaults(), store: store, sources: { [source] },
            songs: { _, ids in
                batches.append(ids.count)
                // 曲库里只有头尾两章;第一轮的第二批答不了。
                guard answersEveryBatch || batches.count == 1 else { return nil }
                return [first, last].filter { ids.contains($0.id) }
            },
            fetch: { _ in requests += 1; return records }, protectedSongID: { nil },
            didAdopt: { adopted.append($0.id) }
        )
        await sync.refresh()
        XCTAssertEqual(requests, 1)
        XCTAssertEqual(batches, [LibraryScale.maxMaterializedRows, 1], "a chapter reported twice is read once")
        XCTAssertEqual(adopted, [], "nothing is adopted from a round the library could not fully answer")
        XCTAssertNil(store.position(forSongID: first.id))

        answersEveryBatch = true
        batches = []
        await sync.refresh()
        XCTAssertEqual(requests, 2, "the unanswered round did not start the cooldown")
        XCTAssertEqual(batches, [LibraryScale.maxMaterializedRows, 1])
        XCTAssertEqual(adopted, [first.id, last.id])
        XCTAssertEqual(store.position(forSongID: last.id)?.position, 600)
    }
}
