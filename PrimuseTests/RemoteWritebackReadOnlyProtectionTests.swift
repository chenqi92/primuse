import Foundation
import PrimuseKit
import SMBKit
import XCTest
@testable import Primuse

final class RemoteWritebackReadOnlyProtectionTests: XCTestCase {
    /// 两次改名都像是成了，还要等新文件整个读回来一字节不差才删原文件。大小和时间一样不算数。
    func testTheOriginalIsOnlyDeletedOnceTheWholeNewFileWasReadBack() async throws {
        let audio = Data("fLaC".utf8), newBytes = Data("fLaC-edited".utf8), theirs = Data("WAVE-theirs".utf8)
        XCTAssertEqual(newBytes.count, theirs.count)
        let edited = FileManager.default.temporaryDirectory.appendingPathComponent("primuse-readback-\(UUID().uuidString).flac")
        try newBytes.write(to: edited)
        defer { try? FileManager.default.removeItem(at: edited) }
        let digest = try SHA256FileDigest.hexDigest(at: edited)

        /// `published` 在第二次改名到服务器时动手；`reading` 是这以后打开原来的名字怎么答，`cancels`：那时取消。
        func write(
            cancels: Bool = false, cancelOnRead: Bool = false,
            published: @escaping (PrimuseMockSMBFilesystem, _ staged: String) throws -> Void = { _, _ in },
            reading: NTStatus? = nil
        ) async throws -> (error: (any Error)?, files: [String: Data], changes: Int, reads: Int) {
            let fs = PrimuseMockSMBFilesystem(files: ["a.flac": audio])
            let source = SMBSource(sourceID: "primuse-smb-readback-\(UUID().uuidString)", host: "127.0.0.1", port: 14455, sharePath: "Music",
                                   username: "guest", password: "", transportFactory: { fs.makeTransport() })
            let state = try await source.metadataWritebackState(for: "/a.flac")
            var reads = 0
            let task = fs.lock.withLock {
                let task = Task {
                    _ = try await EmbeddedMetadataWritebackCoordinator.replaceAndVerify(
                        adapter: source, path: "/a.flac", with: edited, expectedSHA256: digest, previousState: state,
                        source: "SMB", sleep: { _ in }
                    )
                }
                fs.onRead = {
                    reads += 1
                    if cancelOnRead { task.cancel() }
                    return $0
                }
                fs.steps = []
                var changes = 0
                fs.answer = { command, name in
                    if command == .setInfo {
                        changes += 1
                        if changes == 2 { try published(fs, name) }
                    }
                    guard changes >= 2, command == .create, name == "a.flac" else { return nil }
                    if cancels { task.cancel() }
                    return reading
                }
                return task
            }
            var failure: (any Error)?
            do { try await task.value } catch { failure = error }
            await source.disconnect()
            return fs.lock.withLock { (failure, fs.files, fs.steps.filter { $0.command == .setInfo }.count, reads) }
        }
        let done = try await write()
        XCTAssertNil(done.error)
        XCTAssertEqual(done.files, ["a.flac": newBytes])
        XCTAssertEqual(done.changes, 3, "two renames, then the backup")
        XCTAssertEqual(done.reads, 1)

        func check(_ result: (error: (any Error)?, files: [String: Data], changes: Int, reads: Int), under name: Data, _ what: String) {
            let backups = result.files.filter { $0.key.contains(".primuse-backup-") }
            XCTAssertEqual(Array(backups.values), [audio], what)
            XCTAssertEqual(result.files["a.flac"], name, what)
            XCTAssertEqual(result.changes, 2, "nothing was renamed again or deleted: \(what)")
            XCTAssertLessThanOrEqual(result.reads, 1, what)
            XCTAssertEqual((result.error as? EmbeddedMetadataRecoveryError)?.location, backups.keys.first.map { "Music/" + $0 }, what)
        }
        // 第二次改名的答复丢了，名字上是别人的文件，大小和时间都和新文件一样。
        check(try await write(published: { fs, staged in
            fs.files.removeValue(forKey: staged)
            fs.files["a.flac"] = theirs
            throw SMBError.transportClosed
        }), under: theirs, "someone else's file")
        // 改名成了，读回来的内容不对。
        check(try await write(published: { fs, _ in
            let onRead = fs.onRead
            fs.onRead = { Data(onRead($0).reversed()) }
        }), under: newBytes, "other bytes came back")
        check(try await write(reading: .accessDenied), under: newBytes, "could not be read")
        // 核对到一半取消了。
        check(try await write(cancels: true), under: newBytes, "cancelled")
        let late = try await write(cancelOnRead: true)
        XCTAssertEqual(late.reads, 1)
        check(late, under: newBytes, "cancelled while receiving verified bytes")
    }

    // MARK: - Helpers

    private func makeIsolatedDirectory(_ prefix: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func makeDefaults() throws -> (defaults: UserDefaults, suite: String) {
        let suite = "Wave4ReadOnly-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        return (defaults, suite)
    }

    @MainActor
    private func makeLibraryFixture() async throws -> (
        directory: URL,
        defaults: UserDefaults,
        suite: String,
        library: MusicLibrary,
        sourcesStore: SourcesStore,
        player: AudioPlayerService,
        cleanup: () -> Void
    ) {
        let directory = try makeIsolatedDirectory("Wave4Fixture")
        let (defaults, suite) = try makeDefaults()
        let library = MusicLibrary(
            storageDirectory: directory.appendingPathComponent("library"),
            deferredMaintenanceAllowed: { false }
        )
        await library.whenReady()
        let sourcesStore = SourcesStore(storageDirectoryURL: directory.appendingPathComponent("sources"))
        let player = AudioPlayerService(
            library: library,
            playbackSettings: PlaybackSettingsStore(defaults: defaults),
            playbackSessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json")),
            activateAudioSession: { _ in XCTFail("Metadata tests must not start playback") }
        )
        return (directory, defaults, suite, library, sourcesStore, player, {
            try? FileManager.default.removeItem(at: directory)
            defaults.removePersistentDomain(forName: suite)
        })
    }

    private func sampleSong(
        id: String = UUID().uuidString,
        title: String = "Track",
        albumID: String? = "album-1",
        albumTitle: String? = "Album",
        artistName: String? = "Artist",
        filePath: String = "/Music/Album/01 Track.flac",
        sourceID: String
    ) -> Song {
        Song(
            id: id,
            title: title,
            albumID: albumID,
            albumTitle: albumTitle,
            artistName: artistName,
            duration: 210,
            fileFormat: .flac,
            filePath: filePath,
            sourceID: sourceID
        )
    }

    @MainActor
    func testLinkedNavidromeWritesOnlyToMappedWritableStorage() async throws {
        let server = MusicSource(id: UUID().uuidString, name: "Server", type: .navidrome, host: "nav.invalid")
        let storage = MusicSource(id: UUID().uuidString, name: "Share", type: .smb, host: "nas.invalid")
        let serverConnector = Wave4RecordingConnector(sourceID: server.id)
        let storageConnector = Wave4RecordingConnector(sourceID: storage.id)
        func makeManager(_ server: MusicSource, _ storage: MusicSource) -> SourceManager {
            SourceManager(sourcesProvider: { [server, storage] }, connectorFactory: { source in
                source.id == server.id ? serverConnector : storageConnector
            })
        }
        let manager = makeManager(server, storage)
        var song = sampleSong(filePath: "/songs/42.flac", sourceID: server.id)
        song.serverFilePath = "/music/Album/01.flac"
        var edit = song
        edit.title = "New title"
        let unlinked = await manager.tagMetadataPersistenceMode(for: song)
        XCTAssertEqual(unlinked, .localOnly)
        let link = SubsonicLinkedStorageConfig(subsonicSourceID: server.id, storageSourceID: storage.id,
                                               serverPrefix: "/music", storagePrefix: "/Library")
        SubsonicLinkedStorageStore.save(link, for: server.id)
        defer { SubsonicLinkedStorageStore.save(nil, for: server.id) }
        let batch = await manager.tagMetadataPersistenceModes(for: [song])
        XCTAssertEqual(batch[song.id], .serverAPI)
        let report = try await manager.writeTagMetadata(original: song, updated: edit, coverData: nil)
        XCTAssertTrue(report.remoteMutationOccurred)
        XCTAssertEqual(report.updatedSong.filePath, song.filePath)
        let writtenPath = await storageConnector.lastEmbeddedPath
        XCTAssertEqual(writtenPath, "/Library/Album/01.flac")

        var missingPath = song
        missingPath.serverFilePath = nil
        let failed = try await manager.writeTagMetadata(original: missingPath, updated: edit, coverData: nil)
        XCTAssertFalse(failed.remoteMutationOccurred)
        var protectedServer = server
        protectedServer.isReadOnly = true
        var protectedStorage = storage
        protectedStorage.isReadOnly = true
        for protected in [makeManager(protectedServer, storage), makeManager(server, protectedStorage)] {
            let local = try await protected.writeTagMetadata(original: song, updated: edit, coverData: nil)
            XCTAssertEqual(local.mode, .localOnly)
            let supportsScrape = await protected.supportsMediaServerWriteback(for: song)
            XCTAssertFalse(supportsScrape)
        }
        let storageCalls = await storageConnector.totalMutationCalls
        let serverCalls = await serverConnector.totalMutationCalls
        XCTAssertEqual(storageCalls, 1)
        XCTAssertEqual(serverCalls, 0)
    }

    /// #649:填反了文件夹、文件不在那里时说清楚是哪一条路径;只改备注、情绪这些也写进关联存储,不再悄悄只存在 Primuse。
    @MainActor
    func testLinkedStorageExplainsMissesAndTakesExtendedTags() async throws {
        let server = MusicSource(id: UUID().uuidString, name: "Server", type: .navidrome, host: "nav.invalid")
        let storage = MusicSource(id: UUID().uuidString, name: "Share", type: .smb, host: "nas.invalid")
        func makeManager(_ connector: Wave4RecordingConnector) -> SourceManager {
            SourceManager(sourcesProvider: { [server, storage] }, connectorFactory: { source in
                source.id == server.id ? Wave4RecordingConnector(sourceID: server.id) : connector
            })
        }
        func link(_ serverPrefix: String, _ storagePrefix: String) {
            SubsonicLinkedStorageStore.save(
                .init(subsonicSourceID: server.id, storageSourceID: storage.id,
                      serverPrefix: serverPrefix, storagePrefix: storagePrefix),
                for: server.id
            )
        }
        defer { SubsonicLinkedStorageStore.save(nil, for: server.id) }
        var song = sampleSong(filePath: "/songs/42.flac", sourceID: server.id)
        song.serverFilePath = "/music/2025/Café.flac"
        var edit = song
        edit.title = "New title"

        // 服务器那一格填成了存储源的文件夹。
        link("/Library", "")
        let working = Wave4RecordingConnector(sourceID: storage.id, files: ["/Library/2025/Café.flac"])
        let mismatch = try await makeManager(working).writeTagMetadata(original: song, updated: edit, coverData: nil)
        XCTAssertFalse(mismatch.remoteMutationOccurred)
        XCTAssertTrue(mismatch.keepOutcome.isLocalOnly)
        let mismatchMessage = try XCTUnwrap(mismatch.issueMessage)
        XCTAssertTrue(mismatchMessage.contains("/music/2025/Café.flac") && mismatchMessage.contains("/Library"), mismatchMessage)
        // 服务器没给真实路径是另一回事,不叫人去改文件夹。
        var virtual = song
        virtual.serverFilePath = "Artist/Album/01.flac"
        let noPath = try await makeManager(working).writeTagMetadata(original: virtual, updated: edit, coverData: nil)
        XCTAssertEqual(
            noPath.issueMessage?.contains(String(localized: "subsonic_linked_storage_no_real_path")), true
        )

        // 前缀对得上,但存储源上没有这个文件 / 有这个文件而写失败。
        link("/music", "/Wrong")
        let broken = SourceError.connectionFailed("STATUS_SHARING_VIOLATION")
        let missing = Wave4RecordingConnector(
            sourceID: storage.id, embeddedWriteError: broken, files: ["/Library/2025/Café.flac"]
        )
        let missingMessage = try await makeManager(missing)
            .writeTagMetadata(original: song, updated: edit, coverData: nil).issueMessage
        XCTAssertEqual(missingMessage?.contains("/Wrong/2025/Café.flac"), true, missingMessage ?? "")
        XCTAssertEqual(missingMessage?.contains("Share"), true)
        link("/music", "/Library")
        let refusedMessage = try await makeManager(missing)
            .writeTagMetadata(original: song, updated: edit, coverData: nil).issueMessage
        XCTAssertEqual(refusedMessage?.contains("STATUS_SHARING_VIOLATION"), true, refusedMessage ?? "")

        // 设置页的核对:大小写不同、重音字母分解着存的都算找到。
        let checker = makeManager(working)
        let found = await checker.checkLinkedStorageFile("/Library/2025/cafe\u{301}.flac", on: storage)
        XCTAssertEqual(found, .found)
        let absent = await checker.checkLinkedStorageFile("/Library/2025/Other.flac", on: storage)
        XCTAssertEqual(absent, .missing)
        let noFolder = await checker.checkLinkedStorageFile("/2025/Café.flac", on: storage)
        XCTAssertEqual(noFolder, .missing)
        let offline = Wave4RecordingConnector(sourceID: storage.id, files: nil)
        guard case .unavailable = await makeManager(offline).checkLinkedStorageFile("/Library/2025/Café.flac", on: storage)
        else { return XCTFail("An unreachable share is not a missing file") }

        // 只改情绪、只改备注。
        for (extended, label) in [
            (EmbeddedMetadataEdits.ExtendedTagEdits(mood: .set("Calm")), "mood"),
            (EmbeddedMetadataEdits.ExtendedTagEdits(comment: .set("Note")), "comment"),
        ] {
            let connector = Wave4RecordingConnector(sourceID: storage.id, files: ["/Library/2025/Café.flac"])
            let written = await BatchTagEditService.writeExtendedOnly(
                song, updated: song, extended: extended, coverData: nil, sourceManager: makeManager(connector)
            )
            XCTAssertEqual(written?.isLocalOnly, false, label)
            XCTAssertNil(written?.notice, label)
            XCTAssertEqual(written?.song.filePath, song.filePath, label)
            let path = await connector.lastEmbeddedPath
            XCTAssertEqual(path, "/Library/2025/Café.flac", label)
        }
        link("/Library", "")
        let kept = await BatchTagEditService.writeExtendedOnly(
            song, updated: song, extended: .init(mood: .set("Calm")), coverData: nil, sourceManager: makeManager(working)
        )
        XCTAssertEqual(kept?.isLocalOnly, true)
        XCTAssertEqual(kept?.notice?.contains("/music/2025/Café.flac"), true)
    }

    // MARK: - 1. LibraryFolderMarksService (album.nfo) Read-Only Circuit Breaker

    @MainActor
    func testFolderMarksRefusalStopsRetriesAndHoldsTheChange() async throws {
        let fixture = try await makeLibraryFixture()
        defer { fixture.cleanup() }

        let source = MusicSource(id: "ro-webdav-\(UUID().uuidString)", name: "Read-Only NAS", type: .webdav, host: "nas.invalid")
        fixture.sourcesStore.add(source)
        let song = sampleSong(sourceID: source.id)
        fixture.library.addSongs([song])
        _ = await fixture.library.catalogHost?.catchUpWithQueuedWrites()
        fixture.library.toggleLiked(songID: song.id)

        let connector = Wave4RecordingConnector(sourceID: source.id, writeFileError: SourceFileMutationError.readOnly)
        let sourceManager = SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in connector })
        let service = LibraryFolderMarksService(
            library: fixture.library,
            sourceManager: sourceManager,
            sourcesStore: fixture.sourcesStore,
            defaults: fixture.defaults,
            signaturesURL: fixture.directory.appendingPathComponent("sigs.json")
        )
        service.markDirtyForTesting(songIDs: [song.id])

        let shouldRetry = await service.flush()
        XCTAssertFalse(shouldRetry, "Read-only refusal must not schedule 60/120/300/600s retries")
        XCTAssertEqual(service.pendingDirtyCount, 0, "Nothing is left on the retry schedule")
        XCTAssertEqual(service.heldCount, 1, "The like waits until the folder takes writes again")
        XCTAssertEqual(try pendingSongIDs(in: fixture.defaults), [song.id], "Waiting changes survive a relaunch")
        XCTAssertTrue(
            SourceWriteRefusalMemory.recentlyRefused(among: [source.id], defaults: fixture.defaults)
                .contains(source.id)
        )
        let firstWriteAttempts = await connector.writeFileCount
        XCTAssertEqual(firstWriteAttempts, 1)

        // Subsequent edits / launches must not hammer the refused source again.
        service.markDirtyForTesting(songIDs: [song.id])
        let secondRetry = await service.flush()
        XCTAssertFalse(secondRetry)
        XCTAssertEqual(service.pendingDirtyCount, 0)
        XCTAssertEqual(service.heldCount, 1)
        let totalWriteAttempts = await connector.writeFileCount
        XCTAssertEqual(totalWriteAttempts, 1, "Refused folder must stay circuit-broken without new write calls")

        // The source was edited (another account, new address): the old refusal no longer counts.
        service.sourcesChanged([source.id])
        XCTAssertEqual(service.heldCount, 0)
        XCTAssertEqual(service.pendingDirtyCount, 1)
    }

    @MainActor
    func testFolderMarksTransientFailureRetainsDirtyForRetry() async throws {
        let fixture = try await makeLibraryFixture()
        defer { fixture.cleanup() }

        let source = MusicSource(id: "flaky-webdav-\(UUID().uuidString)", name: "Flaky NAS", type: .webdav, host: "nas.invalid")
        fixture.sourcesStore.add(source)
        let song = sampleSong(sourceID: source.id)
        fixture.library.addSongs([song])
        _ = await fixture.library.catalogHost?.catchUpWithQueuedWrites()
        fixture.library.toggleLiked(songID: song.id)

        let connector = Wave4RecordingConnector(sourceID: source.id, writeFileError: URLError(.timedOut))
        let sourceManager = SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in connector })
        let service = LibraryFolderMarksService(
            library: fixture.library,
            sourceManager: sourceManager,
            sourcesStore: fixture.sourcesStore,
            defaults: fixture.defaults,
            signaturesURL: fixture.directory.appendingPathComponent("sigs.json")
        )
        service.markDirtyForTesting(songIDs: [song.id])

        let shouldRetry = await service.flush()
        XCTAssertTrue(shouldRetry, "Transient timeout must keep retry scheduling")
        XCTAssertEqual(service.pendingDirtyCount, 1)
        XCTAssertEqual(service.heldCount, 0)
        XCTAssertTrue(SourceWriteRefusalMemory.recentlyRefused(among: [source.id], defaults: fixture.defaults).isEmpty)
    }

    @MainActor
    func testFolderMarksWaitWhileTheSourceIsInReadOnlyMode() async throws {
        let fixture = try await makeLibraryFixture()
        defer { fixture.cleanup() }

        let source = MusicSource(id: "protected-\(UUID().uuidString)", name: "Protected", type: .webdav, host: "nas.invalid", readOnlyMode: true)
        fixture.sourcesStore.add(source)
        let song = sampleSong(sourceID: source.id)
        fixture.library.addSongs([song])
        _ = await fixture.library.catalogHost?.catchUpWithQueuedWrites()
        fixture.library.toggleLiked(songID: song.id)

        let connector = Wave4RecordingConnector(sourceID: source.id)
        let sourceManager = SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in connector })
        let service = LibraryFolderMarksService(
            library: fixture.library,
            sourceManager: sourceManager,
            sourcesStore: fixture.sourcesStore,
            defaults: fixture.defaults,
            signaturesURL: fixture.directory.appendingPathComponent("sigs.json")
        )
        service.markDirtyForTesting(songIDs: [song.id])

        let shouldRetry = await service.flush()
        XCTAssertFalse(shouldRetry)
        XCTAssertEqual(service.pendingDirtyCount, 0)
        XCTAssertEqual(service.heldCount, 1)
        XCTAssertEqual(try pendingSongIDs(in: fixture.defaults), [song.id])
        let writes = await connector.writeFileCount
        XCTAssertEqual(writes, 0)

        // Switching the mode off writes what was set aside.
        fixture.sourcesStore.update(source.id) { $0.readOnlyMode = false }
        let writable = try XCTUnwrap(fixture.sourcesStore.source(id: source.id))
        XCTAssertFalse(writable.isReadOnly)
        let openManager = SourceManager(sourcesProvider: { [writable] }, connectorFactory: { _ in connector })
        let resumed = LibraryFolderMarksService(
            library: fixture.library,
            sourceManager: openManager,
            sourcesStore: fixture.sourcesStore,
            defaults: fixture.defaults,
            signaturesURL: fixture.directory.appendingPathComponent("sigs.json")
        )
        resumed.markDirtyForTesting(songIDs: try pendingSongIDs(in: fixture.defaults))
        let retriesAgain = await resumed.flush()
        XCTAssertFalse(retriesAgain)
        XCTAssertEqual(resumed.heldCount, 0)
        XCTAssertEqual(resumed.pendingDirtyCount, 0)
        let writesAfterSwitchingOff = await connector.writeFileCount
        XCTAssertEqual(writesAfterSwitchingOff, 1)
    }

    /// The song ids stored for the next launch.
    @MainActor
    private func pendingSongIDs(in defaults: UserDefaults) throws -> Set<String> {
        let key = LibraryFolderMarksService.pendingWritesKey
        let data = try XCTUnwrap(defaults.data(forKey: key))
        let saved = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        return Set(try XCTUnwrap(saved["songIDs"] as? [String]))
    }

    // MARK: - 2. Bounded Pending Tag Retries, Loop Circuit-Breakers & Fallbacks

    @MainActor
    func testUnverifiedWebDAVReplacementKeepsEditAndDoesNotQueueAnotherUpload() async {
        let original = sampleSong(sourceID: "webdav")
        var edited = original
        edited.title = "Edited"
        // 第二种：SMB 换文件时结果说不清，原文件还在备份名上。过后自动再写可能写进别人的文件。
        for error in [
            EmbeddedMetadataCoordinatedWritebackError.remoteVerificationFailed(source: "WebDAV", readbackRetried: true),
            EmbeddedMetadataRecoveryError(location: "Music/.song.flac.primuse-backup-1")
        ] as [any Error] {
            let connector = Wave4RecordingConnector(sourceID: original.sourceID, embeddedWriteError: error)
            let report = await TagMetadataWritebackCoordinator.write(
                mode: .embedded, connector: connector, original: original, updated: edited, coverData: nil
            )
            let result = BatchTagEditService.written(from: report)
            XCTAssertTrue(report.hasFailures)
            XCTAssertFalse(report.remoteMutationOccurred)
            XCTAssertNotNil(result.notice)
            XCTAssertEqual(result.song.title, edited.title)
            XCTAssertTrue(result.isLocalOnly)
            XCTAssertFalse(result.missedWrite)
            XCTAssertFalse(result.canRetry)
            let attempts = await connector.embeddedWriteCount
            XCTAssertEqual(attempts, 1)
        }
    }

    @MainActor
    func testPendingTagWritebackEntryDecodesLegacyJSONAndCapsRefusedRetries() async throws {
        // A list saved by an older version does not know `refusedAutomaticAttempts`.
        let legacyJSON = Data("""
        {
          "songID": "legacy-1",
          "sourceID": "src-1",
          "filePath": "/music/a.flac",
          "title": "A",
          "refused": true,
          "fileTags": {"title": "Old A"},
          "recordedAt": 0,
          "lastAttemptAt": 0
        }
        """.utf8)
        let decoded = try JSONDecoder().decode(PendingTagWritebackStore.Entry.self, from: legacyJSON)
        XCTAssertNil(decoded.refusedAutomaticAttempts)

        let fixture = try await makeLibraryFixture()
        defer { fixture.cleanup() }
        let source = MusicSource(id: "refuse-retry-\(UUID().uuidString)", name: "NAS", type: .webdav, host: "nas.invalid")
        let original = sampleSong(title: "Original", sourceID: source.id)
        var edited = original
        edited.title = "Edited"
        fixture.library.addSongs([edited])

        let connector = Wave4RecordingConnector(
            sourceID: source.id,
            embeddedWriteError: EmbeddedMetadataCoordinatedWritebackError.accessDenied(
                source: "webdav", stage: .replace, reason: .permissionDenied
            )
        )
        let manager = SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in connector })
        let store = PendingTagWritebackStore.shared
        let previousContext = store.context
        store.attach(library: fixture.library, sourceManager: manager, player: fixture.player)
        defer {
            store.remove(songIDs: [original.id])
            store.context = previousContext
        }

        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        store.record(
            .init(
                songID: original.id,
                title: edited.title,
                artist: edited.artistName,
                sourceID: source.id,
                filePath: edited.filePath,
                reason: "Denied",
                canRetry: true,
                refused: true,
                missedWrite: true,
                original: original
            ),
            at: t0
        )

        // First automatic retry after 24h: attempts once, fails with refusal, reaches cap (1).
        let t1 = t0.addingTimeInterval(25 * 3_600)
        let firstWritten = await store.runAutomaticRetry(now: t1, reachable: [], respectingEnvironment: false)
        XCTAssertEqual(firstWritten, 0)
        let attemptsAfterFirst = await connector.embeddedWriteCount
        XCTAssertEqual(attemptsAfterFirst, 1)
        XCTAssertEqual(store.entries.first(where: { $0.songID == original.id })?.refusedAutomaticAttempts, 1)

        // Second 24h window: cap reached -> zero further automatic retries forever.
        let t2 = t1.addingTimeInterval(48 * 3_600)
        let secondWritten = await store.runAutomaticRetry(now: t2, reachable: [source.id], respectingEnvironment: false)
        XCTAssertEqual(secondWritten, 0)
        let attemptsAfterSecond = await connector.embeddedWriteCount
        XCTAssertEqual(attemptsAfterSecond, 1, "Refused pending tag write must not loop every 24h forever")

        // It stays in the list, and the listener can still write it by hand.
        XCTAssertTrue(store.entries.contains { $0.songID == original.id })
        _ = await store.retry(songIDs: [original.id])
        let attemptsByHand = await connector.embeddedWriteCount
        XCTAssertEqual(attemptsByHand, 2)
        XCTAssertNil(store.entries.first { $0.songID == original.id }?.refusedAutomaticAttempts)
    }

    @MainActor
    func testPendingTagMultiSongRetryConvergenceAndNonRefusalDropIsolation() async throws {
        let fixture = try await makeLibraryFixture()
        defer { fixture.cleanup() }
        let store = PendingTagWritebackStore.shared
        let previousContext = store.context
        defer { store.context = previousContext }
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)

        func seedTwoTransient(sourceID: String) -> (Song, Song) {
            let s1 = sampleSong(id: "\(sourceID)-1", title: "Orig 1", filePath: "/Music/Album/01.flac", sourceID: sourceID)
            let s2 = sampleSong(id: "\(sourceID)-2", title: "Orig 2", filePath: "/Music/Album/02.flac", sourceID: sourceID)
            var e1 = s1; e1.title = "Edit 1"
            var e2 = s2; e2.title = "Edit 2"
            fixture.library.addSongs([e1, e2])
            for (orig, edit) in [(s1, e1), (s2, e2)] {
                store.record(.init(
                    songID: orig.id, title: edit.title, artist: edit.artistName,
                    sourceID: sourceID, filePath: edit.filePath, reason: "Timeout",
                    canRetry: true, refused: false, missedWrite: true, original: orig
                ), at: t0)
            }
            return (s1, s2)
        }

        // A) Permission refusal on probe marks siblings refused=true AND caps retries.
        let permSource = MusicSource(id: "multi-perm-\(UUID().uuidString)", name: "NAS", type: .webdav, host: "nas.invalid")
        let (p1, p2) = seedTwoTransient(sourceID: permSource.id)
        defer { store.remove(songIDs: [p1.id, p2.id]) }
        let permConnector = Wave4RecordingConnector(
            sourceID: permSource.id,
            embeddedWriteError: EmbeddedMetadataCoordinatedWritebackError.accessDenied(
                source: "webdav", stage: .replace, reason: .permissionDenied
            )
        )
        store.attach(
            library: fixture.library,
            sourceManager: SourceManager(sourcesProvider: { [permSource] }, connectorFactory: { _ in permConnector }),
            player: fixture.player
        )
        let t1 = t0.addingTimeInterval(20 * 60)
        _ = await store.runAutomaticRetry(now: t1, reachable: [], respectingEnvironment: false)
        let p2Entry = try XCTUnwrap(store.entries.first(where: { $0.songID == p2.id }))
        XCTAssertTrue(p2Entry.refused, "Sibling must flip to refused=true so it leaves transient 10m retry schedule")
        XCTAssertEqual(p2Entry.refusedAutomaticAttempts, 1)
        let callsAfterPerm = await permConnector.embeddedWriteCount
        XCTAssertEqual(callsAfterPerm, 1)
        _ = await store.runAutomaticRetry(now: t1.addingTimeInterval(48 * 3_600), reachable: [permSource.id], respectingEnvironment: false)
        let callsAfterSecondWindow = await permConnector.embeddedWriteCount
        XCTAssertEqual(callsAfterSecondWindow, 1, "Both probe and sibling must stop retrying after cap")

        // B) A read-only answer costs one try as well, and every song stays in the list: whoever fixes the
        //    permission later still finds them there.
        let roSource = MusicSource(id: "multi-ro-\(UUID().uuidString)", name: "RO", type: .webdav, host: "ro.invalid")
        let (r1, r2) = seedTwoTransient(sourceID: roSource.id)
        defer { store.remove(songIDs: [r1.id, r2.id]) }
        let roConnector = Wave4RecordingConnector(
            sourceID: roSource.id,
            embeddedWriteError: EmbeddedMetadataCoordinatedWritebackError.accessDenied(
                source: "webdav", stage: .replace, reason: .readOnly
            )
        )
        store.attach(
            library: fixture.library,
            sourceManager: SourceManager(sourcesProvider: { [roSource] }, connectorFactory: { _ in roConnector }),
            player: fixture.player
        )
        _ = await store.runAutomaticRetry(now: t1, reachable: [], respectingEnvironment: false)
        let roCalls = await roConnector.embeddedWriteCount
        XCTAssertEqual(roCalls, 1)
        XCTAssertEqual(Set(store.entries.filter { $0.sourceID == roSource.id }.map(\.songID)), [r1.id, r2.id])
        XCTAssertTrue(store.entries.filter { $0.sourceID == roSource.id }.allSatisfy(\.refused))

        // C) Non-refusal drop (.unsupported) on probe must NOT mark sibling refused or bump refusal attempts.
        let unsupSource = MusicSource(id: "multi-unsup-\(UUID().uuidString)", name: "Unsup", type: .webdav, host: "u.invalid")
        let (u1, u2) = seedTwoTransient(sourceID: unsupSource.id)
        defer { store.remove(songIDs: [u1.id, u2.id]) }
        let unsupConnector = Wave4RecordingConnector(
            sourceID: unsupSource.id,
            embeddedWriteError: EmbeddedMetadataWritebackSourceError.unsupported
        )
        store.attach(
            library: fixture.library,
            sourceManager: SourceManager(sourcesProvider: { [unsupSource] }, connectorFactory: { _ in unsupConnector }),
            player: fixture.player
        )
        _ = await store.runAutomaticRetry(now: t1, reachable: [], respectingEnvironment: false)
        let u2Entry = try XCTUnwrap(store.entries.first(where: { $0.songID == u2.id }))
        XCTAssertFalse(u2Entry.refused, "Non-refusal drop must not poison sibling with refused=true")
        XCTAssertNil(u2Entry.refusedAutomaticAttempts)
    }

    @MainActor
    func testBatchEditRefusedAsReadOnlyKeepsEverySongForALaterRetry() async throws {
        let fixture = try await makeLibraryFixture()
        defer { fixture.cleanup() }
        let source = MusicSource(id: "batch-ro-skip-\(UUID().uuidString)", name: "RO DAV", type: .webdav, host: "ro.invalid")
        let songs = (1...6).map { i in
            sampleSong(id: "ro-skip-\(i)", title: "Orig \(i)", filePath: "/Music/Album/0\(i).flac", sourceID: source.id)
        }
        fixture.library.addSongs(songs)
        let changes = songs.map { song -> (Song, Song) in
            var edited = song
            edited.title = "New \(song.title)"
            return (song, edited)
        }
        let connector = Wave4RecordingConnector(
            sourceID: source.id,
            embeddedWriteError: EmbeddedMetadataCoordinatedWritebackError.accessDenied(
                source: "webdav", stage: .replace, reason: .readOnly
            )
        )
        let manager = SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in connector })
        defer { PendingTagWritebackStore.shared.remove(songIDs: Set(songs.map(\.id))) }

        let outcome = await BatchTagEditService.apply(
            changes, coverData: nil, sourceManager: manager, library: fixture.library, player: fixture.player
        ) { _, _ in }

        XCTAssertEqual(outcome.localOnlyWrites.count, 6)
        XCTAssertTrue(outcome.localOnlyWrites.allSatisfy { $0.canRetry && $0.refused })
        let queued = PendingTagWritebackStore.shared.entries.filter { $0.sourceID == source.id }
        XCTAssertEqual(Set(queued.map(\.songID)), Set(songs.map(\.id)), "Skipped siblings wait in the list like the refused ones")
        let attempts = await connector.embeddedWriteCount
        XCTAssertLessThan(attempts, 6, "Songs after the first wave (concurrency=3) must take .skip(index) -> skippedAfterRefusal")
    }

    @MainActor
    func testEmbedCommentAndDeleteLoopsStopOnFirstSourceWideRefusal() async throws {
        let fixture = try await makeLibraryFixture()
        defer { fixture.cleanup() }
        let source = MusicSource(id: "loop-stop-\(UUID().uuidString)", name: "Drive", type: .dropbox, authType: .oauth)
        fixture.sourcesStore.add(source)
        let songs = (1...3).map { i in
            sampleSong(id: "s-\(i)", title: "Song \(i)", filePath: "/Music/Album/0\(i).flac", sourceID: source.id)
        }
        fixture.library.addSongs(songs)

        // 1) LibraryInsightWriteback.embedComment stops after the first refused track.
        let defaults = UserDefaults.standard
        let oldFileWrite = defaults.object(forKey: LibraryInsightWritebackPolicy.fileWriteEnabledKey)
        let oldEmbed = defaults.object(forKey: LibraryInsightWritebackPolicy.embedCommentEnabledKey)
        defaults.set(false, forKey: LibraryInsightWritebackPolicy.fileWriteEnabledKey)
        defaults.set(true, forKey: LibraryInsightWritebackPolicy.embedCommentEnabledKey)
        defer {
            if let oldFileWrite { defaults.set(oldFileWrite, forKey: LibraryInsightWritebackPolicy.fileWriteEnabledKey) }
            else { defaults.removeObject(forKey: LibraryInsightWritebackPolicy.fileWriteEnabledKey) }
            if let oldEmbed { defaults.set(oldEmbed, forKey: LibraryInsightWritebackPolicy.embedCommentEnabledKey) }
            else { defaults.removeObject(forKey: LibraryInsightWritebackPolicy.embedCommentEnabledKey) }
        }
        let commentConnector = Wave4RecordingConnector(
            sourceID: source.id,
            embeddedWriteError: EmbeddedMetadataCoordinatedWritebackError.accessDenied(
                source: "dropbox", stage: .replace, reason: .readOnly
            )
        )
        let commentManager = SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in commentConnector })
        let record = LibraryInsightRecord(
            id: "rec-1", kind: .album, albumTitle: "Album", artistName: "Artist",
            summary: "Album notes", tags: [], isUserEdited: true, updatedAt: Date()
        )
        let subject = LibraryInsightSubject.album(title: "Album", artist: "Artist", year: nil, genres: [], tracks: [])
        _ = await LibraryInsightWriteback.write(
            record, subject: subject, songs: songs,
            library: fixture.library, sourceManager: commentManager, sourcesStore: fixture.sourcesStore
        )
        let commentCalls = await commentConnector.embeddedWriteCount
        XCTAssertEqual(commentCalls, 1, "embedComment must stop after first source refusal instead of attempting all 3 songs")

        // 2) Batch deletion hitting source-wide refusal does NOT expand into N individual delete calls.
        let batchConnector = Wave4RecordingConnector(
            sourceID: source.id,
            preferredDeleteBatchSize: 10,
            deleteError: CloudDriveError.permissionDenied(.fileWrite)
        )
        let batchManager = SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in batchConnector })
        let batchOutcomes = await batchManager.deleteSourceFiles(for: songs, deleteSidecarsForSongIDs: []) { _ in }
        XCTAssertEqual(batchOutcomes.count, 3)
        XCTAssertTrue(batchOutcomes.allSatisfy {
            $0.result.refusalScope == .source && $0.result.hasFailures && !$0.result.shouldRemoveLibraryRecord
        })
        let batchDeleteCalls = await batchConnector.deleteFilesBatchCount
        let singleDeleteCalls = await batchConnector.deleteFileSingleCount
        XCTAssertEqual(batchDeleteCalls, 1)
        XCTAssertEqual(singleDeleteCalls, 0, "Source-wide batch refusal must not expand into N individual retries")

        // 3) Single-item deletion loop stops on first .readOnly refusal.
        let singleConnector = Wave4RecordingConnector(
            sourceID: source.id,
            preferredDeleteBatchSize: 1,
            deleteError: SourceFileMutationError.readOnly
        )
        let singleManager = SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in singleConnector })
        let singleOutcomes = await singleManager.deleteSourceFiles(for: songs, deleteSidecarsForSongIDs: []) { _ in }
        XCTAssertEqual(singleOutcomes.count, 3)
        XCTAssertTrue(singleOutcomes.allSatisfy { $0.result.refusalScope == .folder })
        let stoppedSingleCalls = await singleConnector.deleteFileSingleCount
        XCTAssertEqual(stoppedSingleCalls, 1, "Single-item deletion loop must stop for the folder that is read-only")
    }

    @MainActor
    func testScrapeWritebackCoverDenialFallsBackLocallyAndHonorsTimeoutKey() async throws {
        let fixture = try await makeLibraryFixture()
        defer { fixture.cleanup() }
        let source = MusicSource(id: "scrape-ro-\(UUID().uuidString)", name: "WebDAV", type: .webdav, host: "dav.invalid")
        let song = sampleSong(sourceID: source.id)
        fixture.library.addSongs([song])
        let connector = Wave4RecordingConnector(sourceID: source.id, writeFileError: SourceFileMutationError.permissionDenied)
        let manager = SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in connector })

        let outcome = await ScrapeWritebackCenter.writeFileMetadata(
            coverData: Data([0xFF, 0xD8, 0xFF, 0xD9]),
            selectedTags: [],
            tagTarget: LyricsWriteback.EditTarget(song),
            for: song,
            sourceManager: manager,
            library: fixture.library,
            defaults: fixture.defaults
        )
        XCTAssertEqual(outcome, .localOnlyFallback(MetadataWriteFailurePolicy.localSaveNotice))
        XCTAssertTrue(
            SourceWriteRefusalMemory.recentlyRefused(among: [source.id], defaults: fixture.defaults)
                .contains(source.id)
        )

        // Timeout setting honored and clamped to [5, 120], defaulting to 30.
        XCTAssertEqual(ScrapeWritebackCenter.sidecarWriteTimeout(defaults: fixture.defaults), 30)
        fixture.defaults.set(75.0, forKey: MusicScraperService.sidecarWriteTimeoutKey)
        XCTAssertEqual(ScrapeWritebackCenter.sidecarWriteTimeout(defaults: fixture.defaults), 75)
        fixture.defaults.set(1.0, forKey: MusicScraperService.sidecarWriteTimeoutKey)
        XCTAssertEqual(ScrapeWritebackCenter.sidecarWriteTimeout(defaults: fixture.defaults), 5)
        fixture.defaults.set(999.0, forKey: MusicScraperService.sidecarWriteTimeoutKey)
        XCTAssertEqual(ScrapeWritebackCenter.sidecarWriteTimeout(defaults: fixture.defaults), 120)

        // The audio file refusing its tags says nothing about a cover file next to it: that one is still tried once.
        let embedRefuseSource = MusicSource(id: "scrape-embed-ro-\(UUID().uuidString)", name: "DAV", type: .webdav, host: "dav.invalid")
        let embedSong = sampleSong(sourceID: embedRefuseSource.id)
        fixture.library.addSongs([embedSong])
        let embedConnector = Wave4RecordingConnector(
            sourceID: embedRefuseSource.id,
            writeFileError: SourceFileMutationError.permissionDenied,
            embeddedWriteError: EmbeddedMetadataCoordinatedWritebackError.accessDenied(
                source: "webdav", stage: .replace, reason: .permissionDenied
            )
        )
        let embedManager = SourceManager(sourcesProvider: { [embedRefuseSource] }, connectorFactory: { _ in embedConnector })
        let embedOutcome = await ScrapeWritebackCenter.writeFileMetadata(
            coverData: Data([0xFF, 0xD8, 0xFF, 0xD9]),
            selectedTags: [.title],
            tagTarget: LyricsWriteback.EditTarget(embedSong),
            for: embedSong,
            sourceManager: embedManager,
            library: fixture.library,
            defaults: fixture.defaults
        )
        XCTAssertEqual(embedOutcome, .localOnlyFallback(MetadataWriteFailurePolicy.localSaveNotice))
        let embedAttempts = await embedConnector.embeddedWriteCount
        let sidecarAttempts = await embedConnector.writeFileCount
        XCTAssertEqual(embedAttempts, 1)
        XCTAssertEqual(sidecarAttempts, 1)
        XCTAssertTrue(
            SourceWriteRefusalMemory.recentlyRefused(among: [embedRefuseSource.id], defaults: fixture.defaults)
                .contains(embedRefuseSource.id)
        )

        // Locally protected read-only source must NOT pollute 30-day SourceWriteRefusalMemory.
        let localROSource = MusicSource(id: "scrape-local-ro-\(UUID().uuidString)", name: "Local RO", type: .webdav, host: "dav.invalid", readOnlyMode: true)
        let localROSong = sampleSong(sourceID: localROSource.id)
        fixture.library.addSongs([localROSong])
        let localROConnector = Wave4RecordingConnector(sourceID: localROSource.id)
        let localROManager = SourceManager(sourcesProvider: { [localROSource] }, connectorFactory: { _ in localROConnector })
        let localROOutcome = await ScrapeWritebackCenter.writeFileMetadata(
            coverData: Data([0xFF, 0xD8, 0xFF, 0xD9]),
            selectedTags: [],
            tagTarget: LyricsWriteback.EditTarget(localROSong),
            for: localROSong,
            sourceManager: localROManager,
            library: fixture.library,
            defaults: fixture.defaults
        )
        XCTAssertEqual(localROOutcome, .localOnlyFallback(MetadataWriteFailurePolicy.localSaveNotice))
        XCTAssertTrue(
            SourceWriteRefusalMemory.recentlyRefused(among: [localROSource.id], defaults: fixture.defaults).isEmpty,
            "Turning on local Read-Only Mode must not record a stale 30-day remote refusal"
        )
    }

    func testRefusedEmbeddedPictureIsKeptOnlyWhenItIsTheSongsCover() {
        let cover = Data([0x89, 0x50, 0x4E, 0x47])
        let denied = KeptEmbeddedPicture(
            error: SourceFileMutationError.permissionDenied, stagedPictures: ["pic-1": cover], shownPictureID: "pic-1"
        )
        XCTAssertEqual(denied?.cover, cover)
        XCTAssertEqual(denied?.notice, MetadataWriteFailurePolicy.localSaveNotice)

        let readOnly = KeptEmbeddedPicture(
            error: SourceFileMutationError.readOnly, stagedPictures: ["pic-1": cover], shownPictureID: "pic-1"
        )
        XCTAssertEqual(readOnly?.cover, cover)
        XCTAssertEqual(readOnly?.notice, String(localized: "save_location_tags_read_only_source"))

        let backCover = KeptEmbeddedPicture(
            error: SourceFileMutationError.permissionDenied, stagedPictures: ["back": cover], shownPictureID: "front"
        )
        XCTAssertNil(backCover, "A replaced back cover must not become the song's cover")
        let both = KeptEmbeddedPicture(
            error: SourceFileMutationError.permissionDenied,
            stagedPictures: ["front": cover, "back": Data([1])], shownPictureID: "front"
        )
        XCTAssertNil(both, "Primuse has no place for the second picture, so the editor says that nothing was written")

        let transient = KeptEmbeddedPicture(
            error: URLError(.timedOut), stagedPictures: ["pic-1": cover], shownPictureID: "pic-1"
        )
        XCTAssertNil(transient, "Transient network failures must not silently fall back as permission refusal")
    }

    // MARK: - 4. Per-Source Read-Only Protection Mode End-to-End

    @MainActor
    func testMusicSourceReadOnlyCodableBackwardCompatibilityAndCentralEnforcement() async throws {
        // Legacy JSON without the switch decodes as off; an explicit choice round-trips.
        var encoded = MusicSource(id: "ro-codable", name: "My WebDAV", type: .webdav, host: "dav.invalid")
        let legacyData = try JSONEncoder().encode(encoded)
        var legacyDict = try XCTUnwrap(JSONSerialization.jsonObject(with: legacyData) as? [String: Any])
        legacyDict.removeValue(forKey: "readOnlyMode")
        let strippedData = try JSONSerialization.data(withJSONObject: legacyDict)
        let decodedLegacy = try JSONDecoder().decode(MusicSource.self, from: strippedData)
        XCTAssertFalse(decodedLegacy.isReadOnly)

        encoded.isReadOnly = true
        let roundTripped = try JSONDecoder().decode(MusicSource.self, from: try JSONEncoder().encode(encoded))
        XCTAssertTrue(roundTripped.isReadOnly)

        // End-to-end enforcement across all remote mutation gates with ZERO connector calls.
        let fixture = try await makeLibraryFixture()
        defer { fixture.cleanup() }
        let roSource = MusicSource(id: "ro-full-\(UUID().uuidString)", name: "Protected NAS", type: .webdav, host: "dav.invalid", readOnlyMode: true)
        let roServer = MusicSource(id: "ro-jf-\(UUID().uuidString)", name: "Protected Jellyfin", type: .jellyfin, host: "jf.invalid", readOnlyMode: true)
        fixture.sourcesStore.add(roSource)
        fixture.sourcesStore.add(roServer)

        let song = sampleSong(sourceID: roSource.id)
        let serverSong = sampleSong(filePath: "item-99", sourceID: roServer.id)
        fixture.library.addSongs([song, serverSong])

        let connector = Wave4RecordingConnector(sourceID: roSource.id)
        let serverConnector = Wave4RecordingConnector(sourceID: roServer.id)
        let manager = SourceManager(
            sourcesProvider: { [roSource, roServer] },
            connectorFactory: { src in src.id == roServer.id ? serverConnector : connector }
        )

        // Tag writeback saves local-only without touching connector.
        var edited = song
        edited.title = "Local Title"
        let tagReport = try await manager.writeTagMetadata(original: song, updated: edited, coverData: nil)
        XCTAssertEqual(tagReport.mode, .localOnly)
        XCTAssertFalse(tagReport.remoteMutationOccurred)
        XCTAssertFalse(tagReport.embeddedWriteFailed)

        // Sidecar / embedded / media server capabilities all report false and block writes.
        let supportsSidecar = await manager.supportsSidecarWriting(for: song)
        let supportsEmbedded = await manager.supportsEmbeddedTagWrite(for: song)
        let supportsServer = await manager.supportsMediaServerWriteback(for: serverSong)
        let canRename = await manager.canRenameSongFile(song)
        XCTAssertFalse(supportsSidecar)
        XCTAssertFalse(supportsEmbedded)
        XCTAssertFalse(supportsServer)
        XCTAssertFalse(canRename)

        do {
            _ = try await manager.sidecarWriteConnector(for: song)
            XCTFail("sidecarWriteConnector must throw readOnly")
        } catch SourceFileMutationError.readOnly {}

        do {
            _ = try await manager.writeEmbeddedComment(.set("Note"), for: song)
            XCTFail("writeEmbeddedComment must throw readOnly")
        } catch SourceFileMutationError.readOnly {}

        do {
            _ = try await manager.writeEmbeddedPictures(["p1": Data([1])], for: song)
            XCTFail("writeEmbeddedPictures must throw readOnly")
        } catch SourceFileMutationError.readOnly {}

        let serverWrite = await manager.writeScrapedMetadataToMediaServer(
            original: serverSong, updated: serverSong, coverData: Data([1]), lyricsLines: nil
        )
        XCTAssertFalse(serverWrite.unsupported.isEmpty)

        // File deletion & rename blocked.
        let singleDelete = await manager.deleteSourceFiles(for: song)
        XCTAssertEqual(singleDelete.refusalScope, .source)
        XCTAssertEqual(singleDelete.failedPaths.first?.reason, .readOnly)

        do {
            _ = try await manager.renameSongFile(song, stem: "NewName")
            XCTFail("renameSongFile must throw readOnly")
        } catch SourceFileMutationError.readOnly {}

        // Folder rename/move/delete blocked.
        let scanService = ScanService()
        let folderOps = SourceFolderOperations(
            sourceManager: manager,
            scanService: scanService,
            library: fixture.library,
            sourcesStore: fixture.sourcesStore,
            player: fixture.player
        )
        do {
            _ = try await folderOps.rename(folder: "/Music/Album", in: roSource, to: "Album2")
            XCTFail("folder rename must throw readOnly")
        } catch SourceFileMutationError.readOnly {}
        do {
            _ = try await folderOps.move(folder: "/Music/Album", in: roSource, into: "/Archive")
            XCTFail("folder move must throw readOnly")
        } catch SourceFileMutationError.readOnly {}
        do {
            _ = try await folderOps.delete(folder: "/Music/Album", in: roSource)
            XCTFail("folder delete must throw readOnly")
        } catch SourceFileMutationError.readOnly {}

        // Lyrics target resolution resolves to localOnly without probing connector.
        let lyricsTarget = await LyricsWriteback.resolveTarget(
            for: song, sourceManager: manager, sourcesStore: fixture.sourcesStore, respectsCachedVersion: false
        )
        XCTAssertTrue(lyricsTarget.mode.isLocalStructuredOnly)

        // Verify ZERO mutation calls reached either connector.
        let totalFileMutations = await connector.totalMutationCalls
        let totalServerMutations = await serverConnector.totalMutationCalls
        XCTAssertEqual(totalFileMutations, 0)
        XCTAssertEqual(totalServerMutations, 0)
    }
}
