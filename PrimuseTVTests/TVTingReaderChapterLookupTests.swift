#if os(tvOS)
import Foundation
import PrimuseKit
import UIKit
import XCTest
@testable import PrimuseTV

/// Ting Reader 服务端进度按章节算出歌曲 id 再取歌。电视存的是规范化的短 id(扫描入库与装快照后的迁移都这样存),
/// 按算出的长 id 直接问一首也对不上;电视上要换成短 id 问,没迁移完的长 id 也认。
@MainActor
final class TVTingReaderChapterLookupTests: XCTestCase {
    func testChaptersStoredUnderTheTVsShortIDsAreFound() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("TVTingReaderChapterLookupTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let defaultsName = "TVTingReaderChapterLookupTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsName))
        defer { defaults.removePersistentDomain(forName: defaultsName) }
        let sources = SourcesStore(storageDirectoryURL: directory)
        let library = MusicLibrary(storageDirectory: directory)
        let ting = MusicSource(id: "ting-source", name: "Ting", type: .tingReader)
        try sources.addDurably(ting)
        func longID(_ chapterID: String) -> String { TingReaderCatalogBook.songID(sourceID: ting.id, chapterID: chapterID) }
        func chapter(_ chapterID: String, id: String) -> Song {
            Song(id: id, title: "Chapter \(chapterID)", fileFormat: .mp3,
                 filePath: TingReaderAPIProtocol.trackPath(bookID: "book", chapterID: chapterID, fileExtension: "mp3"),
                 sourceID: ting.id)
        }
        // 电视扫描入库的样子(短 id),和快照带来、还没迁移的长 id。
        library.addSongs([chapter("c1", id: TVScanPipelinePolicy.canonicalSongID(longID("c1"))), chapter("c2", id: longID("c2"))])
        await library.waitForCatalogMirror()
        let store = TVStore(sourcesStore: sources, library: library, defaults: defaults,
                            sessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json")))

        XCTAssertEqual(library.sourceVisibleSongs(ting.id, ids: [longID("c1")])?.count, 0, "the long id alone misses the TV's row")
        let found = await store.tingReaderChapterSongs(sourceID: ting.id, ids: ["c1", "c2", "missing"].map(longID))
        XCTAssertEqual(found.map { Set($0.compactMap { TingReaderAPIProtocol.trackReference(from: $0.filePath)?.chapterID }) },
                       ["c1", "c2"])
    }

    func testAudiobookshelfShortIDsAndSleepTimerFadeStateWorkOnTV() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("TVAudiobookshelfLookupTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let defaultsName = "TVAudiobookshelfLookupTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsName))
        defer { defaults.removePersistentDomain(forName: defaultsName) }
        let sources = SourcesStore(storageDirectoryURL: directory)
        let library = MusicLibrary(storageDirectory: directory)
        let abs = MusicSource(id: "abs-source", name: "ABS", type: .audiobookshelf, host: "books.invalid", authType: .apiKey)
        try sources.addDurably(abs)
        let path = AudiobookshelfAPIProtocol.trackPath(itemID: "li_1", kind: .file(ino: "99"), fileExtension: "m4b")
        let longID = try XCTUnwrap(AudiobookshelfAPIProtocol.songID(sourceID: abs.id, trackPath: path))
        let song = Song(id: TVScanPipelinePolicy.canonicalSongID(longID), title: "Part 1", fileFormat: .m4a, filePath: path, sourceID: abs.id, genre: "Audiobook")
        library.addSongs([song])
        await library.waitForCatalogMirror()
        let store = TVStore(sourcesStore: sources, library: library, defaults: defaults,
                            sessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json")))

        let found = await store.tingReaderChapterSongs(sourceID: abs.id, ids: [longID])
        XCTAssertEqual(found?.map(\.filePath), [path])
        XCTAssertTrue(store.tingReaderProgressSync.hasSources)

        let transport = AudiobookshelfRequestTransport(data: { request in
            let url = try XCTUnwrap(request.url)
            let payload: [String: Any]
            if url.path == "/api/me" {
                let record: [String: Any] = ["libraryItemId": "li_1", "lastUpdate": 1_730_000_000_000,
                                             "currentTime": 180, "duration": 900]
                payload = ["mediaProgress": [record]]
            } else {
                XCTAssertEqual(url.path, "/api/items/batch/get")
                let file: [String: Any] = ["ino": "99", "duration": 900, "metadata": ["ext": ".m4b"]]
                let item: [String: Any] = ["id": "li_1", "mediaType": "book", "media": ["audioFiles": [file]]]
                payload = ["libraryItems": [item]]
            }
            let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
            return (try JSONSerialization.data(withJSONObject: payload), response)
        }, download: { _ in throw URLError(.unsupportedURL) })
        let reader = TVSourceAssetReader(audiobookshelfTransport: transport)
        let spoken = SpokenWordStore(storeURL: directory.appendingPathComponent("spoken.json"))
        var playing: String? = song.id
        var adopted: [String] = []
        let sync = ServerSpokenWordProgressSyncCoordinator(
            defaults: defaults, store: spoken, sources: { [abs] },
            songs: { await store.tingReaderChapterSongs(sourceID: $0, ids: $1) },
            fetch: { _ in [] }, fetchAudiobookshelf: {
                try await reader.recentAudiobookshelfProgress(source: $0, credential: SourceCredential(token: "fixture"))
            }, protectedSongID: { playing }, didAdopt: { adopted.append($0.id) }
        )
        await sync.refresh(manual: true)
        XCTAssertNil(spoken.position(forSongID: song.id))
        playing = nil
        await sync.refresh(manual: true)
        XCTAssertEqual(adopted, [song.id])
        XCTAssertEqual(spoken.position(forSongID: song.id)?.position, 180)
        XCTAssertNil(spoken.position(forSongID: longID))

        store.setSleepTimer(minutes: 15)
        XCTAssertEqual(store.sleepTimerMinutes, 15)
        XCTAssertNotNil(store.sleepTimerEndDate)
        XCTAssertNotNil(store.sleepTimerTask)
        store.cancelSleepTimer()
        XCTAssertEqual(store.sleepTimerMinutes, 0)
        XCTAssertNil(store.sleepTimerEndDate)
        XCTAssertNil(store.sleepTimerTask)
    }

    /// Audiobookshelf 上一本书的一章;书每改一次,修改时间往后走一天。
    private func shelfChapter(_ ino: String, _ title: String, size: Int64 = 1_000, day: Int = 0) throws -> Song {
        let path = AudiobookshelfAPIProtocol.trackPath(itemID: "li_1", kind: .file(ino: ino), fileExtension: "mp3")
        let id = try XCTUnwrap(AudiobookshelfAPIProtocol.songID(sourceID: "abs-source", trackPath: path))
        let edited = 1_700_000_000 + day * 86_400
        return Song(
            id: TVScanPipelinePolicy.canonicalSongID(id), title: title, albumTitle: "纸塔", duration: 600,
            fileFormat: .mp3, filePath: path, sourceID: "abs-source", fileSize: size, genre: "Audiobook",
            lastModified: Date(timeIntervalSince1970: TimeInterval(edited)),
            revision: "audiobookshelf:\(edited)000:\(size):abs2-day\(day)"
        )
    }

    /// 在服务器上撤掉封面:电视刷新、重新读取整库之后都不再指着它,按歌曲存下的那张也不再显示;用本机封面的那一章不动。
    func testACoverTakenOffTheServerIsNoLongerShown() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("TVWithdrawnCoverTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let library = MusicLibrary(storageDirectory: directory)
        let assets = MetadataAssetStore.shared
        let reference = AudiobookshelfAPIProtocol.coverReference(itemID: "li_1", updatedAt: Date(timeIntervalSince1970: 1_700_000_000))
        var covered = try shelfChapter("11", "第一章")
        covered.coverArtFileName = reference
        var own = try shelfChapter("12", "第二章")
        own.coverArtFileName = assets.expectedCoverFileName(for: own.id)
        let key = try XCTUnwrap(SourceArtworkPolicy.cacheID(sourceID: "abs-source", reference: reference, maximumPixels: 1536))
        let keys = [covered.id, own.id, key]
        addTeardownBlock { for key in keys { MetadataAssetStore.shared.invalidateCoverCacheSync(forSongID: key) } }
        func picture(_ color: UIColor) throws -> Data {
            try XCTUnwrap(UIGraphicsImageRenderer(size: CGSize(width: 64, height: 64)).image { context in
                color.setFill()
                context.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
            }.pngData())
        }
        let mine = try picture(.blue)
        library.addSongs([covered, own])
        await library.waitForCatalogMirror()
        let stored = await assets.cacheSourceCover(
            try picture(.red), songID: covered.id, sourceID: "abs-source", reference: reference, maximumPixels: 1536
        )
        XCTAssertTrue(stored)
        let storedOwn = await assets.cacheCover(mine, forSongID: own.id)
        XCTAssertTrue(storedOwn)

        let listed = [try shelfChapter("11", "第一章", day: 1), try shelfChapter("12", "第二章", day: 1)]
        XCTAssertNil(TVSourceScanner.rereadServerSong(existing: covered, incoming: listed[0]).coverArtFileName)
        XCTAssertEqual(TVSourceScanner.rereadServerSong(existing: own, incoming: listed[1]).coverArtFileName, own.coverArtFileName)
        let rows = zip([covered, own], listed).map { TVScanPipelinePolicy.reconciledSkeleton(existing: $0, candidate: $1) }
        library.addSongs(rows, pruneMissingSongs: false)
        await library.waitForCatalogMirror()
        XCTAssertNotNil(library.song(id: covered.id))
        XCTAssertNil(library.song(id: covered.id)?.coverArtFileName)
        XCTAssertNil(assets.displayCoverData(songID: covered.id, reference: nil))
        XCTAssertEqual(library.song(id: own.id)?.coverArtFileName, own.coverArtFileName)
        XCTAssertEqual(assets.displayCoverData(songID: own.id, reference: own.coverArtFileName), mine)
        await library.stopCatalogMirror()
    }

    /// 在服务器上改过书,不等于换了音频:从这台电视移除的章节不跟着回来,重新读取整库时文字稿还在;
    /// 音频真换了,移除的那一章才放新的进来。
    func testEditingABookOnTheServerBringsNoRemovedChapterBack() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("TVEditedBookTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let library = MusicLibrary(storageDirectory: directory)
        library.deviceExclusionsYieldToReplacedFiles = true
        var kept = try shelfChapter("11", "第一章")
        kept.lyricsText = "第一段"
        let removed = try shelfChapter("12", "第二章")
        library.addSongs([kept, removed])
        await library.waitForCatalogMirror()
        try library.removeSongsFromThisDevice([removed])

        let renamed = [try shelfChapter("11", "第一章 启航", day: 1), try shelfChapter("12", "第二章 远行", day: 1)]
        library.addSongs(renamed, pruneMissingSongs: false)
        await library.waitForCatalogMirror()
        XCTAssertNotNil(library.song(id: kept.id))
        XCTAssertNil(library.song(id: removed.id), "only the book was edited, the removed chapter is the same file")
        let reread = TVSourceScanner.rereadServerSong(existing: kept, incoming: renamed[0])
        XCTAssertEqual(reread.title, "第一章 启航")
        XCTAssertEqual(reread.lyricsText, "第一段")

        library.addSongs([try shelfChapter("12", "第二章", size: 2_048, day: 2)], pruneMissingSongs: false)
        await library.waitForCatalogMirror()
        XCTAssertEqual(library.song(id: removed.id)?.fileSize, 2_048)
        await library.stopCatalogMirror()
    }
}
#endif
