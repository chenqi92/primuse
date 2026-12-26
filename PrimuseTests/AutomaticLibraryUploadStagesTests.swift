import CloudKit
import Foundation
import os
import PrimuseKit
import XCTest
@testable import Primuse

/// DL7:自动整库上传按段做、按段留(导出、整理的检查点、快照、交给系统的传输),做完的不重做;剩下的后台时间做不完下一段
/// 就当场还回去;传的那段交给系统的长时操作,App 挂起、退出之后接上再记账。CloudKit 是假的(`FakeUploadDatabase`),
/// 后台时间是假的(按解出的页数倒数),小样例按每页 2 首整理,好在每一页之间停。
@MainActor
final class AutomaticLibraryUploadStagesTests: AutomaticLibraryUploadTestCase {
    // MARK: - The whole sequence over several backgrounds

    /// 一座「大」曲库(按段做)四次进后台、一次回来:导出留下、整理停在第 2 页(时间不够)、两次被打断(第二遍里)都从检查点
    /// 接着做、整理完留下快照、交给系统(时间不够等结果)、App 被挂起后退出、系统那边传完、回来时接上 → 记一次「传过」,
    /// 留着的文件全删;一共只导出一次,传上去的字节与一口气整理的相同。
    func testALargeLibraryUploadsInStagesOverSeveralBackgroundsAndIsBookedOnceAtTheReturn() async throws {
        let songs = Self.fixture(prefix: "dl7a")
        let (library, storage) = try makeLaunchedTwin("dl7a", songs: songs)
        let sync = try await prepareSync(for: library, storage: storage)
        let expected = try await expectedPayload(of: library, storage: storage)
        let clock = forceStages()
        let followUps = OSAllocatedUnfairLock(initialState: 0)
        LibrarySnapshotSync.transferFollowUpForTesting = { _ in followUps.withLock { $0 += 1 } }
        cloud.systemBehaviour = .hold
        let now = Date()

        // Background 1: the export is kept, two pages are prepared, then the time runs out.
        clock.stop(afterMorePages: 2)
        let first = await sync.uploadAutomaticallyIfNeeded(now: now, trigger: "background", budget: clock.budget)
        XCTAssertFalse(first)
        XCTAssertEqual(events(), ["started: export", "saved: export", "saved: preparation", "gave back: preparation"])
        XCTAssertEqual(sync.exports, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: sync.base.keptExportURL.path))
        XCTAssertTrue(sync.shouldAttemptAutomaticUpload(now: now), "progress: resumed at the next opportunity, not after an hour")

        // Background 2 and 3: resumed from the checkpoint, each cut short by the scene in the second pass.
        for (cancelAt, label) in [(2, "second background"), (6, "third background")] {
            resetEvents()
            clock.reset()
            let base = sync.base
            PortableSnapshotPreparationTesting.pageDidDecode = { pass, songs in
                clock.tick()
                guard pass == 2, songs == cancelAt else { return }
                _ = base.automaticUploadMayBeCancelled(reason: "the scene became active")
                withUnsafeCurrentTask { $0?.cancel() }
            }
            let cut = await Task { await sync.uploadAutomaticallyIfNeeded(now: now, trigger: "background", budget: clock.budget) }.value
            XCTAssertFalse(cut, label)
            XCTAssertEqual(events(), ["started: preparation checkpoint", "resumed: preparation", "saved: preparation",
                                      "cancelled: preparation"], label)
            XCTAssertEqual(sync.exports, 1, "\(label): no second export")
        }

        // Background 4: the preparation finishes; the transfer is handed to the system; its result does not come in time.
        resetEvents()
        clock.reset()
        PortableSnapshotPreparationTesting.pageDidDecode = { _, _ in clock.tick() }
        clock.left = 1_500
        let fourth = await sync.uploadAutomaticallyIfNeeded(now: now, trigger: "background", budget: clock.budget)
        XCTAssertFalse(fourth)
        XCTAssertEqual(events(), ["started: preparation checkpoint", "resumed: preparation", "saved: snapshot",
                                  "handed over", "gave back: transfer"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: sync.base.keptExportURL.path), "the export is gone once the snapshot is kept")
        XCTAssertFalse(FileManager.default.fileExists(atPath: sync.base.keptPreparationDirectory.path))
        XCTAssertEqual(cloud.longLivedStarts.count, 1)
        XCTAssertTrue(cloud.uploadedPayloads.isEmpty, "nothing confirmed yet")
        XCTAssertTrue(sync.base.hasPendingAutomaticUpload(), "not booked before the server confirms")

        // The app is suspended and then terminated; the system finishes the upload meanwhile.
        cloud.dropCompletions()
        AutomaticTransferWatch.shared.forgetEverythingForTesting()
        cloud.finishSystemOperation(nil, .success(()))

        // The return: re-attached, the result is booked, the catalog record and credentials follow.
        resetEvents()
        await sync.base.reattachAutomaticTransferIfNeeded()
        try await waitUntil("the follow-up was asked for") { followUps.withLock { $0 } == 1 }
        XCTAssertEqual(Set(events()), ["re-attached", "transfer finished: saved"])
        let followUp = await sync.uploadAutomaticallyIfNeeded(now: now, trigger: "transfer finished")
        XCTAssertTrue(followUp)
        XCTAssertEqual(Array(events().suffix(2)), ["started: saved device record", "done: saved device record"])
        XCTAssertEqual(cloud.uploadedPayloads, [expected], "one device record, the bytes an uninterrupted preparation gives")
        XCTAssertEqual(cloud.savedRecordNames.filter { $0.hasPrefix("library-snapshot.") }.count, 1)
        XCTAssertTrue(cloud.savedRecordNames.contains("library-snapshot"), "the singleton record after the device record")
        XCTAssertEqual(cloud.longLivedStarts.count, 1, "never handed over twice")
        XCTAssertEqual(sync.exports, 1)
        XCTAssertFalse(sync.base.hasPendingAutomaticUpload(), "booked once")
        XCTAssertFalse(FileManager.default.fileExists(atPath: sync.base.keptUploadDirectory.path), "every kept file is gone")
        let again = await sync.uploadAutomaticallyIfNeeded(now: now, trigger: "background")
        XCTAssertFalse(again)
        XCTAssertEqual(events().last, "skipped: nothing owed")
    }

    // MARK: - Re-attached: failed, lost and saved, lost and not saved

    /// 交给系统之后 App 退出,回来接上时:系统那边答了失败 → 留着的快照按间隔再传;找不到操作而服务器上的记录就是这一次存的
    /// → 当成收下了、接着传单例记录;找不到、服务器上也不是这一次的 → 下一个时机重新交出去。
    func testAReattachedTransferThatFailedOrWasLostIsBookedCorrectly() async throws {
        let songs = Self.fixture(prefix: "dl7l")
        let (library, storage) = try makeLaunchedTwin("dl7l", songs: songs)
        let sync = try await prepareSync(for: library, storage: storage)
        let expected = try await expectedPayload(of: library, storage: storage)
        let clock = forceStages()
        let followUps = OSAllocatedUnfairLock(initialState: 0)
        LibrarySnapshotSync.transferFollowUpForTesting = { _ in followUps.withLock { $0 += 1 } }
        func handOverAndDie(at now: Date, _ label: String) async {
            cloud.systemBehaviour = .hold
            clock.reset()
            clock.left = 1_500
            resetEvents()
            _ = await sync.uploadAutomaticallyIfNeeded(now: now, trigger: "background", budget: clock.budget)
            XCTAssertEqual(Array(events().suffix(2)), ["handed over", "gave back: transfer"], label)
            cloud.dropCompletions()
            AutomaticTransferWatch.shared.forgetEverythingForTesting()
            resetEvents()
        }
        let now = Date()

        // 1. The server answered with a failure while the app was gone: booked at the return, the snapshot waits the interval.
        await handOverAndDie(at: now, "failed")
        cloud.finishSystemOperation(nil, .failure(CKError(.networkFailure)))
        await sync.base.reattachAutomaticTransferIfNeeded()
        try await waitUntil("the failure was booked") { self.events().contains("transfer finished: failed") }
        XCTAssertNil(sync.base.automaticTransferRecord())
        XCTAssertTrue(sync.base.hasMatchingKeptStage(), "the snapshot stays")
        XCTAssertFalse(sync.shouldAttemptAutomaticUpload(now: now), "a server failure waits the interval")
        XCTAssertTrue(cloud.uploadedPayloads.isEmpty)

        // 2. Lost, but the server has this upload's device record: booked as saved; the follow-up sends the singleton.
        // (The interval is counted from when the failure was booked, a few seconds after `now`.)
        let later = now.addingTimeInterval(AutomaticLibraryUploadPolicy.retryInterval + 300)
        await handOverAndDie(at: later, "lost, saved")
        cloud.loseOperations(savedOnServer: true)
        await sync.base.reattachAutomaticTransferIfNeeded()
        try await waitUntil("the follow-up was asked for") { followUps.withLock { $0 } == 1 }
        XCTAssertEqual(events(), ["re-attached: lost, saved", "transfer finished: saved"])
        let booked = await sync.uploadAutomaticallyIfNeeded(now: later, trigger: "transfer finished")
        XCTAssertTrue(booked)
        XCTAssertEqual(events().last, "done: saved device record")
        XCTAssertEqual(cloud.uploadedPayloads, [expected])
        XCTAssertFalse(sync.base.hasPendingAutomaticUpload())

        // 3. Lost and the server's record is an older one: handed over again at the next opportunity, then done.
        _ = library.createPlaylist(name: "Changed", songIDs: [songs[4].id])
        guard case .success = await library.persistNowAndWait() else { return XCTFail("did not persist") }
        let changedExpected = try await expectedPayload(of: library, storage: storage)
        await handOverAndDie(at: later, "lost, not saved")
        cloud.loseOperations(savedOnServer: false)
        await sync.base.reattachAutomaticTransferIfNeeded()
        try await waitUntil("the loss was booked") { self.events().contains("transfer finished: failed") }
        XCTAssertTrue(events().contains("re-attached: lost"))
        XCTAssertNil(sync.base.automaticTransferRecord())
        XCTAssertTrue(sync.shouldAttemptAutomaticUpload(now: later), "owed again at once")
        cloud.systemBehaviour = .answer(.success(()))
        let resent = await sync.uploadAutomaticallyIfNeeded(now: later, trigger: "background")
        XCTAssertTrue(resent)
        XCTAssertEqual(cloud.uploadedPayloads.count, 2)
        XCTAssertEqual(cloud.uploadedPayloads.last, changedExpected)
        XCTAssertEqual(followUps.withLock { $0 }, 1)
    }

    // MARK: - 等系统传完

    /// 前台的自动上传不限时,也只等系统到上限:到点让出位置,传完时由系统那边的回调入账,不算失败。
    func testAnUnlimitedAutomaticUploadStopsWaitingAtTheCap() async throws {
        let (library, storage) = try makeLaunchedTwin("cap", songs: Self.fixture(prefix: "cap"))
        let sync = try await prepareSync(for: library, storage: storage)
        _ = forceStages()
        let followUps = OSAllocatedUnfairLock(initialState: 0)
        LibrarySnapshotSync.transferFollowUpForTesting = { _ in followUps.withLock { $0 += 1 } }
        LibrarySnapshotSync.unlimitedTransferWaitCapForTesting = .milliseconds(200)
        cloud.systemBehaviour = .hold

        let finished = await sync.uploadAutomaticallyIfNeeded(trigger: "foreground")
        XCTAssertFalse(finished)
        XCTAssertEqual(Array(events().suffix(2)), ["handed over", "gave back: transfer"])
        XCTAssertTrue(cloud.cancelledOperations.isEmpty, "传输还在走")
        cloud.finishSystemOperation(nil, .success(()))
        try await waitUntil("the transfer was booked") { followUps.withLock { $0 } == 1 }
        XCTAssertEqual(events().last, "transfer finished: saved")
    }

    /// 同一个上限不能用在用户点的「发送」上:它加入了正在传的那次自动上传,就要等到真结果。
    /// 到点让出去的话,界面报失败,而曲库其实还在往上传。
    func testAnExplicitUploadThatJoinedWaitsForTheRealResultPastTheCap() async throws {
        let (library, storage) = try makeLaunchedTwin("join", songs: Self.fixture(prefix: "join"))
        let sync = try await prepareSync(for: library, storage: storage)
        _ = forceStages()
        LibrarySnapshotSync.unlimitedTransferWaitCapForTesting = .milliseconds(1_500)
        cloud.systemBehaviour = .hold

        let automatic = Task { await sync.uploadAutomaticallyIfNeeded(trigger: "foreground") }
        try await waitUntil("the transfer was handed over") { self.events().contains("handed over") }
        let explicit = Task { await sync.base.uploadNowResult(owner: .explicit) }
        try await Task.sleep(for: .milliseconds(2_500))
        XCTAssertFalse(events().contains("gave back: transfer"), "过了上限还在等")
        cloud.finishSystemOperation(nil, .success(()))
        let result = await explicit.value
        guard case .success = result else { return XCTFail("the joined upload reported \(result)") }
        let automaticFinished = await automatic.value
        XCTAssertTrue(automaticFinished)
        XCTAssertEqual(cloud.longLivedStarts.count, 1, "还是同一次传输")
    }

    // MARK: - A changed library (song rows)

    func testReplacingAnActiveUploadCancelsOnlyTheOldSnapshot() async throws {
        let songs = Self.fixture(prefix: "replace")
        let (library, storage) = try makeLaunchedTwin("replace", songs: songs)
        let sync = try await prepareSync(for: library, storage: storage)
        let clock = forceStages()
        clock.left = 1_500
        cloud.systemBehaviour = .hold
        let now = Date()
        _ = await sync.uploadAutomaticallyIfNeeded(now: now, trigger: "background", budget: clock.budget)
        let old = try XCTUnwrap(sync.base.automaticTransferRecord())
        XCTAssertTrue(AutomaticTransferWatch.shared.isWatching(old.operationID))
        _ = library.createPlaylist(name: "New snapshot", songIDs: [songs[0].id])
        guard case .success = await library.persistNowAndWait() else { return XCTFail("did not persist") }
        let expected = try await expectedPayload(of: library, storage: storage)
        resetEvents()
        cloud.systemBehaviour = .answer(.success(()))
        let uploaded = await sync.uploadAutomaticallyIfNeeded(
            now: now.addingTimeInterval(AutomaticLibraryUploadPolicy.retryInterval + 300), trigger: "background"
        )
        XCTAssertTrue(uploaded, "\(events())")
        XCTAssertEqual(cloud.cancelledOperations, [old.operationID])
        XCTAssertFalse(AutomaticTransferWatch.shared.isWatching(old.operationID))
        XCTAssertFalse(events().contains("transfer finished: failed"))
        XCTAssertEqual(cloud.longLivedStarts.count, 2)
        XCTAssertEqual(cloud.uploadedPayloads, [expected])
        XCTAssertNil(sync.base.automaticTransferRecord())
    }

    func testLateCallbackCannotFinishAnotherOperationWithTheSameTimestamp() async throws {
        let (library, storage) = try makeLaunchedTwin("late", songs: Self.fixture(prefix: "late"))
        let sync = try await prepareSync(for: library, storage: storage)
        let clock = forceStages()
        clock.left = 1_500
        cloud.systemBehaviour = .hold
        _ = await sync.uploadAutomaticallyIfNeeded(trigger: "background", budget: clock.budget)
        let current = try XCTUnwrap(sync.base.automaticTransferRecord())
        sync.base.automaticTransferDidFinish(
            operationIDFromCompletion: "old", outcome: .failed(LongLivedUploadSaveFailure(CKError(.operationCancelled))),
            expected: current.modifiedAt
        )
        XCTAssertEqual(sync.base.automaticTransferRecord(), current)
        XCTAssertTrue(AutomaticTransferWatch.shared.isWatching(current.operationID))
        XCTAssertFalse(events().contains("transfer finished: failed"))
    }

    /// 歌曲行在两次之间变了(修订号前进):留着的导出与检查点对不上,删掉;新的导出照间隔,之后整份重来,传的是变了之后的曲库。
    func testAChangedLibraryDiscardsTheKeptStagesAndExportsAgain() async throws {
        let songs = Self.fixture(prefix: "dl7c")
        let (library, storage) = try makeLaunchedTwin("dl7c", songs: songs)
        let sync = try await prepareSync(for: library, storage: storage)
        let clock = forceStages()
        let now = Date()
        clock.stop(afterMorePages: 2)
        _ = await sync.uploadAutomaticallyIfNeeded(now: now, trigger: "background", budget: clock.budget)
        XCTAssertTrue(sync.base.hasMatchingKeptStage())

        var updated = songs[0]
        updated.title = "Updated Song Title"
        library.addSongs([updated], affectedSourceIDs: [updated.sourceID], notifyRemovals: false, pruneMissingSongs: false)
        await library.waitForPendingIndex()
        await library.waitForCatalogMirror()
        guard case .success = await library.persistNowAndWait() else { return XCTFail("did not persist") }
        XCTAssertFalse(sync.base.hasMatchingKeptStage(), "the kept export no longer matches once a song row changed")
        resetEvents()
        _ = await sync.uploadAutomaticallyIfNeeded(now: now, trigger: "background", budget: clock.budget)
        XCTAssertEqual(events(), ["discarded: export", "skipped: export cadence"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: sync.base.keptExportURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: sync.base.keptPreparationDirectory.path))

        resetEvents()
        clock.reset()
        let later = now.addingTimeInterval(AutomaticLibraryUploadPolicy.retryInterval + 1)
        let uploaded = await sync.uploadAutomaticallyIfNeeded(now: later, trigger: "background")
        XCTAssertTrue(uploaded)
        XCTAssertEqual(events().first, "started: export")
        XCTAssertEqual(events().last, "done: export")
        XCTAssertEqual(sync.exports, 2)
        let expected = try await expectedPayload(of: library, storage: storage)
        XCTAssertEqual(cloud.uploadedPayloads.last, expected, "the changed library was uploaded")
    }

    // MARK: - Every interruption point

    /// 每一个停下的地方(导出期间、两遍的每一页之后、收尾之前、两段之间、传的时候系统取消)停一次再做完:导出从不重做,
    /// 传上去的字节都与一口气整理的相同。
    func testEveryInterruptionPointResumesWithoutRepeatingAndUploadsTheSameBytes() async throws {
        let songs = Self.fixture(prefix: "dl7i")
        let (library, storage) = try makeLaunchedTwin("dl7i", songs: songs)
        let sync = try await prepareSync(for: library, storage: storage)
        let expected = try await expectedPayload(of: library, storage: storage)
        _ = forceStages()
        let pagesPerPass = (songs.count + 1) / 2

        enum Point: CustomStringConvertible {
            case export, page(pass: Int, songs: Int), betweenStages, transfer
            var description: String {
                switch self {
                case .export: return "during the export"
                case .page(let pass, let songs): return "after pass \(pass) page ending at song \(songs)"
                case .betweenStages: return "between the preparation and the transfer"
                case .transfer: return "during the transfer"
                }
            }
        }
        var points: [Point] = [.export, .betweenStages, .transfer]
        for pass in 1...2 {
            for page in 1...pagesPerPass { points.append(.page(pass: pass, songs: min(page * 2, songs.count))) }
        }
        for point in points {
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
            case .transfer:
                cloud.systemBehaviour = .answer(.failure(CKError(.operationCancelled)))
            }
            let cut = await Task { await sync.uploadAutomaticallyIfNeeded(trigger: "background") }.value
            XCTAssertFalse(cut, "\(point)")
            XCTAssertTrue(events().contains { $0.hasPrefix("cancelled: ") }, "\(point): \(events())")
            sync.onExport = nil
            PortableSnapshotPreparationTesting.pageDidDecode = nil
            cloud.systemBehaviour = .answer(.success(()))
            var done = false
            for _ in 0..<3 where !done {
                done = await sync.uploadAutomaticallyIfNeeded(trigger: "background")
            }
            XCTAssertTrue(done, "\(point): finished after the interruption: \(events())")
            XCTAssertEqual(sync.exports - exportsBefore, 1, "\(point): the export is never repeated")
            XCTAssertEqual(cloud.uploadedPayloads, [expected], "\(point): the same bytes")
            XCTAssertFalse(FileManager.default.fileExists(atPath: sync.base.keptUploadDirectory.path), "\(point): nothing left")
        }
    }

    // MARK: - Time given back

    /// 剩下的时间放不下下一段时当场结束(不导出、不接着整理、不等传输结果),记一行为什么;一段都没存下的连着两次之后按间隔等。
    func testTimeIsGivenBackAtOnceWhenTheNextStageCannotFinish() async throws {
        let songs = Self.fixture(prefix: "dl7g")
        let (library, storage) = try makeLaunchedTwin("dl7g", songs: songs)
        let sync = try await prepareSync(for: library, storage: storage)
        let clock = forceStages()
        let now = Date()

        // The export (measured at 30 s on this device) does not fit in 10 s.
        sync.base.automaticUploadTimings = AutomaticUploadTimeBudget.Measurements(exportMilliseconds: 30_000)
        clock.left = 10_000
        _ = await sync.uploadAutomaticallyIfNeeded(now: now, trigger: "background", budget: clock.budget)
        XCTAssertEqual(events(), ["started: export", "gave back: export"])
        XCTAssertEqual(sync.exports, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: sync.base.keptUploadDirectory.path), "nothing written")
        XCTAssertTrue(sync.shouldAttemptAutomaticUpload(now: now), "no progress once: owed")
        _ = await sync.uploadAutomaticallyIfNeeded(now: now, trigger: "background", budget: clock.budget)
        XCTAssertFalse(sync.shouldAttemptAutomaticUpload(now: now), "no progress twice: the interval")

        // A kept export, but the next page (9 s) does not fit in 5 s: given back before the checkpoint is even read.
        useFreshBookkeeping()
        clock.left = 60_000
        clock.reset()
        clock.stop(afterMorePages: 2)
        _ = await sync.uploadAutomaticallyIfNeeded(now: now, trigger: "background", budget: clock.budget)
        XCTAssertTrue(events().contains("saved: preparation"))
        resetEvents()
        clock.reset()
        clock.left = 5_000
        var timings = sync.base.automaticUploadTimings
        timings.preparationPageMilliseconds = 9_000
        sync.base.automaticUploadTimings = timings
        _ = await sync.uploadAutomaticallyIfNeeded(now: now, trigger: "background", budget: clock.budget)
        XCTAssertEqual(events(), ["started: preparation checkpoint", "gave back: preparation"])
        XCTAssertEqual(clock.pages, 0, "no page was decoded")

        // The preparation fits, but the transfer (1 byte per second) does not: handed over, not waited for.
        resetEvents()
        timings.preparationPageMilliseconds = 1
        timings.transferBytesPerSecond = 1
        sync.base.automaticUploadTimings = timings
        cloud.systemBehaviour = .hold
        clock.left = 60_000
        let started = ContinuousClock.now
        _ = await sync.uploadAutomaticallyIfNeeded(now: now, trigger: "background", budget: clock.budget)
        XCTAssertEqual(Array(events().suffix(3)), ["saved: snapshot", "handed over", "gave back: transfer"])
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(10), "did not wait for the transfer")
    }

    // MARK: - Processor use in the background

    /// REQ-498:后台不限时间的整理(空闲处理任务、放着歌退到后台)每一页之后都按用掉的处理器时间歇一次,交出的字节不变;
    /// 前台、只有二十几秒的后台时间不歇。
    func testAnUnlimitedBackgroundPreparationRestsAfterEveryPage() async throws {
        let songs = Self.fixture(prefix: "r498")
        let (library, storage) = try makeLaunchedTwin("r498", songs: songs)
        let sync = try await prepareSync(for: library, storage: storage)
        let expected = try await expectedPayload(of: library, storage: storage)
        let clock = forceStages()
        let pages = (songs.count + 1) / 2 * 2

        func upload(inBackground: Bool, trigger: String, budget: AutomaticUploadBudget) async -> Int {
            useFreshBookkeeping()
            sync.base.removeKeptPayload()
            cloud = FakeUploadDatabase()
            LibrarySnapshotSync.uploadDatabaseForTesting = cloud
            clock.reset()
            LibrarySnapshotSync.isAppInBackgroundForTesting = inBackground
            LibrarySnapshotSync.preparationRestsForTesting = []
            let uploaded = await sync.uploadAutomaticallyIfNeeded(trigger: trigger, budget: budget)
            XCTAssertTrue(uploaded, "\(trigger): \(events())")
            XCTAssertEqual(cloud.uploadedPayloads, [expected], "\(trigger): the same bytes")
            return LibrarySnapshotSync.preparationRestsForTesting?.count ?? -1
        }
        let processing = await upload(inBackground: true, trigger: "background-processing", budget: .unlimited)
        XCTAssertEqual(processing, pages, "the system's processing task")
        let playing = await upload(inBackground: true, trigger: "background", budget: .unlimited)
        XCTAssertEqual(playing, pages, "in the background while music plays")
        let foreground = await upload(inBackground: false, trigger: "lifecycle", budget: .unlimited)
        XCTAssertEqual(foreground, 0, "in front")
        let shortGrant = await upload(inBackground: true, trigger: "background", budget: clock.budget)
        XCTAssertEqual(shortGrant, 0, "a short background grant")
    }

    // MARK: - Small libraries, explicit uploads, released and never-loaded, a failed catalog read

    /// 小曲库(导出不到 8 MiB)照以前一路做完:不留导出、不存检查点、不交给系统的长时操作。
    func testASmallLibraryRunsStraightThroughWithoutKeptStages() async throws {
        let songs = Self.fixture(prefix: "dl7s")
        let (library, storage) = try makeLaunchedTwin("dl7s", songs: songs)
        let sync = try await prepareSync(for: library, storage: storage)
        let exportURL = sync.base.keptExportURL
        let preparationURL = sync.base.keptPreparationDirectory
        let sawStageFiles = OSAllocatedUnfairLock(initialState: false)
        PortableSnapshotPreparationTesting.pageDidDecode = { _, _ in
            if FileManager.default.fileExists(atPath: exportURL.path) || FileManager.default.fileExists(atPath: preparationURL.path) {
                sawStageFiles.withLock { $0 = true }
            }
        }
        let uploaded = await sync.uploadAutomaticallyIfNeeded(trigger: "background", budget: AutomaticUploadBudget { 20_000 })
        XCTAssertTrue(uploaded)
        XCTAssertEqual(events(), ["started: export", "done: export"])
        XCTAssertFalse(sawStageFiles.withLock { $0 }, "no export or checkpoint written while preparing")
        XCTAssertTrue(cloud.longLivedStarts.isEmpty, "a small record is saved directly, as before")
        let expected = try await expectedPayload(of: library, storage: storage)
        XCTAssertEqual(cloud.uploadedPayloads, [expected])
    }

    /// 显式上传(设置里的「立即同步」、发到 Apple TV)照旧:不用留着的段、重新导出、直接存;确认之后留着的一并删掉。
    func testExplicitUploadsAreUnchangedAndClearTheKeptStages() async throws {
        let songs = Self.fixture(prefix: "dl7e")
        let (library, storage) = try makeLaunchedTwin("dl7e", songs: songs)
        let sync = try await prepareSync(for: library, storage: storage)
        let clock = forceStages()
        clock.stop(afterMorePages: 2)
        _ = await sync.uploadAutomaticallyIfNeeded(trigger: "background", budget: clock.budget)
        XCTAssertTrue(sync.base.hasMatchingKeptStage())
        XCTAssertEqual(sync.exports, 1)

        guard case .success = await sync.base.uploadNowResult(owner: .explicit) else { return XCTFail("the explicit upload") }
        XCTAssertEqual(sync.exports, 2, "a fresh export, the kept one is not used")
        XCTAssertTrue(cloud.longLivedStarts.isEmpty, "saved directly")
        let expected = try await expectedPayload(of: library, storage: storage)
        XCTAssertEqual(cloud.uploadedPayloads, [expected])
        XCTAssertFalse(sync.base.hasPendingAutomaticUpload())
        XCTAssertFalse(FileManager.default.fileExists(atPath: sync.base.keptUploadDirectory.path))
    }

    /// 模型真放掉之后、从没装过模型的启动:导出从曲库目录来,按段做完的与装着时的相同,不装模型、不读整库数组。
    func testReleasedAndNeverLoadedLibrariesUploadInStagesWithoutALoad() async throws {
        let songs = Self.fixture(prefix: "dl7r")
        let (library, storage) = try makeLaunchedTwin("dl7r", songs: songs)
        let sync = try await prepareSync(for: library, storage: storage)
        let loadedPayload = try await expectedPayload(of: library, storage: storage)
        let before = try await releaseForReal(library)
        XCTAssertTrue(library.exportsWithoutTheSongModel)
        let clock = forceStages()
        clock.stop(afterMorePages: 3)
        _ = await sync.uploadAutomaticallyIfNeeded(trigger: "background", budget: clock.budget)
        XCTAssertEqual(events(), ["started: export", "saved: export", "saved: preparation", "gave back: preparation"])
        clock.reset()
        let released = await sync.uploadAutomaticallyIfNeeded(trigger: "background", budget: clock.budget)
        XCTAssertTrue(released)
        XCTAssertEqual(cloud.uploadedPayloads, [loadedPayload], "released: the same bytes as loaded")
        assertNoLoadAndNoArrayRead(library, since: before, "released staged upload")

        let (source, sourceDirectory) = try await launchFixture("dl7n", songs: Self.fixture(prefix: "dl7n"))
        try writeSources(in: sourceDirectory)
        useFreshBookkeeping()
        let sourceSync = CountingSync(directory: sourceDirectory, library: source)
        _ = await sourceSync.uploadAutomaticallyIfNeeded(trigger: "test")
        let launchedPayload = try XCTUnwrap(cloud.uploadedPayloads.last)
        let copy = try copyOfDirectory(sourceDirectory, "dl7n-copy")
        let neverLoaded = await launch(copy, unloaded: true)
        try await waitUntilUsable(neverLoaded)
        let neverBefore = try await releaseForReal(neverLoaded)
        let neverSync = CountingSync(directory: copy, library: neverLoaded)
        useFreshBookkeeping()
        clock.reset()
        clock.stop(afterMorePages: 2)
        _ = await neverSync.uploadAutomaticallyIfNeeded(trigger: "background", budget: clock.budget)
        clock.reset()
        let neverUploaded = await neverSync.uploadAutomaticallyIfNeeded(trigger: "background", budget: clock.budget)
        XCTAssertTrue(neverUploaded)
        XCTAssertEqual(neverSync.exports, 1)
        XCTAssertEqual(try Self.comparable(try XCTUnwrap(cloud.uploadedPayloads.last)), try Self.comparable(launchedPayload),
                       "never loaded: the same library as the launch that loaded")
        assertNoLoadAndNoArrayRead(neverLoaded, since: neverBefore, "never-loaded staged upload")
    }

    /// 曲库目录答不了(导出 `.unavailable`):什么都不传、什么都不留,按导出的间隔再试。
    func testACatalogThatCannotAnswerUploadsNothingAndKeepsNothing() async throws {
        let songs = Self.fixture(prefix: "dl7u")
        let (library, storage) = try makeLaunchedTwin("dl7u", songs: songs)
        let sync = try await prepareSync(for: library, storage: storage)
        _ = forceStages()
        sync.exportIsUnavailable = true
        let now = Date()
        let uploaded = await sync.uploadAutomaticallyIfNeeded(now: now, trigger: "background")
        XCTAssertFalse(uploaded)
        XCTAssertEqual(events(), ["started: export", "failed: export"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: sync.base.keptUploadDirectory.path), "nothing kept")
        XCTAssertTrue(cloud.savedRecordNames.isEmpty, "nothing sent")
        XCTAssertFalse(sync.shouldAttemptAutomaticUpload(now: now), "the export cadence applies")
        XCTAssertTrue(sync.base.hasPendingAutomaticUpload())
    }

    // MARK: - The coordinator

    /// 留着一段时进后台不再等 8 秒;拿着后台时间时把系统说的剩余时间(减 5 秒)交给上传,没拿着就不限;回到前台接上交给系统的那次。
    func testTheCoordinatorSkipsTheWaitWithAKeptStagePassesTheDeadlineAndReattachesOnReturn() async throws {
        let fake = FakeUploadEnvironment()
        let coordinator = LifecycleSnapshotUploadCoordinator(environment: fake.environment)
        XCTAssertEqual(LifecycleSnapshotUploadCoordinator.startDelay(.seconds(8), skipsWaitWithKeptStage: true, hasKeptStage: false), .seconds(8))
        XCTAssertEqual(LifecycleSnapshotUploadCoordinator.startDelay(.seconds(8), skipsWaitWithKeptStage: true, hasKeptStage: true), .zero)
        XCTAssertEqual(LifecycleSnapshotUploadCoordinator.startDelay(.seconds(20), skipsWaitWithKeptStage: false, hasKeptStage: true), .seconds(20))

        // The kept stage is known only once the outlook is worked out (off the main thread, DL9): the 8 seconds are still skipped.
        fake.hasKeptStage = true
        fake.remaining = 27.5
        coordinator.sceneWillSettleInBackground(syncEnabled: true, isPlaybackActive: false)
        XCTAssertTrue(coordinator.holdsBackgroundTime)
        let scheduledAt = ContinuousClock.now
        coordinator.schedule(trigger: "background", after: .seconds(8), skipsWaitWithKeptStage: true, syncEnabled: true,
                             hasPendingSmallState: false, mayUpload: { true }, persist: { true })
        try await waitUntil("the upload started") { fake.uploadsStarted == 1 }
        XCTAssertLessThan(ContinuousClock.now - scheduledAt, .seconds(4), "did not wait the 8 seconds")
        let left = try XCTUnwrap(fake.budgets.last ?? nil, "a deadline while background time is held")
        XCTAssertEqual(Double(left), 22_500, accuracy: 300)
        fake.finishUpload()
        try await waitUntil("the time was returned") { !coordinator.holdsBackgroundTime }

        coordinator.schedule(trigger: "foreground", after: .zero, syncEnabled: true, hasPendingSmallState: false,
                             mayUpload: { true }, persist: { true })
        try await waitUntil("the second upload started") { fake.uploadsStarted == 2 }
        XCTAssertNil(fake.budgets.last ?? nil, "no background time held: unlimited")
        fake.finishUpload()

        coordinator.sceneDidReturnToForeground(syncEnabled: true)
        XCTAssertEqual(fake.reattached, 1)
        coordinator.sceneDidReturnToForeground(syncEnabled: false)
        XCTAssertEqual(fake.reattached, 1, "sync off: nothing to re-attach")
        // Both returns also told the upload why (a task each): wait for them while the fake is still alive.
        try await waitUntil("both cancels reached the upload") { fake.cancelReasons.count == 2 }
        withExtendedLifetime(fake) {}
    }
}

final class LongLivedUploadOperationsTests: XCTestCase {
    func testCancellationUsesTheOriginalCloudKitOperationWithoutReenqueuing() async throws {
        let operations = LongLivedUploadOperations()
        let original = CKModifyRecordsOperation()
        let id = original.operationID
        let results = OSAllocatedUnfairLock(initialState: [LongLivedUploadSaveOutcome]())
        let first = await operations.operation(id, load: { original }, enqueue: { _ in }) { outcome in
            results.withLock { $0.append(outcome) }
        }
        XCTAssertTrue(first === original)
        let existing = await operations.operation(id, load: {
            XCTFail("Already running in this process")
            return nil
        }, enqueue: { _ in XCTFail("Duplicate CloudKit registration") }, completion: nil)
        let finish = try XCTUnwrap(original.modifyRecordsResultBlock)
        existing?.cancel()
        XCTAssertTrue(original.isCancelled)
        finish(.failure(CKError(.operationCancelled)))
        XCTAssertEqual(results.withLock { $0.count }, 1)
        let afterCompletion = await operations.operation(id, load: { nil }, enqueue: { _ in
            XCTFail("The operation no longer exists")
        }, completion: nil)
        XCTAssertNil(afterCompletion)
    }

    func testConcurrentReattachmentAndCancellationShareOneCloudKitRegistration() async throws {
        let operations = LongLivedUploadOperations()
        let original = CKModifyRecordsOperation()
        let id = original.operationID
        let attempts = OSAllocatedUnfairLock(initialState: (loads: 0, submissions: 0, callbacks: 0))
        let missing = await operations.operation(id, load: { nil }, enqueue: { _ in XCTFail() }, completion: nil)
        XCTAssertNil(missing)
        await withTaskGroup(of: Void.self) { group in
            for index in 0..<32 {
                group.addTask {
                    let callback: LongLivedUploadOperations.Completion = { _ in attempts.withLock { $0.callbacks += 1 } }
                    let operation = await operations.operation(id, load: {
                        attempts.withLock { $0.loads += 1 }
                        await Task.yield()
                        return original
                    }, enqueue: { _ in attempts.withLock { $0.submissions += 1 } }, completion: index == 0 ? nil : callback)
                    XCTAssertTrue(operation === original)
                    if index == 0 { operation?.cancel() }
                }
            }
        }
        XCTAssertTrue(original.isCancelled)
        let finish = try XCTUnwrap(original.modifyRecordsResultBlock)
        finish(.failure(CKError(.operationCancelled)))
        let counts = attempts.withLock { $0 }
        XCTAssertEqual(counts.loads, 1)
        XCTAssertEqual(counts.submissions, 1)
        XCTAssertEqual(counts.callbacks, 1)
    }
}

/// 假的后台时间:解出一页记一下;到了「停在第几页之后」就只剩 0 毫秒,否则剩 `left`。
final class PageClock: @unchecked Sendable {
    private let lock = NSLock()
    private var _pages = 0
    private var _stopAt = Int.max
    private var _left = 60_000

    var pages: Int { lock.withLock { _pages } }
    var left: Int {
        get { lock.withLock { _left } }
        set { lock.withLock { _left = newValue } }
    }

    func tick() { lock.withLock { _pages += 1 } }

    /// 这一次进后台从头数,不再限页数。
    func reset() {
        lock.withLock {
            _pages = 0
            _stopAt = .max
        }
    }

    func stop(afterMorePages count: Int) {
        lock.withLock { _stopAt = _pages + count }
    }

    var budget: AutomaticUploadBudget {
        AutomaticUploadBudget { [self] in
            lock.withLock { _pages >= _stopAt ? 0 : _left }
        }
    }
}
