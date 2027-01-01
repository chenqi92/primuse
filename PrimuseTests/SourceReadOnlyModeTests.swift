import CloudKit
import Foundation
import os
import PrimuseKit
import XCTest
@testable import Primuse

/// 「只读模式」和拒绝写入：开关不会被别的设备悄悄关掉；一个共享文件夹拒绝，别的照写照删；
/// 没写成的改动放着等，不丢。
@MainActor
final class SourceReadOnlyModeTests: XCTestCase {
    // MARK: - 开关跟着源同步

    func testReadOnlyModeSurvivesAnEditFromAnOlderVersion() throws {
        let store = SourcesStore(storageDirectoryURL: try makeDirectory())
        let id = "nas-\(UUID().uuidString)"
        store.add(MusicSource(id: id, name: "Harbour NAS", type: .webdav, readOnlyMode: true))
        let local = try XCTUnwrap(store.source(id: id))

        // An older version does not know the switch, so its copy of the source comes back without it.
        var older = local
        older.readOnlyMode = nil
        XCTAssertFalse(store.remoteUpsertWouldChangeSources(older))
        older.name = "Renamed elsewhere"
        older.modifiedAt = local.modifiedAt.addingTimeInterval(60)
        store.upsertFromRemote(older)
        XCTAssertEqual(store.source(id: id)?.name, "Renamed elsewhere")
        XCTAssertEqual(store.source(id: id)?.isReadOnly, true)

        // Switched off on a device that knows it: that is a choice.
        var switchedOff = try XCTUnwrap(store.source(id: id))
        switchedOff.readOnlyMode = false
        switchedOff.modifiedAt = older.modifiedAt.addingTimeInterval(60)
        XCTAssertTrue(store.remoteUpsertWouldChangeSources(switchedOff))
        store.upsertFromRemote(switchedOff)
        XCTAssertEqual(store.source(id: id)?.isReadOnly, false)
    }

    func testReadOnlyModeSurvivesDeletionByAnOlderVersion() throws {
        let store = SourcesStore(storageDirectoryURL: try makeDirectory())
        let id = "nas-\(UUID().uuidString)"
        store.add(MusicSource(id: id, name: "Harbour NAS", type: .webdav, readOnlyMode: true))
        var deleted = try XCTUnwrap(store.source(id: id))
        deleted.readOnlyMode = nil
        deleted.isDeleted = true
        deleted.modifiedAt = deleted.modifiedAt.addingTimeInterval(60)
        deleted.deletedAt = deleted.modifiedAt
        store.upsertFromRemote(deleted)
        let tombstone = try XCTUnwrap(store.source(id: id))
        XCTAssertTrue(tombstone.isDeleted)
        XCTAssertTrue(tombstone.isReadOnly, "Restoring the source must not quietly make it writable")
    }

    func testReadOnlyModeSurvivesALibrarySnapshotFromAnOlderVersion() throws {
        let root = try makeDirectory()
        let id = "nas-\(UUID().uuidString)"
        let store = SourcesStore(storageDirectoryURL: root)
        store.add(MusicSource(id: id, name: "Harbour NAS", type: .webdav, readOnlyMode: true))
        var incoming = try XCTUnwrap(store.source(id: id))
        incoming.readOnlyMode = nil
        incoming.name = "Renamed elsewhere"
        incoming.modifiedAt = incoming.modifiedAt.addingTimeInterval(60)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let record = CKRecord(recordType: "LibrarySnapshot")
        record["sourcesGz"] = (try (encoder.encode([incoming]) as NSData).compressed(using: .zlib)) as CKRecordValue

        XCTAssertTrue(LibrarySnapshotSync(storageDirectoryURL: root).extractSourcesSnapshot(
            record, to: root.appendingPathComponent("sources.json"), fm: .default
        ))
        let restored = SourcesStore(storageDirectoryURL: root)
        XCTAssertEqual(restored.source(id: id)?.name, "Renamed elsewhere")
        XCTAssertEqual(restored.source(id: id)?.isReadOnly, true)
    }

    // MARK: - 评分、红心写进 album.nfo

    func testOneRefusingSharedFolderDoesNotHoldBackMarksInAnother() async throws {
        let fixture = try await makeFixture()
        let source = MusicSource(id: "nas-\(UUID().uuidString)", name: "Harbour NAS", type: .webdav, host: "nas.invalid")
        fixture.sourcesStore.add(source)
        let locked = song("/Locked/Paper Boats/01.flac", album: "Paper Boats", sourceID: source.id)
        let open = song("/Open/Harbour Lights/01.flac", album: "Harbour Lights", sourceID: source.id)
        fixture.library.addSongs([locked, open])
        _ = await fixture.library.catalogHost?.catchUpWithQueuedWrites()
        for song in [locked, open] { fixture.library.toggleLiked(songID: song.id) }

        let connector = SharedFolderConnector(sourceID: source.id) {
            $0.hasPrefix("/Locked/") ? SourceFileMutationError.permissionDenied : nil
        }
        let service = marksService(fixture, source: source, connector: connector)
        service.markDirtyForTesting(songIDs: [locked.id, open.id])
        let retries = await service.flush()
        XCTAssertFalse(retries)
        XCTAssertEqual(service.heldCount, 1)
        var writes = await connector.fileWrites
        XCTAssertEqual(Set(writes), ["/Locked/Paper Boats/album.nfo", "/Open/Harbour Lights/album.nfo"])

        // Later likes in the open folder still go straight to its file.
        service.markDirtyForTesting(songIDs: [locked.id, open.id])
        _ = await service.flush()
        writes = await connector.fileWrites
        XCTAssertEqual(writes.filter { $0.hasPrefix("/Locked/") }.count, 1)
    }

    func testAnExpiredSignInCostsOneTryAndTheMarksWait() async throws {
        let fixture = try await makeFixture()
        let source = MusicSource(id: "dav-\(UUID().uuidString)", name: "Harbour NAS", type: .webdav, host: "nas.invalid")
        fixture.sourcesStore.add(source)
        let songs = [
            song("/Music/Paper Boats/01.flac", album: "Paper Boats", sourceID: source.id),
            song("/Archive/Harbour Lights/01.flac", album: "Harbour Lights", sourceID: source.id),
        ]
        fixture.library.addSongs(songs)
        _ = await fixture.library.catalogHost?.catchUpWithQueuedWrites()
        for song in songs { fixture.library.toggleLiked(songID: song.id) }

        let connector = SharedFolderConnector(sourceID: source.id) { _ in SourceError.authenticationFailed }
        let service = marksService(fixture, source: source, connector: connector)
        service.markDirtyForTesting(songIDs: Set(songs.map(\.id)))
        let retries = await service.flush()
        XCTAssertFalse(retries)
        XCTAssertEqual(service.heldCount, 2)
        let writes = await connector.fileWrites
        XCTAssertEqual(writes.count, 1)
        XCTAssertTrue(
            SourceWriteRefusalMemory.recentlyRefused(among: [source.id], defaults: fixture.defaults).isEmpty,
            "Signing in again is not a missing write permission"
        )

        // A scan went through, so the source is signed in again.
        service.sourceScanSucceeded(sourceID: source.id)
        XCTAssertEqual(service.heldCount, 0)
        XCTAssertEqual(service.pendingDirtyCount, 2)
    }

    func testHeldFolderMarksComeBackOnlyForFoldersThatMayTakeWrites() {
        var held = HeldFolderMarks()
        let locked = TagWritebackFolderKey.key(sourceID: "nas", filePath: "/Locked/Paper Boats/01.flac")
        let open = TagWritebackFolderKey.key(sourceID: "nas", filePath: "/Open/Harbour Lights/01.flac")
        held.hold(songIDs: ["a"], albumID: "album-a", folder: locked, sourceID: "nas")
        held.hold(songIDs: ["b"], albumID: nil, folder: open, sourceID: "nas")
        held.noteRefusal(locked)
        XCTAssertEqual(held.count, 3)

        let whileReadOnly = held.release(readOnly: { $0 == "nas" })
        XCTAssertTrue(whileReadOnly.songIDs.isEmpty)
        let first = held.release(readOnly: { _ in false })
        XCTAssertEqual(first.songIDs, ["b"])
        XCTAssertTrue(first.albumIDs.isEmpty)
        XCTAssertEqual(held.songIDs, ["a"])
        XCTAssertFalse(held.isRefused(locked, now: Date().addingTimeInterval(PendingTagWritebackSchedule.refusedInterval + 1)))

        held.forgetRefusals(sourceIDs: ["another"])
        XCTAssertTrue(held.isRefused(locked))
        held.forgetRefusals(sourceIDs: ["nas"])
        let second = held.release(readOnly: { _ in false })
        XCTAssertEqual(second.songIDs, ["a"])
        XCTAssertEqual(second.albumIDs, ["album-a"])
        XCTAssertEqual(held.count, 0)
    }

    // MARK: - 没写进文件的修改

    func testWaitingEditsStayInTheListDuringReadOnlyModeAndGoOnAfterwards() async throws {
        let fixture = try await makeFixture()
        let source = MusicSource(
            id: "paused-\(UUID().uuidString)", name: "Harbour NAS", type: .webdav, host: "nas.invalid", readOnlyMode: true
        )
        let current = OSAllocatedUnfairLock(initialState: source)
        let connector = SharedFolderConnector(sourceID: source.id) { _ in nil }
        let manager = SourceManager(
            sourcesProvider: { current.withLock { [$0] } }, connectorFactory: { _ in connector }
        )
        let original = song("/Music/Paper Boats/01.flac", album: "Paper Boats", sourceID: source.id)
        let store = attachStore(fixture, manager: manager, edits: [original])

        let whilePaused = await store.runAutomaticRetry(
            now: Self.recordedAt.addingTimeInterval(48 * 3_600), reachable: [source.id], respectingEnvironment: false
        )
        XCTAssertEqual(whilePaused, 0)
        let byHand = await store.retry(songIDs: [original.id])
        XCTAssertEqual(byHand, 0)
        var tries = await connector.tagWrites
        XCTAssertTrue(tries.isEmpty)
        let entry = try XCTUnwrap(store.entries.first { $0.songID == original.id })
        XCTAssertEqual(entry.reason, SourceFileMutationError.readOnly.localizedDescription)

        current.withLock { $0.readOnlyMode = false }
        let resumed = await store.runAutomaticRetry(
            now: Self.recordedAt.addingTimeInterval(49 * 3_600), reachable: [source.id], respectingEnvironment: false
        )
        XCTAssertEqual(resumed, 1)
        tries = await connector.tagWrites
        XCTAssertEqual(tries, [original.filePath])
        XCTAssertFalse(store.entries.contains { $0.songID == original.id })
    }

    func testAutomaticRetryTriesEverySharedFolderOnce() async throws {
        let fixture = try await makeFixture()
        let source = MusicSource(id: "folders-\(UUID().uuidString)", name: "Harbour NAS", type: .webdav, host: "nas.invalid")
        let connector = SharedFolderConnector(sourceID: source.id) {
            $0.hasPrefix("/Locked/") ? EmbeddedMetadataCoordinatedWritebackError.accessDenied(
                source: "webdav", stage: .replace, reason: .permissionDenied
            ) : nil
        }
        let manager = SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in connector })
        let locked = (1...3).map { song("/Locked/Paper Boats/0\($0).flac", album: "Paper Boats", sourceID: source.id) }
        let open = (1...3).map { song("/Open/Harbour Lights/0\($0).flac", album: "Harbour Lights", sourceID: source.id) }
        let store = attachStore(fixture, manager: manager, edits: locked + open)

        let written = await store.runAutomaticRetry(
            now: Self.recordedAt.addingTimeInterval(20 * 60), reachable: [], respectingEnvironment: false
        )
        XCTAssertEqual(written, 3)
        let tries = await connector.tagWrites
        XCTAssertEqual(tries.filter { $0.hasPrefix("/Locked/") }.count, 1)
        XCTAssertEqual(tries.filter { $0.hasPrefix("/Open/") }.count, 3)
        let left = store.entries.filter { $0.sourceID == source.id }
        XCTAssertEqual(Set(left.map(\.songID)), Set(locked.map(\.id)))
        XCTAssertTrue(left.allSatisfy(\.refused))
    }

    // MARK: - 删除源文件

    func testDeletionGoesOnInOtherFoldersAfterOneIsReadOnly() async throws {
        for batchSize in [1, 10] {
            let source = MusicSource(id: "del-\(UUID().uuidString)", name: "Harbour NAS", type: .webdav, host: "nas.invalid")
            let connector = SharedFolderConnector(sourceID: source.id, deleteBatchSize: batchSize) {
                $0.hasPrefix("/Locked/") ? SourceFileMutationError.readOnly : nil
            }
            let manager = SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in connector })
            let locked = (1...3).map { song("/Locked/Paper Boats/0\($0).flac", album: "Paper Boats", sourceID: source.id) }
            let open = (1...2).map { song("/Open/Harbour Lights/0\($0).flac", album: "Harbour Lights", sourceID: source.id) }

            let outcomes = await manager.deleteSourceFiles(for: locked + open, deleteSidecarsForSongIDs: []) { _ in }
            XCTAssertEqual(outcomes.map(\.song.id), (locked + open).map(\.id))
            XCTAssertTrue(outcomes.prefix(3).allSatisfy { $0.result.hasFailures && $0.result.refusalScope == .folder })
            XCTAssertTrue(outcomes.suffix(2).allSatisfy(\.result.shouldRemoveLibraryRecord), "batch size \(batchSize)")
            let tries = await connector.deletions
            XCTAssertEqual(tries.filter { $0.hasPrefix("/Locked/") }.count, 1, "batch size \(batchSize)")
        }
    }

    func testFTPDeleteRefusalKeepsTheRecordingAndDoesNotTryItsSidecars() async {
        let track = song("/Music/Track.flac", album: "Album", sourceID: "ftp")
        for code in [550, 553] {
            let refused = SharedFolderConnector(sourceID: track.sourceID) { path in
                let reply = FTPClientError.replyFailure(command: "DELE", code: code, message: "Access denied: \(path)")
                return FTPSource.deletionError(for: reply, path: path)
            }
            let result = await SourceManager.performSourceFileDeletion(for: track, connector: refused, deleteSidecars: true)
            XCTAssertFalse(result.shouldRemoveLibraryRecord)
            XCTAssertTrue(result.hasFailures)
            XCTAssertNil(result.refusalScope)
            XCTAssertFalse(result.failedPaths.contains { $0.message.contains(track.filePath) })
            let attempted = await refused.deletions
            XCTAssertEqual(attempted, [track.filePath])
        }
    }

    func testFTPDeleteStillSucceedsWhenGuessedSidecarsAreAbsent() async {
        let track = song("/Music/Track.flac", album: "Album", sourceID: "ftp")
        let audioPath = track.filePath
        let connector = SharedFolderConnector(sourceID: track.sourceID) { path in
            if path == audioPath { return nil }
            let response = FTPClientError.replyFailure(command: "DELE", code: 550, message: "Unavailable")
            return FTPSource.deletionError(for: response, path: path)
        }
        let result = await SourceManager.performSourceFileDeletion(for: track, connector: connector, deleteSidecars: true)
        XCTAssertTrue(result.shouldRemoveLibraryRecord)
        XCTAssertTrue(result.sidecarWarnings.isEmpty)
        XCTAssertTrue(result.failedPaths.isEmpty)
        let attempted = await connector.deletions
        XCTAssertGreaterThan(attempted.count, 1)
    }

    func testOneProtectedFileOrAnExpiredSignInDuringDeletion() async throws {
        let source = MusicSource(id: "del-\(UUID().uuidString)", name: "Harbour NAS", type: .webdav, host: "nas.invalid")
        let songs = (1...4).map { song("/Music/Paper Boats/0\($0).flac", album: "Paper Boats", sourceID: source.id) }

        // One file without permission says nothing about the others.
        let oneFile = SharedFolderConnector(sourceID: source.id) {
            $0.hasSuffix("/01.flac") ? SourceFileMutationError.permissionDenied : nil
        }
        var manager = SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in oneFile })
        var outcomes = await manager.deleteSourceFiles(for: songs, deleteSidecarsForSongIDs: []) { _ in }
        XCTAssertEqual(outcomes.map(\.result.shouldRemoveLibraryRecord), [false, true, true, true])
        XCTAssertNil(outcomes.first?.result.refusalScope)

        // Without a valid sign-in every song would be answered the same way.
        let signedOut = SharedFolderConnector(sourceID: source.id) { _ in SourceError.authenticationFailed }
        manager = SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in signedOut })
        outcomes = await manager.deleteSourceFiles(for: songs, deleteSidecarsForSongIDs: []) { _ in }
        XCTAssertTrue(outcomes.allSatisfy { $0.result.hasFailures && $0.result.refusalScope == .source })
        let tries = await signedOut.deletions
        XCTAssertEqual(tries.count, 1)
    }

    func testDeletionRefusalScopes() {
        XCTAssertEqual(SourceDeletionRefusals.scope(of: CloudDriveError.permissionDenied(.fileWrite)), .source)
        XCTAssertEqual(SourceDeletionRefusals.scope(of: CloudDriveError.tokenExpired), .source)
        XCTAssertEqual(SourceDeletionRefusals.scope(of: SourceFileMutationError.readOnly), .folder)
        XCTAssertEqual(SourceDeletionRefusals.scope(of: POSIXError(.EROFS)), .folder)
        let wrapped = NSError(domain: "Harbour", code: 1, userInfo: [NSUnderlyingErrorKey: POSIXError(.EROFS)])
        XCTAssertEqual(SourceDeletionRefusals.scope(of: wrapped), .folder)
        XCTAssertNil(SourceDeletionRefusals.scope(of: SourceFileMutationError.permissionDenied))
        XCTAssertNil(SourceDeletionRefusals.scope(of: URLError(.timedOut)))
        XCTAssertNil(SourceDeletionRefusals.scope(of: CancellationError()))
        // Jellyfin grants deletion per library; Plex switches it for the whole server.
        XCTAssertNil(SourceDeletionRefusals.scope(of: MusicServerDeletionError.notPermitted(.jellyfin)))
        XCTAssertEqual(SourceDeletionRefusals.scope(of: MusicServerDeletionError.notPermitted(.plex)), .source)

        // A folder where a file was deleted takes deletions; a later refusal there is that file's own.
        var refusals = SourceDeletionRefusals()
        let songs = (1...3).map { song("/Music/Paper Boats/0\($0).flac", album: "Paper Boats", sourceID: "nas") }
        var deleted = SongFileDeletionResult()
        deleted.deletedPaths.append(songs[0].filePath)
        deleted.audioStatus = .deleted
        refusals.note(deleted, for: songs[0])
        XCTAssertFalse(refusals.note(SourceFileMutationError.readOnly, for: [songs[1]]))
        XCTAssertNil(refusals.outcome(for: songs[2]))
    }

    // MARK: - Helpers

    private static let recordedAt = Date(timeIntervalSince1970: 1_700_000_000)

    private struct Fixture {
        let directory: URL
        let defaults: UserDefaults
        let library: MusicLibrary
        let sourcesStore: SourcesStore
        let player: AudioPlayerService
    }

    private func makeDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("SourceReadOnlyMode-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func makeFixture() async throws -> Fixture {
        let directory = try makeDirectory()
        let suite = "SourceReadOnlyMode-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let library = MusicLibrary(
            storageDirectory: directory.appendingPathComponent("library"), deferredMaintenanceAllowed: { false }
        )
        await library.whenReady()
        return Fixture(
            directory: directory, defaults: defaults, library: library,
            sourcesStore: SourcesStore(storageDirectoryURL: directory.appendingPathComponent("sources")),
            player: AudioPlayerService(
                library: library,
                playbackSettings: PlaybackSettingsStore(defaults: defaults),
                playbackSessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json")),
                activateAudioSession: { _ in XCTFail("These tests must not start playback") }
            )
        )
    }

    private func song(_ path: String, album: String, sourceID: String) -> Song {
        Song(
            id: UUID().uuidString, title: "Track", albumID: "album-\(album)", albumTitle: album, artistName: "Nora Sample",
            duration: 210, fileFormat: .flac, filePath: path, sourceID: sourceID
        )
    }

    private func marksService(
        _ fixture: Fixture, source: MusicSource, connector: SharedFolderConnector
    ) -> LibraryFolderMarksService {
        LibraryFolderMarksService(
            library: fixture.library,
            sourceManager: SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in connector }),
            sourcesStore: fixture.sourcesStore,
            defaults: fixture.defaults,
            signaturesURL: fixture.directory.appendingPathComponent("signatures.json")
        )
    }

    /// 这些歌的标题都改过、还没写进文件，记在共享的补写清单里（写回走的就是它）。
    private func attachStore(_ fixture: Fixture, manager: SourceManager, edits originals: [Song]) -> PendingTagWritebackStore {
        let store = PendingTagWritebackStore.shared
        let previous = store.context
        store.attach(library: fixture.library, sourceManager: manager, player: fixture.player)
        let ids = Set(originals.map(\.id))
        addTeardownBlock { @MainActor in
            store.remove(songIDs: ids)
            store.context = previous
        }
        fixture.library.addSongs(originals.map { original in
            var edited = original
            edited.title = "Edited"
            return edited
        })
        for original in originals {
            store.record(.init(
                songID: original.id, title: "Edited", artist: original.artistName, sourceID: original.sourceID,
                filePath: original.filePath, reason: "Timeout", canRetry: true, refused: false, missedWrite: true,
                original: original
            ), at: Self.recordedAt)
        }
        return store
    }
}

/// 按路径决定拒不拒绝的音乐源，记下每一次尝试。
private actor SharedFolderConnector: MusicSourceConnector {
    let sourceID: String
    nonisolated let supportsSidecarWriting = true
    nonisolated let preferredDeleteBatchSize: Int
    private let refusal: @Sendable (String) -> (any Error)?
    private(set) var fileWrites: [String] = []
    private(set) var tagWrites: [String] = []
    /// 一首一首删的那些；一次请求删一批的不算。
    private(set) var deletions: [String] = []

    init(sourceID: String, deleteBatchSize: Int = 1, refusal: @escaping @Sendable (String) -> (any Error)?) {
        self.sourceID = sourceID
        self.preferredDeleteBatchSize = deleteBatchSize
        self.refusal = refusal
    }

    func connect() async throws {}
    func disconnect() async {}
    func listFiles(at path: String) async throws -> [RemoteFileItem] { [] }
    func localURL(for path: String) async throws -> URL { throw SourceError.fileNotFound(path) }
    func streamData(for path: String) async throws -> AsyncThrowingStream<Data, Error> { .init { $0.finish() } }
    func scanAudioFiles(from path: String) async throws -> AsyncThrowingStream<RemoteFileItem, Error> { .init { $0.finish() } }

    func writeFile(data: Data, to path: String) async throws {
        fileWrites.append(path)
        if let error = refusal(path) { throw error }
    }

    func verifySidecarWrite(data: Data, at path: String) async throws {}

    func writeEmbeddedMetadata(
        original: Song, updated: Song, coverData: Data?, lyrics: EmbeddedLyricsEdit, writesTextTags: Bool
    ) async throws -> EmbeddedMetadataWritebackResult {
        tagWrites.append(original.filePath)
        if let error = refusal(original.filePath) { throw error }
        return EmbeddedMetadataWritebackResult(
            fileSize: updated.fileSize, modifiedDate: Date(), revision: "rev", fileSHA256: "",
            verification: EmbeddedMetadataVerification(
                title: updated.title, artist: updated.artistName, albumTitle: updated.albumTitle, genre: updated.genre,
                year: updated.year, trackNumber: updated.trackNumber, discNumber: updated.discNumber, coverData: nil
            ),
            filePath: updated.filePath
        )
    }

    func deleteFile(at path: String) async throws {
        deletions.append(path)
        if let error = refusal(path) { throw error }
    }

    func deleteFiles(at paths: [String]) async throws {
        if let error = paths.lazy.compactMap(refusal).first { throw error }
    }
}
