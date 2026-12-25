import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

@MainActor
final class AudioCacheSyncCatalogImportTests: XCTestCase {
    private var librariesToCleanUp: [MusicLibrary] = []
    private var directoriesToCleanUp: [URL] = []

    override func tearDown() async throws {
        for library in librariesToCleanUp {
            await library.stopCatalogMirror()
        }
        librariesToCleanUp.removeAll()
        for directory in directoriesToCleanUp {
            try? FileManager.default.removeItem(at: directory)
        }
        directoriesToCleanUp.removeAll()
        try await super.tearDown()
    }

    func testCatalogBackedAudioCacheSyncImportSucceedsWithProductionWiring() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("mac-cache-sync-catalog-\(UUID().uuidString)", isDirectory: true)
        directoriesToCleanUp.append(root)
        let cacheDirectory = root.appendingPathComponent("cache", isDirectory: true)
        let offlineDirectory = root.appendingPathComponent("offline", isDirectory: true)
        let downloadsDirectory = root.appendingPathComponent("downloads", isDirectory: true)
        for directory in [root, cacheDirectory, offlineDirectory, downloadsDirectory] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }

        let source = MusicSource(id: UUID().uuidString, name: "Mac catalog import fixture", type: .navidrome)
        let prefix = UUID().uuidString.prefix(6).lowercased()
        let installedSong = Song(
            id: "\(prefix)-install",
            title: "Install",
            fileFormat: .flac,
            filePath: "/songs/\(prefix)-install.flac",
            sourceID: source.id,
            fileSize: 128
        )
        let cancelledSong = Song(
            id: "\(prefix)-cancel",
            title: "Cancel",
            fileFormat: .flac,
            filePath: "/songs/\(prefix)-cancel.flac",
            sourceID: source.id,
            fileSize: 128
        )
        let library = MusicLibrary(
            storageDirectory: root.appendingPathComponent("library"),
            catalogMirroring: .enabled(startDelay: .zero)
        )
        librariesToCleanUp.append(library)
        await library.whenReady()
        library.addSongs([installedSong, cancelledSong], affectedSourceIDs: [source.id])
        await library.waitForCatalogMirror()
        XCTAssertEqual(library.catalogHost?.revisions.isReadable, true)

        let cacheManager = AudioCacheManager(
            cacheDirectory: cacheDirectory,
            offlineDirectory: offlineDirectory,
            downloadsDirectory: downloadsDirectory
        )

        // Exact production wiring from AppServices: default empty songsProvider + librarySongsAreLoaded = false.
        let manager = SourceManager(sourcesProvider: { [source] })
        manager.catalogReaderProvider = { [weak library] in
            guard let host = library?.catalogHost, host.revisions.isReadable else { return nil }
            return host.reader
        }
        manager.librarySongsAreLoaded = { false }

        let deadline = Date().addingTimeInterval(3)
        while !(await manager.prepareAutomaticOfflineDownload(song: installedSong, forceRedownload: false)) {
            guard Date() < deadline else { throw URLError(.timedOut) }
            try await Task.sleep(for: .milliseconds(20))
        }

        let payload = Data(repeating: 0x5A, count: 128)
        let reservation = try await manager.beginAudioCacheSyncImport(
            for: installedSong,
            expectedByteCount: Int64(payload.count),
            audioCacheManager: cacheManager,
            cacheRootURL: cacheDirectory
        )
        XCTAssertEqual(reservation.songID, installedSong.id)
        XCTAssertEqual(manager.offlineAudioSnapshot(for: installedSong).state, .downloading)
        try payload.write(to: reservation.stagingURL)
        try await manager.finishAudioCacheSyncImport(reservation, audioCacheManager: cacheManager)

        XCTAssertEqual(manager.offlineAudioSnapshot(for: installedSong).state, .pinned)
        XCTAssertEqual(try Data(contentsOf: reservation.targetURL), payload)
        let publishedURL = try XCTUnwrap(
            cacheManager.downloadStore.fileURL(for: reservation.relativePath, kind: .original)
        )
        XCTAssertEqual(try Data(contentsOf: publishedURL), payload)

        let cancelReservation = try await manager.beginAudioCacheSyncImport(
            for: cancelledSong,
            expectedByteCount: 128,
            audioCacheManager: cacheManager,
            cacheRootURL: cacheDirectory
        )
        try Data(repeating: 0x11, count: 32).write(to: cancelReservation.stagingURL)
        await manager.cancelAudioCacheSyncImport(cancelReservation, audioCacheManager: cacheManager)
        XCTAssertFalse(FileManager.default.fileExists(atPath: cancelReservation.stagingURL.path))
        XCTAssertEqual(manager.offlineAudioSnapshot(for: cancelledSong).state, .notCached)

        let wrongSource = await manager.currentSongForAudioCacheSync(
            songID: installedSong.id,
            sourceID: "different-source"
        )
        XCTAssertNil(wrongSource)
    }

    func testAudioCacheSyncSongLookupRespectsFallbackGuardsWhenCatalogReaderIsAbsent() async {
        let source = MusicSource(id: UUID().uuidString, name: "Fallback fixture", type: .navidrome)
        let song = Song(
            id: UUID().uuidString,
            title: "Memory only",
            fileFormat: .flac,
            filePath: "/songs/memory.flac",
            sourceID: source.id,
            fileSize: 128
        )
        let manager = SourceManager(sourcesProvider: { [source] }, songsProvider: { [song] })
        manager.catalogReaderProvider = { nil }
        manager.librarySongsAreLoaded = { false }

        let skipped = await manager.currentSongForAudioCacheSync(songID: song.id, sourceID: source.id)
        XCTAssertNil(skipped, "must not read songsProvider when librarySongsAreLoaded is false")

        manager.librarySongsAreLoaded = { true }
        let matched = await manager.currentSongForAudioCacheSync(songID: song.id, sourceID: source.id)
        XCTAssertEqual(matched?.id, song.id)
        let mismatchedSource = await manager.currentSongForAudioCacheSync(songID: song.id, sourceID: "other")
        XCTAssertNil(mismatchedSource)
    }
}
