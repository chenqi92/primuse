import CloudKit
import Foundation
import os
import PrimuseKit
import SQLite3
import XCTest
@testable import Primuse

/// DL8:自动整库上传的各段(导出、整理检查点、整理好的快照)跨日常使用存活(听歌、点喜欢、改歌单、写历史、进程重启/WAL 合并),
/// 传上去的字节与那一刻整份重导重整理的逐字节相同;歌曲行或封面真变了而不得不重起时,连着两次重起按间隔冷却,安静下来后恢复;
/// 超大曲库不在普通退后台白跑,而在系统空闲处理任务(`BackgroundProcessingDrain`)里不装模型整理出来。
@MainActor
final class AutomaticLibraryUploadSurvivalTests: AutomaticLibraryUploadTestCase {
    // MARK: - Small-state changes and WAL checkpoints between every stage

    func testEverydayListeningLikesPlaylistsAndWALCheckpointsKeepEveryStageAndUploadIdenticalBytes() async throws {
        let songs = Self.fixture(prefix: "dl8s")
        let (library, storage) = try makeLaunchedTwin("dl8s", songs: songs)
        let sync = try await prepareSync(for: library, storage: storage)
        let clock = forceStages()
        let now = Date()

        // 1. Stop right after the export is kept (before any preparation page runs).
        sync.onExport = { withUnsafeCurrentTask { $0?.cancel() } }
        _ = await Task { await sync.uploadAutomaticallyIfNeeded(now: now, trigger: "background", budget: clock.budget) }.value
        sync.onExport = nil
        XCTAssertEqual(sync.exports, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: sync.base.keptExportURL.path))

        // Play a song (moves recentPlaybackSongIDs in library-cache.json) + checkpoint SQLite WAL (simulates relaunch).
        library.recordPlayback(of: songs[0].id)
        guard case .success = await library.persistNowAndWait() else { return XCTFail("persist playback") }
        try checkpointCatalogWAL(in: storage)
        XCTAssertTrue(sync.base.hasMatchingKeptStage(), "kept export survives playing a song and WAL checkpoint")

        // 2. Advance preparation 2 pages into pass 1, then give back time.
        resetEvents()
        clock.reset()
        clock.stop(afterMorePages: 2)
        _ = await sync.uploadAutomaticallyIfNeeded(now: now.addingTimeInterval(30), trigger: "background", budget: clock.budget)
        XCTAssertTrue(events().contains("reused: export"), "logged that the export survived small-state change: \(events())")
        XCTAssertTrue(events().contains("saved: preparation"))
        XCTAssertEqual(sync.exports, 1)

        // Like a song at the end of the library + create a playlist referencing songs already passed in pass 1 and songs ahead!
        library.toggleLiked(songID: songs[songs.count - 1].id)
        let playlist = library.createPlaylist(name: "Daily Mix", songIDs: [songs[0].id, songs[1].id, songs[songs.count - 2].id])
        guard case .success = await library.persistNowAndWait() else { return XCTFail("persist like + playlist") }
        XCTAssertTrue(sync.base.hasMatchingKeptStage(), "preparation checkpoint survives likes and playlist edits")

        // 3. Resume into pass 2, then cancel mid-pass-2; play another song and edit the playlist again.
        resetEvents()
        clock.reset()
        let base = sync.base
        PortableSnapshotPreparationTesting.pageDidDecode = { pass, decoded in
            clock.tick()
            guard pass == 2, decoded == 4 else { return }
            _ = base.automaticUploadMayBeCancelled(reason: "the scene became active")
            withUnsafeCurrentTask { $0?.cancel() }
        }
        _ = await Task {
            await sync.uploadAutomaticallyIfNeeded(now: now.addingTimeInterval(90), trigger: "background", budget: clock.budget)
        }.value
        XCTAssertTrue(events().contains("reused: preparation"), "\(events())")
        XCTAssertTrue(events().contains("resumed: preparation"), "\(events())")
        XCTAssertEqual(sync.exports, 1)

        library.recordPlayback(of: songs[5].id)
        library.add(songIDs: [songs[3].id], toPlaylist: playlist.id)
        guard case .success = await library.persistNowAndWait() else { return XCTFail("persist second listening") }

        // 4. Finish preparation into kept `snapshot`, but cancel right before transfer; then play one more song!
        resetEvents()
        clock.reset()
        PortableSnapshotPreparationTesting.pageDidDecode = { _, _ in clock.tick() }
        cloud.metadataFetchThrowsCancellation = true
        _ = await sync.uploadAutomaticallyIfNeeded(now: now.addingTimeInterval(150), trigger: "background", budget: clock.budget)
        XCTAssertTrue(events().contains("saved: snapshot"), "\(events())")
        XCTAssertEqual(sync.exports, 1)

        library.recordPlayback(of: songs[7].id)
        guard case .success = await library.persistNowAndWait() else { return XCTFail("persist post-snapshot listening") }
        XCTAssertTrue(sync.base.hasMatchingKeptStage(), "kept snapshot splices fresh small state without re-preparing")

        // 5. Complete the transfer: 1 export total, byte-for-byte equal to a fresh one-go export + preparation right now!
        resetEvents()
        cloud.systemBehaviour = .answer(.success(()))
        let done = await sync.uploadAutomaticallyIfNeeded(now: now.addingTimeInterval(210), trigger: "background")
        XCTAssertTrue(done)
        XCTAssertTrue(events().contains("reused: snapshot"), "\(events())")
        XCTAssertEqual(sync.exports, 1, "49 MB export ran once across four listening sessions")
        let expected = try await expectedPayload(of: library, storage: storage)
        XCTAssertEqual(cloud.uploadedPayloads, [expected], "uploaded bytes match a fresh one-go export and preparation byte for byte")
        XCTAssertFalse(sync.base.hasPendingAutomaticUpload())
    }

    // MARK: - Every interruption point with small-state changes in between

    func testEveryInterruptionPointWithSmallStateChangesBetweenStagesUploadsIdenticalBytes() async throws {
        let songs = Self.fixture(prefix: "dl8i")
        let (library, storage) = try makeLaunchedTwin("dl8i", songs: songs)
        let sync = try await prepareSync(for: library, storage: storage)
        _ = forceStages()
        let pagesPerPass = (songs.count + 1) / 2

        enum Point {
            case export
            case page(pass: Int, songs: Int)
            case betweenStages
        }
        var points: [Point] = [.export, .betweenStages]
        for pass in 1...2 {
            for page in 1...pagesPerPass { points.append(.page(pass: pass, songs: min(page * 2, songs.count))) }
        }

        for (index, point) in points.enumerated() {
            useFreshBookkeeping()
            sync.base.removeKeptPayload()
            cloud = FakeUploadDatabase()
            LibrarySnapshotSync.uploadDatabaseForTesting = cloud
            resetEvents()
            let exportsBefore = sync.exports
            let base = sync.base
            switch point {
            case .export:
                sync.onExport = { withUnsafeCurrentTask { $0?.cancel() } }
            case .page(let pass, let target):
                PortableSnapshotPreparationTesting.pageDidDecode = { decodedPass, decoded in
                    guard decodedPass == pass, decoded == target else { return }
                    _ = base.automaticUploadMayBeCancelled(reason: "the scene became active")
                    withUnsafeCurrentTask { $0?.cancel() }
                }
            case .betweenStages:
                cloud.metadataFetchThrowsCancellation = true
            }
            _ = await Task { await sync.uploadAutomaticallyIfNeeded(trigger: "background") }.value
            sync.onExport = nil
            PortableSnapshotPreparationTesting.pageDidDecode = nil

            // Mutate small state between the interrupted stage and completion: play + like + playlist edit.
            let targetSong = songs[index % songs.count]
            library.recordPlayback(of: targetSong.id)
            library.toggleLiked(songID: songs[(index + 3) % songs.count].id)
            _ = library.createPlaylist(name: "P-\(index)", songIDs: [targetSong.id])
            guard case .success = await library.persistNowAndWait() else { return XCTFail("persist \(index)") }

            cloud.systemBehaviour = .answer(.success(()))
            var completed = false
            for _ in 0..<3 where !completed {
                completed = await sync.uploadAutomaticallyIfNeeded(trigger: "background")
            }
            XCTAssertTrue(completed, "finished at point \(index): \(events())")
            XCTAssertEqual(sync.exports - exportsBefore, 1, "no second export at point \(index)")
            let expected = try await expectedPayload(of: library, storage: storage)
            XCTAssertEqual(cloud.uploadedPayloads, [expected], "exact byte match at point \(index)")
        }
    }

    // MARK: - Out-of-model song-row writes bump revision and discard kept stages

    func testSongRowWritesWhileReleasedMarkUploadOwedAndDiscardKeptStages() async throws {
        let songs = Self.fixture(prefix: "dl8r")
        let (library, storage) = try makeLaunchedTwin("dl8r", songs: songs)
        let sync = try await prepareSync(for: library, storage: storage)
        let initial = await sync.uploadAutomaticallyIfNeeded(trigger: "background")
        XCTAssertTrue(initial)
        XCTAssertFalse(sync.base.hasPendingAutomaticUpload())

        // Release the song model, then apply an incoming song row directly through the catalog/store without rewriting library-cache.json.
        let beforeRelease = try await releaseForReal(library)
        let cacheIdentityBefore = LibrarySnapshotSync.fileIdentity(at: storage.appendingPathComponent("library-cache.json"))
        let added = Song(
            id: "dl8r-new-track", title: "Out Of Model Track", albumTitle: "Album", artistName: "Artist",
            duration: 200, fileFormat: .flac, filePath: "/Music/dl8r-new.flac", sourceID: Self.sourceA
        )
        library.addSongs([added], affectedSourceIDs: [Self.sourceA], notifyRemovals: false, pruneMissingSongs: false)
        await library.waitForCatalogMirror()
        let cacheIdentityAfter = LibrarySnapshotSync.fileIdentity(at: storage.appendingPathComponent("library-cache.json"))
        XCTAssertEqual(cacheIdentityBefore, cacheIdentityAfter, "library-cache.json was not rewritten while the model was out")
        XCTAssertTrue(sync.base.hasPendingAutomaticUpload(), "songStoreRevision in fingerprint sees out-of-model writes (20t decision 5)")

        // Now keep a partial stage, mutate another song row while released, and verify kept stages are discarded.
        let clock = forceStages()
        let later = Date().addingTimeInterval(AutomaticLibraryUploadPolicy.retryInterval + 10)
        clock.stop(afterMorePages: 2)
        _ = await sync.uploadAutomaticallyIfNeeded(now: later, trigger: "background", budget: clock.budget)
        XCTAssertTrue(sync.base.hasMatchingKeptStage())

        var edited = added
        edited.title = "Out Of Model Track Edited"
        library.addSongs([edited], affectedSourceIDs: [Self.sourceA], notifyRemovals: false, pruneMissingSongs: false)
        await library.waitForCatalogMirror()
        XCTAssertFalse(sync.base.hasMatchingKeptStage(), "song-row write invalidates kept stages immediately")
        assertNoLoadAndNoArrayRead(library, since: beforeRelease, "out-of-model song-row upload tracking")
    }

    // MARK: - Cost bound: two restarts in a row enter cooldown, then recover once quiet

    func testTwoRestartsInARowEnterCooldownAndRecoverOnceQuietEvenWhileListening() async throws {
        let songs = Self.fixture(prefix: "dl8b")
        let (library, storage) = try makeLaunchedTwin("dl8b", songs: songs)
        let sync = try await prepareSync(for: library, storage: storage)
        let clock = forceStages()
        let customDir = MetadataAssetStore.shared.customArtworkDirectoryURL
        try FileManager.default.createDirectory(at: customDir, withIntermediateDirectories: true)
        var addedCustomFiles: [URL] = []
        defer { for url in addedCustomFiles { try? FileManager.default.removeItem(at: url) } }

        let t0 = Date(timeIntervalSince1970: 1_800_100_000)

        // Background 1 (t0): starts from scratch, keeps export + 2 pages, stops -> restart #1 (no cooldown yet).
        clock.stop(afterMorePages: 2)
        _ = await sync.uploadAutomaticallyIfNeeded(now: t0, trigger: "background", budget: clock.budget)
        XCTAssertEqual(sync.exports, 1)
        XCTAssertTrue(sync.shouldAttemptAutomaticUpload(now: t0.addingTimeInterval(60)))

        // User listens between Background 1 and Background 2, AND uploads a custom cover (invalidates preparation checkpoint!).
        library.recordPlayback(of: songs[0].id)
        guard case .success = await library.persistNowAndWait() else { return XCTFail("persist 1") }
        let custom1 = customDir.appendingPathComponent("dl8b-\(UUID().uuidString).jpg")
        try Data([0xFF, 0xD8, 0xFF, 0xD9]).write(to: custom1)
        addedCustomFiles.append(custom1)

        // Background 2 (t0 + 120s): discards preparation checkpoint and stops again -> restart #2 -> 60-min cooldown!
        resetEvents()
        clock.reset()
        clock.stop(afterMorePages: 2)
        let t2 = t0.addingTimeInterval(120)
        _ = await sync.uploadAutomaticallyIfNeeded(now: t2, trigger: "background", budget: clock.budget)
        XCTAssertTrue(events().contains("discarded: preparation"), "\(events())")
        XCTAssertFalse(sync.shouldAttemptAutomaticUpload(now: t2.addingTimeInterval(300)), "2 restarts in a row: cooling down")

        // User keeps listening at +5m and +30m: cooldown holds, zero CPU/export spent!
        library.recordPlayback(of: songs[2].id)
        guard case .success = await library.persistNowAndWait() else { return XCTFail("persist 2") }
        resetEvents()
        _ = await sync.uploadAutomaticallyIfNeeded(now: t2.addingTimeInterval(600), trigger: "background", budget: clock.budget)
        XCTAssertEqual(events(), ["skipped: kept stage retry later"])
        XCTAssertEqual(sync.exports, 1)

        // Once the 60-min cooldown has elapsed and no more lyrics/song churn occurs, it resumes and finishes even with listening!
        let quiet = t2.addingTimeInterval(AutomaticLibraryUploadPolicy.retryInterval + 5)
        resetEvents()
        clock.reset()
        clock.stop(afterMorePages: 3)
        _ = await sync.uploadAutomaticallyIfNeeded(now: quiet, trigger: "background", budget: clock.budget)
        XCTAssertTrue(events().contains("resumed: preparation"), "\(events())")

        library.recordPlayback(of: songs[4].id)
        guard case .success = await library.persistNowAndWait() else { return XCTFail("persist 3") }
        resetEvents()
        clock.reset()
        cloud.systemBehaviour = .answer(.success(()))
        let finished = await sync.uploadAutomaticallyIfNeeded(now: quiet.addingTimeInterval(60), trigger: "background")
        XCTAssertTrue(finished)
        XCTAssertEqual(sync.exports, 1, "still only one export across the entire churn + recovery cycle")
        let expected = try await expectedPayload(of: library, storage: storage)
        XCTAssertEqual(cloud.uploadedPayloads, [expected])
    }

    // MARK: - Portable size limit versus a short background grant

    func testRejectedExportStaysPendingAcrossRelaunchUntilSongRevisionChanges() async throws {
        let songs = Self.fixture(prefix: "size")
        let (library, storage) = try makeLaunchedTwin("size", songs: songs)
        let first = try await prepareSync(for: library, storage: storage)
        let revision = try XCTUnwrap(first.base.automaticUploadFingerprint()?.songStoreRevision)
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let count = songs.count
        first.base.setFullLibrarySnapshotExporter { _ in
            calls.withLock { $0 += 1 }
            return .tooLarge(songCount: count)
        }
        let now = Date()
        let uploaded = await first.uploadAutomaticallyIfNeeded(now: now, trigger: "background", budget: .init { 22_000 })
        XCTAssertFalse(uploaded)
        XCTAssertEqual(calls.withLock { $0 }, 1)
        XCTAssertTrue(first.base.hasPendingAutomaticUpload())

        let again = CountingSync(directory: storage, library: library)
        let later = now.addingTimeInterval(AutomaticLibraryUploadPolicy.retryInterval + 30)
        again.base.noteLibraryReadingProgress()
        resetEvents()
        for grant in [false, true] {
            let outlook = again.base.automaticUploadOutlook(forBackgroundGrant: grant, now: later)
            XCTAssertFalse(outlook.isOwed)
            XCTAssertFalse(outlook.isBackgroundGrantFeasible)
            XCTAssertFalse(again.base.shouldAttemptAutomaticUpload(now: later, forBackgroundGrant: grant))
        }
        for trigger in ["foreground", "background-processing", "reading progress", "background"] {
            let budget = trigger == "background" ? AutomaticUploadBudget { 22_000 } : .unlimited
            let retried = await again.uploadAutomaticallyIfNeeded(now: later, trigger: trigger, budget: budget)
            XCTAssertFalse(retried, trigger)
        }
        XCTAssertEqual(again.exports, 0)
        XCTAssertEqual(events(), ["skipped: background infeasible"])
        XCTAssertTrue(cloud.uploadedPayloads.isEmpty)
        XCTAssertTrue(again.base.hasPendingAutomaticUpload())

        // Same count, different content. Skipping the obsolete export must not restart the cooldown.
        var edited = songs[0]
        edited.title = "Revised"
        library.addSongs([edited], affectedSourceIDs: [Self.sourceA], notifyRemovals: false, pruneMissingSongs: false)
        await library.waitForCatalogMirror()
        let next = try XCTUnwrap(again.base.automaticUploadFingerprint()?.songStoreRevision)
        XCTAssertNotEqual(next, revision)
        XCTAssertTrue(again.shouldAttemptAutomaticUpload(now: later))
        let resumed = await again.uploadAutomaticallyIfNeeded(now: later, trigger: "background-processing")
        XCTAssertTrue(resumed)
        XCTAssertEqual(again.exports, 1)
        let expected = try await expectedPayload(of: library, storage: storage)
        XCTAssertEqual(cloud.uploadedPayloads, [expected])
        XCTAssertFalse(again.base.hasPendingAutomaticUpload())
    }

    /// 149–151 会凭抽样估算写下超限记录。升级后曲库没变也要照实际编码再量一次；真的超限只再导出这一回。
    func testOversizeRecordFromAnEarlierBuildIsMeasuredOnceAfterUpgrade() async throws {
        let songs = Self.fixture(prefix: "legacy")
        let (library, storage) = try makeLaunchedTwin("legacy", songs: songs)
        let old = try await prepareSync(for: library, storage: storage)
        let count = songs.count
        old.base.setFullLibrarySnapshotExporter { _ in .tooLarge(songCount: count) }
        let now = Date()
        _ = await old.uploadAutomaticallyIfNeeded(now: now, trigger: "foreground")
        let key = LibrarySnapshotSync.automaticUploadTooLargeExportKey
        let defaults = old.base.automaticUploadDefaults
        let saved = try XCTUnwrap(defaults.data(forKey: key))
        var record = try XCTUnwrap(JSONSerialization.jsonObject(with: saved) as? [String: Any])
        for field in ["songStoreRevision", "formatVersion", "library", "headerBytes"] { record[field] = nil }
        defaults.set(try JSONSerialization.data(withJSONObject: record), forKey: key)

        let upgraded = CountingSync(directory: storage, library: library)
        let later = now.addingTimeInterval(AutomaticLibraryUploadPolicy.retryInterval + 30)
        XCTAssertTrue(upgraded.shouldAttemptAutomaticUpload(now: later))
        let calls = OSAllocatedUnfairLock(initialState: 0)
        upgraded.base.setFullLibrarySnapshotExporter { _ in
            calls.withLock { $0 += 1 }
            return .tooLarge(songCount: count)
        }
        _ = await upgraded.uploadAutomaticallyIfNeeded(now: later, trigger: "foreground")
        XCTAssertEqual(calls.withLock { $0 }, 1)
        let muchLater = later.addingTimeInterval(AutomaticLibraryUploadPolicy.retryInterval + 30)
        XCTAssertFalse(upgraded.shouldAttemptAutomaticUpload(now: muchLater))
        _ = await upgraded.uploadAutomaticallyIfNeeded(now: muchLater, trigger: "foreground")
        XCTAssertEqual(calls.withLock { $0 }, 1)
    }

    func testSmallerPlaylistDeltaAllowsRetryWithTheSameSongs() async throws {
        let songs = Self.fixture(prefix: "head")
        let (library, storage) = try makeLaunchedTwin("head", songs: songs)
        let sync = try await prepareSync(for: library, storage: storage)
        let playlist = library.createPlaylist(name: String(repeating: "Mix", count: 40), songIDs: [songs[0].id])
        guard case .success = await library.persistNowAndWait() else { return XCTFail("persist playlist") }
        let original = try XCTUnwrap(sync.base.automaticUploadFingerprint())
        let count = songs.count
        sync.base.setFullLibrarySnapshotExporter { _ in .tooLarge(songCount: count) }
        let now = Date()
        _ = await sync.uploadAutomaticallyIfNeeded(now: now, trigger: "foreground")
        let later = now.addingTimeInterval(AutomaticLibraryUploadPolicy.retryInterval + 30)
        XCTAssertFalse(sync.shouldAttemptAutomaticUpload(now: later))

        XCTAssertTrue(library.renamePlaylist(id: playlist.id, to: String(repeating: "Mix", count: 70)))
        guard case .success = await library.persistNowAndWait(materializePortableSnapshot: false) else {
            return XCTFail("persist larger delta")
        }
        XCTAssertFalse(sync.shouldAttemptAutomaticUpload(now: later))

        XCTAssertTrue(library.renamePlaylist(id: playlist.id, to: "Mix"))
        guard case .success = await library.persistNowAndWait(materializePortableSnapshot: false) else {
            return XCTFail("persist smaller delta")
        }
        let smaller = try XCTUnwrap(sync.base.automaticUploadFingerprint())
        XCTAssertEqual(smaller.songStoreRevision, original.songStoreRevision)
        XCTAssertEqual(smaller.library.size, original.library.size)
        XCTAssertNotEqual(smaller.library.auxiliaryIdentity, original.library.auxiliaryIdentity)
        XCTAssertTrue(sync.shouldAttemptAutomaticUpload(now: later))
    }

    func testCatalogLowerBoundSkipsFreshExportsButAllowsResumingKeptWork() async throws {
        let songs = Self.fixture(prefix: "floor")
        let (library, storage) = try makeLaunchedTwin("floor", songs: songs)
        let sync = try await prepareSync(for: library, storage: storage)
        let previous = LibrarySnapshotSync.portableSnapshotByteLimitForTesting
        defer { LibrarySnapshotSync.portableSnapshotByteLimitForTesting = previous }
        LibrarySnapshotSync.portableSnapshotByteLimitForTesting = 1
        let now = Date()
        XCTAssertFalse(sync.base.automaticUploadOutlook(forBackgroundGrant: true, now: now).isOwed)
        XCTAssertFalse(sync.shouldAttemptAutomaticUpload(now: now))
        let skipped = await sync.uploadAutomaticallyIfNeeded(now: now, trigger: "background-processing")
        XCTAssertFalse(skipped)
        XCTAssertEqual(sync.exports, 0)
        XCTAssertTrue(sync.base.hasPendingAutomaticUpload())
        XCTAssertTrue(cloud.uploadedPayloads.isEmpty)

        LibrarySnapshotSync.portableSnapshotByteLimitForTesting = previous
        XCTAssertTrue(sync.shouldAttemptAutomaticUpload(now: now))
        let clock = forceStages()
        clock.stop(afterMorePages: 2)
        _ = await sync.uploadAutomaticallyIfNeeded(now: now, trigger: "background", budget: clock.budget)
        XCTAssertTrue(sync.base.hasMatchingKeptStage())
        XCTAssertEqual(sync.exports, 1)
        LibrarySnapshotSync.portableSnapshotByteLimitForTesting = 1
        let later = now.addingTimeInterval(30)
        XCTAssertTrue(sync.shouldAttemptAutomaticUpload(now: later))
        let resumed = await sync.uploadAutomaticallyIfNeeded(now: later, trigger: "background-processing")
        XCTAssertTrue(resumed)
        XCTAssertEqual(sync.exports, 1)
        let expected = try await expectedPayload(of: library, storage: storage)
        XCTAssertEqual(cloud.uploadedPayloads, [expected])
    }

    func testInfeasibleBackgroundLibraryLogsOnceAndPreparesInIdleBackgroundProcessingWithoutLoadingModel() async throws {
        let songs = Self.fixture(prefix: "dl8p")
        let (library, storage) = try makeLaunchedTwin("dl8p", songs: songs)
        let sync = try await prepareSync(for: library, storage: storage)
        let beforeRelease = try await releaseForReal(library)
        _ = forceStages()
        sync.base.automaticUploadTimings = AutomaticUploadTimeBudget.Measurements(
            exportMilliseconds: 20_000, preparationPageMilliseconds: 1_200, preparationFinishMilliseconds: 15_000,
            checkpointMilliseconds: 500, restoreMilliseconds: 100, totalSongs: 250_000, preparationPageSize: 1_000
        )
        let now = Date()

        // Ordinary UIKit background grant: refused, logged once across multiple checks/backgrounds.
        resetEvents()
        XCTAssertFalse(sync.base.shouldAttemptAutomaticUpload(now: now, forBackgroundGrant: true))
        XCTAssertFalse(sync.base.shouldAttemptAutomaticUpload(now: now.addingTimeInterval(60), forBackgroundGrant: true))
        _ = await sync.uploadAutomaticallyIfNeeded(
            now: now.addingTimeInterval(120), trigger: "background", budget: AutomaticUploadBudget { 22_000 }
        )
        XCTAssertEqual(events(), ["skipped: background infeasible"], "logged only once")
        XCTAssertEqual(sync.exports, 0)

        // Idle BGProcessingTask drain runs without holding the song model, prepares the snapshot and hands over.
        resetEvents()
        cloud.systemBehaviour = .answer(.success(()))
        let completion = TestBackgroundDrainCompletion()
        var uploadRan = false
        var dependencies = BackgroundProcessingDrain.Dependencies()
        dependencies.holdLibraryIfThereIsWork = {
            // Only an upload is owed: BGProcessing must NOT load the song model.
            return nil
        }
        dependencies.runAutomaticUploadIfNeeded = {
            uploadRan = true
            XCTAssertTrue(LifecycleSnapshotUploadCoordinator.songModelAllowsAutomaticUpload(library))
            _ = await sync.uploadAutomaticallyIfNeeded(now: now.addingTimeInterval(300), trigger: "background-processing", budget: .unlimited)
        }
        let drain = BackgroundProcessingDrain(completion: completion, dependencies: dependencies)
        await drain.run()
        XCTAssertTrue(completion.isCompleted)
        XCTAssertEqual(completion.lastSuccess, true)
        XCTAssertTrue(uploadRan)
        XCTAssertTrue(events().contains("prepared: idle task"), "\(events())")
        let expected = try await expectedPayload(of: library, storage: storage)
        XCTAssertEqual(cloud.uploadedPayloads, [expected])
        assertNoLoadAndNoArrayRead(library, since: beforeRelease, "idle BGProcessing upload")
    }

    // MARK: - Home CachedArtworkView REDIRECT pointers and passive lyrics cache never discard stages

    func testHomeArtworkRedirectsAndPassiveLyricsCacheSurviveAcrossPass1Pass2AndSnapshot() async throws {
        let songs = Self.fixture(prefix: "dl9r")
        let (library, storage) = try makeLaunchedTwin("dl9r", songs: songs)
        let sync = try await prepareSync(for: library, storage: storage)
        let clock = forceStages()
        let artworkDir = MetadataAssetStore.shared.artworkDirectoryURL
        let lyricsDir = MetadataAssetStore.shared.lyricsDirectoryURL
        try FileManager.default.createDirectory(at: artworkDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: lyricsDir, withIntermediateDirectories: true)
        var tempFiles: [URL] = []
        defer { for url in tempFiles { try? FileManager.default.removeItem(at: url) } }

        func writeRedirectPointer(_ label: String) throws {
            let url = artworkDir.appendingPathComponent("dl9-\(label)-\(UUID().uuidString).jpg")
            let sha = String(repeating: "a", count: 64)
            try Data(("REDIRECT:" + sha).utf8).write(to: url)
            tempFiles.append(url)
        }
        func writePassiveLyric(_ label: String) throws {
            let url = lyricsDir.appendingPathComponent("dl9-\(label)-\(UUID().uuidString).json")
            try Data("{}".utf8).write(to: url)
            tempFiles.append(url)
        }

        let t0 = Date(timeIntervalSince1970: 1_800_200_000)
        let sourceEncoder = JSONEncoder()
        sourceEncoder.dateEncodingStrategy = .iso8601
        let initialAM = MusicSource(id: "apple-music-system", name: "Apple Music", type: .appleMusic)
        let dup1 = MusicSource(id: "dup-pan-3", name: "百度网盘", type: .baiduPan)
        let dup2 = MusicSource(id: "dup-pan-1", name: "百度网盘", type: .baiduPan)
        let dup3 = MusicSource(id: "dup-pan-2", name: "百度网盘", type: .baiduPan)
        var tomb = MusicSource(id: "dup-pan-0", name: "百度网盘", type: .baiduPan)
        tomb.isDeleted = true
        tomb.deletedAt = t0.addingTimeInterval(-600)
        try sourceEncoder.encode([MusicSourceDeletionRecord(id: tomb.id, deletedAt: t0.addingTimeInterval(-600), tombstone: tomb)])
            .write(to: storage.appendingPathComponent(MusicSourceDeletionRecord.fileName), options: .atomic)
        try sourceEncoder.encode([
            MusicSource(id: Self.sourceA, name: "A", type: .navidrome),
            MusicSource(id: Self.sourceB, name: "B", type: .navidrome),
            dup1, dup2, dup3, initialAM,
        ]).write(to: storage.appendingPathComponent("sources.json"), options: .atomic)

        // Grant 1: exports + runs 2 pages of pass 1, saves checkpoint.
        clock.stop(afterMorePages: 2)
        _ = await sync.uploadAutomaticallyIfNeeded(now: t0, trigger: "background", budget: clock.budget)
        XCTAssertEqual(sync.exports, 1)
        XCTAssertTrue(events().contains("saved: preparation"))

        // User opens Home (CachedArtworkView writes REDIRECT pointer), plays a song (caches a lyric JSON),
        // AND background source availability / Apple Music launch refresh updates lastScannedAt & songCount in sources.json!
        try writeRedirectPointer("home1")
        try writePassiveLyric("play1")
        var probedSourceA = MusicSource(id: Self.sourceA, name: "A", type: .navidrome)
        probedSourceA.lastScannedAt = t0.addingTimeInterval(30)
        probedSourceA.songCount = 999
        var localAM = initialAM
        localAM.lastScannedAt = t0.addingTimeInterval(31)
        try sourceEncoder.encode([probedSourceA, MusicSource(id: Self.sourceB, name: "B", type: .navidrome), dup2, dup3, dup1, localAM])
            .write(to: storage.appendingPathComponent("sources.json"), options: .atomic)
        library.recordPlayback(of: songs[0].id)
        guard case .success = await library.persistNowAndWait() else { return XCTFail("persist play1") }

        // Grant 2: resumes pass 1 WITHOUT discarding checkpoint, enters pass 2, stops mid-pass-2!
        resetEvents()
        clock.reset()
        let base = sync.base
        PortableSnapshotPreparationTesting.pageDidDecode = { pass, decoded in
            clock.tick()
            guard pass == 2, decoded == 4 else { return }
            _ = base.automaticUploadMayBeCancelled(reason: "the scene became active")
            withUnsafeCurrentTask { $0?.cancel() }
        }
        _ = await Task {
            await sync.uploadAutomaticallyIfNeeded(now: t0.addingTimeInterval(60), trigger: "background", budget: clock.budget)
        }.value
        XCTAssertFalse(events().contains("discarded: preparation"), "Home REDIRECT pointer did not discard pass-1 checkpoint: \(events())")
        XCTAssertTrue(events().contains("resumed: preparation"), "\(events())")

        // User opens Home AGAIN between pass-2 grants (CachedArtworkView writes another REDIRECT pointer!).
        try writeRedirectPointer("home2")
        library.recordPlayback(of: songs[2].id)
        guard case .success = await library.persistNowAndWait() else { return XCTFail("persist play2") }

        // Grant 3: resumes pass 2 WITHOUT discarding checkpoint, saves snapshot, and completes upload!
        resetEvents()
        clock.reset()
        PortableSnapshotPreparationTesting.pageDidDecode = { _, _ in clock.tick() }
        cloud.systemBehaviour = .answer(.success(()))
        let completed = await sync.uploadAutomaticallyIfNeeded(now: t0.addingTimeInterval(120), trigger: "background")
        XCTAssertTrue(completed, "upload completed across Home visits and playback: \(events())")
        XCTAssertFalse(events().contains("discarded: preparation"), "\(events())")
        XCTAssertEqual(sync.exports, 1)

        // The lyric cached mid-pass-1 is remembered for the next cadence without having aborted Grant 2/3;
        // once caught up, a Home REDIRECT pointer alone does NOT mark a new upload owed!
        XCTAssertTrue(sync.base.hasPendingAutomaticUpload(), "mid-pass-1 lyric is remembered for the next cadence")
        let caughtUp = await sync.uploadAutomaticallyIfNeeded(
            now: t0.addingTimeInterval(AutomaticLibraryUploadPolicy.retryInterval + 180), trigger: "background"
        )
        XCTAssertTrue(caughtUp)
        XCTAssertFalse(sync.base.hasPendingAutomaticUpload())
        try writeRedirectPointer("home3")
        XCTAssertFalse(sync.base.hasPendingAutomaticUpload(), "REDIRECT pointer alone does not trigger another 49 MB upload")
    }

    private func checkpointCatalogWAL(in storage: URL) throws {
        let path = storage.appendingPathComponent("library-catalog.sqlite").path
        var db: OpaquePointer?
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let db else {
            sqlite3_close(db)
            throw NSError(domain: "AutomaticLibraryUploadSurvivalTests", code: 1)
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 5_000)
        guard sqlite3_exec(db, "PRAGMA wal_checkpoint(TRUNCATE);", nil, nil, nil) == SQLITE_OK else {
            throw NSError(domain: "AutomaticLibraryUploadSurvivalTests", code: 2)
        }
    }
}

private final class TestBackgroundDrainCompletion: BackgroundTaskCompleting, @unchecked Sendable {
    private let lock = NSLock()
    private var completed = false
    private(set) var lastSuccess: Bool?

    var isCompleted: Bool { lock.withLock { completed } }

    @discardableResult
    func complete(success: Bool) -> Bool {
        lock.withLock {
            guard !completed else { return false }
            completed = true
            lastSuccess = success
            return true
        }
    }
}
