import CloudKit
import Foundation
import os
import PrimuseKit
import XCTest
@testable import Primuse

/// 自动整库上传两组测试(DL6 的 `AutomaticLibraryUploadTests`、DL7 的 `AutomaticLibraryUploadStagesTests`)共用的:
/// 假的 CloudKit、数着导出次数的 `LibrarySnapshotSync`、一份新的记账、事件清单、源清单、期望的字节。
@MainActor
class AutomaticLibraryUploadTestCase: LibraryReleasedTwinTestCase {
    private var defaultsSuites: [String] = []
    private var credentialsChannelBefore: Any?
    var cloud: FakeUploadDatabase!

    override func setUp() async throws {
        try await super.setUp()
        cloud = FakeUploadDatabase()
        LibrarySnapshotSync.uploadDatabaseForTesting = cloud
        useFreshBookkeeping()
        LibrarySnapshotSync.automaticUploadEventsForTesting = []
        AutomaticTransferWatch.shared.forgetEverythingForTesting()
        // 凭据那一步读钥匙串、写另一条记录,与这里要看的无关:关掉那个通道(它关着时那一步直接算成功)。
        credentialsChannelBefore = UserDefaults.standard.object(forKey: CloudSyncChannel.credentials.defaultsKey)
        UserDefaults.standard.set(false, forKey: CloudSyncChannel.credentials.defaultsKey)
    }

    override func tearDown() async throws {
        LibrarySnapshotSync.uploadDatabaseForTesting = nil
        LibrarySnapshotSync.automaticUploadDefaultsForTesting = nil
        LibrarySnapshotSync.automaticUploadEventsForTesting = nil
        LibrarySnapshotSync.automaticPreparationPageSizeForTesting = nil
        LibrarySnapshotSync.keptStageMinimumBytesForTesting = nil
        LibrarySnapshotSync.longLivedTransferMinimumBytesForTesting = nil
        LibrarySnapshotSync.transferFollowUpForTesting = nil
        LibrarySnapshotSync.unlimitedTransferWaitCapForTesting = nil
        LibrarySnapshotSync.isAppInBackgroundForTesting = nil
        LibrarySnapshotSync.preparationRestsForTesting = nil
        PortableSnapshotPreparationTesting.pageDidDecode = nil
        AutomaticTransferWatch.shared.forgetEverythingForTesting()
        for suite in defaultsSuites { UserDefaults.standard.removePersistentDomain(forName: suite) }
        if let credentialsChannelBefore {
            UserDefaults.standard.set(credentialsChannelBefore, forKey: CloudSyncChannel.credentials.defaultsKey)
        } else {
            UserDefaults.standard.removeObject(forKey: CloudSyncChannel.credentials.defaultsKey)
        }
        try await super.tearDown()
    }

    /// 自动上传的记账写进一份新的设置(像从没传过)。
    func useFreshBookkeeping() {
        let suite = "dl6-\(UUID().uuidString)"
        defaultsSuites.append(suite)
        LibrarySnapshotSync.automaticUploadDefaultsForTesting = UserDefaults(suiteName: suite)
    }

    func events() -> [String] {
        LibrarySnapshotSync.automaticUploadEventsForTesting ?? []
    }

    /// 从这一刻起的事件(清掉之前的)。
    func resetEvents() {
        LibrarySnapshotSync.automaticUploadEventsForTesting = []
    }

    /// 源清单(A 可同步;B 停用,也可同步)、落盘的不带歌快照、接上导出的 `LibrarySnapshotSync`。
    func prepareSync(for library: MusicLibrary, storage: URL) async throws -> CountingSync {
        try writeSources(in: storage)
        await assertShadowMatches(library, "fixture")
        library.markPortableSnapshotDirtyForTesting()
        guard case .success = await library.persistNowAndWait() else { throw XCTSkip("the fixture did not persist") }
        XCTAssertTrue(MusicLibrary.snapshotKeepsSongsSeparately(
            try Data(contentsOf: storage.appendingPathComponent("library-cache.json"))
        ), "the upload goes through the export")
        return CountingSync(directory: storage, library: library)
    }

    func writeSources(in storage: URL) throws {
        let sources = [
            MusicSource(id: Self.sourceA, name: "A", type: .navidrome),
            MusicSource(id: Self.sourceB, name: "B", type: .navidrome),
        ]
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(sources).write(to: storage.appendingPathComponent("sources.json"), options: .atomic)
    }

    /// 这个库此刻导出、为 iCloud 整理出的字节(与上传那条路同一组参数,DL4 一口气整理的那一份)。
    func expectedPayload(of library: MusicLibrary, storage: URL) async throws -> Data {
        guard case .snapshot(let export) = await library.portableSnapshotIncludingSongs(byteLimit: 64 << 20) else {
            throw XCTSkip("the library did not export")
        }
        let sources = LibrarySnapshotSync(storageDirectoryURL: storage).cloudSnapshotSources()
        let prepared = await MusicLibrary.preparePortableSnapshotDataIncludingArtworkAssets(export, cloudSources: sources)
        return try XCTUnwrap(prepared?.data)
    }

    /// 解出来比:`deletedSongIdentities` 的先后随集合实例(20g),排一下序。
    static func comparable(_ payload: Data) throws -> NSDictionary {
        var object = try XCTUnwrap(try JSONSerialization.jsonObject(with: payload) as? [String: Any])
        if let identities = object["deletedSongIdentities"] as? [String] { object["deletedSongIdentities"] = identities.sorted() }
        return object as NSDictionary
    }

    func waitUntil(_ what: String, _ condition: @escaping @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(15)
        while !condition() {
            guard ContinuousClock.now < deadline else { return XCTFail("timed out: \(what)") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    /// 按段做(不看 8 MiB 的门槛)、每页 2 首、小快照也交给长时操作;返回按解出的页数倒数的假后台时间。
    func forceStages() -> PageClock {
        LibrarySnapshotSync.keptStageMinimumBytesForTesting = 0
        LibrarySnapshotSync.automaticPreparationPageSizeForTesting = 2
        LibrarySnapshotSync.longLivedTransferMinimumBytesForTesting = 0
        let clock = PageClock()
        PortableSnapshotPreparationTesting.pageDidDecode = { _, _ in clock.tick() }
        return clock
    }
}

/// 一个接上导出的 `LibrarySnapshotSync`,数着导出调了几次;导出可以换成「答不了」,或者在导出时插一手(取消这一次)。
@MainActor
final class CountingSync {
    let base: LibrarySnapshotSync
    private let counter = OSAllocatedUnfairLock(initialState: 0)
    private let hooks = OSAllocatedUnfairLock<(unavailable: Bool, onExport: (@Sendable () -> Void)?)>(
        initialState: (false, nil)
    )
    var exports: Int { counter.withLock { $0 } }

    /// 导出答不了(目录读失败)。
    var exportIsUnavailable: Bool {
        get { hooks.withLock { $0.unavailable } }
        set { hooks.withLock { $0.unavailable = newValue } }
    }

    /// 导出时调一次(在上传的任务里)。
    var onExport: (@Sendable () -> Void)? {
        get { hooks.withLock { $0.onExport } }
        set { hooks.withLock { $0.onExport = newValue } }
    }

    init(directory: URL, library: MusicLibrary) {
        base = LibrarySnapshotSync(storageDirectoryURL: directory)
        let counter = counter
        let hooks = hooks
        base.setFullLibrarySnapshotExporter { [weak library] limit in
            counter.withLock { $0 += 1 }
            let (unavailable, onExport) = hooks.withLock { $0 }
            onExport?()
            guard !unavailable else { return .unavailable }
            return await library?.portableSnapshotIncludingSongs(byteLimit: limit) ?? .unavailable
        }
    }

    func shouldAttemptAutomaticUpload(now: Date) -> Bool { base.shouldAttemptAutomaticUpload(now: now) }

    func uploadAutomaticallyIfNeeded(
        now: Date = Date(), trigger: String, budget: AutomaticUploadBudget = .unlimited
    ) async -> Bool {
        await base.uploadAutomaticallyIfNeeded(now: now, trigger: trigger, budget: budget)
    }
}

/// 假的私有库:记下存上去的记录和整库快照的字节;可以让存失败、或者停在半路等测试放行。DL7:交给系统的长时操作 ——
/// 开始(读附件留到结束时读,系统那边读的就是那个文件)、App 挂起或退出(回调丢了,操作还在)、接上(结果交回来)、
/// 服务器答成功 / 失败、系统那边找不到这个操作了(服务器上有或没有这一次的记录)。
final class FakeUploadDatabase: LibrarySnapshotLongLivedUploadDatabase, @unchecked Sendable {
    enum SaveBehaviour {
        case succeed
        case fail(Error)
        case suspend
    }

    /// 交给系统的操作:马上(稍后一刻)答,还是等测试放行。
    enum SystemBehaviour {
        case answer(Result<Void, Error>)
        case hold
    }

    private struct SystemOperation {
        let record: CKRecord
        var completion: (@Sendable (LongLivedUploadSaveOutcome) -> Void)?
        var outcome: LongLivedUploadSaveOutcome?
    }

    private let lock = NSLock()
    private var records: [String: CKRecord] = [:]
    private var _saveBehaviour: SaveBehaviour = .succeed
    private var _systemBehaviour: SystemBehaviour = .answer(.success(()))
    private var _savedRecordNames: [String] = []
    private var _uploadedPayloads: [Data] = []
    private var _suspendedSaves = 0
    private var suspended: CheckedContinuation<Void, Never>?
    private var operations: [String: SystemOperation] = [:]
    private var _longLivedStarts: [String] = []
    private var _cancelledOperations: [String] = []
    private var _metadataFetchThrowsCancellation = false

    var saveBehaviour: SaveBehaviour {
        get { lock.withLock { _saveBehaviour } }
        set { lock.withLock { _saveBehaviour = newValue } }
    }
    var systemBehaviour: SystemBehaviour {
        get { lock.withLock { _systemBehaviour } }
        set { lock.withLock { _systemBehaviour = newValue } }
    }
    var savedRecordNames: [String] { lock.withLock { _savedRecordNames } }
    var uploadedPayloads: [Data] { lock.withLock { _uploadedPayloads } }
    var suspendedSaves: Int { lock.withLock { _suspendedSaves } }
    /// 交给系统的操作 id(按先后)。
    var longLivedStarts: [String] { lock.withLock { _longLivedStarts } }
    var cancelledOperations: [String] { lock.withLock { _cancelledOperations } }
    var pendingOperations: [String] { lock.withLock { operations.filter { $0.value.outcome == nil }.map(\.key) } }
    /// 下一次取元数据(交出去之前)时这一次被取消了。
    var metadataFetchThrowsCancellation: Bool {
        get { lock.withLock { _metadataFetchThrowsCancellation } }
        set { lock.withLock { _metadataFetchThrowsCancellation = newValue } }
    }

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

    // MARK: Long-lived

    func fetchUploadRecordMetadata(_ recordID: CKRecord.ID) async throws -> CKRecord {
        let throwsCancellation = lock.withLock { () -> Bool in
            defer { _metadataFetchThrowsCancellation = false }
            return _metadataFetchThrowsCancellation
        }
        if throwsCancellation { throw CancellationError() }
        // 服务器给的是一份新的记录:改它不改服务器上那份(交出去时会改 `modifiedAt` 等字段)。
        let record = try await fetchUploadRecord(recordID)
        return record.copy() as? CKRecord ?? record
    }

    func startLongLivedUploadSave(
        _ record: CKRecord, willStart: (String) throws -> Void,
        completion: @escaping @Sendable (String, LongLivedUploadSaveOutcome) -> Void
    ) async -> String? {
        let operationID = "op-" + UUID().uuidString.lowercased()
        do {
            try willStart(operationID)
        } catch {
            return nil
        }
        let behaviour = lock.withLock { () -> SystemBehaviour in
            operations[operationID] = SystemOperation(record: record, completion: { completion(operationID, $0) })
            _longLivedStarts.append(operationID)
            return _systemBehaviour
        }
        if case .answer(let result) = behaviour {
            Task.detached { self.finishSystemOperation(operationID, result) }
        }
        return operationID
    }

    func reattachLongLivedUploadSave(
        _ operationID: String, completion: @escaping @Sendable (LongLivedUploadSaveOutcome) -> Void
    ) async -> Bool {
        let (found, outcome) = lock.withLock { () -> (Bool, LongLivedUploadSaveOutcome?) in
            guard var operation = operations[operationID] else { return (false, nil) }
            operation.completion = completion
            operations[operationID] = operation
            return (true, operation.outcome)
        }
        if let outcome {
            // 系统那边做完了、结果记着:接上之后交回来,交完就不再记着(与 cloudd 一样)。
            lock.withLock { _ = operations.removeValue(forKey: operationID) }
            Task.detached { completion(outcome) }
        }
        return found
    }

    func cancelLongLivedUploadSave(_ operationID: String) async {
        let cancelled = lock.withLock {
            _cancelledOperations.append(operationID)
            return operations.removeValue(forKey: operationID)
        }
        cancelled?.completion?(.failed(LongLivedUploadSaveFailure(CKError(.operationCancelled))))
    }

    /// 系统那边这个操作结束了(nil:最近交出去的那个)。成功时附件此刻读(硬链接还在就读得到),记录存上服务器。
    /// App 活着(回调还在)就当场交回,交完不再记着;App 不在就记着,等接上。
    func finishSystemOperation(_ operationID: String? = nil, _ result: Result<Void, Error>) {
        let (completion, outcome) = lock.withLock { () -> ((@Sendable (LongLivedUploadSaveOutcome) -> Void)?, LongLivedUploadSaveOutcome?) in
            guard let id = operationID ?? _longLivedStarts.last, var operation = operations[id], operation.outcome == nil else {
                return (nil, nil)
            }
            let outcome: LongLivedUploadSaveOutcome
            switch result {
            case .success:
                let record = operation.record
                let payload = (record["library"] as? CKAsset)?.fileURL.flatMap { try? Data(contentsOf: $0) }
                if let payload {
                    records[record.recordID.recordName] = record
                    _savedRecordNames.append(record.recordID.recordName)
                    _uploadedPayloads.append(payload)
                    outcome = .saved(modifiedAt: record["modifiedAt"] as? Date)
                } else {
                    outcome = .failed(LongLivedUploadSaveFailure(CKError(.assetFileNotFound)))
                }
            case .failure(let error):
                outcome = .failed(LongLivedUploadSaveFailure(error))
            }
            operation.outcome = outcome
            if operation.completion != nil {
                operations.removeValue(forKey: id)
            } else {
                operations[id] = operation
            }
            return (operation.completion, outcome)
        }
        if let completion, let outcome { completion(outcome) }
    }

    /// App 被挂起后退出:回调都丢了,系统那边的操作还在。
    func dropCompletions() {
        lock.withLock {
            for id in operations.keys { operations[id]?.completion = nil }
        }
    }

    /// 系统那边找不到这些操作了;`savedOnServer`:它们其实存上去了(结果交过了,App 没来得及记)。
    func loseOperations(savedOnServer: Bool) {
        let ids = lock.withLock { Array(operations.keys) }
        if savedOnServer {
            for id in ids { finishSystemOperation(id, .success(())) }
        }
        lock.withLock { operations.removeAll() }
    }
}

/// 协调者的假环境:有没有要传的、普通退后台做不做得完、留着的一段、算的那一步与上传停在半路等测试放行、取消的理由、
/// 要来 / 还回去的后台时间、剩余时间、接上的次数。
@MainActor
final class FakeUploadEnvironment {
    var owed = true
    var feasible = true
    var hasKeptStage = false
    /// 算了几次要不要传;`holdsOutlook` 时每次都停在那里,等 `releaseOutlooks()`。
    var outlooks = 0
    var holdsOutlook = false
    private var heldOutlooks: [CheckedContinuation<Void, Never>] = []
    var heldOutlookCount: Int { heldOutlooks.count }
    var remaining: TimeInterval?
    var skipped: [String] = []
    var cancelReasons: [String] = []
    var uploadsStarted = 0
    var budgets: [Int?] = []
    var reattached = 0
    var begun = 0
    var ended = 0
    private var expiry: (@MainActor () -> Void)?
    private var running: CheckedContinuation<Void, Never>?

    var environment: LifecycleSnapshotUploadCoordinator.Environment {
        LifecycleSnapshotUploadCoordinator.Environment(
            outlook: { [unowned self] forBackgroundGrant in
                outlooks += 1
                if holdsOutlook { await withCheckedContinuation { heldOutlooks.append($0) } }
                return .init(
                    isOwed: owed, isBackgroundGrantFeasible: owed && (feasible || !forBackgroundGrant), hasKeptStage: hasKeptStage
                )
            },
            noteSkipped: { [unowned self] trigger in skipped.append(trigger) },
            upload: { [unowned self] _, budget in
                uploadsStarted += 1
                budgets.append(budget.leftMilliseconds())
                await withCheckedContinuation { running = $0 }
            },
            cancelUpload: { [unowned self] reason in cancelReasons.append(reason) },
            beginBackgroundTime: { [unowned self] onExpiry in
                begun += 1
                expiry = onExpiry
                return LifecycleSnapshotUploadCoordinator.BackgroundTime { [unowned self] in ended += 1 }
            },
            backgroundTimeRemaining: { [unowned self] in remaining },
            reattachTransfer: { [unowned self] in reattached += 1 },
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

    func releaseOutlooks() {
        holdsOutlook = false
        let held = heldOutlooks
        heldOutlooks = []
        for continuation in held { continuation.resume() }
    }
}
