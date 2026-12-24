import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// 换了扫描目录后整源重扫：同一个文件按新路径入库、旧路径的歌移除，已经下载的那份要跟着搬过去。
@MainActor
final class OfflineCarryOverTests: XCTestCase {
    private let day = Date(timeIntervalSince1970: 1_700_000_000)
    private var library: MusicLibrary!
    private var manager: SourceManager!
    private var directory: URL!
    private var source: MusicSource!

    override func setUp() async throws {
        source = MusicSource(id: UUID().uuidString, name: "Folder switch", type: .ftp)
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("carry-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        library = MusicLibrary(storageDirectory: directory, catalogMirroring: .enabled(startDelay: .zero))
        manager = SourceManager(sourcesProvider: { [source] in [source!] })
        manager.catalogReaderProvider = { [weak library] in library?.readableCatalogReader }
        manager.catalogCatchUp = { [weak library] in _ = await library?.catalogHost?.catchUpWithQueuedWrites() }
    }

    override func tearDown() async throws {
        await closeCatalog(of: library)
        library = nil
        manager = nil
        try? FileManager.default.removeItem(at: directory)
    }

    private func song(_ path: String, size: Int64 = 128, modified: Date? = nil) -> Song {
        Song(id: "\(source.id):\(path)", title: "Fixture", fileFormat: .flac, filePath: path, sourceID: source.id,
             fileSize: size, lastModified: modified ?? day)
    }

    /// 把 `song` 放进曲库并当作已经下载好。
    private func download(_ song: Song) async throws -> String {
        library.addSongs([song], affectedSourceIDs: [source.id])
        await library.waitForCatalogMirror()
        try await waitUntil("the source validates its cache") {
            await self.manager.prepareAutomaticOfflineDownload(song: song, forceRedownload: false)
        }
        try Data(repeating: 7, count: 128).write(to: manager.cacheURL(for: song))
        let path = manager.audioCacheRelativePath(for: song)
        await AudioCacheManager.shared.markDownloaded(path: path, byteCount: 128, pinned: true)
        await manager.refreshOfflineAudioSnapshot(for: song)
        XCTAssertEqual(manager.offlineAudioSnapshotEntry(for: song).snapshot.state, .pinned)
        return path
    }

    /// 一轮整源扫描的结果：只有 `songs` 还在，其余的移除。
    private func finishScan(with songs: [Song]) {
        library.addSongs(songs, affectedSourceIDs: [source.id], notifyRemovals: true, pruneMissingSongs: true)
    }

    func testTheSameFileUnderAnotherFolderStaysDownloaded() async throws {
        let old = song("/old/Album/01.flac"), new = song("/new/Album/01.flac"), other = song("/new/Album/02.flac", size: 256)
        let oldPath = try await download(old)
        // 缓存目录可能已经被系统清掉，只剩用户看得见的那份下载。
        try FileManager.default.removeItem(at: manager.cacheURL(for: old))
        finishScan(with: [new, other])
        let newPath = manager.audioCacheRelativePath(for: new)
        addTeardownBlock { await AudioCacheManager.shared.removeEntry(path: newPath) }
        try await waitUntil("the download moves to the new path") { await AudioCacheManager.shared.isPinned(path: newPath) }
        try await waitUntil("the row shows the download") {
            await self.manager.refreshOfflineAudioSnapshot(for: new)
            return self.manager.offlineAudioSnapshotEntry(for: new).snapshot.state == .pinned
        }
        let oldIsPinned = await AudioCacheManager.shared.isPinned(path: oldPath)
        let otherIsPinned = await AudioCacheManager.shared.isPinned(path: manager.audioCacheRelativePath(for: other))
        XCTAssertFalse(oldIsPinned)
        XCTAssertFalse(otherIsPinned)
        XCTAssertGreaterThan(AudioCacheManager.shared.downloadStore.byteCount(for: newPath), 0)
        XCTAssertNotNil(manager.cachedPlaybackURL(for: new))
    }

    func testAChangedFileUnderTheNewFolderIsNotTreatedAsDownloaded() async throws {
        let old = song("/old/Album/01.flac"), new = song("/new/Album/01.flac", modified: day.addingTimeInterval(3_600))
        let oldPath = try await download(old)
        addTeardownBlock { await AudioCacheManager.shared.removeEntry(path: oldPath) }
        finishScan(with: [new])
        await library.waitForCatalogMirror()
        try await Task.sleep(for: .milliseconds(500))
        let newIsPinned = await AudioCacheManager.shared.isPinned(path: manager.audioCacheRelativePath(for: new))
        XCTAssertFalse(newIsPinned)
        XCTAssertGreaterThan(AudioCacheManager.shared.downloadStore.byteCount(for: oldPath), 0, "the old file is not thrown away")
    }

    /// 「重新扫描此文件夹」认出的移动沿用原来的歌曲 id。FTP 不给版本号，也不能因此把下载删掉。
    func testAMoveWithoutARevisionKeepsTheDownload() async throws {
        let old = song("/music/A/01.flac"); var moved = old; moved.filePath = "/music/B/01.flac"
        _ = try await download(old)
        let newPath = manager.audioCacheRelativePath(for: moved)
        addTeardownBlock { await AudioCacheManager.shared.removeEntry(path: newPath) }
        NotificationCenter.default.post(
            name: .primuseSongLocationChanged, object: nil, userInfo: ["previousSongs": [old], "songs": [moved]]
        )
        try await waitUntil("the download follows the move") { await AudioCacheManager.shared.isPinned(path: newPath) }
        XCTAssertGreaterThan(AudioCacheManager.shared.downloadStore.byteCount(for: newPath), 0)
    }

    private func waitUntil(_ what: String, _ predicate: () async -> Bool) async throws {
        let deadline = Date().addingTimeInterval(10)
        while !(await predicate()) {
            guard Date() < deadline else {
                XCTFail("timed out: \(what)")
                throw URLError(.timedOut)
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}
