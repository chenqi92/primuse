import CloudKit
import Foundation
import os
import PrimuseKit

// MARK: - The long-lived CloudKit save of the device record (DL7)

/// 长时操作的结果(系统那边记着,App 不在时也记,接上时交回来)。
enum LongLivedUploadSaveOutcome: Sendable, Equatable {
    case saved(modifiedAt: Date?)
    case failed(LongLivedUploadSaveFailure)
}

struct LongLivedUploadSaveFailure: Sendable, Equatable {
    var code: Int?
    var detail: String
    var isCancellation: Bool
    var isConflict: Bool
    var isQuotaExceeded: Bool
    var schemaGap: CloudSchemaDeploymentPolicy.Gap?

    init(_ error: Error?) {
        let cloudError = error as? CKError
        code = cloudError?.code.rawValue
        detail = error.map { "\(($0 as NSError).localizedDescription) [\(($0 as NSError).domain) \(($0 as NSError).code)]" }
            ?? "no per-record result"
        isCancellation = cloudError?.code == .operationCancelled || error is CancellationError
        isConflict = cloudError?.code == .serverRecordChanged
        isQuotaExceeded = error.map { CloudSchemaDeploymentPolicy.isQuotaExceeded(in: $0) } ?? false
        schemaGap = error.flatMap { CloudSchemaDeploymentPolicy.gap(in: $0) }
    }
}

/// 整库上传把本机曲库记录(带 49 MB 附件)交给系统长时操作的那几样(DL7)。App 里是私有库的容器;测试换成假的,
/// 模拟「交出去、App 挂起或退出、接上、服务器答成功 / 失败 / 系统那边已经没有这个操作了」。
protocol LibrarySnapshotLongLivedUploadDatabase: LibrarySnapshotUploadDatabase {
    /// 只取这条记录的元数据与 `modifiedAt`(不下载附件;以前整条取会先把服务器上那份 49 MB 下载下来)。
    func fetchUploadRecordMetadata(_ recordID: CKRecord.ID) async throws -> CKRecord
    /// 交给系统:`willStart` 在操作真正开始之前拿到操作 id(先记进盘上,进程这时没了也找得回来;它报错就不开始,返回 nil);
    /// `completion` 在结果到时调用(App 活着时;进程没了,下次接上时再交)。等系统记下这个操作(最多几秒)再返回。
    func startLongLivedUploadSave(
        _ record: CKRecord, willStart: (String) throws -> Void,
        completion: @escaping @Sendable (String, LongLivedUploadSaveOutcome) -> Void
    ) async -> String?
    /// 接上之前交给系统的那次;false:系统那边已经没有这个操作了(结果交过了、过了 24 小时、或者从没记下)。
    func reattachLongLivedUploadSave(
        _ operationID: String, completion: @escaping @Sendable (LongLivedUploadSaveOutcome) -> Void
    ) async -> Bool
    /// 取消系统那边的这次(它传的那份已经不是曲库此刻的样子)。
    func cancelLongLivedUploadSave(_ operationID: String) async
}

/// App 里的长时操作:私有库所在的容器(接上长时操作要容器)。
final class CloudKitLongLivedUploadDatabase: LibrarySnapshotLongLivedUploadDatabase, @unchecked Sendable {
    private let container: CKContainer
    private var database: CKDatabase { container.privateCloudDatabase }

    init(container: CKContainer) {
        self.container = container
    }

    func fetchUploadRecord(_ recordID: CKRecord.ID) async throws -> CKRecord {
        try await database.fetchUploadRecord(recordID)
    }

    func saveUploadRecord(
        _ record: CKRecord, savePolicy: CKModifyRecordsOperation.RecordSavePolicy
    ) async throws -> Result<CKRecord, Error>? {
        try await database.saveUploadRecord(record, savePolicy: savePolicy)
    }

    func deleteUploadRecord(_ recordID: CKRecord.ID) async throws {
        try await database.deleteUploadRecord(recordID)
    }

    func fetchUploadRecordMetadata(_ recordID: CKRecord.ID) async throws -> CKRecord {
        let results = try await database.records(for: [recordID], desiredKeys: ["modifiedAt"])
        guard let result = results[recordID] else { throw CKError(.unknownItem) }
        return try result.get()
    }

    func startLongLivedUploadSave(
        _ record: CKRecord, willStart: (String) throws -> Void,
        completion: @escaping @Sendable (String, LongLivedUploadSaveOutcome) -> Void
    ) async -> String? {
        let operation = CKModifyRecordsOperation(recordsToSave: [record], recordIDsToDelete: nil)
        // 只在服务器上这条记录没被别的上传改过时才存(本机另一次上传 —— 比如设置里的「立即同步」—— 先落了地,
        // 这一份旧的就不再盖上去);存的字段与以前相同。
        operation.savePolicy = .ifServerRecordUnchanged
        // `configuration` 是复制语义的属性:配好一份再整份交给它(其余各项仍是默认值,与 DL6 相同)。
        let configuration = CKOperation.Configuration()
        configuration.isLongLived = true
        operation.configuration = configuration
        let operationID = operation.operationID
        do {
            try willStart(operationID)
        } catch {
            return nil
        }
        let persisted = AsyncStream<Void>.makeStream()
        let signal = persisted.continuation
        operation.longLivedOperationWasPersistedBlock = { signal.finish() }
        _ = await LongLivedUploadOperations.shared.operation(
            operationID, load: { operation }, enqueue: { [database] in database.add($0) }
        ) { outcome in
            completion(operationID, outcome)
            signal.finish()
        }
        let timeout = Task {
            try await Task.sleep(for: .seconds(5))
            signal.finish()
        }
        defer { timeout.cancel() }
        var iterator = persisted.stream.makeAsyncIterator()
        _ = await iterator.next()
        return operationID
    }

    func reattachLongLivedUploadSave(
        _ operationID: String, completion: @escaping @Sendable (LongLivedUploadSaveOutcome) -> Void
    ) async -> Bool {
        await restore(operationID, completion: completion) != nil
    }

    func cancelLongLivedUploadSave(_ operationID: String) async {
        await restore(operationID, completion: nil)?.cancel()
    }

    private func restore(
        _ operationID: String, completion: (@Sendable (LongLivedUploadSaveOutcome) -> Void)?
    ) async -> CKModifyRecordsOperation? {
        await LongLivedUploadOperations.shared.operation(operationID, load: { [container] in
            await withCheckedContinuation { continuation in
                container.fetchLongLivedOperation(withID: operationID) { operation, error in
                    continuation.resume(returning: error == nil ? operation as? CKModifyRecordsOperation : nil)
                }
            }
        }, enqueue: { [container] in container.add($0) }, completion: completion)
    }
}

/// 每次自动上传都可能新建数据库适配器，但 CloudKit 在整个进程内按 ID 登记长时操作。
/// 取消和恢复必须共用首次入队的实例，包括还在向系统取回操作的那段时间。
final class LongLivedUploadOperations: Sendable {
    static let shared = LongLivedUploadOperations()
    typealias Completion = @Sendable (LongLivedUploadSaveOutcome) -> Void

    private struct Entry {
        let task: Task<CKModifyRecordsOperation?, Never>
        var completion: Completion?
    }
    private let entries = OSAllocatedUnfairLock(initialState: [String: Entry]())

    func operation(
        _ id: String,
        load: @escaping @Sendable () async -> CKModifyRecordsOperation?,
        enqueue: @escaping @Sendable (CKModifyRecordsOperation) -> Void,
        completion: Completion?
    ) async -> CKModifyRecordsOperation? {
        let task = entries.withLock { entries -> Task<CKModifyRecordsOperation?, Never> in
            if let entry = entries[id] {
                if entry.completion == nil { entries[id]?.completion = completion }
                return entry.task
            }
            let task = Task<CKModifyRecordsOperation?, Never> { [self] in
                guard let operation = await load() else {
                    _ = self.entries.withLock { $0.removeValue(forKey: id) }
                    return nil
                }
                Self.attach({ [weak self] outcome in
                    let notify = self?.entries.withLock { $0.removeValue(forKey: id)?.completion }
                    notify?(outcome)
                }, to: operation)
                enqueue(operation)
                return operation
            }
            entries[id] = Entry(task: task, completion: completion)
            return task
        }
        return await task.value
    }

    /// 结果到时交给 `completion`:这一条记录自己的结果为准(冲突、取消从这里看)。
    private static func attach(
        _ completion: @escaping @Sendable (LongLivedUploadSaveOutcome) -> Void, to operation: CKModifyRecordsOperation
    ) {
        let perRecord = OSAllocatedUnfairLock<LongLivedUploadSaveOutcome?>(initialState: nil)
        operation.perRecordSaveBlock = { _, result in
            switch result {
            case .success(let saved):
                let modifiedAt = saved["modifiedAt"] as? Date
                perRecord.withLock { $0 = .saved(modifiedAt: modifiedAt) }
            case .failure(let error):
                let failure = LongLivedUploadSaveFailure(error)
                perRecord.withLock { $0 = .failed(failure) }
            }
        }
        operation.modifyRecordsResultBlock = { result in
            let recorded = perRecord.withLock { $0 }
            switch result {
            case .success:
                completion(recorded ?? .failed(LongLivedUploadSaveFailure(nil)))
            case .failure(let error):
                if case .failed? = recorded {
                    completion(recorded ?? .failed(LongLivedUploadSaveFailure(error)))
                } else {
                    completion(.failed(LongLivedUploadSaveFailure(error)))
                }
            }
        }
    }
}

// MARK: - What was handed to the system

/// 交给系统的那次传输(`transfer/pending.json`):操作 id、附件(快照的硬链接)、传的是哪一份快照、给记录写的 `modifiedAt`
/// (系统那边找不到这个操作时,拿它认服务器上的记录是不是这一次存的)。
struct AutomaticTransferRecord: Codable, Equatable, Sendable {
    var formatVersion = 1
    var operationID: String
    var linkFile: String
    var stageKey: String
    var modifiedAt: Date
    var startedAt: Date
    var bytes: Int
    /// 服务器收下了本机曲库记录(长时操作报成功,或者找不到操作但服务器上的 `modifiedAt` 就是这一次的)。
    var deviceRecordSavedAt: Date?
}

/// 这个进程里接上了的长时操作。结果到时:有那次上传等着就交给它(它记账、接着传单例记录),没人等就由
/// `automaticTransferDidFinish` 记账、接着做后面的。占位先于操作开始,结果不会两边都处理。
final class AutomaticTransferWatch: Sendable {
    static let shared = AutomaticTransferWatch()

    private struct State {
        var watching: Set<String> = []
        /// 有一次上传占着位、等着这个结果;结果先到时先放在这里。
        var slots: [String: LongLivedUploadSaveOutcome?] = [:]
        var waiters: [String: CheckedContinuation<LongLivedUploadSaveOutcome?, Never>] = [:]
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    func isWatching(_ operationID: String) -> Bool {
        state.withLock { $0.watching.contains(operationID) }
    }

    /// 这个进程开始看着它(交出去或接上时)。已经在看为 false。
    @discardableResult
    func startWatching(_ operationID: String) -> Bool {
        state.withLock { $0.watching.insert(operationID).inserted }
    }

    /// 不再看着它(系统那边已经没有这个操作了)。
    func stopWatching(_ operationID: String) {
        state.withLock { _ = $0.watching.remove(operationID) }
    }

    /// 一次上传占位等这个结果。
    func reserve(_ operationID: String) {
        state.withLock { state in
            if state.slots[operationID] == nil { state.slots[operationID] = .some(nil) }
        }
    }

    /// 结果到了:有人占位就交给占位的(true),没人就交回调用方处理(false)。
    func deliver(_ operationID: String, _ outcome: LongLivedUploadSaveOutcome) -> Bool {
        let waiter = state.withLock { state -> CheckedContinuation<LongLivedUploadSaveOutcome?, Never>?? in
            state.watching.remove(operationID)
            guard state.slots[operationID] != nil else { return nil }
            if let waiter = state.waiters.removeValue(forKey: operationID) {
                state.slots[operationID] = nil
                return .some(waiter)
            }
            state.slots[operationID] = .some(outcome)
            return .some(nil)
        }
        switch waiter {
        case nil: return false
        case .some(let continuation?):
            continuation.resume(returning: outcome)
            return true
        case .some(nil):
            return true
        }
    }

    /// 占着位等结果,最多等 `timeout`(nil:一直等直到任务取消)。到点或取消就让出位置
    /// (之后的结果由 `automaticTransferDidFinish` 处理),返回 nil。到点时 `keepsWaiting` 答 true 就不让,接着等。
    func wait(
        _ operationID: String, timeout: Duration?, keepsWaiting: @escaping @Sendable () -> Bool = { false }
    ) async -> LongLivedUploadSaveOutcome? {
        if Task.isCancelled {
            release(operationID)
            return nil
        }
        let early = state.withLock { state -> LongLivedUploadSaveOutcome?? in
            guard let slot = state.slots[operationID] else { return .some(nil) }
            if let outcome = slot {
                state.slots[operationID] = nil
                return .some(outcome)
            }
            return nil
        }
        if let early { return early }
        let timer = timeout.map { timeout in
            Task { [weak self] in
                try? await Task.sleep(for: timeout)
                guard !Task.isCancelled, !keepsWaiting() else { return }
                self?.release(operationID)
            }
        }
        defer { timer?.cancel() }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let resumeNow = state.withLock { state -> LongLivedUploadSaveOutcome?? in
                    if Task.isCancelled {
                        if case .some(.none) = state.slots[operationID] {
                            state.slots[operationID] = nil
                        }
                        return .some(nil)
                    }
                    guard let slot = state.slots[operationID] else { return .some(nil) }
                    if let outcome = slot {
                        state.slots[operationID] = nil
                        return .some(outcome)
                    }
                    state.waiters[operationID] = continuation
                    return nil
                }
                if let resumeNow { continuation.resume(returning: resumeNow) }
            }
        } onCancel: { [weak self] in
            self?.release(operationID)
        }
    }

    /// 不等了:让出位置;等着的那个拿到 nil。
    func release(_ operationID: String) {
        let waiter = state.withLock { state -> CheckedContinuation<LongLivedUploadSaveOutcome?, Never>? in
            guard state.slots[operationID] != nil else { return nil }
            if case .some(.some) = state.slots[operationID], state.waiters[operationID] == nil { return nil }
            state.slots[operationID] = nil
            return state.waiters.removeValue(forKey: operationID)
        }
        waiter?.resume(returning: nil)
    }

    #if DEBUG
    /// 测试:进程没了(看着的、占位的全忘掉;等着的拿到 nil)。
    func forgetEverythingForTesting() {
        let waiters = state.withLock { state -> [CheckedContinuation<LongLivedUploadSaveOutcome?, Never>] in
            defer { state = State() }
            return Array(state.waiters.values)
        }
        for waiter in waiters { waiter.resume(returning: nil) }
    }
    #endif
}

extension LibrarySnapshotSync {
    #if DEBUG
    /// 测试:传输在系统那边结束、没人等着时不自己起下一次上传,交给测试(nil 时照 App 里的做)。
    nonisolated(unsafe) static var transferFollowUpForTesting: (@Sendable (LibrarySnapshotSync) -> Void)?
    #endif

    var longLivedUploadDatabase: (any LibrarySnapshotLongLivedUploadDatabase)? {
        #if DEBUG
        if let fake = fakeUploadDatabase { return fake as? any LibrarySnapshotLongLivedUploadDatabase }
        #endif
        return CloudKitRuntime.makeContainer().map(CloudKitLongLivedUploadDatabase.init)
    }

    private var transferRecordURL: URL { keptTransferDirectory.appendingPathComponent("pending.json") }

    func automaticTransferRecord() -> AutomaticTransferRecord? {
        guard let data = try? Data(contentsOf: transferRecordURL),
              let record = try? JSONDecoder().decode(AutomaticTransferRecord.self, from: data),
              record.formatVersion == 1 else { return nil }
        return record
    }

    func writeTransferRecord(_ record: AutomaticTransferRecord) throws {
        try FileManager.default.createDirectory(at: keptTransferDirectory, withIntermediateDirectories: true)
        try JSONEncoder().encode(record).write(to: transferRecordURL, options: .atomic)
    }

    /// 这次传输有结果了(或者不要了):记录与附件的硬链接一起删。
    func removeTransferRecord() {
        try? FileManager.default.removeItem(at: keptTransferDirectory)
    }

    /// 毫秒取整的此刻(CloudKit 的日期按毫秒存:找不到操作时拿它与服务器上的比)。
    static func millisecondDate(_ date: Date = Date()) -> Date {
        Date(timeIntervalSince1970: (date.timeIntervalSince1970 * 1_000).rounded() / 1_000)
    }

    // MARK: Handing over, waiting, re-attaching

    /// 1. 本机曲库记录交给系统的长时操作(自动上传、附件是留着的快照时)。之前交出去过就接上那次;服务器收下过就直接往下传单例记录。
    /// 交出去之后,剩下的后台时间按本机上次量到的传输速度估得完就等结果,估不完就不等(这一次结束、还回时间,结果下次接上时拿)。
    func saveDeviceLibraryRecordInTheSystem(
        _ upload: PreparedLibraryUpload, libraryKeys: [String], database: any LibrarySnapshotLongLivedUploadDatabase
    ) async -> Result<String, AppleTVTransferFailure> {
        guard let fingerprint = upload.fingerprint, let payloadURL = upload.keptFileURL else {
            return .failure(.snapshotPreparationFailed)
        }
        let stageKey = keptStageKey(for: fingerprint)
        let bytes = upload.snapshot.data.count
        let info = "library=asset raw=\(bytes)B"
        if let record = automaticTransferRecord() {
            if record.stageKey == stageKey {
                if record.deviceRecordSavedAt != nil { return .success(info + " (saved earlier)") }
                return await finishTransfer(record, outcome: await reattachAndWait(record, database: database), info: info)
            }
            // 先撤下旧记录，避免取消回调把正在替换的快照记成上传失败。
            try? FileManager.default.removeItem(at: transferRecordURL)
            AutomaticTransferWatch.shared.stopWatching(record.operationID)
            AutomaticTransferWatch.shared.release(record.operationID)
            await database.cancelLongLivedUploadSave(record.operationID)
            removeTransferRecord()
        }
        // 交出去:元数据取来带上服务器的 change tag(取不到时新建,与以前相同)。
        let deviceRecord: CKRecord
        do {
            deviceRecord = try await database.fetchUploadRecordMetadata(deviceRecordID)
        } catch is CancellationError {
            return .failure(.cancelled)
        } catch {
            // crash-pattern: allow cloud-record-invented-after-failed-read 只有本机写这条记录,而且服务器上那份没变过才存得进去
            deviceRecord = CKRecord(recordType: recordType, recordID: deviceRecordID)
        }
        for key in libraryKeys { deviceRecord[key] = nil }
        // 附件用快照的硬链接:快照被删(曲库变了、显式上传确认了)也不动系统正在读的文件。
        let linkName = UUID().uuidString.lowercased() + ".json"
        let linkURL = keptTransferDirectory.appendingPathComponent(linkName)
        do {
            try FileManager.default.createDirectory(at: keptTransferDirectory, withIntermediateDirectories: true)
            do {
                try FileManager.default.linkItem(at: payloadURL, to: linkURL)
            } catch {
                try FileManager.default.copyItem(at: payloadURL, to: linkURL)
            }
        } catch {
            plog("LibrarySnapshotSync: cannot stage library snapshot, keeping cloud record unchanged")
            return .failure(.snapshotPreparationFailed)
        }
        deviceRecord["library"] = CKAsset(fileURL: linkURL)
        var libInfo = info
        if let lyrics = Self.gatherInlineLyricsBlob(
            allowedFileNames: upload.snapshot.eligibleLyricsFileNames, inlineLimit: Self.inlineRecordBudget
        ) {
            deviceRecord["lyricsGz"] = lyrics.gz as CKRecordValue
            libInfo += "; lyricsGz=\(lyrics.gz.count)B files=\(lyrics.snapshot.fileCount) skipped=\(lyrics.snapshot.skippedFileCount)"
        }
        let modifiedAt = Self.millisecondDate()
        deviceRecord["modifiedAt"] = modifiedAt as CKRecordValue
        let watch = AutomaticTransferWatch.shared
        let startedID = await database.startLongLivedUploadSave(deviceRecord, willStart: { operationID in
            try writeTransferRecord(AutomaticTransferRecord(
                operationID: operationID, linkFile: linkName, stageKey: stageKey, modifiedAt: modifiedAt,
                startedAt: Date(), bytes: bytes
            ))
            watch.startWatching(operationID)
            watch.reserve(operationID)
        }, completion: { [self] operationID, outcome in
            automaticTransferDidFinish(operationIDFromCompletion: operationID, outcome: outcome, expected: modifiedAt)
        })
        guard let operationID = startedID, let record = automaticTransferRecord(), record.operationID == operationID else {
            if let startedID {
                watch.release(startedID)
                watch.stopWatching(startedID)
            }
            removeTransferRecord()
            plog("LibrarySnapshotSync: the transfer could not be handed to the system")
            return .failure(.snapshotPreparationFailed)
        }
        automaticAttempt.withLock { $0.progress = true }
        noteAutomaticUpload(
            "transfer handed to the system operation=\(operationID.prefix(8)) bytes=\(bytes)", event: "handed over"
        )
        let outcome = await waitForTheSystem(operationID, bytes: bytes)
        return await finishTransfer(record, outcome: outcome, info: libInfo)
    }

    /// Cap wait time even when `budget == .unlimited` so a stalled long-lived
    /// CloudKit operation hands over cleanly to `automaticTransferDidFinish`
    /// instead of pinning `fullUploadSingleFlight` indefinitely.
    static let defaultUnlimitedTransferWaitCap: Duration = .seconds(90)

    #if DEBUG
    nonisolated(unsafe) static var unlimitedTransferWaitCapForTesting: Duration?
    #endif

    private static var effectiveUnlimitedTransferWaitCap: Duration {
        #if DEBUG
        if let override = unlimitedTransferWaitCapForTesting { return override }
        #endif
        return defaultUnlimitedTransferWaitCap
    }

    /// 剩下的后台时间里等结果最多等多久:用户加入了这一次就一直等(他等着真结果);不限时的自动上传也只等到上限
    /// (到点交给 `automaticTransferDidFinish`);估得完(或者没量过,试一次)等到截止前一秒;估不完不等。
    private func transferWaitTimeout(bytes: Int) -> Duration? {
        let attempt = automaticAttempt.withLock { $0 }
        guard !attempt.joinedByExplicit else { return nil }
        guard let left = attempt.budget.leftMilliseconds() else { return Self.effectiveUnlimitedTransferWaitCap }
        let estimate = automaticUploadTimings.transferEstimate(bytes: bytes).map { $0 + 2_000 }
        switch AutomaticUploadTimeBudget.verdict(estimate: estimate, left: left) {
        case .go:
            return .milliseconds(max(0, left - 1_000))
        case .giveBack(let needed, let left):
            automaticAttempt.withLock { $0.gaveBack = "the transfer needs ≈\(needed) ms, \(left) ms left" }
            return .zero
        }
    }

    /// 接上交给系统的那次并在剩下的时间里等结果(这个进程已经看着它就直接等)。系统那边找不到它时看服务器上的记录。
    private func reattachAndWait(
        _ record: AutomaticTransferRecord, database: any LibrarySnapshotLongLivedUploadDatabase
    ) async -> LongLivedUploadSaveOutcome? {
        let watch = AutomaticTransferWatch.shared
        watch.reserve(record.operationID)
        if watch.startWatching(record.operationID) {
            let found = await database.reattachLongLivedUploadSave(record.operationID) { [self] outcome in
                automaticTransferDidFinish(operationIDFromCompletion: record.operationID, outcome: outcome, expected: record.modifiedAt)
            }
            if !found {
                watch.release(record.operationID)
                return await lostTransferOutcome(record, database: database)
            }
            noteAutomaticUpload(
                "re-attached: operation=\(record.operationID.prefix(8)) (waiting for its result)", event: "re-attached"
            )
        }
        return await waitForTheSystem(record.operationID, bytes: record.bytes)
    }

    /// 等系统那边答(期间不算「要 App 醒着」:再进后台时不为它要时间)。等着的时候用户点了发送,到点也不让出位置:
    /// 传输其实还在走,那时结束会让发送界面报失败。
    private func waitForTheSystem(_ operationID: String, bytes: Int) async -> LongLivedUploadSaveOutcome? {
        let timeout = transferWaitTimeout(bytes: bytes)
        automaticAttempt.withLock { $0.waitingForTheSystem = true }
        defer { automaticAttempt.withLock { $0.waitingForTheSystem = false } }
        return await AutomaticTransferWatch.shared.wait(operationID, timeout: timeout) { [automaticAttempt] in
            automaticAttempt.withLock { $0.joinedByExplicit }
        }
    }

    /// 系统那边已经没有这个操作了:服务器上的记录是这一次存的(`modifiedAt` 对得上)就算收下了,否则下次重新交出去。
    private func lostTransferOutcome(
        _ record: AutomaticTransferRecord, database: any LibrarySnapshotLongLivedUploadDatabase
    ) async -> LongLivedUploadSaveOutcome {
        AutomaticTransferWatch.shared.release(record.operationID)
        AutomaticTransferWatch.shared.stopWatching(record.operationID)
        let serverModifiedAt = (try? await database.fetchUploadRecordMetadata(deviceRecordID))?["modifiedAt"] as? Date
        if let serverModifiedAt, abs(serverModifiedAt.timeIntervalSince(record.modifiedAt)) < 0.002 {
            noteAutomaticUpload(
                "re-attached: operation=\(record.operationID.prefix(8)) lost; the server has this upload's device record",
                event: "re-attached: lost, saved"
            )
            return .saved(modifiedAt: serverModifiedAt)
        }
        noteAutomaticUpload(
            "re-attached: operation=\(record.operationID.prefix(8)) lost; the device record is sent again",
            event: "re-attached: lost"
        )
        return .failed(LongLivedUploadSaveFailure(CKError(.operationCancelled)))
    }

    /// 等到(或没等到)结果之后:收下了 → 往下传单例记录;还在传 → 这一次结束(交给系统);失败 → 按段与原因记账。
    private func finishTransfer(
        _ record: AutomaticTransferRecord, outcome: LongLivedUploadSaveOutcome?, info: String
    ) async -> Result<String, AppleTVTransferFailure> {
        guard let outcome else {
            automaticAttempt.withLock {
                $0.handedOver = true
                if $0.gaveBack == nil { $0.gaveBack = "the result did not come before the deadline" }
            }
            return .failure(.cancelled)
        }
        switch outcome {
        case .saved:
            noteTransferSaved(record)
            return .success(info)
        case .failed(let failure):
            removeTransferRecord()
            plog("LibrarySnapshotSync: device library upload failed — \(failure.detail)")
            if failure.isConflict {
                automaticAttempt.withLock {
                    $0.cancelReason = "the device record changed on the server since it was read (another upload of this device)"
                }
                return .failure(.cancelled)
            }
            if failure.isCancellation { return .failure(.cancelled) }
            if failure.isQuotaExceeded { return .failure(.cloudQuotaExceeded) }
            if let gap = failure.schemaGap { return .failure(.cloudSchemaNotDeployed(gap: gap)) }
            return .failure(.cloudUploadFailed(detail: failure.detail))
        }
    }

    /// 服务器收下了本机曲库记录:盘上记下(之后只差单例记录与凭据),量一下这次传了多快。
    private func noteTransferSaved(_ record: AutomaticTransferRecord) {
        guard var current = automaticTransferRecord(), current.operationID == record.operationID else { return }
        guard current.deviceRecordSavedAt == nil else { return }
        current.deviceRecordSavedAt = Date()
        try? writeTransferRecord(current)
        let seconds = Date().timeIntervalSince(current.startedAt)
        if seconds > 0.5 {
            var timings = automaticUploadTimings
            timings.transferBytesPerSecond = Double(current.bytes) / seconds
            automaticUploadTimings = timings
        }
    }

    /// 长时操作的结果到了(任何线程)。有那次上传等着就交给它;没人等:记账、记一行,收下了就接着做后面的(单例记录与凭据)。
    func automaticTransferDidFinish(operationIDFromCompletion: String, outcome: LongLivedUploadSaveOutcome, expected: Date) {
        guard let record = automaticTransferRecord(), record.modifiedAt == expected,
              operationIDFromCompletion == record.operationID else {
            AutomaticTransferWatch.shared.stopWatching(operationIDFromCompletion)
            AutomaticTransferWatch.shared.release(operationIDFromCompletion)
            plog("☁️ automatic library upload: a transfer that is no longer wanted finished in the system (ignored)")
            return
        }
        if case .saved = outcome { noteTransferSaved(record) }
        guard !AutomaticTransferWatch.shared.deliver(record.operationID, outcome) else { return }
        switch outcome {
        case .saved:
            noteAutomaticUpload(
                "transfer finished in the system: the device record was saved operation=\(record.operationID.prefix(8));"
                    + " the catalog record and credentials follow",
                event: "transfer finished: saved"
            )
            #if DEBUG
            if let followUp = Self.transferFollowUpForTesting { return followUp(self) }
            #endif
            Task(priority: .utility) { await self.uploadAutomaticallyIfNeeded(trigger: "transfer finished") }
        case .failed(let failure):
            removeTransferRecord()
            let end: AutomaticLibraryUploadPolicy.End = failure.isCancellation || failure.isConflict
                ? .stopped(stage: .transfer, progress: false) : .failed(stage: .transfer, keepsStages: true)
            let bookkeeping = AutomaticLibraryUploadPolicy.bookkeeping(
                after: end, attemptsWithoutProgress: automaticUploadAttemptsWithoutProgress,
                hasKeptStage: keptUploadManifest() != nil, interval: automaticUploadFacts().state.interval, now: Date()
            )
            applyAutomaticUploadBookkeeping(bookkeeping)
            noteAutomaticUpload(
                "transfer finished in the system: failed \(failure.code.map { "CKError \($0)" } ?? "") \(failure.detail)"
                    + " operation=\(record.operationID.prefix(8));"
                    + (bookkeeping.retryNotBefore != nil ? " the kept snapshot is sent again after the interval"
                        : " sent again at the next opportunity"),
                event: "transfer finished: failed"
            )
        }
    }

    /// 启动、回到前台时:之前交给系统的那次这个进程还没看着就接上它(结果到时由 `automaticTransferDidFinish` 处理);
    /// 系统那边已经没有它了就看服务器上的记录。只是登记回调,不做 CPU 活。
    func reattachAutomaticTransferIfNeeded() async {
        guard let record = automaticTransferRecord(), record.deviceRecordSavedAt == nil,
              !hasAutomaticUploadInFlight, let database = longLivedUploadDatabase,
              AutomaticTransferWatch.shared.startWatching(record.operationID) else { return }
        let found = await database.reattachLongLivedUploadSave(record.operationID) { [self] outcome in
            automaticTransferDidFinish(operationIDFromCompletion: record.operationID, outcome: outcome, expected: record.modifiedAt)
        }
        if found {
            noteAutomaticUpload(
                "re-attached: operation=\(record.operationID.prefix(8)) (its result is booked when it arrives)",
                event: "re-attached"
            )
            return
        }
        let outcome = await lostTransferOutcome(record, database: database)
        automaticTransferDidFinish(operationIDFromCompletion: record.operationID, outcome: outcome, expected: record.modifiedAt)
    }
}
