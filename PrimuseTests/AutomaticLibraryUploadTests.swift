import CloudKit
import Foundation
import os
import PrimuseKit
import XCTest
@testable import Primuse

/// DL6:自动整库上传(这台设备的曲库快照传到 iCloud)每一种结束都有一行、只在服务器确认之后记「传过的样子」、
/// 被打断或传失败时留着整理好的那份、曲库没变时下一次不再整份导出。CloudKit 换成假的(模拟器上没有私有库),
/// 记下每条存上去的记录;导出数一数调了几次。
@MainActor
final class AutomaticLibraryUploadTests: AutomaticLibraryUploadTestCase {
    // MARK: - Success, nothing owed, a changed library (every switch off: the shipped path)

    /// 模型装着(开关全关时就是这样):传成功之后记下传过的样子、不留东西;曲库没变时下一次什么都不做(一行「没变」);
    /// 曲库变了照原来的间隔再导一次。传上去的就是装着时那份导出整理出来的字节。
    func testASuccessRecordsTheUploadAndOnlyAChangedLibraryExportsAgain() async throws {
        let songs = Self.fixture(prefix: "dl6s")
        let (library, storage) = try makeLaunchedTwin("dl6s", songs: songs)
        let sync = try await prepareSync(for: library, storage: storage)
        let now = Date()

        XCTAssertTrue(sync.shouldAttemptAutomaticUpload(now: now))
        let uploaded = await sync.uploadAutomaticallyIfNeeded(now: now, trigger: "test")
        XCTAssertTrue(uploaded)
        XCTAssertEqual(events(), ["started: export", "done: export"])
        XCTAssertEqual(sync.exports, 1)
        XCTAssertFalse(sync.base.hasPendingAutomaticUpload(), "the confirmed upload is recorded")
        XCTAssertNil(sync.base.keptUploadManifest(), "nothing is kept after a confirmed upload")
        XCTAssertEqual(cloud.savedRecordNames.filter { $0.hasPrefix("library-snapshot.") }.count, 1, "the device record")
        XCTAssertTrue(cloud.savedRecordNames.contains("library-snapshot"), "the singleton record")
        let expected = try await expectedPayload(of: library, storage: storage)
        XCTAssertEqual(cloud.uploadedPayloads.last, expected, "the same bytes the loaded export prepares to")

        let again = await sync.uploadAutomaticallyIfNeeded(now: now, trigger: "test")
        XCTAssertFalse(again)
        XCTAssertEqual(events().last, "skipped: nothing owed")
        XCTAssertEqual(sync.exports, 1)

        // A changed library: owed again, after the shipped cadence.
        _ = library.createPlaylist(name: "Changed", songIDs: [songs[2].id])
        guard case .success = await library.persistNowAndWait() else { return XCTFail("did not persist") }
        XCTAssertTrue(sync.base.hasPendingAutomaticUpload())
        XCTAssertFalse(sync.shouldAttemptAutomaticUpload(now: now), "within the hour of the last export")
        _ = await sync.uploadAutomaticallyIfNeeded(now: now, trigger: "test")
        XCTAssertEqual(events().last, "skipped: export cadence")
        let later = now.addingTimeInterval(AutomaticLibraryUploadPolicy.retryInterval + 1)
        let changed = await sync.uploadAutomaticallyIfNeeded(now: later, trigger: "test")
        XCTAssertTrue(changed)
        XCTAssertEqual(Array(events().suffix(2)), ["started: export", "done: export"])
        XCTAssertEqual(sync.exports, 2)
        XCTAssertNotEqual(cloud.uploadedPayloads.last, expected, "the changed library was exported")
    }

    // MARK: - Failure: keep the payload, retry after the interval without a second export

    func testAFailedTransferKeepsThePayloadAndIsRetriedWithoutASecondExport() async throws {
        let songs = Self.fixture(prefix: "dl6f")
        let (library, storage) = try makeLaunchedTwin("dl6f", songs: songs)
        let sync = try await prepareSync(for: library, storage: storage)
        let now = Date()

        cloud.saveBehaviour = .fail(CKError(.networkFailure))
        let failed = await sync.uploadAutomaticallyIfNeeded(now: now, trigger: "test")
        XCTAssertFalse(failed)
        XCTAssertEqual(events(), ["started: export", "failed: transfer"])
        XCTAssertTrue(sync.base.hasPendingAutomaticUpload(), "a failure never records the upload")
        XCTAssertNotNil(sync.base.keptUploadManifest(), "the prepared snapshot is kept")
        let notBefore = try XCTUnwrap(
            LibrarySnapshotSync.automaticUploadDefaultsForTesting?.object(forKey: LibrarySnapshotSync.automaticUploadRetryNotBeforeKey) as? Date
        )
        XCTAssertEqual(notBefore.timeIntervalSince(now), AutomaticLibraryUploadPolicy.retryInterval, accuracy: 30)

        // Right away: the server said no, so the interval applies (no export either).
        _ = await sync.uploadAutomaticallyIfNeeded(now: now, trigger: "test")
        XCTAssertEqual(events().last, "skipped: kept stage retry later")

        cloud.saveBehaviour = .succeed
        let retried = await sync.uploadAutomaticallyIfNeeded(now: notBefore.addingTimeInterval(1), trigger: "test")
        XCTAssertTrue(retried)
        XCTAssertEqual(Array(events().suffix(2)), ["started: kept", "done: kept"])
        XCTAssertEqual(sync.exports, 1, "the retry sent the kept snapshot without exporting again")
        let expected = try await expectedPayload(of: library, storage: storage)
        XCTAssertEqual(cloud.uploadedPayloads.last, expected)
        XCTAssertFalse(sync.base.hasPendingAutomaticUpload())
        XCTAssertNil(sync.base.keptUploadManifest())
        XCTAssertFalse(FileManager.default.fileExists(atPath: sync.base.keptUploadDirectory.path))
    }

    // MARK: - Cancelled while preparing: owed once at the next opportunity

    func testACancelledPreparationIsOwedOnceAtTheNextOpportunityThenFollowsTheCadence() async throws {
        let songs = Self.fixture(prefix: "dl6c")
        let (library, storage) = try makeLaunchedTwin("dl6c", songs: songs)
        let sync = try await prepareSync(for: library, storage: storage)
        let now = Date()
        let base = sync.base
        // 整理到一页时「回到前台」:与 `cancelUpload(reason:)` 做的相同(记下理由、取消正在做的那次)。
        PortableSnapshotPreparationTesting.pageDidDecode = { _, _ in
            XCTAssertTrue(base.automaticUploadMayBeCancelled(reason: "the scene became active"))
            withUnsafeCurrentTask { $0?.cancel() }
        }

        let first = await sync.uploadAutomaticallyIfNeeded(now: now, trigger: "test")
        XCTAssertFalse(first)
        XCTAssertEqual(events(), ["started: export", "cancelled: preparation"])
        XCTAssertNil(base.keptUploadManifest(), "nothing half-prepared is kept")
        XCTAssertTrue(base.hasPendingAutomaticUpload())
        XCTAssertTrue(sync.shouldAttemptAutomaticUpload(now: now), "owed at once, although the export began just now")
        XCTAssertTrue(cloud.savedRecordNames.isEmpty, "nothing reached the server")

        let second = await sync.uploadAutomaticallyIfNeeded(now: now, trigger: "test")
        XCTAssertFalse(second)
        XCTAssertEqual(Array(events().suffix(2)), ["started: export", "cancelled: preparation"])
        XCTAssertFalse(sync.shouldAttemptAutomaticUpload(now: now), "the owed retry cut short again: the cadence applies")
        _ = await sync.uploadAutomaticallyIfNeeded(now: now, trigger: "test")
        XCTAssertEqual(events().last, "skipped: export cadence")

        PortableSnapshotPreparationTesting.pageDidDecode = nil
        let later = now.addingTimeInterval(AutomaticLibraryUploadPolicy.retryInterval + 1)
        let third = await sync.uploadAutomaticallyIfNeeded(now: later, trigger: "test")
        XCTAssertTrue(third)
        XCTAssertEqual(sync.exports, 3)
        XCTAssertFalse(base.hasPendingAutomaticUpload())
    }

    // MARK: - The transfer goes on through a scene change; a system cancel is retried with the kept payload

    func testATransferContinuesThroughTheSceneChangeAndASystemCancelIsRetriedWithoutASecondExport() async throws {
        let songs = Self.fixture(prefix: "dl6t")
        let (library, storage) = try makeLaunchedTwin("dl6t", songs: songs)
        let sync = try await prepareSync(for: library, storage: storage)
        let now = Date()

        cloud.saveBehaviour = .suspend
        let upload = Task { await sync.base.uploadAutomaticallyIfNeeded(now: now, trigger: "test") }
        try await waitUntil("the transfer reached CloudKit") { self.cloud.suspendedSaves > 0 }
        await sync.base.cancelUpload(reason: "the scene became active")
        XCTAssertEqual(events().last, "continues: transfer", "the network stage is not cancelled by a scene change")
        cloud.saveBehaviour = .succeed
        cloud.resumeSuspendedSave()
        let uploaded = await upload.value
        XCTAssertTrue(uploaded)
        XCTAssertEqual(events().last, "done: export")
        XCTAssertFalse(sync.base.hasPendingAutomaticUpload())

        // The library changes; the system cancels the CloudKit operation (as after a suspension).
        _ = library.createPlaylist(name: "Changed", songIDs: [songs[1].id])
        guard case .success = await library.persistNowAndWait() else { return XCTFail("did not persist") }
        cloud.saveBehaviour = .fail(CKError(.operationCancelled))
        let later = now.addingTimeInterval(AutomaticLibraryUploadPolicy.retryInterval + 1)
        let cancelled = await sync.uploadAutomaticallyIfNeeded(now: later, trigger: "test")
        XCTAssertFalse(cancelled)
        XCTAssertEqual(Array(events().suffix(2)), ["started: export", "cancelled: transfer"])
        XCTAssertTrue(sync.base.hasMatchingKeptStage(), "the snapshot prepared in that attempt is kept")
        XCTAssertTrue(sync.shouldAttemptAutomaticUpload(now: later), "and resumed at the next opportunity")
        XCTAssertEqual(sync.exports, 2)

        cloud.saveBehaviour = .succeed
        let retried = await sync.uploadAutomaticallyIfNeeded(now: later.addingTimeInterval(5), trigger: "test")
        XCTAssertTrue(retried)
        XCTAssertEqual(Array(events().suffix(2)), ["started: kept", "done: kept"])
        XCTAssertEqual(sync.exports, 2, "no second export for the retry")
        XCTAssertFalse(sync.base.hasPendingAutomaticUpload())
    }

    // MARK: - Released and never-loaded libraries

    /// 模型真放掉之后、从没装过模型的启动:导出从曲库目录来,传上去的与装着时的相同,不装模型、不读整库数组。
    func testReleasedAndNeverLoadedLibrariesUploadLikeTheLoadedLibraryWithoutALoad() async throws {
        let songs = Self.fixture(prefix: "dl6r")
        let (library, storage) = try makeLaunchedTwin("dl6r", songs: songs)
        let sync = try await prepareSync(for: library, storage: storage)
        let loadedUploaded = await sync.uploadAutomaticallyIfNeeded(trigger: "test")
        XCTAssertTrue(loadedUploaded)
        let loadedPayload = try XCTUnwrap(cloud.uploadedPayloads.last)

        let before = try await releaseForReal(library)
        XCTAssertTrue(library.exportsWithoutTheSongModel)
        useFreshBookkeeping()
        let releasedUploaded = await sync.uploadAutomaticallyIfNeeded(trigger: "test")
        XCTAssertTrue(releasedUploaded)
        XCTAssertEqual(Array(events().suffix(2)), ["started: export", "done: export"])
        XCTAssertEqual(cloud.uploadedPayloads.last, loadedPayload, "released: the same bytes as loaded")
        assertNoLoadAndNoArrayRead(library, since: before, "released upload")

        // Never loaded: a launch from a copy of a persisted library that never loads the model.
        let (source, sourceDirectory) = try await launchFixture("dl6n", songs: Self.fixture(prefix: "dl6n"))
        try writeSources(in: sourceDirectory)
        let sourceSync = CountingSync(directory: sourceDirectory, library: source)
        useFreshBookkeeping()
        let sourceUploaded = await sourceSync.uploadAutomaticallyIfNeeded(trigger: "test")
        XCTAssertTrue(sourceUploaded)
        let launchedPayload = try XCTUnwrap(cloud.uploadedPayloads.last)
        let copy = try copyOfDirectory(sourceDirectory, "dl6n-copy")
        let neverLoaded = await launch(copy, unloaded: true)
        try await waitUntilUsable(neverLoaded)
        XCTAssertTrue(neverLoaded.exportsWithoutTheSongModel)
        let neverBefore = try await releaseForReal(neverLoaded)
        let neverSync = CountingSync(directory: copy, library: neverLoaded)
        useFreshBookkeeping()
        let neverUploaded = await neverSync.uploadAutomaticallyIfNeeded(trigger: "test")
        XCTAssertTrue(neverUploaded)
        XCTAssertEqual(Array(events().suffix(2)), ["started: export", "done: export"])
        let neverPayload = try XCTUnwrap(cloud.uploadedPayloads.last)
        XCTAssertEqual(try Self.comparable(neverPayload), try Self.comparable(launchedPayload),
                       "never loaded: the same library as the launch that loaded")
        assertNoLoadAndNoArrayRead(neverLoaded, since: neverBefore, "never-loaded upload")
    }

    // MARK: - The coordinator: background time only while an upload is owed, released at every end

    func testTheCoordinatorHoldsBackgroundTimeOnlyWhileAnUploadIsOwedAndReleasesItAtEveryEnd() async throws {
        let fake = FakeUploadEnvironment()
        let coordinator = LifecycleSnapshotUploadCoordinator(environment: fake.environment)
        func schedule(after delay: Duration = .milliseconds(20)) {
            coordinator.schedule(
                trigger: "background", after: delay, syncEnabled: true, hasPendingSmallState: false,
                mayUpload: { true }, persist: { true }
            )
        }

        // Nothing owed: the time held while that is worked out (off the main thread, DL9) is returned at once;
        // one skip line, nothing scheduled.
        fake.owed = false
        coordinator.sceneWillSettleInBackground(syncEnabled: true, isPlaybackActive: false)
        XCTAssertEqual(fake.begun, 1, "held while the outlook is worked out")
        try await waitUntil("returned: nothing owed") { fake.ended == 1 }
        schedule()
        try await waitUntil("one skip line") { fake.skipped == ["background"] }
        XCTAssertFalse(coordinator.holdsBackgroundTime)
        // Playing (the process stays awake by itself) or sync off: no background time, nothing worked out.
        fake.owed = true
        coordinator.sceneWillSettleInBackground(syncEnabled: true, isPlaybackActive: true)
        coordinator.sceneWillSettleInBackground(syncEnabled: false, isPlaybackActive: false)
        XCTAssertEqual(fake.begun, 1)
        XCTAssertEqual(fake.outlooks, 2)
        // Too large for an ordinary background grant: returned as well, nothing scheduled.
        fake.feasible = false
        coordinator.sceneWillSettleInBackground(syncEnabled: true, isPlaybackActive: false)
        try await waitUntil("returned: infeasible") { fake.ended == 2 }
        schedule()
        try await waitUntil("second skip line") { fake.skipped == ["background", "background"] }
        fake.feasible = true

        // Owed: time from `.background`, through the settle and the upload, returned when it ends.
        coordinator.sceneWillSettleInBackground(syncEnabled: true, isPlaybackActive: false)
        XCTAssertEqual(fake.begun, 3)
        XCTAssertTrue(coordinator.holdsBackgroundTime)
        schedule()
        try await waitUntil("the upload started") { fake.uploadsStarted == 1 }
        XCTAssertTrue(coordinator.holdsBackgroundTime, "held while the upload runs")
        fake.finishUpload()
        try await waitUntil("the time was returned") { fake.ended == 3 }
        XCTAssertFalse(coordinator.holdsBackgroundTime)

        // The scene comes back before the timer: nothing starts, the upload is told why, the time is returned.
        coordinator.sceneWillSettleInBackground(syncEnabled: true, isPlaybackActive: false)
        schedule(after: .seconds(5))
        try await waitUntil("decided to upload") { fake.outlooks == 8 }
        coordinator.cancelScheduledUpload(reason: "the scene became active")
        XCTAssertEqual(fake.ended, 4)
        try await waitUntil("the cancel reached the upload") { fake.cancelReasons == ["the scene became active"] }
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(fake.uploadsStarted, 1, "the cancelled timer never started an upload")

        // The scene comes back while it is still being worked out: nothing starts, no skip line, returned once.
        fake.holdsOutlook = true
        coordinator.sceneWillSettleInBackground(syncEnabled: true, isPlaybackActive: false)
        schedule()
        try await waitUntil("being worked out") { fake.heldOutlookCount == 2 }
        coordinator.cancelScheduledUpload(reason: "the scene became active")
        XCTAssertEqual(fake.ended, 5)
        fake.releaseOutlooks()
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(fake.uploadsStarted, 1)
        XCTAssertEqual(fake.skipped.count, 2)
        XCTAssertEqual(fake.ended, 5)
        XCTAssertFalse(coordinator.holdsBackgroundTime)

        // The system takes the time back during the upload: returned at once, the upload is told; no second end later.
        coordinator.sceneWillSettleInBackground(syncEnabled: true, isPlaybackActive: false)
        schedule()
        try await waitUntil("the second upload started") { fake.uploadsStarted == 2 }
        fake.expire()
        XCTAssertEqual(fake.ended, 6, "returned inside the expiry handler")
        try await waitUntil("the expiry reached the upload") { fake.cancelReasons.last == "background time expired" }
        fake.finishUpload()
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(fake.ended, 6, "returned only once")

        // Time taken but the settle never schedules (playback began meanwhile): returned after the grace.
        coordinator.sceneWillSettleInBackground(syncEnabled: true, isPlaybackActive: false)
        XCTAssertEqual(fake.begun, 7)
        try await waitUntil("returned after the settle grace") { fake.ended == 7 }
    }
}
