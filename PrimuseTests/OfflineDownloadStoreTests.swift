import XCTest
import PrimuseKit
@testable import Primuse

/// All filesystem regressions use an isolated container, never the app's downloads.
final class OfflineDownloadStoreTests: XCTestCase {
    private struct Fixture {
        let root: URL
        let relativePath: String
        let cacheURL: URL
        let manager: AudioCacheManager
    }

    private func makeFixture(byteCount: Int = 64 * 1_024) throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("OfflineStoreTests-\(UUID().uuidString)")
        let cache = root.appendingPathComponent("Caches")
        let path = "source/track.flac"
        let file = cache.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 7, count: byteCount).write(to: file)
        let manager = AudioCacheManager(cacheDirectory: cache,
            offlineDirectory: root.appendingPathComponent("Private"),
            downloadsDirectory: root.appendingPathComponent("Downloads"))
        addTeardownBlock {
            await manager.finishOfflineStoreTesting()
            try? FileManager.default.removeItem(at: root)
        }
        return Fixture(root: root, relativePath: path, cacheURL: file, manager: manager)
    }

    private func inode(_ url: URL) -> UInt64? {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes?[.systemFileNumber] as? NSNumber)?.uint64Value
    }

    func testOfflineJournalIgnoresOrderingWhenRebuildingTheSameQueue() throws {
        let persisted = """
        {
          "jobs": {"a": {
            "song": {"id":"a","title":"Example","fileFormat":"mp3","filePath":"a.mp3","sourceID":"s","fileSize":128},
            "playlistIDs":["first","second"],"contentSignature":"v1","forceRedownload":false,
            "attemptCount":1,"nextAttemptAt":"2026-01-01T00:01:00Z","enqueuedAt":"2026-01-01T00:00:00Z"
          }},
          "completedSignatures":{"b":"v2","c":"v3"}
        }
        """
        let reordered = persisted
            .replacingOccurrences(of: #""first","second""#, with: #""second","first""#)
            .replacingOccurrences(of: #""b":"v2","c":"v3""#, with: #""c":"v3","b":"v2""#)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let original = try decoder.decode(AutomaticOfflineJournal.self, from: Data(persisted.utf8))
        var rebuilt = try decoder.decode(AutomaticOfflineJournal.self, from: Data(reordered.utf8))
        XCTAssertNotEqual(persisted, reordered)
        XCTAssertFalse(rebuilt.needsSnapshot(after: original, alreadyDirty: false))
        XCTAssertTrue(rebuilt.needsSnapshot(after: original, alreadyDirty: true))

        rebuilt.jobs["a"]?.playlistIDs.remove("second")
        XCTAssertTrue(rebuilt.needsSnapshot(after: original, alreadyDirty: false))
        rebuilt = original
        rebuilt.jobs["a"]?.nextAttemptAt.addTimeInterval(60)
        XCTAssertTrue(rebuilt.needsSnapshot(after: original, alreadyDirty: false))
    }

    func testOfflineJournalTracksChangesOutsideThePendingQueue() {
        let original = AutomaticOfflineJournal(completedSignatures: ["a": "v1"])
        var changed = original
        changed.completedSignatures["a"] = "v2"
        XCTAssertTrue(changed.needsSnapshot(after: original, alreadyDirty: false))
        changed = original
        changed.artifactSourceIdentitySignatures = ["a.mp3": "new-owner"]
        XCTAssertTrue(changed.needsSnapshot(after: original, alreadyDirty: false))
        changed = original
        changed.sourceRetryAfter = ["s": Date(timeIntervalSince1970: 120)]
        XCTAssertTrue(changed.needsSnapshot(after: original, alreadyDirty: false))
        changed = original
        changed.lastAppliedDeltaSequence = 1
        XCTAssertTrue(changed.needsSnapshot(after: original, alreadyDirty: false))
    }

    func testCachedPlaybackProtectionDoesNotWaitForBusyCacheActor() async throws {
        let fixture = try makeFixture()
        let entered = expectation(description: "Cache maintenance is busy")
        let release = DispatchSemaphore(value: 0)
        let maintenance = Task.detached {
            await fixture.manager.holdCacheActorForPlaybackTest(entered: entered, release: release)
        }
        defer { release.signal() }
        await fulfillment(of: [entered], timeout: 3)
        let started = ContinuousClock.now
        fixture.manager.endSourcePurge(prefix: "source/", generation: 1)
        let lease = try XCTUnwrap(fixture.manager.acquirePlaybackReadLease(path: fixture.relativePath))
        XCTAssertLessThan(started.duration(to: .now), .milliseconds(200))
        XCTAssertEqual(try Data(contentsOf: fixture.cacheURL).count, 65_536)
        XCTAssertTrue(fixture.manager.releasePlaybackReadLease(lease))
        release.signal()
        await maintenance.value
    }

    func testSupersededPinReconciliationSkipsTheLibraryWideCheck() async throws {
        let fixture = try makeFixture()
        let manager = fixture.manager
        let request = AutomaticOfflinePinRequest(
            path: fixture.relativePath, playlistIDs: ["playlist"], expectedByteCount: 65_536
        )
        let superseded = Task { () -> Set<String>? in
            try? await Task.sleep(for: .seconds(30))
            return await manager.reconcileAutomaticPlaylistPins([request], generation: 1)
        }
        superseded.cancel()
        let skipped = await superseded.value
        XCTAssertNil(skipped)
        let entriesAfterSkip = await manager.offlineDownloadEntries()
        XCTAssertTrue(entriesAfterSkip.isEmpty)

        let missing = await manager.reconcileAutomaticPlaylistPins([request], generation: 1)
        XCTAssertEqual(missing, Set<String>())
        let entries = await manager.offlineDownloadEntries()
        XCTAssertEqual(entries.count, 1)
    }

    func testStoredDownloadStaysAvailableAcrossPinPassesWithoutItsCacheAlias() async throws {
        let fixture = try makeFixture()
        let request = AutomaticOfflinePinRequest(
            path: fixture.relativePath, playlistIDs: ["playlist"], expectedByteCount: 65_536
        )
        let firstMissing = await fixture.manager.reconcileAutomaticPlaylistPins([request], generation: 1)
        XCTAssertEqual(firstMissing, Set<String>())
        let download = try XCTUnwrap(
            fixture.manager.downloadStore.fileURL(for: fixture.relativePath, kind: .original)
        )
        try FileManager.default.removeItem(at: fixture.cacheURL)
        let laterMissing = await fixture.manager.reconcileAutomaticPlaylistPins([request], generation: 2)
        XCTAssertEqual(laterMissing, Set<String>())
        XCTAssertTrue(FileManager.default.fileExists(atPath: download.path))
    }

    func testReadLeaseProtectsOriginalAndCompactFilesUntilEveryReaderStops() async throws {
        let fixture = try makeFixture()
        let one = try XCTUnwrap(fixture.manager.acquirePlaybackReadLease(path: fixture.relativePath))
        let two = try XCTUnwrap(fixture.manager.acquirePlaybackReadLease(path: fixture.relativePath))
        let compact = OfflineDownloadQualityPolicy.compactRelativePath(forCanonical: fixture.relativePath)
        let compactIsProtected = await fixture.manager.isPathFamilyLeased(path: compact)
        XCTAssertTrue(compactIsProtected)
        let began = await fixture.manager.beginSourcePurge(prefix: "source/", generation: 1)
        XCTAssertFalse(began)
        XCTAssertNil(fixture.manager.acquirePlaybackReadLease(path: fixture.relativePath))
        fixture.manager.releasePlaybackReadLease(one)
        let stillProtected = await fixture.manager.purgeSourceCacheDirectoryIfReady(prefix: "source/", generation: 1)
        XCTAssertFalse(stillProtected)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.cacheURL.path))
        fixture.manager.releasePlaybackReadLease(two)
        let purged = await fixture.manager.purgeSourceCacheDirectoryIfReady(prefix: "source/", generation: 1)
        XCTAssertTrue(purged)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.cacheURL.path))
        fixture.manager.endSourcePurge(prefix: "source/", generation: 1)
        let next = try XCTUnwrap(fixture.manager.acquirePlaybackReadLease(path: fixture.relativePath))
        fixture.manager.releasePlaybackReadLease(next)
    }

    func testReadLeasePreventsEvictionAndCountsAgainstWriterExclusivity() async throws {
        let fixture = try makeFixture()
        let acquiredWriter = await fixture.manager.acquirePathFamilyLease(path: fixture.relativePath)
        let writer = try XCTUnwrap(acquiredWriter)
        let reader = try XCTUnwrap(fixture.manager.acquirePlaybackReadLease(path: fixture.relativePath))
        let shared = await fixture.manager.pathFamilyHasOtherLeases(path: fixture.relativePath, excluding: writer)
        XCTAssertTrue(shared)
        await fixture.manager.releasePathFamilyLease(writer)
        let limit = await fixture.manager.cacheLimitBytes()
        guard limit > 0 else { fixture.manager.releasePlaybackReadLease(reader); throw XCTSkip("Cache limit disabled") }
        let whileReading = await fixture.manager.evictIfNeeded(reserveBytes: limit)
        XCTAssertFalse(whileReading)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.cacheURL.path))
        fixture.manager.releasePlaybackReadLease(reader)
        let afterReading = await fixture.manager.evictIfNeeded(reserveBytes: limit)
        XCTAssertTrue(afterReading)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.cacheURL.path))
    }

    func testCompactionKeepsOriginalUntilCachedPlaybackReleasesIt() async throws {
        let fixture = try makeFixture()
        let pinned = await fixture.manager.pin(path: fixture.relativePath, byteCount: 65_536)
        XCTAssertTrue(pinned)
        let acquiredWriter = await fixture.manager.acquirePathFamilyLease(path: fixture.relativePath)
        let writer = try XCTUnwrap(acquiredWriter)
        let reader = try XCTUnwrap(fixture.manager.acquirePlaybackReadLease(path: fixture.relativePath))
        let staging = fixture.root.appendingPathComponent("compact.m4a")
        try Data(repeating: 9, count: 1_024).write(to: staging)
        let compact = OfflineCompactArtifact.url(forCanonical: fixture.cacheURL)
        try OfflineCompactArtifact.install(staging: staging, at: compact,
            record: OfflineCompactArtifactRecord(originalByteCount: 65_536, bitRateKbps: 128))
        let finish = await fixture.manager.finishOfflineCompaction(path: fixture.relativePath,
            lease: writer, originalByteCount: 65_536, originalModifiedAt: nil)
        XCTAssertEqual(finish, .keptOriginal)
        await fixture.manager.releasePathFamilyLease(writer)
        let whileReading = await fixture.manager.removeSupersededOfflineOriginal(
            path: fixture.relativePath, originalByteCount: 65_536)
        XCTAssertEqual(whileReading, .inUse)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.cacheURL.path))
        fixture.manager.releasePlaybackReadLease(reader)
        let afterReading = await fixture.manager.removeSupersededOfflineOriginal(
            path: fixture.relativePath, originalByteCount: 65_536)
        XCTAssertEqual(afterReading, .removed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.cacheURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: compact.path))
    }

    func testFinishedPurgeCannotBeReopenedByAnOlderValidation() async throws {
        let fixture = try makeFixture()
        fixture.manager.endSourcePurge(prefix: "source/", generation: 2)
        let stale = await fixture.manager.beginSourcePurge(prefix: "source/", generation: 1)
        XCTAssertFalse(stale)
        let current = await fixture.manager.beginSourcePurge(prefix: "source/", generation: 3)
        XCTAssertTrue(current)
        fixture.manager.endSourcePurge(prefix: "source/", generation: 2)
        XCTAssertNil(fixture.manager.acquirePlaybackReadLease(path: fixture.relativePath))
        fixture.manager.endSourcePurge(prefix: "source/", generation: 3)
        let reader = try XCTUnwrap(fixture.manager.acquirePlaybackReadLease(path: fixture.relativePath))
        fixture.manager.releasePlaybackReadLease(reader)
    }

    func testPinnedFileGetsAnIndependentDownloadWithoutDuplicatingBytes() async throws {
        let fixture = try makeFixture()
        let installed = await fixture.manager.pin(path: fixture.relativePath, byteCount: 64 * 1_024)
        XCTAssertTrue(installed)
        let download = try XCTUnwrap(fixture.manager.downloadStore.fileURL(for: fixture.relativePath, kind: .original))
        XCTAssertEqual(inode(download), inode(fixture.cacheURL))
        await fixture.manager.unpin(path: fixture.relativePath)
        XCTAssertFalse(FileManager.default.fileExists(atPath: download.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.cacheURL.path))
    }

    func testRemovingDownloadAlsoRemovesFileInDownloads() async throws {
        let fixture = try makeFixture()
        await fixture.manager.pin(path: fixture.relativePath, byteCount: 64 * 1_024)
        let download = try XCTUnwrap(fixture.manager.downloadStore.fileURL(for: fixture.relativePath, kind: .original))
        await fixture.manager.removeEntry(path: fixture.relativePath)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.cacheURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: download.path))
    }

    func testRemovedDownloadIsNotRecreatedByALateLeaseRelease() async throws {
        let fixture = try makeFixture()
        await fixture.manager.pin(path: fixture.relativePath, byteCount: 65_536)
        let activeLease = await fixture.manager.acquirePathFamilyLease(path: fixture.relativePath)
        let lease = try XCTUnwrap(activeLease)
        try fixture.manager.downloadStore.remove(fixture.relativePath, recordRemoval: true)
        try FileManager.default.removeItem(at: fixture.cacheURL)
        await fixture.manager.releasePathFamilyLease(lease)
        XCTAssertNil(fixture.manager.downloadStore.fileURL(for: fixture.relativePath, kind: .original))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.cacheURL.path))
        await fixture.manager.removeEntry(path: fixture.relativePath)
        XCTAssertTrue(fixture.manager.downloadStore.wasExternallyRemoved(fixture.relativePath))
    }

    func testClearingOneCacheFilePreservesDownloadAndListWithoutAMarker() async throws {
        let fixture = try makeFixture()
        await fixture.manager.pin(path: fixture.relativePath, byteCount: 64 * 1_024)
        let savedInode = inode(fixture.cacheURL)
        try FileManager.default.removeItem(at: fixture.cacheURL)
        let entries = await fixture.manager.offlineDownloadEntries()
        XCTAssertEqual(entries.count, 1)
        XCTAssertGreaterThan(entries.first?.byteCount ?? 0, 0)
        await fixture.manager.resyncOfflineStoreForTesting()
        XCTAssertEqual(inode(fixture.cacheURL), savedInode)
        let snapshot = await fixture.manager.snapshot(path: fixture.relativePath, fileExists: false, byteCount: nil)
        XCTAssertTrue(snapshot.isDownloaded)
    }

    func testDeletingFromFilesRemovesPinAndStaleCacheAlias() async throws {
        let fixture = try makeFixture()
        await fixture.manager.pin(path: fixture.relativePath, byteCount: 64 * 1_024)
        let download = try XCTUnwrap(fixture.manager.downloadStore.fileURL(for: fixture.relativePath, kind: .original))
        try FileManager.default.removeItem(at: download)
        await fixture.manager.resyncOfflineStoreForTesting()
        let entries = await fixture.manager.offlineDownloadEntries()
        XCTAssertTrue(entries.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.cacheURL.path))
        XCTAssertTrue(fixture.manager.downloadStore.wasExternallyRemoved(fixture.relativePath))
    }

    func testLegacyOfflineFileMigratesWhenCacheFileWasAlreadyDeleted() async throws {
        let fixture = try makeFixture()
        let legacy = fixture.root.appendingPathComponent("Private/\(fixture.relativePath)")
        try FileManager.default.createDirectory(at: legacy.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: fixture.cacheURL, to: legacy)
        let manifest: [String: Any] = [fixture.relativePath: ["isManuallyPinned": true, "playlistIDs": [], "byteCount": 65536]]
        try JSONSerialization.data(withJSONObject: manifest).write(to: fixture.root.appendingPathComponent("Private/.offline_manifest.json"))
        await fixture.manager.resyncOfflineStoreForTesting()
        XCTAssertNotNil(fixture.manager.downloadStore.fileURL(for: fixture.relativePath, kind: .original))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.cacheURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacy.path))
        let entries = await fixture.manager.offlineDownloadEntries()
        XCTAssertEqual(entries.count, 1)
    }

    func testPinnedBytesDoNotCountTowardCacheLimit() async throws {
        let fixture = try makeFixture(byteCount: 256 * 1_024)
        let cached = await fixture.manager.totalCacheSize()
        XCTAssertGreaterThanOrEqual(cached, 256 * 1_024)
        await fixture.manager.pin(path: fixture.relativePath, byteCount: 256 * 1_024)
        let pinned = await fixture.manager.totalCacheSize()
        XCTAssertEqual(pinned, 0)
    }

    func testPlaylistDownloadSurvivesClearingTheEntireCache() async throws {
        let fixture = try makeFixture()
        await fixture.manager.pin(path: fixture.relativePath, byteCount: 65_536, forPlaylistIDs: ["playlist"])
        try FileManager.default.removeItem(at: fixture.root.appendingPathComponent("Caches"))
        await fixture.manager.clearUnpinnedAccessEntries()
        let entries = await fixture.manager.offlineDownloadEntries()
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries.first?.playlistIDs, ["playlist"])
        XCTAssertFalse(entries.first?.isManuallyPinned ?? true)
        XCTAssertEqual(try Data(contentsOf: fixture.cacheURL), Data(repeating: 7, count: 65_536))
    }

    func testDownloadSurvivesCacheCleanerEvenIfPinProtectionIsMissing() async throws {
        let fixture = try makeFixture()
        await fixture.manager.pin(path: fixture.relativePath, byteCount: 65_536, forPlaylistIDs: ["playlist"])
        let cache = fixture.root.appendingPathComponent("Caches")
        let result = await SourceManager.removeUnpinnedAudioCacheFiles(
            dirs: [cache], basePath: cache, removableDirPaths: [],
            pinnedRelativePaths: [], protectedAbsolutePaths: []
        )
        XCTAssertGreaterThan(result.freedBytes, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.cacheURL.path))
        await fixture.manager.clearUnpinnedAccessEntries()
        let entries = await fixture.manager.offlineDownloadEntries()
        XCTAssertEqual(entries.first?.playlistIDs, ["playlist"])
        XCTAssertEqual(try Data(contentsOf: fixture.cacheURL), Data(repeating: 7, count: 65_536))
    }

    func testExternalDeletionBlocksAutomaticDownloadButAllowsPlaybackCacheAndManualDownload() async throws {
        let fixture = try makeFixture()
        await fixture.manager.pin(path: fixture.relativePath, byteCount: 65_536, forPlaylistIDs: ["playlist"])
        let download = try XCTUnwrap(fixture.manager.downloadStore.fileURL(for: fixture.relativePath, kind: .original))
        try FileManager.default.removeItem(at: download)
        try Data(repeating: 9, count: 65_536).write(to: fixture.cacheURL, options: .atomic)
        await fixture.manager.markDownloaded(path: fixture.relativePath, byteCount: 65_536, pinned: false)
        let automatic = await fixture.manager.pin(path: fixture.relativePath, byteCount: 65_536, forPlaylistIDs: ["playlist"])
        XCTAssertFalse(automatic)
        let cached = await fixture.manager.snapshot(path: fixture.relativePath, fileExists: true, byteCount: 65_536)
        XCTAssertEqual(cached.state, .cached)
        let manual = await fixture.manager.pin(path: fixture.relativePath, byteCount: 65_536)
        XCTAssertTrue(manual)
        XCTAssertFalse(fixture.manager.downloadStore.wasExternallyRemoved(fixture.relativePath))
    }

    func testPlaybackCacheIsAvailableOfflineButNotInDownloadedFilter() {
        let cached = OfflineAudioCacheSnapshot(state: .cached, progress: nil, byteCount: 10, errorMessage: nil)
        XCTAssertTrue(cached.isAvailableLocally)
        XCTAssertFalse(cached.isDownloaded)
        let downloaded = OfflineAudioCacheSnapshot(state: .pinned, progress: nil, byteCount: 10, errorMessage: nil)
        XCTAssertTrue(downloaded.isDownloaded)
    }

    func testCacheClearRecognizesPinnedFilesThroughAnAliasedRoot() throws {
        let fixture = try makeFixture()
        let alias = fixture.root.appendingPathComponent("CachesAlias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: fixture.root.appendingPathComponent("Caches"))
        XCTAssertTrue(SourceManager.audioCacheClearShouldSkip(
            fileURL: fixture.cacheURL, basePath: alias,
            pinnedRelativePaths: [fixture.relativePath], protectedAbsolutePaths: []
        ))
        XCTAssertFalse(SourceManager.audioCacheClearShouldSkip(
            fileURL: fixture.cacheURL, basePath: alias,
            pinnedRelativePaths: [], protectedAbsolutePaths: []
        ))
    }

    func testOfflineListCountsASharedFileOnceAndShowsNewestFirst() {
        let older = Song(id: "older", title: "Older", fileFormat: .flac,
                         filePath: "/music/older.flac", sourceID: "source", fileSize: 10)
        let cueFirst = Song(id: "cue-1", title: "Track 1", fileFormat: .flac,
                            filePath: "/music/album.flac", sourceID: "source", fileSize: 100)
        let cueSecond = Song(id: "cue-2", title: "Track 2", fileFormat: .flac,
                             filePath: "/music/album.flac", sourceID: "source", fileSize: 100)
        let notDownloaded = Song(id: "other", title: "Other", fileFormat: .flac,
                                 filePath: "/music/other.flac", sourceID: "source", fileSize: 10)
        func path(_ song: Song) -> String {
            "source/" + CacheFileNamePolicy.make(path: song.filePath, preferredExtension: "flac")
        }
        let entries = [
            AudioCacheManager.OfflineDownloadEntry(
                path: path(older),
                playlistIDs: [],
                isManuallyPinned: true,
                byteCount: 10,
                downloadedAt: Date(timeIntervalSince1970: 100)
            ),
            AudioCacheManager.OfflineDownloadEntry(
                path: path(cueFirst),
                playlistIDs: ["playlist"],
                isManuallyPinned: false,
                byteCount: 500,
                downloadedAt: Date(timeIntervalSince1970: 200)
            ),
        ]
        let items = SourceManager.offlineDownloadItems(
            entries: entries,
            songs: [older, cueFirst, cueSecond, notDownloaded]
        )
        XCTAssertEqual(items.map(\.id), ["cue-1", "cue-2", "older"])
        XCTAssertEqual(items.reduce(0) { $0 + $1.byteCount }, 510)
        XCTAssertEqual(items.first?.playlistIDs, ["playlist"])
    }

    func testRemovalTurnsOffOnlyPlaylistsThatStillKeepTheSongs() {
        let song = Song(id: "song", title: "Song", fileFormat: .flac,
                        filePath: "/music/song.flac", sourceID: "source", fileSize: 10)
        let item = SourceManager.OfflineDownloadItem(
            song: song,
            byteCount: 10,
            playlistIDs: ["enabled", "already-off"],
            downloadedAt: nil
        )
        let request = OfflineDownloadRemovalRequest.make(
            for: [item],
            enabledPlaylistIDs: ["enabled", "unrelated"]
        )
        XCTAssertEqual(request.playlistIDs, ["enabled"])
        XCTAssertEqual(request.byteCount, 10)
        XCTAssertEqual(request.songs.map(\.id), ["song"])
    }
}

/// 一次性整首下载用完即删, 以及存储管理里「音乐源文件缓存」的统计与清除。
/// 用真实的 Caches / tmp 路径: 设备上 tmp 是 /private/var 开头, Caches 是 /var 开头,
/// 两边要统一成同一种写法才比得上, 这一点只有 Apple 平台上测得到。
final class SourceFileCacheStorageTests: XCTestCase {
    private var createdDirectories: [URL] = []

    override func tearDown() {
        for directory in createdDirectories {
            try? FileManager.default.removeItem(at: directory)
        }
        createdDirectories = []
        super.tearDown()
    }

    private func makeFile(in base: URL, _ components: [String], bytes: Int = 4_096) throws -> URL {
        var directory = base
        for component in components.dropLast() {
            directory.appendPathComponent(component, isDirectory: true)
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent(components.last!)
        try Data(repeating: 0x5A, count: bytes).write(to: file)
        return file
    }

    private func sourceRoot(_ name: String, temporary: Bool, sourceID: String) -> URL {
        let base = temporary
            ? FileManager.default.temporaryDirectory
            : FileManager.default.primuseDirectoryURL(for: .cachesDirectory)
        let root = base.appendingPathComponent(name).appendingPathComponent(sourceID)
        createdDirectories.append(root)
        return root
    }

    func testFreshConnectorDownloadsAreDiscardedInCachesAndTemporaryDirectories() throws {
        let sourceID = "test-one-off-\(UUID().uuidString)"
        let startedAt = Date()
        let s3 = try makeFile(
            in: sourceRoot("primuse_s3_cache", temporary: false, sourceID: sourceID),
            ["ns", "song.mp3"]
        )
        let webDAV = try makeFile(
            in: sourceRoot("primuse_webdav_cache", temporary: true, sourceID: sourceID),
            ["ns", "song.mp3"]
        )

        for file in [s3, webDAV] {
            XCTAssertTrue(
                SourceManager.isOneOffSourceDownload(file, sourceID: sourceID, downloadedSince: startedAt),
                file.path
            )
            SourceManager.discardOneOffSourceDownload(file, sourceID: sourceID, downloadedSince: startedAt)
            XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), file.path)
        }
    }

    func testCopiesThatExistedBeforeTheCallAreKept() throws {
        let sourceID = "test-one-off-\(UUID().uuidString)"
        let file = try makeFile(
            in: sourceRoot("primuse_webdav_cache", temporary: true, sourceID: sourceID),
            ["ns", "song.wma"]
        )
        Thread.sleep(forTimeInterval: 0.02)
        let startedAt = Date()

        SourceManager.discardOneOffSourceDownload(file, sourceID: sourceID, downloadedSince: startedAt)

        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
    }

    func testAudioCacheAndFilesOutsideConnectorCachesAreNeverDiscarded() throws {
        let sourceID = "test-one-off-\(UUID().uuidString)"
        let startedAt = Date()
        let audioCache = try makeFile(
            in: sourceRoot("primuse_audio_cache", temporary: false, sourceID: sourceID),
            ["song.flac"]
        )
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("test-one-off-\(UUID().uuidString)", isDirectory: true)
        createdDirectories.append(documents)
        let localOriginal = try makeFile(in: documents, ["song.flac"])
        let otherSource = try makeFile(
            in: sourceRoot("primuse_s3_cache", temporary: false, sourceID: sourceID + "-other"),
            ["ns", "song.mp3"]
        )

        for file in [audioCache, localOriginal, otherSource] {
            SourceManager.discardOneOffSourceDownload(file, sourceID: sourceID, downloadedSince: startedAt)
            XCTAssertTrue(FileManager.default.fileExists(atPath: file.path), file.path)
        }
    }

    func testRemovingFilesKeepsDirectoriesAndProtectedFiles() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("test-source-files-\(UUID().uuidString)", isDirectory: true)
        createdDirectories.append(root)
        let plain = try makeFile(in: root, ["ns", "a.mp3"])
        let hidden = try makeFile(in: root, ["ns", ".b.part-1"])
        let kept = try makeFile(in: root, ["ns", "c.mp3"])

        XCTAssertGreaterThanOrEqual(SourceManager.allocatedFileBytes(under: root), 3 * 4_096)

        let result = SourceManager.removeFiles(
            under: root,
            protectedPaths: [kept.standardizedFileURL.path]
        )

        XCTAssertEqual(result.failedCount, 0)
        XCTAssertGreaterThanOrEqual(result.freedBytes, 2 * 4_096)
        XCTAssertFalse(FileManager.default.fileExists(atPath: plain.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: hidden.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: kept.path))
        var isDirectory: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: root.appendingPathComponent("ns").path,
            isDirectory: &isDirectory
        ))
        XCTAssertTrue(isDirectory.boolValue)
    }
}

extension AudioCacheManager {
    func holdCacheActorForPlaybackTest(entered: XCTestExpectation, release: DispatchSemaphore) {
        entered.fulfill()
        _ = release.wait(timeout: .now() + 5)
    }
}
