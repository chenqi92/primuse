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

    /// 服务器只说「没有这个文件」，上级文件夹也不在（盘没挂上）或者问不出来的，都先留着。每首歌只问一次，旁边的歌词、封面不问。
    func testASongIsKeptWhenItsWholeFolderIsMissing() async throws {
        let source = MusicSource(id: "del-\(UUID().uuidString)", name: "Harbour NAS", type: .webdav, host: "nas.invalid")
        let connector = SharedFolderConnector(sourceID: source.id, folderProblem: {
            $0.hasPrefix("/Unmounted/") ? SourceError.pathNotFound($0) : $0.hasPrefix("/Silent/") ? URLError(.timedOut) : nil
        }) { SourceError.fileNotFound($0) }
        let manager = SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in connector })
        let songs = ["/Open", "/Unmounted", "/Silent"].map { song("\($0)/Paper Boats/01.flac", album: "Paper Boats", sourceID: source.id) }

        let outcomes = await manager.deleteSourceFiles(for: songs, deleteSidecarsForSongIDs: Set(songs.map(\.id))) { _ in }
        XCTAssertEqual(outcomes.map(\.result.audioStatus), [.alreadyMissing, .failed, .failed])
        XCTAssertEqual(outcomes.map(\.result.shouldRemoveLibraryRecord), [true, false, false])
        XCTAssertEqual(outcomes.map { $0.result.failedPaths.first?.reason }, [nil, .unavailable, .unavailable])
        let asked = await connector.askedFolders, tries = await connector.deletions
        XCTAssertEqual(asked, songs.map(\.filePath))
        XCTAssertEqual(tries, songs.map(\.filePath), "no lyrics or cover is touched unless the song's own file was deleted")
    }

    func testKeepSharedSidecarsWhenCaseDiffersAndOnlyOneRecordingIsDeleted() async {
        let source = MusicSource(id: "case-\(UUID().uuidString)", name: "Bookshelf", type: .webdav, host: "storage.invalid")
        let selected = song("/A/Track.flac", album: "A", sourceID: source.id)
        let retained = song("/A/track.mp3", album: "A", sourceID: source.id)
        let elsewhere = song("/A/track.mp3", album: "A", sourceID: source.id + "-other")
        let another = song("/A/Tracks.mp3", album: "A", sourceID: source.id)
        var withCover = song("/A/track-cover.mp3", album: "A", sourceID: source.id)
        withCover.coverArtFileName = "/A/track-cover.JPG"
        XCTAssertTrue(SourceManager.sidecarDeletionSongIDs(deleting: [selected], retaining: [withCover]).isEmpty)
        let originalPaths = SourceManager.sidecarPathsToDelete(for: selected)
        XCTAssertTrue(originalPaths.contains("/A/Track.srt"))
        XCTAssertFalse(originalPaths.contains("/A/track.srt"))
        XCTAssertTrue(SourceManager.sidecarDeletionSongIDs(deleting: [selected], retaining: [retained]).isEmpty)
        XCTAssertEqual(SourceManager.sidecarDeletionSongIDs(deleting: [selected], retaining: [elsewhere, another]), [selected.id])
        for batchSize in [1, 10] {
            let connector = SharedFolderConnector(sourceID: source.id, deleteBatchSize: batchSize) {
                $0 == retained.filePath ? SourceError.fileNotFound($0) : nil
            }
            let manager = SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in connector })
            let outcomes = await manager.deleteSourceFiles(
                for: [selected, retained], deleteSidecarsForSongIDs: [selected.id, retained.id]
            ) { _ in }
            XCTAssertEqual(outcomes.map(\.result.audioStatus), [.deleted, .alreadyMissing])
            let paths = await connector.deletions + connector.batchDeletions.joined()
            XCTAssertEqual(Set(paths), [selected.filePath, retained.filePath])
        }
    }

    /// 旁边的歌词、封面只跟着这一次真的删掉的音频走。本来就没有的歌照旧出库，旁边的文件一个都不碰；
    /// 一首一首删、一次请求删一批、一批出错再逐首确认，都一样。
    func testOnlyADeletionThatReallyHappenedTakesTheLyricsAndCoverWithIt() async throws {
        let source = MusicSource(id: "sidecar-\(UUID().uuidString)", name: "Harbour NAS", type: .webdav, host: "nas.invalid")
        let songs = ["/Gone", "/There", "/Refused"].map { song("\($0)/Paper Boats/01.flac", album: "Paper Boats", sourceID: source.id) }
        let sidecars = songs.map { Set(SourceManager.sidecarPathsToDelete(for: $0)) }
        XCTAssertTrue(sidecars.allSatisfy { $0.count > 1 })
        for batchSize in [1, 10] {
            let connector = SharedFolderConnector(sourceID: source.id, deleteBatchSize: batchSize) {
                $0 == "/Gone/Paper Boats/01.flac" ? SourceError.fileNotFound($0) : $0 == "/Refused/Paper Boats/01.flac" ? SourceFileMutationError.permissionDenied : nil
            }
            let manager = SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in connector })
            let outcomes = await manager.deleteSourceFiles(for: songs, deleteSidecarsForSongIDs: Set(songs.map(\.id))) { _ in }
            XCTAssertEqual(outcomes.map(\.result.audioStatus), [.alreadyMissing, .deleted, .failed], "batch size \(batchSize)")
            XCTAssertEqual(outcomes.map(\.result.shouldRemoveLibraryRecord), [true, true, false], "what leaves the library stays as it was")
            let tries = await Set(connector.deletions)
            XCTAssertTrue(tries.isDisjoint(with: sidecars[0]), "already missing, batch size \(batchSize)")
            XCTAssertTrue(tries.isSuperset(of: sidecars[1]), "deleted, batch size \(batchSize)")
            XCTAssertTrue(tries.isDisjoint(with: sidecars[2]), "refused, batch size \(batchSize)")
        }
        let open = SharedFolderConnector(sourceID: source.id, deleteBatchSize: 10) { _ in nil }
        let manager = SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in open })
        _ = await manager.deleteSourceFiles(for: songs, deleteSidecarsForSongIDs: Set(songs.map(\.id))) { _ in }
        let batched = await open.batchDeletions
        XCTAssertEqual(Set(batched.dropFirst().joined()), sidecars.reduce(into: []) { $0.formUnion($1) }, "a batch that went through cleans up as before")
    }

    /// `a.flac` 和 `a.mp3` 认同一份 `a.lrc`：两个都由这一次删掉才清；有一个没删成、本来就没有，都留着。
    /// 同一个文件在库里有两行时算一个文件。
    func testSharedLyricsWaitForEveryFileThatUsesThem() async throws {
        func tries(_ paths: [String], batchSize: Int, _ refusal: @escaping @Sendable (String) -> (any Error)?) async -> [String] {
            let source = MusicSource(id: "shared-\(UUID().uuidString)", name: "Harbour NAS", type: .webdav, host: "nas.invalid")
            let connector = SharedFolderConnector(sourceID: source.id, deleteBatchSize: batchSize, refusal: refusal)
            let manager = SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in connector })
            let songs = paths.map { song($0, album: "Paper Boats", sourceID: source.id) }
            _ = await manager.deleteSourceFiles(for: songs, deleteSidecarsForSongIDs: Set(songs.map(\.id))) { _ in }
            return await connector.deletions + connector.batchDeletions.joined()
        }
        let pair = ["/Album/a.flac", "/Album/a.mp3"], lyrics = "/Album/a.lrc"
        for batchSize in [1, 10] {
            let both = await tries(pair, batchSize: batchSize) { _ in nil }
            XCTAssertTrue(both.contains(lyrics), "both files were deleted, batch size \(batchSize)")
            for other in [SourceError.fileNotFound(pair[1]), SourceFileMutationError.permissionDenied, URLError(.timedOut)] as [any Error & Sendable] {
                for paths in [pair, pair.reversed()] {
                    let partial = await tries(paths, batchSize: batchSize) { $0 == "/Album/a.mp3" ? other : nil }
                    XCTAssertFalse(partial.contains(lyrics), "\(other), batch size \(batchSize)")
                }
            }
        }
        let sameFileTwice = await tries(["/Album/a.flac", "/Album/a.flac"], batchSize: 1) { _ in nil }
        XCTAssertTrue(sameFileTwice.contains(lyrics))
    }

    /// 只读的源连旁边的歌词、封面也不碰，哪怕别处以为音频已经删掉了。
    func testAReadOnlySourceKeepsItsLyricsAndCovers() async {
        var locked = MusicSource(id: "locked-\(UUID().uuidString)", name: "Harbour NAS", type: .webdav, host: "nas.invalid")
        locked.isReadOnly = true
        let source = locked, connector = SharedFolderConnector(sourceID: locked.id) { _ in nil }
        let manager = SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in connector })
        await manager.deleteSidecars(for: [song("/Album/a.flac", album: "Paper Boats", sourceID: source.id)], retaining: [])
        let tries = await connector.deletions
        XCTAssertEqual(tries, [])
    }

    /// 删除由一条线路答「没有这个文件」后，手机换了网络、该走另一条线路了：上级文件夹还得问刚才那一台。
    /// 换一台问，那边有这个文件夹就会把这首歌当成已经删了。
    func testARouteChangeMidDeletionDoesNotLetAnotherServerVouchForTheFolder() async throws {
        let onUnmountedDisk = { @Sendable (path: String) -> (any Error)? in SourceError.pathNotFound(path) }
        let dropped = { @Sendable (_: String) -> (any Error)? in URLError(.networkConnectionLost) }
        let gone = { @Sendable (path: String) -> (any Error)? in SourceError.fileNotFound(path) }
        let cases: [(home: @Sendable (String) -> (any Error)?, away: @Sendable (String) -> (any Error)?, expected: SourceAudioDeletionStatus)] = [
            (onUnmountedDisk, { _ in nil }, .failed), (dropped, { _ in nil }, .failed), ({ _ in nil }, onUnmountedDisk, .alreadyMissing)
        ]
        for (index, item) in cases.enumerated() {
            let id = "route-\(UUID().uuidString)", runtime = SourceConnectionRuntime()
            await runtime.observeNetworkPath(prefersLocalNetwork: true, pathChanged: false)
            let home = SharedFolderConnector(sourceID: id, folderProblem: item.home, beforeFolderCheck: {
                await runtime.observeNetworkPath(prefersLocalNetwork: false, pathChanged: true)
            }, refusal: gone)
            let away = SharedFolderConnector(sourceID: id, folderProblem: item.away, refusal: gone)
            let router = SourceConnectionRouter(sourceID: id, candidates: [
                .init(kind: .localAddress, endpoint: .init(host: "home.invalid", port: 443, useSsl: true), connector: home),
                .init(kind: .publicAddress, endpoint: .init(host: "away.invalid", port: 443, useSsl: true), connector: away)
            ], runtime: runtime, endpointProbe: { _ in }) { _ in }
            let routed = RoutedMusicSourceConnector(sourceID: id, routing: router, routedSupportsSidecarWriting: true, routedPreferredDeleteBatchSize: 1)
            let track = song("/Album/01.flac", album: "Paper Boats", sourceID: id)
            let result = await SourceManager.performSourceFileDeletion(for: track, connector: routed, deleteSidecars: false)

            XCTAssertEqual(result.audioStatus, item.expected, "case \(index)")
            let homeDeletions = await home.deletions, homeFolders = await home.askedFolders
            let awayDeletions = await away.deletions, awayFolders = await away.askedFolders
            XCTAssertEqual(homeDeletions, [track.filePath], "the deletion is sent once, case \(index)")
            XCTAssertEqual(homeFolders, [track.filePath], "case \(index)")
            XCTAssertEqual(awayDeletions + awayFolders, [], "the other server is never asked, case \(index)")
            // 这次之后才换线路。
            try? await routed.deleteFile(at: "/Album/next.flac")
            let next = await away.deletions
            XCTAssertEqual(next, ["/Album/next.flac"], "case \(index)")
        }
    }

    /// WebDAV 对「文件没了」和「文件夹没了」都答 404，要再看一眼上级文件夹。请求由进程里的假服务器回答。
    func testWebDAVTellsAMissingFolderFromAMissingFile() async throws {
        let fixture = DirectoryQuotaFixture { request in
            let path = request.url!.path
            return path.hasSuffix(".flac") || path.contains("Unmounted") ? (404, [:], Data()) : DirectoryQuotaFixture.listing(request)
        }
        let sourceID = "del-\(UUID().uuidString)"
        let source = WebDAVSource(sourceID: sourceID, host: "nas.invalid", useSsl: true, basePath: "/Music",
                                  username: "reader", password: "fixture", sessionConfiguration: { fixture.configuration() },
                                  quotaRegistry: fixture.registry, directoryTiming: fixture.clock.timing)
        addTeardownBlock { await source.disconnect(); fixture.close() }
        var statuses: [SourceAudioDeletionStatus] = []
        for path in ["/Open/01.flac", "/01.flac", "/Unmounted/01.flac"] {
            let track = song(path, album: "Paper Boats", sourceID: sourceID)
            statuses.append(await SourceManager.performSourceFileDeletion(for: track, connector: source, deleteSidecars: false).audioStatus)
        }
        XCTAssertEqual(statuses, [.alreadyMissing, .alreadyMissing, .failed])
        let asked = fixture.requests.filter { $0.httpMethod == "PROPFIND" }
        XCTAssertTrue(asked.allSatisfy { $0.value(forHTTPHeaderField: "Depth") == "0" }, "the folder is checked, not listed")
        XCTAssertEqual(asked.last?.url?.absoluteString, "https://nas.invalid/Music/Unmounted/")
    }

    private func davReply(_ href: String, type: String = "<D:collection/>", status: String = "<D:status>HTTP/1.1 200 OK</D:status>") -> String {
        "<D:response><D:href>\(href)</D:href><D:propstat><D:prop><D:resourcetype>\(type)</D:resourcetype></D:prop>\(status)</D:propstat></D:response>"
    }

    /// 服务器对 /Album/01.flac 的 DELETE 答 404 以后，按 `answers` 答后面的问题；没列的照常答。返回结果和从 DELETE 起发出的请求。
    /// `from`：哪个地址的回答其实来自别处。
    private func deletionOfMissingSong(
        answers: [String: (Int, String)], from: [String: String] = [:]
    ) async -> (SongFileDeletionResult, [URLRequest]) {
        let fixture = DirectoryQuotaFixture { request in
            if request.httpMethod == "DELETE" { return (404, [:], Data()) }
            let headers = from[request.url!.path].map { ["X-Answered-From": $0] } ?? [:]
            guard let (status, body) = answers[request.url!.path] else { return (207, headers, DirectoryQuotaFixture.listing(request).2) }
            return (status, headers, Data((status == 207 ? "<D:multistatus xmlns:D=\"DAV:\">\(body)</D:multistatus>" : body).utf8))
        }
        let sourceID = "proof-\(UUID().uuidString)"
        let source = WebDAVSource(sourceID: sourceID, host: "nas.invalid", useSsl: true, basePath: "/Music",
                                  username: "reader", password: "fixture", sessionConfiguration: { fixture.configuration() },
                                  quotaRegistry: fixture.registry, directoryTiming: fixture.clock.timing)
        let result = await SourceManager.performSourceFileDeletion(
            for: song("/Album/01.flac", album: "Paper Boats", sourceID: sourceID), connector: source, deleteSidecars: false
        )
        await source.disconnect()
        fixture.close()
        return (result, Array(fixture.requests.drop { $0.httpMethod != "DELETE" }))
    }

    /// 只有服务器明说「这是个文件夹」才算上级文件夹还在。答得含糊、答的是别的、不让看，都先留着这首歌，也不再往下问。
    func testWebDAVOnlyAcceptsAFolderTheServerActuallyDescribes() async {
        let folder = "/Music/Album/"
        let answers: [(name: String, status: Int, body: String, counts: Bool)] = [
            ("a folder", 207, davReply(folder), true),
            ("a file", 207, davReply(folder, type: ""), false),
            ("the type is refused", 207, davReply(folder, status: "<D:status>HTTP/1.1 403 Forbidden</D:status>"), false),
            ("the folder is missing inside a 207", 207, davReply(folder, status: "<D:status>HTTP/1.1 404 Not Found</D:status>"), false),
            ("no status line", 207, davReply(folder, status: ""), false),
            ("an unreadable status line", 207, davReply(folder, status: "<D:status>OK</D:status>"), false),
            ("a bare number for a status line", 207, davReply(folder, status: "<D:status>200</D:status>"), false),
            ("one property cannot be read", 207, davReply(folder).replacingOccurrences(of: "</D:response>", with:
                "<D:propstat><D:prop><D:getetag/></D:prop><D:status>HTTP/1.1 404 Not Found</D:status></D:propstat></D:response>"), true),
            ("a made-up HTTP version", 207, davReply(folder, status: "<D:status>HTTP/abc 200</D:status>"), false),
            ("refused and fine at once", 207, davReply(folder, status: "<D:status>HTTP/1.1 403 Forbidden</D:status><D:status>HTTP/1.1 200 OK</D:status>"), false),
            ("two addresses in one answer", 207, davReply("\(folder)</D:href><D:href>/Music/Other/"), false),
            ("the word collection in the name", 207, davReply(folder, type: "").replacingOccurrences(of: "<D:resourcetype>", with:
                "<D:displayname><D:collection/></D:displayname><D:resourcetype>"), false),
            ("the same path on another port", 207, davReply("https://nas.invalid:5006\(folder)"), false),
            ("two answers about one folder", 207, davReply(folder) + davReply(folder, type: ""), false),
            ("another folder", 207, davReply("/Music/Other/"), false),
            ("nothing", 207, "", false),
            ("the right words under the wrong status", 200, "<D:multistatus xmlns:D=\"DAV:\">\(davReply(folder))</D:multistatus>", false),
            ("a web page", 200, "<html>Welcome</html>", false),
            ("sign in", 401, "", false), ("denied", 403, "", false), ("not allowed", 405, "", false), ("busy", 503, "", false)
        ]
        for answer in answers {
            let (result, requests) = await deletionOfMissingSong(answers: ["/Music/Album": (answer.status, answer.body), "/Music/Album/01.flac": (404, "")])
            XCTAssertEqual(result.audioStatus, answer.counts ? .alreadyMissing : .failed, answer.name)
            XCTAssertNil(result.refusalScope, "one unreadable folder does not stop the rest of the batch: \(answer.name)")
            XCTAssertEqual(requests.compactMap(\.httpMethod), answer.counts ? ["DELETE", "PROPFIND", "PROPFIND"] : ["DELETE", "PROPFIND"], answer.name)
        }
    }

    /// 207 的写法：属性分几组、有的读不出来都正常；状态行、地址、文件夹标记写错、重复或放错地方，都不能拿来当证据。
    /// 列目录沿用原有规则，读到拒绝状态时仍不列出。
    func testFolderProofTakesOnlyAWellFormedAnswerAndListingStaysLenient() throws {
        let folder = try XCTUnwrap(URL(string: "https://nas.invalid/Music/Album/"))
        let href = "<D:href>/Music/Album/</D:href>", type = "<D:resourcetype><D:collection/></D:resourcetype>", name = "<D:displayname>Album</D:displayname>"
        func line(_ text: String) -> String { "<D:status>\(text)</D:status>" }
        func group(_ props: String, _ status: String = "<D:status>HTTP/1.1 200 OK</D:status>") -> String { "<D:propstat><D:prop>\(props)</D:prop>\(status)</D:propstat>" }
        func reply(_ answers: String...) -> Data {
            Data("<D:multistatus xmlns:D=\"DAV:\" xmlns:X=\"urn:other\">\(answers.map { "<D:response>\($0)</D:response>" }.joined())</D:multistatus>".utf8)
        }
        let missing = line("HTTP/1.1 404 Not Found"), denied = line("HTTP/1.1 403 Forbidden"), ok = line("HTTP/1.1 200 OK")
        let proofs: [(String, Data)] = [
            ("one group", reply(href + group(type + name))),
            ("some properties are not there", reply(href + group(type + name) + group("<D:getetag/><D:getcontentlength/>", missing))),
            ("one property is refused, listed first", reply(href + group("<D:getetag/>", denied) + group(type))),
            ("two groups that both worked", reply(href + group(name) + group(type))),
            ("an explanation beside the status", reply(href + group(type, ok + "<D:responsedescription>fine</D:responsedescription>") + "<D:responsedescription>fine</D:responsedescription>")),
            ("another resource type as well", reply(href + group("<D:resourcetype><D:collection/><X:calendar/></D:resourcetype>"))),
            ("the address in CDATA", reply("<D:href><![CDATA[/Music/Album/]]></D:href>" + group(type))),
            ("no reason phrase", reply(href + group(type, line("HTTP/1.1 200")))),
            ("HTTP/2.0", reply(href + group(type, line("HTTP/2.0 200 OK")))), ("HTTP/2", reply(href + group(type, line(" HTTP/2 200 OK\n")))),
            ("the children are listed too", reply(href + group(type), "<D:href>/Music/Album/02.flac</D:href>" + group("<D:resourcetype/>", line("nonsense")))),
            ("no prefixes", Data("<multistatus xmlns=\"DAV:\"><response><href>/Music/Album</href><propstat><prop><resourcetype><collection/></resourcetype></prop><status>HTTP/1.1 200 OK</status></propstat></response></multistatus>".utf8))
        ]
        for (name, body) in proofs { XCTAssertTrue(WebDAVFolderProof.confirms(body, folder: folder), name) }

        let refused: [(name: String, body: Data, lists: Bool)] = [
            ("made-up version", reply(href + group(type, line("HTTP/abc 200"))), true),
            ("a refusal tucked into CDATA", reply(href + group(type, line("HTTP/1.1 <![CDATA[403 ]]>200 OK"))), false),
            ("the same refusal in plain text", reply(href + group(type, line("HTTP/1.1 403 200 OK"))), false),
            ("no version", reply(href + group(type, line("HTTP/ 200 OK"))), true),
            ("signed status", reply(href + group(type, line("HTTP/1.1 +200 OK"))), true),
            ("two statuses, refused then fine", reply(href + group(type, denied + ok)), true),
            ("two statuses, the same", reply(href + group(type, ok + ok)), true),
            ("another group has two statuses", reply(href + group(type) + group("<D:getetag/>", missing + ok)), true),
            ("another group has none", reply(href + group(type) + group("<D:getetag/>", "")), true),
            ("a status outside its group", reply(href + group(type) + ok), true),
            ("two addresses", reply(href + "<D:href>/Music/Other/</D:href>" + group(type)), true),
            ("two addresses, ours last", reply("<D:href>/Music/Other/</D:href>" + href + group(type)), false),
            ("the same address twice", reply(href + href + group(type)), true),
            ("collection under the name", reply(href + group("<D:displayname><D:collection/></D:displayname>")), true),
            ("collection under the name of a file", reply(href + group("<D:resourcetype/><D:displayname><D:collection/></D:displayname>")), true),
            ("collection deeper down", reply(href + group("<D:resourcetype><X:was><D:collection/></X:was></D:resourcetype>")), true),
            ("somebody else's collection", reply(href + group("<D:resourcetype><X:collection/></D:resourcetype>")), true),
            ("the type said twice", reply(href + group(type) + group("<D:resourcetype/>", denied)), true),
            ("success without a type", reply(href + group(name) + group("<D:resourcetype/>", denied)), true),
            ("a code that is not 200", reply(href + group(type, line("HTTP/1.1 204 No Content"))), true),
            ("no address", reply(group(type)), false)
        ]
        for (name, body, lists) in refused {
            XCTAssertFalse(WebDAVFolderProof.confirms(body, folder: folder), name)
            let listed = try? WebDAVMultistatusParser.parse(body).listedEntries(in: "/Album") { $0 == "/Music/Album/" }
            XCTAssertEqual(listed != nil, lists, "listing: \(name)")
        }
        let whole = reply(href + group(type))
        for length in 0..<whole.count { XCTAssertFalse(WebDAVFolderProof.confirms(whole.prefix(length), folder: folder), "cut off after \(length) bytes") }
    }

    /// 回答里写的地址要就是问的那个：协议、主机、端口、路径都一样。反代内部的地址、换过的前缀，列目录照认，这里不认。
    func testFolderProofComparesTheWholeAddress() throws {
        let asked = try XCTUnwrap(URL(string: "https://nas.invalid/proxy/dav/My%20Album/"))
        let same = ["/proxy/dav/My%20Album/", "/proxy/dav/My%20Album", "/proxy/dav/My Album/", "https://nas.invalid/proxy/dav/My%20Album/",
                    "https://nas.invalid:443/proxy/dav/My%20Album/", "HTTPS://NAS.invalid/proxy/dav/My%20Album/"]
        for address in same { XCTAssertTrue(WebDAVFolderProof.isSameAddress(address, as: asked), address) }
        let other = ["http://nas.invalid/proxy/dav/My%20Album/", "https://nas.invalid:5006/proxy/dav/My%20Album/", "https://192.0.2.77/proxy/dav/My%20Album/",
                     "//other.invalid/proxy/dav/My%20Album/", "/dav/My%20Album/", "/proxy/dav/my%20album/", "/proxy/dav/", "/proxy/dav/My%20Album/01.flac",
                     "/proxy%2Fdav/My%20Album/", "/proxy/dav/x/../My%20Album/", "/proxy/dav/My%20Album/?page=2", "My%20Album/", "./", ""]
        for address in other { XCTAssertFalse(WebDAVFolderProof.isSameAddress(address, as: asked), address) }
        let port = try XCTUnwrap(URL(string: "http://nas.invalid:5005/Music/"))
        XCTAssertTrue(WebDAVFolderProof.isSameAddress("http://nas.invalid:5005/Music/", as: port))
        XCTAssertFalse(WebDAVFolderProof.isSameAddress("http://nas.invalid/Music/", as: port))
    }

    /// 看文件夹、看文件时被转到了别处：内容再像也不算，不多问。
    func testWebDAVIgnoresAnswersThatCameFromAnotherAddress() async {
        let folder = "/Music/Album", file = "/Music/Album/01.flac"
        let moved: [(name: String, base: String, suffix: String, counts: Bool)] = [
            ("the same address", "https://nas.invalid", "", true), ("the port written out", "https://nas.invalid:443", "", true),
            ("another port", "https://nas.invalid:5006", "", false), ("another scheme", "http://nas.invalid", "", false),
            ("another host", "https://backup.invalid", "", false), ("a sign-in page", "https://nas.invalid", "?login=1", false)
        ]
        for answer in moved {
            let atFolder = await deletionOfMissingSong(answers: [file: (404, "")], from: [folder: "\(answer.base)\(folder)/\(answer.suffix)"])
            XCTAssertEqual(atFolder.0.audioStatus, answer.counts ? .alreadyMissing : .failed, "folder: \(answer.name)")
            XCTAssertEqual(atFolder.1.count, answer.counts ? 3 : 2, "folder: \(answer.name)")
            let atFile = await deletionOfMissingSong(answers: [file: (404, "")], from: [file: "\(answer.base)\(file)\(answer.suffix)"])
            XCTAssertEqual(atFile.0.audioStatus, answer.counts ? .alreadyMissing : .failed, "file: \(answer.name)")
            XCTAssertEqual(atFile.1.count, 3, "file: \(answer.name)")
        }
    }

    /// 删的时候盘没挂上、看文件夹时又挂回来了：最后再看一眼文件本身，确实答「没有」才算。
    func testWebDAVLooksAtTheFileItselfBeforeCountingItAsGone() async {
        let file = "/Music/Album/01.flac"
        let answers: [(name: String, status: Int, body: String, counts: Bool)] = [
            ("gone", 404, "", true), ("gone for good", 410, "", true),
            ("the disk is back", 207, davReply(file, type: ""), false),
            ("missing inside a 207", 207, davReply(file, type: "", status: "<D:status>HTTP/1.1 404 Not Found</D:status>"), false),
            ("no status line", 207, davReply(file, type: "", status: ""), false),
            ("another file", 207, davReply("/Music/Album/02.flac", type: ""), false),
            ("nothing", 207, "", false), ("a web page", 200, "<html>Welcome</html>", false),
            ("sign in", 401, "", false), ("denied", 403, "", false), ("not allowed", 405, "", false), ("busy", 503, "", false)
        ]
        for answer in answers {
            let (result, requests) = await deletionOfMissingSong(answers: [file: (answer.status, answer.body)])
            XCTAssertEqual(result.audioStatus, answer.counts ? .alreadyMissing : .failed, answer.name)
            XCTAssertNil(result.refusalScope, answer.name)
            XCTAssertEqual(requests.compactMap(\.httpMethod), ["DELETE", "PROPFIND", "PROPFIND"], "one look each, nothing repeated: \(answer.name)")
            XCTAssertEqual(requests.last?.url?.absoluteString, "https://nas.invalid\(file)", answer.name)
            XCTAssertEqual(requests.last?.value(forHTTPHeaderField: "Depth"), "0", answer.name)
        }
    }

    /// 最后一眼还没答完就取消了，或者重新连过：答回来的「没有」不算数，也不重发删除。删成功的不多问一句。
    func testWebDAVKeepsASongWhenTheLastLookIsInterrupted() async throws {
        for interruption in ["none", "cancelled", "reconnected", "deleted normally"] {
            let fixture = DirectoryQuotaFixture { request in
                if request.httpMethod == "DELETE" { return (interruption == "deleted normally" ? 204 : 404, [:], Data()) }
                return request.url!.path.hasSuffix(".flac") ? nil : DirectoryQuotaFixture.listing(request)
            }
            let sourceID = "last-look-\(UUID().uuidString)"
            let source = WebDAVSource(sourceID: sourceID, host: "nas.invalid", useSsl: true, basePath: "/Music",
                                      username: "reader", password: "fixture", sessionConfiguration: { fixture.configuration() },
                                      quotaRegistry: fixture.registry, directoryTiming: fixture.clock.timing)
            let track = song("/Album/01.flac", album: "Paper Boats", sourceID: sourceID)
            let deletion = Task { await SourceManager.performSourceFileDeletion(for: track, connector: source, deleteSidecars: false) }
            if interruption != "deleted normally" { try await fixture.waitForRequests(4) }
            if interruption == "cancelled" { deletion.cancel() }
            if interruption == "reconnected" {
                await source.disconnect()
                try await source.connect()
            }
            fixture.releaseHeld(path: "/Music/Album/01.flac", status: 404)
            let result = await deletion.value
            let expected: SourceAudioDeletionStatus = interruption == "none" ? .alreadyMissing : interruption == "deleted normally" ? .deleted : .failed
            XCTAssertEqual(result.audioStatus, expected, interruption)
            XCTAssertEqual(fixture.requests.filter { $0.httpMethod == "DELETE" }.count, 1, interruption)
            if interruption == "deleted normally" { XCTAssertEqual(fixture.requests.last?.httpMethod, "DELETE", "a plain deletion asks nothing more") }
            await source.disconnect()
            fixture.close()
        }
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
private actor SharedFolderConnector: SongFileDeletingConnector {
    let sourceID: String
    nonisolated let supportsSidecarWriting = true
    nonisolated let preferredDeleteBatchSize: Int
    private let refusal: @Sendable (String) -> (any Error)?
    private let folderProblem: @Sendable (String) -> (any Error)?
    /// 服务器答完「没有这个文件」、还没看上级文件夹的那一刻。
    private let beforeFolderCheck: @Sendable () async -> Void
    private(set) var askedFolders: [String] = []
    private(set) var fileWrites: [String] = []
    private(set) var tagWrites: [String] = []
    /// 一首一首删的那些；一次请求删一批的不算。
    private(set) var deletions: [String] = []
    private(set) var batchDeletions: [[String]] = []

    init(sourceID: String, deleteBatchSize: Int = 1, folderProblem: @escaping @Sendable (String) -> (any Error)? = { _ in nil },
         beforeFolderCheck: @escaping @Sendable () async -> Void = {}, refusal: @escaping @Sendable (String) -> (any Error)?) {
        self.sourceID = sourceID
        self.beforeFolderCheck = beforeFolderCheck
        self.folderProblem = folderProblem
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
        batchDeletions.append(paths)
        if let error = paths.lazy.compactMap(refusal).first { throw error }
    }

    func deleteSongFile(at path: String) async throws {
        do { try await deleteFile(at: path) } catch SourceError.fileNotFound {
            await beforeFolderCheck()
            askedFolders.append(path)
            throw folderProblem(path) ?? SourceError.fileNotFound(path)
        }
    }
}
