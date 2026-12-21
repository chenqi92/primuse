#if os(tvOS)
import Foundation
import PrimuseKit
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
}
#endif
