#if os(tvOS)
import Foundation
import PrimuseKit
import SQLite3
import XCTest
@testable import PrimuseTV

/// 装手机或 iCloud 快照前读电视本机扫过的歌:要么读到整份,要么这次不装。以前读到一半出错就把前半截当整份,
/// 漏掉的歌随整库替换从目录删掉,歌单成员、喜欢、最近播放跟着清掉。
@MainActor
final class TVSnapshotInstallReadTests: XCTestCase {
    func testScannedSongsAreReadWholeOrNotAtAll() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("TVSnapshotInstallReadTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let defaultsName = "TVSnapshotInstallReadTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsName))
        defer { defaults.removePersistentDomain(forName: defaultsName) }
        let sources = SourcesStore(storageDirectoryURL: directory)
        let library = MusicLibrary(storageDirectory: directory)
        let scannedA = MusicSource(id: "tv-scanned-a", name: "A", type: .local)
        let scannedB = MusicSource(id: "tv-scanned-b", name: "B", type: .local)
        let phone = MusicSource(id: "phone-only", name: "Phone", type: .local)
        for source in [scannedA, scannedB, phone] { try sources.addDurably(source) }
        defaults.set([scannedA.id, scannedB.id], forKey: "tv.scannedSourceIDs")
        func song(_ id: String, _ source: MusicSource) -> Song {
            Song(id: id, title: "Track \(id)", fileFormat: .mp3, filePath: "/Music/\(id).mp3", sourceID: source.id)
        }
        library.addSongs([song("tv-a", scannedA), song("tv-b", scannedB), song("tv-b-bad", scannedB), song("phone", phone)])
        await library.waitForCatalogMirror()
        let store = TVStore(sourcesStore: sources, library: library, defaults: defaults,
                            sessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json")))

        let whole = await store.locallyScannedSongs(settle: .seconds(5))
        XCTAssertEqual(whole.map { Set($0.map(\.id)) }, ["tv-a", "tv-b", "tv-b-bad"])

        // 目录落不定(路上的写等不到确认、冻着读者):不答,也不拿半份。
        MusicLibrary.serverSyncReadsCannotAnswerForTesting = true
        let unsettled = await store.locallyScannedSongs(settle: .zero)
        MusicLibrary.serverSyncReadsCannotAnswerForTesting = false
        XCTAssertNil(unsettled)

        // 目录读不了。
        library.catalogHost?.mirror.setReadable(false)
        let unreadable = await store.locallyScannedSongs(settle: .milliseconds(300))
        library.catalogHost?.mirror.setReadable(true)
        XCTAssertNil(unreadable)

        // 第二个源读到一半解码出错:以前收下第一个源的歌就当整份,`tv-b` 随后被整库替换删掉。
        let path = try XCTUnwrap(library.catalogHost?.mirror.caughtUpCatalog?.path)
        try execute("UPDATE song SET fileFormat = 'not-a-format' WHERE id = 'tv-b-bad'", at: path)
        let partial = await store.locallyScannedSongs(settle: .seconds(5))
        XCTAssertNil(partial)
    }

    private func execute(_ sql: String, at path: String) throws {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else {
            throw CocoaError(.fileReadUnknown, userInfo: [NSFilePathErrorKey: path])
        }
        sqlite3_busy_timeout(db, 5_000)
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK, String(cString: sqlite3_errmsg(db)))
        XCTAssertEqual(sqlite3_changes(db), 1)
    }
}
#endif
