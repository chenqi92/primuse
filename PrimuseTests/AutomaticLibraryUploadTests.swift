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
final class AutomaticLibraryUploadTests: LibraryReleasedTwinTestCase {
    private var defaultsSuites: [String] = []
    private var credentialsChannelBefore: Any?
    private var cloud: FakeUploadDatabase!

    override func setUp() async throws {
        try await super.setUp()
        cloud = FakeUploadDatabase()
        LibrarySnapshotSync.uploadDatabaseForTesting = cloud
        useFreshBookkeeping()
        LibrarySnapshotSync.automaticUploadEventsForTesting = []
        // 凭据那一步读钥匙串、写另一条记录,与这里要看的无关:关掉那个通道(它关着时那一步直接算成功)。
        credentialsChannelBefore = UserDefaults.standard.object(forKey: CloudSyncChannel.credentials.defaultsKey)
        UserDefaults.standard.set(false, forKey: CloudSyncChannel.credentials.defaultsKey)
    }

    override func tearDown() async throws {
        LibrarySnapshotSync.uploadDatabaseForTesting = nil
        LibrarySnapshotSync.automaticUploadDefaultsForTesting = nil
        LibrarySnapshotSync.automaticUploadEventsForTesting = nil
        PortableSnapshotPreparationTesting.pageDidDecode = nil
        for suite in defaultsSuites { UserDefaults.standard.removePersistentDomain(forName: suite) }
        if let credentialsChannelBefore {
            UserDefaults.standard.set(credentialsChannelBefore, forKey: CloudSyncChannel.credentials.defaultsKey)
        } else {
            UserDefaults.standard.removeObject(forKey: CloudSyncChannel.credentials.defaultsKey)
        }
        try await super.tearDown()
    }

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
        let manifest = try XCTUnwrap(sync.base.keptUploadManifest(), "the prepared snapshot is kept")
        let notBefore = try XCTUnwrap(manifest.retryNotBefore)
        XCTAssertEqual(notBefore.timeIntervalSince(now), AutomaticLibraryUploadPolicy.retryInterval, accuracy: 30)
        XCTAssertFalse(manifest.retryIsOwed)

        // Right away: the server said no, so the interval applies (no export either).
        _ = await sync.uploadAutomaticallyIfNeeded(now: now, trigger: "test")
        XCTAssertEqual(events().last, "skipped: kept payload retry later")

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
        XCTAssertEqual(sync.base.keptUploadManifest()?.retryIsOwed, true, "the kept snapshot is owed at the next opportunity")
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
        XCTAssertFalse(neverLoaded.isReady)
        XCTAssertTrue(neverLoaded.exportsWithoutTheSongModel)
        let neverBefore = neverLoaded.songModelResidencyStatistics
        let neverSync = CountingSync(directory: copy, library: neverLoaded)
        useFreshBookkeeping()
        let neverUploaded = await neverSync.uploadAutomaticallyIfNeeded(trigger: "test")
        XCTAssertTrue(neverUploaded)
        XCTAssertEqual(Array(events().suffix(2)), ["started: export", "done: export"])
        let neverPayload = try XCTUnwrap(cloud.uploadedPayloads.last)
        XCTAssertEqual(try Self.comparable(neverPayload), try Self.comparable(launchedPayload),
                       "never loaded: the same library as the launch that loaded")
        assertNoLoadAndNoArrayRead(neverLoaded, since: neverBefore, "never-loaded upload")
        XCTAssertEqual(neverLoaded.songModelResidencyStatistics.loads, 0)
    }

    // MARK: - The coordinator: background time only while an upload is owed, released at every end

    func testTheCoordinatorHoldsBackgroundTimeOnlyWhileAnUploadIsOwedAndReleasesItAtEveryEnd() async throws {
        let fake = FakeUploadEnvironment()
        let coordinator = LifecycleSnapshotUploadCoordinator(environment: fake.environment)
        func schedule() {
            coordinator.schedule(
                trigger: "background", after: .milliseconds(20), syncEnabled: true, hasPendingSmallState: false,
                mayUpload: { true }, persist: { true }
            )
        }

        // Nothing owed: no background time, one skip line, nothing scheduled.
        fake.owed = false
        coordinator.sceneWillSettleInBackground(syncEnabled: true, isPlaybackActive: false)
        XCTAssertEqual(fake.begun, 0)
        schedule()
        XCTAssertEqual(fake.skipped, ["background"])
        // Playing: the process stays awake by itself; no background time.
        fake.owed = true
        coordinator.sceneWillSettleInBackground(syncEnabled: true, isPlaybackActive: true)
        XCTAssertEqual(fake.begun, 0)

        // Owed: time from `.background`, through the settle and the upload, returned when it ends.
        coordinator.sceneWillSettleInBackground(syncEnabled: true, isPlaybackActive: false)
        XCTAssertEqual(fake.begun, 1)
        XCTAssertTrue(coordinator.holdsBackgroundTime)
        schedule()
        try await waitUntil("the upload started") { fake.uploadsStarted == 1 }
        XCTAssertTrue(coordinator.holdsBackgroundTime, "held while the upload runs")
        fake.finishUpload()
        try await waitUntil("the time was returned") { fake.ended == 1 }
        XCTAssertFalse(coordinator.holdsBackgroundTime)

        // The scene comes back before the timer: nothing starts, the upload is told why, the time is returned.
        coordinator.sceneWillSettleInBackground(syncEnabled: true, isPlaybackActive: false)
        schedule()
        coordinator.cancelScheduledUpload(reason: "the scene became active")
        XCTAssertEqual(fake.ended, 2)
        try await waitUntil("the cancel reached the upload") { fake.cancelReasons == ["the scene became active"] }
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(fake.uploadsStarted, 1, "the cancelled timer never started an upload")

        // The system takes the time back during the upload: returned at once, the upload is told; no second end later.
        coordinator.sceneWillSettleInBackground(syncEnabled: true, isPlaybackActive: false)
        schedule()
        try await waitUntil("the second upload started") { fake.uploadsStarted == 2 }
        fake.expire()
        XCTAssertEqual(fake.ended, 3, "returned inside the expiry handler")
        try await waitUntil("the expiry reached the upload") { fake.cancelReasons.last == "background time expired" }
        fake.finishUpload()
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(fake.ended, 3, "returned only once")

        // Time taken but the settle never schedules (playback began meanwhile): returned after the grace.
        coordinator.sceneWillSettleInBackground(syncEnabled: true, isPlaybackActive: false)
        XCTAssertEqual(fake.begun, 4)
        try await waitUntil("returned after the settle grace") { fake.ended == 4 }
    }

    // MARK: - Helpers

    /// 自动上传的记账写进一份新的设置(像从没传过)。
    private func useFreshBookkeeping() {
        let suite = "dl6-\(UUID().uuidString)"
        defaultsSuites.append(suite)
        LibrarySnapshotSync.automaticUploadDefaultsForTesting = UserDefaults(suiteName: suite)
    }

    private func events() -> [String] {
        LibrarySnapshotSync.automaticUploadEventsForTesting ?? []
    }

    /// 源清单(A 可同步;B 停用,也可同步)、落盘的不带歌快照、接上导出的 `LibrarySnapshotSync`。
    private func prepareSync(for library: MusicLibrary, storage: URL) async throws -> CountingSync {
        try writeSources(in: storage)
        await assertShadowMatches(library, "fixture")
        library.markPortableSnapshotDirtyForTesting()
        guard case .success = await library.persistNowAndWait() else { throw XCTSkip("the fixture did not persist") }
        XCTAssertTrue(MusicLibrary.snapshotKeepsSongsSeparately(
            try Data(contentsOf: storage.appendingPathComponent("library-cache.json"))
        ), "the upload goes through the export")
        return CountingSync(directory: storage, library: library)
    }

    private func writeSources(in storage: URL) throws {
        let sources = [
            MusicSource(id: Self.sourceA, name: "A", type: .navidrome),
            MusicSource(id: Self.sourceB, name: "B", type: .navidrome),
        ]
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(sources).write(to: storage.appendingPathComponent("sources.json"), options: .atomic)
    }

    /// 这个库此刻导出、为 iCloud 整理出的字节(与上传那条路同一组参数)。
    private func expectedPayload(of library: MusicLibrary, storage: URL) async throws -> Data {
        guard case .snapshot(let export) = await library.portableSnapshotIncludingSongs(byteLimit: 64 << 20) else {
            throw XCTSkip("the library did not export")
        }
        let sources = LibrarySnapshotSync(storageDirectoryURL: storage).cloudSnapshotSources()
        let prepared = await MusicLibrary.preparePortableSnapshotDataIncludingArtworkAssets(export, cloudSources: sources)
        return try XCTUnwrap(prepared?.data)
    }

    /// 解出来比:`deletedSongIdentities` 的先后随集合实例(20g),排一下序。
    private static func comparable(_ payload: Data) throws -> NSDictionary {
        var object = try XCTUnwrap(try JSONSerialization.jsonObject(with: payload) as? [String: Any])
        if let identities = object["deletedSongIdentities"] as? [String] { object["deletedSongIdentities"] = identities.sorted() }
        return object as NSDictionary
    }

    private func waitUntil(_ what: String, _ condition: @escaping @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(15)
        while !condition() {
            guard ContinuousClock.now < deadline else { return XCTFail("timed out: \(what)") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}

/// 一个接上导出的 `LibrarySnapshotSync`,数着导出调了几次。
@MainActor
private final class CountingSync {
    let base: LibrarySnapshotSync
    private let counter = OSAllocatedUnfairLock(initialState: 0)
    var exports: Int { counter.withLock { $0 } }

    init(directory: URL, library: MusicLibrary) {
        base = LibrarySnapshotSync(storageDirectoryURL: directory)
        let counter = counter
        base.setFullLibrarySnapshotExporter { [weak library] limit in
            counter.withLock { $0 += 1 }
            return await library?.portableSnapshotIncludingSongs(byteLimit: limit) ?? .unavailable
        }
    }

    func shouldAttemptAutomaticUpload(now: Date) -> Bool { base.shouldAttemptAutomaticUpload(now: now) }

    func uploadAutomaticallyIfNeeded(now: Date = Date(), trigger: String) async -> Bool {
        await base.uploadAutomaticallyIfNeeded(now: now, trigger: trigger)
    }
}

/// 假的私有库:记下存上去的记录和整库快照的字节;可以让存失败、或者停在半路等测试放行。
private final class FakeUploadDatabase: LibrarySnapshotUploadDatabase, @unchecked Sendable {
    enum SaveBehaviour {
        case succeed
        case fail(Error)
        case suspend
    }

    private let lock = NSLock()
    private var records: [String: CKRecord] = [:]
    private var _saveBehaviour: SaveBehaviour = .succeed
    private var _savedRecordNames: [String] = []
    private var _uploadedPayloads: [Data] = []
    private var _suspendedSaves = 0
    private var suspended: CheckedContinuation<Void, Never>?

    var saveBehaviour: SaveBehaviour {
        get { lock.withLock { _saveBehaviour } }
        set { lock.withLock { _saveBehaviour = newValue } }
    }
    var savedRecordNames: [String] { lock.withLock { _savedRecordNames } }
    var uploadedPayloads: [Data] { lock.withLock { _uploadedPayloads } }
    var suspendedSaves: Int { lock.withLock { _suspendedSaves } }

    func resumeSuspendedSave() {
        let continuation = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            defer { suspended = nil }
            return suspended
        }
        continuation?.resume()
    }

    func fetchUploadRecord(_ recordID: CKRecord.ID) async throws -> CKRecord {
        guard let record = lock.withLock({ records[recordID.recordName] }) else { throw CKError(.unknownItem) }
        return record
    }

    func saveUploadRecord(
        _ record: CKRecord, savePolicy: CKModifyRecordsOperation.RecordSavePolicy
    ) async throws -> Result<CKRecord, Error>? {
        if case .suspend = saveBehaviour {
            await withCheckedContinuation { continuation in
                lock.withLock {
                    suspended = continuation
                    _suspendedSaves += 1
                }
            }
        }
        if case .fail(let error) = saveBehaviour { return .failure(error) }
        // 附件的文件只在这次保存期间保证在(暂存的那份传完就删):这里当场读。
        let payload = (record["libraryGz"] as? Data).flatMap { LibrarySnapshotSync.gunzip($0) }
            ?? (record["library"] as? CKAsset)?.fileURL.flatMap { try? Data(contentsOf: $0) }
        lock.withLock {
            records[record.recordID.recordName] = record
            _savedRecordNames.append(record.recordID.recordName)
            if let payload { _uploadedPayloads.append(payload) }
        }
        return .success(record)
    }

    func deleteUploadRecord(_ recordID: CKRecord.ID) async throws {
        lock.withLock { _ = records.removeValue(forKey: recordID.recordName) }
    }
}

/// 协调者的假环境:有没有要传的、上传停在半路等测试放行、取消的理由、要来 / 还回去的后台时间。
@MainActor
private final class FakeUploadEnvironment {
    var owed = true
    var skipped: [String] = []
    var cancelReasons: [String] = []
    var uploadsStarted = 0
    var begun = 0
    var ended = 0
    private var expiry: (@MainActor () -> Void)?
    private var running: CheckedContinuation<Void, Never>?

    var environment: LifecycleSnapshotUploadCoordinator.Environment {
        LifecycleSnapshotUploadCoordinator.Environment(
            isUploadOwed: { [unowned self] in owed },
            noteSkipped: { [unowned self] trigger in skipped.append(trigger) },
            upload: { [unowned self] _ in
                uploadsStarted += 1
                await withCheckedContinuation { running = $0 }
            },
            cancelUpload: { [unowned self] reason in cancelReasons.append(reason) },
            beginBackgroundTime: { [unowned self] onExpiry in
                begun += 1
                expiry = onExpiry
                return LifecycleSnapshotUploadCoordinator.BackgroundTime { [unowned self] in ended += 1 }
            },
            settleGrace: .milliseconds(40)
        )
    }

    func finishUpload() {
        running?.resume()
        running = nil
    }

    func expire() {
        expiry?()
    }
}
