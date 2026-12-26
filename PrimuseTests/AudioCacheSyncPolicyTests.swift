import XCTest
import Network
import os
import PrimuseKit
@testable import Primuse

final class AudioCacheSyncPolicyTests: XCTestCase {
    @MainActor
    func testEncryptedCachePlanningWorksWithoutBonjourAndSurvivesDiscoveryRestart() async throws {
        let receiver = AudioCacheSyncService(advertisesBonjour: false)
        let sender = AudioCacheSyncService(advertisesBonjour: false)
        receiver.setApplicationActive(true)
        defer {
            receiver.setApplicationActive(false)
            sender.stopDiscovery()
        }
        try await waitUntil { receiver.connectionCode != nil }
        XCTAssertEqual(receiver.receiverState, .directOnly)
        let peerID = try XCTUnwrap(sender.connect(using: XCTUnwrap(receiver.connectionCode)))
        sender.startDiscovery()
        XCTAssertTrue(sender.peers.contains { $0.id == peerID })
        sender.inspect(peerID: peerID)
        try await waitUntil { sender.operation == .idle }
        XCTAssertNil(sender.lastError)
        XCTAssertEqual(sender.peerPlans[peerID]?.missingFileCount, 0)
        sender.sync(to: peerID)
        try await waitUntil { sender.operation == .idle }
        XCTAssertNil(sender.lastError)
        XCTAssertEqual(sender.lastCompletion?.transferredFileCount, 0)
        try await waitUntil { receiver.incomingTransferCount == 0 }
        XCTAssertNil(receiver.incomingError)
    }

    @MainActor
    private func waitUntil(_ predicate: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(8)
        while !predicate() {
            guard Date() < deadline else {
                XCTFail("Timed out waiting for cache sync state")
                throw URLError(.timedOut)
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    @MainActor
    func testLocalManifestFromCatalogListsCachedItemsAndWaitsWhileLibraryIsNotUsable() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cache-sync-manifest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = MusicSource(id: UUID().uuidString, name: "Manifest fixture", type: .navidrome)
        let prefix = UUID().uuidString.prefix(6).lowercased()
        let songs = (0..<4).map { index in
            Song(id: "\(prefix)-\(index)", title: "Manifest \(index)", fileFormat: .flac,
                 filePath: "/songs/\(prefix)-\(index).flac", sourceID: source.id, fileSize: 128)
        }
        let manager = SourceManager(sourcesProvider: { [source] }, songsProvider: { songs })
        let deadline = Date().addingTimeInterval(3)
        while !(await manager.prepareAutomaticOfflineDownload(song: songs[0], forceRedownload: false)) {
            guard Date() < deadline else { throw URLError(.timedOut) }
            try await Task.sleep(for: .milliseconds(20))
        }
        for song in songs.prefix(3) {
            let url = manager.cacheURL(for: song)
            try Data(repeating: 7, count: 128).write(to: url)
            await AudioCacheManager.shared.recordAccess(path: source.id + "/" + url.lastPathComponent)
        }
        let sourcesStore = SourcesStore(
            storageDirectoryURL: root.appendingPathComponent("sources"), publishesKeychainOptOuts: false
        )
        sourcesStore.add(source)

        let withCatalog = MusicLibrary(
            storageDirectory: root.appendingPathComponent("with-catalog"),
            catalogMirroring: .enabled(startDelay: .zero)
        )
        withCatalog.addSongs(songs, affectedSourceIDs: [source.id])
        for _ in 0..<500 where withCatalog.unobservedVisibleSong(id: songs[3].id) == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNotNil(withCatalog.unobservedVisibleSong(id: songs[3].id))
        await withCatalog.waitForCatalogMirror()
        XCTAssertEqual(withCatalog.catalogHost?.revisions.isReadable, true)

        let catalogService = AudioCacheSyncService(advertisesBonjour: false)
        catalogService.attach(sourceManager: manager, sourcesStore: sourcesStore, library: withCatalog)
        let finishedWhileUnusable = OSAllocatedUnfairLock(initialState: false)
        var parked: Task<Void, Never>?
        defer { parked?.cancel() }
        addTeardownBlock { @MainActor in
            await manager.deleteLocalCaches(for: songs)?.value
            await withCatalog.stopCatalogMirror()
            try? FileManager.default.removeItem(at: root)
        }

        let fromCatalog = await catalogService.localManifestRoundTripForTesting()
        XCTAssertEqual(Set(fromCatalog.items.values.flatMap { $0 }), Set(songs.prefix(3).map(\.id)))
        XCTAssertEqual(fromCatalog.alreadyPresentCount, 3)
        XCTAssertEqual(fromCatalog.missingItemIDs, [])
        XCTAssertEqual(fromCatalog.rejectedCount, 0)

        let preparingLibrary = MusicLibrary.makePreparing(
            storageDirectory: root.appendingPathComponent("preparing-catalog")
        )
        XCTAssertFalse(preparingLibrary.isUsable)
        let preparingService = AudioCacheSyncService(advertisesBonjour: false)
        preparingService.attach(sourceManager: manager, sourcesStore: sourcesStore, library: preparingLibrary)
        parked = Task { @MainActor in
            _ = await preparingService.localManifestRoundTripForTesting()
            finishedWhileUnusable.withLock { $0 = true }
        }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertFalse(finishedWhileUnusable.withLock { $0 }, "no manifest is handed out while the library is not usable")
    }

    @MainActor
    func testCatalogBackedAudioCacheSyncImportSucceedsWithProductionWiring() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cache-sync-catalog-import-\(UUID().uuidString)", isDirectory: true)
        let cacheDirectory = root.appendingPathComponent("cache", isDirectory: true)
        let offlineDirectory = root.appendingPathComponent("offline", isDirectory: true)
        let downloadsDirectory = root.appendingPathComponent("downloads", isDirectory: true)
        for directory in [root, cacheDirectory, offlineDirectory, downloadsDirectory] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        let source = MusicSource(id: UUID().uuidString, name: "Catalog import fixture", type: .navidrome)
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
        library.addSongs([installedSong, cancelledSong], affectedSourceIDs: [source.id])
        for _ in 0..<500 where library.unobservedVisibleSong(id: cancelledSong.id) == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        await library.waitForCatalogMirror()
        XCTAssertEqual(library.catalogHost?.revisions.isReadable, true)

        let cacheManager = AudioCacheManager(
            cacheDirectory: cacheDirectory,
            offlineDirectory: offlineDirectory,
            downloadsDirectory: downloadsDirectory
        )

        // Exact production wiring: default empty songsProvider and unloaded in-memory song list.
        let manager = SourceManager(sourcesProvider: { [source] })
        manager.catalogReaderProvider = { [weak library] in
            guard let host = library?.catalogHost, host.revisions.isReadable else { return nil }
            return host.reader
        }
        manager.librarySongsAreLoaded = { false }
        @MainActor final class LibraryTeardownBox {
            var library: MusicLibrary?
            init(_ library: MusicLibrary) { self.library = library }
        }
        let teardownBox = LibraryTeardownBox(library)
        addTeardownBlock { @MainActor in
            if let currentLibrary = teardownBox.library {
                await currentLibrary.stopCatalogMirror()
            }
            teardownBox.library = nil
            try? FileManager.default.removeItem(at: root)
        }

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

    @MainActor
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

    func testNetworkFailuresDoNotAllBecomePermissionErrors() {
        XCTAssertEqual(AudioCacheSyncNetworkIssue(.dns(-65570)), .permissionDenied)
        XCTAssertEqual(AudioCacheSyncNetworkIssue(.posix(.EACCES)), .permissionDenied)
        XCTAssertEqual(AudioCacheSyncNetworkIssue(.dns(-65555)), .bonjourUnavailable)
        XCTAssertEqual(AudioCacheSyncNetworkIssue(.posix(.ENETDOWN)), .networkUnavailable)
        guard case .other = AudioCacheSyncNetworkIssue(.posix(.ECONNRESET)) else {
            return XCTFail("Connection resets must not be reported as denied permissions")
        }
    }

    func testConnectionCodePreservesReceiverIdentityAndEncryptionKey() throws {
        let value = invitation()
        let code = try XCTUnwrap(value.code)
        XCTAssertEqual(AudioCacheSyncInvitation.parse(" \n" + code + "\n"), value)
    }

    func testConnectionCodeRejectsPublicAndLoopbackDestinations() throws {
        for host in ["8.8.8.8", "127.0.0.1", "0.0.0.0", "example.com", "192.168.1.4/path", "224.0.0.1"] {
            let code = try XCTUnwrap(invitation(host: host).code)
            XCTAssertNil(AudioCacheSyncInvitation.parse(code), host)
        }
        for host in ["10.1.2.3", "172.16.0.2", "192.168.0.4", "169.254.2.3"] {
            XCTAssertNotNil(AudioCacheSyncInvitation.parse(try XCTUnwrap(invitation(host: host).code)))
        }
    }

    func testConnectionCodeRejectsMalformedOrIncompatibleInvitations() throws {
        let invalid = [
            invitation(version: 2), invitation(port: 0), invitation(id: ""),
            invitation(publicKey: Data(repeating: 1, count: 31)), invitation(name: "bad\nname")
        ]
        for value in invalid {
            XCTAssertNil(AudioCacheSyncInvitation.parse(try XCTUnwrap(value.code)))
        }
        XCTAssertNil(AudioCacheSyncInvitation.parse("primuse-cache:invalid"))
        XCTAssertNil(AudioCacheSyncInvitation.parse(String(repeating: "x", count: 2_049)))
    }

    private func invitation(
        host: String = "192.168.0.2", version: Int = 1, port: UInt16 = 12345,
        id: String = "A1A018EB-3000-4B2E-8539-D97654020EF1", name: String = "Mac",
        publicKey: Data = Data(repeating: 7, count: 32)
    ) -> AudioCacheSyncInvitation {
        AudioCacheSyncInvitation(version: version, host: host, port: port, id: id,
                                 name: name, platform: .mac, publicKey: publicKey)
    }

    func testBonjourServiceTypeMatchesInfoPlistFormat() {
        XCTAssertEqual(AudioCacheSyncPolicy.serviceType, "_primuse-cache._tcp")
        XCTAssertFalse(AudioCacheSyncPolicy.serviceType.hasSuffix("."))
    }

    func testCacheFileNameRejectsTraversalAndControlCharacters() {
        XCTAssertTrue(AudioCacheSyncPolicy.isSafeCacheFileName("2f8451.flac"))
        XCTAssertFalse(AudioCacheSyncPolicy.isSafeCacheFileName("../2f8451.flac"))
        XCTAssertFalse(AudioCacheSyncPolicy.isSafeCacheFileName("folder/2f8451.flac"))
        XCTAssertFalse(AudioCacheSyncPolicy.isSafeCacheFileName("folder\\2f8451.flac"))
        XCTAssertFalse(AudioCacheSyncPolicy.isSafeCacheFileName("bad\u{0}name.flac"))
        XCTAssertFalse(AudioCacheSyncPolicy.isSafeCacheFileName(".."))
    }

    func testTransferredByteCountMustMatchCatalogTolerance() {
        let catalog: Int64 = 100_000
        XCTAssertTrue(AudioCacheSyncPolicy.byteCountIsCompatible(
            transferredByteCount: catalog,
            catalogByteCount: catalog
        ))
        XCTAssertTrue(AudioCacheSyncPolicy.byteCountIsCompatible(
            transferredByteCount: 95_000,
            catalogByteCount: catalog
        ))
        XCTAssertFalse(AudioCacheSyncPolicy.byteCountIsCompatible(
            transferredByteCount: 94_999,
            catalogByteCount: catalog
        ))
        XCTAssertFalse(AudioCacheSyncPolicy.byteCountIsCompatible(
            transferredByteCount: catalog + 4_097,
            catalogByteCount: catalog
        ))
        XCTAssertFalse(AudioCacheSyncPolicy.byteCountIsCompatible(
            transferredByteCount: 0,
            catalogByteCount: catalog
        ))
    }

    func testUnknownCatalogSizeStillRequiresNonemptyFile() {
        XCTAssertTrue(AudioCacheSyncPolicy.byteCountIsCompatible(
            transferredByteCount: 1,
            catalogByteCount: 0
        ))
        XCTAssertFalse(AudioCacheSyncPolicy.byteCountIsCompatible(
            transferredByteCount: 0,
            catalogByteCount: 0
        ))
    }

    func testItemIDUsesCanonicalCacheRelativePath() {
        XCTAssertEqual(
            AudioCacheSyncPolicy.itemID(
                sourceID: "source-id",
                cacheFileName: "hashed-name.m4a"
            ),
            "source-id/hashed-name.m4a"
        )
    }

    func testLimitedItemIDsKeepsDeterministicPrefix() {
        let itemIDs = ["one", "two", "three", "four"]

        XCTAssertEqual(
            AudioCacheSyncPolicy.limitedItemIDs(itemIDs, maximumCount: 3),
            ["one", "two", "three"]
        )
        XCTAssertEqual(
            AudioCacheSyncPolicy.limitedItemIDs(itemIDs, maximumCount: 10),
            itemIDs
        )
        XCTAssertEqual(
            AudioCacheSyncPolicy.limitedItemIDs(itemIDs, maximumCount: nil),
            itemIDs
        )
        XCTAssertTrue(
            AudioCacheSyncPolicy.limitedItemIDs(itemIDs, maximumCount: 0).isEmpty
        )
    }
}

@MainActor
final class OfflineAudioSnapshotTests: XCTestCase {
    func testOfflineBatchSkipsAppleMusicSongs() async {
        let source = MusicSource(
            id: AppleMusicLibraryIdentity.sourceID,
            name: "Apple Music",
            type: .appleMusic
        )
        let song = Song(id: UUID().uuidString, title: "Catalog song", fileFormat: .m4a,
                        filePath: "i.catalog", sourceID: source.id, fileSize: 128)
        XCTAssertTrue(song.isPlayable)
        let manager = SourceManager(sourcesProvider: { [source] }, songsProvider: { [song] })
        let result = await manager.downloadForOfflineBatch(songs: [song])
        XCTAssertEqual(result.requestedCount, 0)
        XCTAssertEqual(result.failedCount, 0)
    }

    func testStreamingCompletionUpdatesAvailabilityWithoutClaimingADownload() async throws {
        let fixture = try await fixture()
        defer { fixture.manager.deleteLocalCaches(for: [fixture.song]) }
        let entry = fixture.manager.offlineAudioSnapshotEntry(for: fixture.song)
        let initialIDs = await fixture.manager.downloadedSongIDs(in: [fixture.song])
        XCTAssertTrue(initialIDs.isEmpty)
        XCTAssertEqual(entry.snapshot.state, .notCached)
        let revision = fixture.manager.offlineAudioSnapshotRevision

        let partial = fixture.url.appendingPathExtension("partial")
        try Data(repeating: 7, count: 128).write(to: partial)
        await AudioCacheManager.shared.refreshPathFamily(path: fixture.path)
        let partialIDs = await fixture.manager.downloadedSongIDs(in: [fixture.song])
        XCTAssertTrue(partialIDs.isEmpty)

        try FileManager.default.moveItem(at: partial, to: fixture.url)
        await AudioCacheManager.shared.recordAccess(path: fixture.path)
        try await waitUntil { entry.snapshot.state == .cached }
        let completedIDs = await fixture.manager.downloadedSongIDs(in: [fixture.song])
        XCTAssertTrue(completedIDs.isEmpty)
        XCTAssertEqual(fixture.manager.offlineAudioSnapshotRevision, revision)
        XCTAssertTrue(entry.snapshot.isAvailableLocally)
    }

    func testDownloadedFilterAndPlaybackUseRetainedFileWhenCacheAliasIsMissing() async throws {
        let fixture = try await fixture()
        defer { fixture.manager.deleteLocalCaches(for: [fixture.song]) }
        try Data(repeating: 7, count: 128).write(to: fixture.url)
        await AudioCacheManager.shared.pin(path: fixture.path, byteCount: 128)
        let downloaded = try XCTUnwrap(AudioCacheManager.shared.downloadStore.fileURL(for: fixture.path, kind: .original))
        try FileManager.default.removeItem(at: fixture.url)
        XCTAssertEqual(fixture.manager.offlineAudioSnapshot(for: fixture.song).state, .pinned)
        XCTAssertEqual(fixture.manager.cachedPlaybackURL(for: fixture.song), downloaded)
        let ids = await fixture.manager.downloadedSongIDs(in: [fixture.song])
        XCTAssertEqual(ids, [fixture.song.id])
    }

    /// 缓存同步出清单用的集合: 播放留下的缓存也要算, 不只下载。
    func testLocallyAvailableSongsIncludePlaybackCacheAndDownloads() async throws {
        let cached = try await fixture()
        let pinned = try await fixture()
        defer {
            cached.manager.deleteLocalCaches(for: [cached.song])
            pinned.manager.deleteLocalCaches(for: [pinned.song])
        }
        try Data(repeating: 7, count: 128).write(to: cached.url)
        await AudioCacheManager.shared.recordAccess(path: cached.path)
        try Data(repeating: 9, count: 128).write(to: pinned.url)
        await AudioCacheManager.shared.pin(path: pinned.path, byteCount: 128)

        let cachedIDs = await cached.manager.locallyAvailableSongIDs(in: [cached.song])
        XCTAssertEqual(cachedIDs, [cached.song.id])
        let cachedDownloads = await cached.manager.downloadedSongIDs(in: [cached.song])
        XCTAssertTrue(cachedDownloads.isEmpty)
        let pinnedIDs = await pinned.manager.locallyAvailableSongIDs(in: [pinned.song])
        XCTAssertEqual(pinnedIDs, [pinned.song.id])
    }

    /// 旧文件名的缓存要数出「整座曲库里只有这一首对得上」才认领。曲库数不了(还没装好,或歌曲模型不在内存里)时
    /// 数出来是 0:以前会被当成来源不明拒掉,而且这一次运行里不再比对,明明缓存着的歌就成了没缓存。
    /// 现在数不了就不动它、也不记;数得了之后照常认领。
    func testLegacyNamedCacheIsNotRejectedWhileTheLibraryCannotBeCounted() async throws {
        let fixture = try await fixture()
        defer { fixture.manager.deleteLocalCaches(for: [fixture.song]) }
        let legacyURL = fixture.url.deletingLastPathComponent().appendingPathComponent("_songs_fixture.flac")
        try Data(repeating: 7, count: 128).write(to: legacyURL)
        defer { try? FileManager.default.removeItem(at: legacyURL) }

        fixture.manager.librarySongsAreLoaded = { false }
        XCTAssertNil(fixture.manager.cachedURL(for: fixture.song), "not adopted while the library cannot be counted")
        XCTAssertTrue(FileManager.default.fileExists(atPath: legacyURL.path), "and left where it is")

        fixture.manager.librarySongsAreLoaded = { true }
        XCTAssertEqual(fixture.manager.cachedURL(for: fixture.song)?.path, fixture.url.path,
                       "adopted once the library can be counted: the earlier miss was not remembered as a rejection")
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacyURL.path))
    }

    func testCacheRemovalUpdatesAvailabilityWithoutReloadingLibrary() async throws {
        let fixture = try await fixture()
        defer { fixture.manager.deleteLocalCaches(for: [fixture.song]) }
        try Data(repeating: 7, count: 128).write(to: fixture.url)
        await AudioCacheManager.shared.recordAccess(path: fixture.path)
        let initialIDs = await fixture.manager.downloadedSongIDs(in: [fixture.song])
        XCTAssertTrue(initialIDs.isEmpty)
        let entry = fixture.manager.offlineAudioSnapshotEntry(for: fixture.song)

        await AudioCacheManager.shared.removeEntry(path: fixture.path)
        try await waitUntil { entry.snapshot.state == .notCached }
        let removedIDs = await fixture.manager.downloadedSongIDs(in: [fixture.song])
        XCTAssertTrue(removedIDs.isEmpty)
    }

    func testBulkSourceRemovalClearsTrackedRowsAndPreservesOtherSources() async throws {
        let removed = try await fixture()
        let retained = try await fixture()
        defer {
            removed.manager.deleteLocalCaches(for: [removed.song])
            retained.manager.deleteLocalCaches(for: [retained.song])
        }
        for fixture in [removed, retained] {
            try Data(repeating: 7, count: 128).write(to: fixture.url)
            await fixture.manager.refreshOfflineAudioSnapshot(for: fixture.song)
        }
        let removedEntry = removed.manager.offlineAudioSnapshotEntry(for: removed.song)
        let retainedEntry = retained.manager.offlineAudioSnapshotEntry(for: retained.song)
        XCTAssertTrue(removedEntry.snapshot.isAvailableLocally)
        let removedRevision = removed.manager.offlineAudioSnapshotRevision
        let retainedRevision = retained.manager.offlineAudioSnapshotRevision
        var ids = Set((0..<2_048).map { "unobserved-\($0)" })
        ids.insert(removed.song.id)
        NotificationCenter.default.post(name: .primuseSongsRemoved, object: nil,
            userInfo: ["songIDs": ids, "sourceIDs": [removed.song.sourceID]])
        XCTAssertEqual(removedEntry.snapshot.state, .notCached)
        XCTAssertEqual(removed.manager.offlineAudioSnapshotRevision, removedRevision)
        XCTAssertTrue(retainedEntry.snapshot.isAvailableLocally)
        XCTAssertEqual(retained.manager.offlineAudioSnapshotRevision, retainedRevision)
    }

    func testSongRemovedFromCatalogClearsOnlyItsLocalCache() async throws {
        let removed = try await fixture()
        let retained = try await fixture()
        defer {
            removed.manager.deleteLocalCaches(for: [removed.song])
            retained.manager.deleteLocalCaches(for: [retained.song])
        }
        for fixture in [removed, retained] {
            try Data(repeating: 7, count: 128).write(to: fixture.url)
            await fixture.manager.refreshOfflineAudioSnapshot(for: fixture.song)
        }
        let removedEntry = removed.manager.offlineAudioSnapshotEntry(for: removed.song)
        let retainedEntry = retained.manager.offlineAudioSnapshotEntry(for: retained.song)
        XCTAssertTrue(removedEntry.snapshot.isAvailableLocally)
        XCTAssertTrue(retainedEntry.snapshot.isAvailableLocally)

        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("removed-without-model-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = MusicLibrary(storageDirectory: directory, catalogMirroring: .enabled(startDelay: .zero))
        library.addSongs(
            [removed.song, retained.song], affectedSourceIDs: [removed.song.sourceID, retained.song.sourceID]
        )
        await library.waitForCatalogMirror()

        let remaining = library.deleteSongs([removed.song])
        XCTAssertEqual(remaining[removed.song.sourceID], 0)
        XCTAssertEqual(removedEntry.snapshot.state, .notCached)
        try await waitUntil { !FileManager.default.fileExists(atPath: removed.url.path) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: retained.url.path), "another song's cached file stays")
        XCTAssertTrue(retainedEntry.snapshot.isAvailableLocally)
        await library.stopCatalogMirror()
    }

    func testCompletedPinnedFileRetainsOfflinePinWhenSnapshotRefreshes() async throws {
        let fixture = try await fixture()
        defer { fixture.manager.deleteLocalCaches(for: [fixture.song]) }
        await fixture.manager.ensureOfflineAudioSnapshot(for: fixture.song)
        let entry = fixture.manager.offlineAudioSnapshotEntry(for: fixture.song)
        try Data(repeating: 7, count: 128).write(to: fixture.url)
        await AudioCacheManager.shared.markDownloaded(path: fixture.path, byteCount: 128, pinned: true)
        try await waitUntil { entry.snapshot.state == .pinned }
        let downloadedIDs = await fixture.manager.downloadedSongIDs(in: [fixture.song])
        XCTAssertEqual(downloadedIDs, [fixture.song.id])
    }

    func testIncompleteCanonicalFileRemainsUndownloadedUntilReplacementCompletes() async throws {
        let fixture = try await fixture()
        defer { fixture.manager.deleteLocalCaches(for: [fixture.song]) }
        await fixture.manager.ensureOfflineAudioSnapshot(for: fixture.song)
        try Data(repeating: 7, count: 16).write(to: fixture.url)
        await AudioCacheManager.shared.recordAccess(path: fixture.path)
        await fixture.manager.refreshOfflineAudioSnapshot(for: fixture.song)
        XCTAssertFalse(fixture.manager.offlineAudioSnapshot(for: fixture.song).isDownloaded)

        try Data(repeating: 7, count: 128).write(to: fixture.url, options: .atomic)
        await AudioCacheManager.shared.recordAccess(path: fixture.path)
        try await waitUntil {
            fixture.manager.offlineAudioSnapshotEntry(for: fixture.song).snapshot.isAvailableLocally
        }
    }

    func testBatchProbeClassifiesEverySongAndKeepsWatchingUncachedOnes() async throws {
        let fixture = try await fixture()
        var other = fixture.song
        other.id = UUID().uuidString
        other.filePath = "/songs/other.flac"
        let otherURL = fixture.manager.cacheURL(for: other)
        let otherPath = other.sourceID + "/" + otherURL.lastPathComponent
        defer { fixture.manager.deleteLocalCaches(for: [fixture.song, other]) }
        try Data(repeating: 7, count: 128).write(to: fixture.url)
        await AudioCacheManager.shared.recordAccess(path: fixture.path)

        // 成批探测: 一首有完整缓存、一首没有, 两首各得其所。
        let ids = await fixture.manager.downloadedSongIDs(in: [fixture.song, other])
        XCTAssertTrue(ids.isEmpty)
        XCTAssertEqual(fixture.manager.offlineAudioSnapshot(for: other).state, .notCached)

        // 没缓存的那首仍在观察名单里, 之后下完能自己亮起来。
        let otherEntry = fixture.manager.offlineAudioSnapshotEntry(for: other)
        try Data(repeating: 7, count: 128).write(to: otherURL)
        await AudioCacheManager.shared.recordAccess(path: otherPath)
        try await waitUntil { otherEntry.snapshot.isAvailableLocally }
    }

    func testBatchedInvalidationPreservesProtectedAudioAcrossBatchBoundaries() async throws {
        let fixture = try await fixture()
        let songs = (0..<260).map { index in
            Song(id: UUID().uuidString, title: "Batch \(index)", fileFormat: .flac,
                 filePath: "/batch/track-\(index).flac", sourceID: fixture.song.sourceID,
                 fileSize: 128)
        }
        let offsets = [0, 127, 128, 259]
        let urls = offsets.map { fixture.manager.cacheURL(for: songs[$0]) }
        for url in urls { try Data(repeating: 7, count: 128).write(to: url) }
        try Data(repeating: 9, count: 128).write(to: fixture.url)
        let protectedPath = songs[128].sourceID + "/" + urls[2].lastPathComponent
        await AudioCacheManager.shared.recordAccess(path: protectedPath)
        await fixture.manager.refreshOfflineAudioSnapshot(for: songs[128])
        let cleanup = fixture.manager.deleteLocalCaches(
            for: songs, preserveFreshMetadataAssets: true,
            preservingAudioPaths: [protectedPath], removedFromLibrary: true
        )
        await cleanup?.value
        XCTAssertFalse(FileManager.default.fileExists(atPath: urls[0].path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: urls[1].path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: urls[2].path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: urls[3].path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.url.path))
        XCTAssertTrue(fixture.manager.offlineAudioSnapshot(for: songs[128]).isAvailableLocally)
        await fixture.manager.deleteLocalCaches(for: [songs[128], fixture.song])?.value
    }

    /// Scrolling past about 4,100 rows evicts an early row: it stops observing its cache path, and the
    /// state it had is dropped with it. When its caching finishes off screen and the row scrolls back,
    /// the row probes again and shows the cached song.
    func testEvictedOfflineAudioEntryShowsCacheThatCompletedWhileOffScreen() async throws {
        let fixture = try await fixture()
        var retained = fixture.song
        retained.id = UUID().uuidString
        retained.filePath = "/songs/retained-eviction.flac"
        let retainedURL = fixture.manager.cacheURL(for: retained)
        let retainedPath = retained.sourceID + "/" + retainedURL.lastPathComponent
        defer { fixture.manager.deleteLocalCaches(for: [fixture.song, retained]) }

        await fixture.manager.ensureOfflineAudioSnapshot(for: fixture.song)
        let evictedEntry = fixture.manager.offlineAudioSnapshotEntry(for: fixture.song)
        XCTAssertFalse(evictedEntry.snapshot.isAvailableLocally)

        for index in 0..<4_100 {
            let filler = Song(
                id: "evict-filler-\(index)", title: "Filler \(index)", fileFormat: .flac,
                filePath: "/songs/evict-filler-\(index).flac", sourceID: fixture.song.sourceID,
                fileSize: 128
            )
            _ = fixture.manager.offlineAudioSnapshotEntry(for: filler)
        }
        await fixture.manager.ensureOfflineAudioSnapshot(for: retained)
        let retainedEntry = fixture.manager.offlineAudioSnapshotEntry(for: retained)

        try Data(repeating: 7, count: 128).write(to: fixture.url)
        try Data(repeating: 7, count: 128).write(to: retainedURL)
        await AudioCacheManager.shared.recordAccess(path: fixture.path)
        await AudioCacheManager.shared.recordAccess(path: retainedPath)

        // The evicted song's path changed first, so its change has been handled by now too.
        try await waitUntil { retainedEntry.snapshot.isAvailableLocally }
        XCTAssertFalse(evictedEntry.snapshot.isAvailableLocally, "An evicted row no longer observes cache-path updates")

        // Scrolling back: the row asks for its entry and probes its first snapshot, as SongRowView does.
        let returningEntry = fixture.manager.offlineAudioSnapshotEntry(for: fixture.song)
        XCTAssertFalse(returningEntry === evictedEntry, "The early row was evicted")
        await fixture.manager.ensureOfflineAudioSnapshot(for: fixture.song)
        XCTAssertTrue(
            returningEntry.snapshot.isAvailableLocally,
            "The returning row shows the cache that completed while it was off screen"
        )
        XCTAssertTrue(fixture.manager.offlineAudioSnapshot(for: fixture.song).isAvailableLocally)
    }

    private func fixture() async throws -> (manager: SourceManager, song: Song, url: URL, path: String) {
        let source = MusicSource(id: UUID().uuidString, name: "Cache fixture", type: .navidrome)
        let song = Song(id: UUID().uuidString, title: "Cache fixture", fileFormat: .flac,
                        filePath: "/songs/fixture.flac", sourceID: source.id, fileSize: 128)
        let manager = SourceManager(sourcesProvider: { [source] }, songsProvider: { [song] })
        // A newly configured source validates its cache namespace before any
        // transfer can install files; creating files earlier tests quarantine.
        let deadline = Date().addingTimeInterval(3)
        while !(await manager.prepareAutomaticOfflineDownload(song: song, forceRedownload: false)) {
            guard Date() < deadline else { throw URLError(.timedOut) }
            try await Task.sleep(for: .milliseconds(20))
        }
        let url = manager.cacheURL(for: song)
        return (manager, song, url, source.id + "/" + url.lastPathComponent)
    }

    private func waitUntil(_ predicate: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(3)
        while !predicate() {
            guard Date() < deadline else {
                XCTFail("Cache change did not reach the observed song")
                throw URLError(.timedOut)
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}
