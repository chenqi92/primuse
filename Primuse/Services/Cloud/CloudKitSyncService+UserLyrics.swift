import CloudKit
import Foundation
import PrimuseKit

extension CloudKitSyncService {
    func userLyricsEditsChanged(keys: [String]) {
        guard CloudSyncChannel.isMasterEnabled(), !keys.isEmpty else { return }
        let eligible = keys.filter { (try? userLyricsSyncStore.syncRecord(for: $0)) != nil }
        guard !eligible.isEmpty else { return }
        enqueueOrDefer(recordType: RecordType.libraryReview, ids: eligible)
    }

    func enqueueUserLyricsEdits(pendingOnly: Bool) {
        guard CloudSyncChannel.isMasterEnabled() else { return }
        let keys = userLyricsSyncStore.reconcileSyncAvailability(forSourceID: nil, pendingOnly: pendingOnly)
        userLyricsEditsChanged(keys: keys)
    }

    /// 单个音乐源在本机关闭或重新打开 iCloud 同步时联动该源下的自定义歌词记录。
    func handleUserLyricsSourceSyncPreferenceChanged(sourceID: String, syncsViaICloud: Bool) {
        if !syncsViaICloud {
            let ids = userLyricsSyncStore.recordIDs(forSourceID: sourceID)
            guard !ids.isEmpty, let target = engine(for: Self.zoneID) else { return }
            let removals: [CKSyncEngine.PendingRecordZoneChange] = ids.map { key in
                .saveRecord(CKRecord.ID(recordName: "\(RecordType.libraryReview)/\(key)", zoneID: Self.zoneID))
            }
            target.state.remove(pendingRecordZoneChanges: removals)
            return
        }
        let keys = userLyricsSyncStore.reconcileSyncAvailability(forSourceID: sourceID, pendingOnly: true)
        userLyricsEditsChanged(keys: keys)
    }

    static func populateUserLyricsRecord(
        _ record: CKRecord,
        cloudKey: String,
        store: UserLyricsSyncStore
    ) -> Bool {
        guard record.recordType == RecordType.libraryReview,
              record.recordID.zoneID == Self.zoneID,
              record.recordID.recordName == "\(RecordType.libraryReview)/\(cloudKey)" else {
            return false
        }
        do {
            guard let entry = try store.syncRecord(for: cloudKey),
                  !entry.isEmpty else { return false }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            record["payload"] = try encoder.encode(entry)
            record["updatedAt"] = Date(timeIntervalSince1970: entry.latestUpdatedAt)
            return true
        } catch {
            plog("CloudKitSync: encode user lyrics failed: \(error.localizedDescription)")
            return false
        }
    }

    static func decodedUserLyricsRecord(_ record: CKRecord) -> UserLyricsSyncRecord? {
        guard record.recordType == RecordType.libraryReview,
              record.recordID.zoneID == Self.zoneID,
              let data = record["payload"] as? Data,
              let entry = try? JSONDecoder().decode(UserLyricsSyncRecord.self, from: data),
              UserLyricsSyncPolicy.isValidRecordID(entry.id),
              record.recordID.recordName == "\(RecordType.libraryReview)/\(entry.id)" else {
            return nil
        }
        return entry
    }

    func mergeUserLyricsRecord(_ remote: UserLyricsSyncRecord) {
        let candidate = pendingUserLyricsMerges[remote.id].map { previous in
            UserLyricsSyncPolicy.merged(previous, remote)
        } ?? remote
        do {
            let needsUpload = try userLyricsSyncStore.applyRemote(candidate)
            pendingUserLyricsMerges.removeValue(forKey: remote.id)
            if needsUpload, let target = engine(for: Self.zoneID) {
                let id = CKRecord.ID(recordName: "\(RecordType.libraryReview)/\(remote.id)", zoneID: Self.zoneID)
                addCoalescedRecordZoneChanges([.saveRecord(id)], to: target)
            }
        } catch {
            pendingUserLyricsMerges[remote.id] = candidate
            plog("CloudKitSync: persist user lyrics failed: \(error.localizedDescription)")
        }
    }

    func retryPendingUserLyricsMerges() -> Bool {
        for record in Array(pendingUserLyricsMerges.values) {
            mergeUserLyricsRecord(record)
        }
        return pendingUserLyricsMerges.isEmpty
    }
}

// MARK: - 借用评分评论记录的几类

extension CloudKitSyncService {
    /// 自定义歌词、逐句评论、手写简介都借用已部署的 `LibraryReview` 记录,按键的前缀认。返回 nil:不是它们,按评分评论拼。
    func populateBorrowedReviewRecord(_ record: CKRecord, cloudKey: String) -> Bool? {
        if cloudKey.hasPrefix(UserLyricsSyncRecord.prefix) {
            guard pendingUserLyricsMerges[cloudKey] == nil else { identityLookupWasUnanswered = true; return false }
            return Self.populateUserLyricsRecord(record, cloudKey: cloudKey, store: userLyricsSyncStore)
        }
        if cloudKey.hasPrefix(LyricLineCommentSyncRecord.prefix) {
            guard pendingLyricCommentMerges[cloudKey] == nil else { identityLookupWasUnanswered = true; return false }
            return Self.populateLyricLineCommentRecord(record, cloudKey: cloudKey, store: lyricLineCommentsStore)
        }
        guard let id = LibraryInsightCloudRecord.id(fromKey: cloudKey) else { return nil }
        guard record.recordID.zoneID == Self.zoneID, let insight = library.storedLibraryInsightRecord(id: id),
              let payload = LibraryInsightCloudRecord.payload(for: insight) else { return false }
        record["payload"] = payload
        record["updatedAt"] = insight.updatedAt
        return true
    }

    /// 返回 true:是上面那几类,已经处理。
    func applyBorrowedReviewRecord(_ record: CKRecord) -> Bool {
        if let remote = Self.decodedUserLyricsRecord(record) {
            mergeUserLyricsRecord(remote)
            return true
        }
        if let remote = Self.decodedLyricLineComment(record) {
            mergeLyricLineComment(remote)
            return true
        }
        guard let remote = decodedLibraryInsight(record) else { return false }
        mergeLibraryInsight(remote)
        return true
    }
}

// MARK: - 手写的专辑、艺人简介

/// iCloud 上每份简介是哪一版,以及排着的那次写盘。
struct LibraryInsightSyncState {
    var ledger: LibraryInsightSyncLedger?
    var isWriteScheduled = false
    /// 测试里几台「设备」在同一个进程,各用各的账本;平时为 nil,和同步游标放在一起。
    var ledgerURL: URL?
}

/// 手写的简介一份一条地传,和评分评论同一个通道。整库快照只有 Apple TV 装,电视又不回传整库:只靠快照,电视上写的
/// 出不了那台电视,iPhone 和 Mac 之间也互相看不到。
extension CloudKitSyncService {
    private static func libraryInsightRecordID(_ id: String) -> CKRecord.ID? {
        LibraryInsightCloudRecord.key(for: id).map {
            CKRecord.ID(recordName: "\(RecordType.libraryReview)/\($0)", zoneID: zoneID)
        }
    }

    func decodedLibraryInsight(_ record: CKRecord) -> LibraryInsightRecord? {
        guard record.recordType == RecordType.libraryReview, record.recordID.zoneID == Self.zoneID,
              let key = parseLocalID(from: record.recordID, recordType: RecordType.libraryReview),
              let data = record["payload"] as? Data else { return nil }
        return LibraryInsightCloudRecord.record(from: data, key: key)
    }

    /// 与同步游标放在一起:Apple TV 的 Caches 被清掉时一起没,下次整份重拉、重新核对。
    var libraryInsightLedger: LibraryInsightSyncLedger {
        get {
            if let ledger = libraryInsightSync.ledger { return ledger }
            let saved = try? Data(contentsOf: libraryInsightLedgerURL)
            let ledger = saved.flatMap { try? JSONDecoder().decode(LibraryInsightSyncLedger.self, from: $0) }
                ?? LibraryInsightSyncLedger()
            libraryInsightSync.ledger = ledger
            return ledger
        }
        set {
            guard newValue != libraryInsightLedger else { return }
            libraryInsightSync.ledger = newValue
            guard !libraryInsightSync.isWriteScheduled else { return }
            // 一批记录在同一轮主线程里落地,合成一次写。
            libraryInsightSync.isWriteScheduled = true
            Task { @MainActor [weak self] in self?.writeLibraryInsightLedger() }
        }
    }

    private var libraryInsightLedgerURL: URL {
        libraryInsightSync.ledgerURL
            ?? stateURL.deletingLastPathComponent().appendingPathComponent("cloudkit-library-insights.json")
    }

    private func writeLibraryInsightLedger() {
        libraryInsightSync.isWriteScheduled = false
        library.libraryInsightRecovery?.flush()
        let ledger = libraryInsightLedger
        stateWriter.write(to: libraryInsightLedgerURL, encode: { try JSONEncoder().encode(ledger) })
    }

    /// 本机知道 iCloud 上有记录的简介。旧版本收到时认不出内容,也记下了 system fields。
    private var cloudLibraryInsightIDs: Set<String> {
        loadSystemFieldsCacheIfNeeded()
        let prefix = "\(RecordType.libraryReview)/\(LibraryInsightCloudRecord.prefix)"
        return Set(systemFieldsCache.keys.compactMap { key in key.range(of: prefix).map { String(key[$0.upperBound...]) } })
    }

    func libraryInsightSyncPlan() -> (uploads: [String], fetches: [String]) {
        libraryInsightLedger.plan(library: library.allLibraryInsightRecords, cloudIDs: cloudLibraryInsightIDs)
    }

    /// 本机刚存下几份。同步没在跑、没传成都不用另外记:还欠着传的,下次核对时看得出来。
    func libraryInsightsChanged(ids: [String]) {
        guard isStarted, CloudSyncChannel.isEnabled(.playlists) else { return }
        let ledger = libraryInsightLedger
        let changed = ids.compactMap { library.storedLibraryInsightRecord(id: $0) }.filter { !ledger.holds($0) }
        guard !changed.isEmpty else { return }
        loadSystemFieldsCacheIfNeeded()
        let cloudIDs = changed.map(\.id).filter { id in
            Self.libraryInsightRecordID(id).map { systemFieldsCache[Self.systemFieldsKey(for: $0)] != nil } ?? false
        }
        let plan = ledger.plan(library: changed, cloudIDs: Set(cloudIDs))
        enqueueLibraryInsights(plan.uploads)
        // 云端那条还没看过内容(旧版本收到过):先取来并好,免得盖掉没见过的一版。
        if !Set(changed.map(\.id)).isDisjoint(with: plan.fetches) {
            Task { @MainActor [weak self] in await self?.reconcileLibraryInsights() }
        }
    }

    /// 首次上传、云端的区没了重建时,把该传的都排上。
    func enqueueAllLibraryInsights() {
        guard library.isUsable, CloudSyncChannel.isEnabled(.playlists) else { return }
        enqueueLibraryInsights(libraryInsightSyncPlan().uploads)
    }

    private func enqueueLibraryInsights(_ ids: [String]) {
        let keys = ids.compactMap { id -> String? in
            guard let insight = library.storedLibraryInsightRecord(id: id) else { return nil }
            guard LibraryInsightCloudRecord.payload(for: insight) != nil else {
                plog("⚠️ CloudKitSync: a library insight is too large for one iCloud record; kept on this device")
                return nil
            }
            return LibraryInsightCloudRecord.key(for: id)
        }
        enqueueOrDefer(recordType: RecordType.libraryReview, ids: keys)
    }

    /// 每次拉取之后核对一遍:本机缺的、退回旧版的按记录名单独取回,还欠着传的排上。
    func reconcileLibraryInsights() async {
        guard let engine, CloudSyncChannel.isEnabled(.playlists) else { return }
        await library.whenUsable()
        guard self.engine === engine else { return }
        let fetches = libraryInsightSyncPlan().fetches
        if !fetches.isEmpty {
            await fetchLibraryInsights(fetches, for: engine)
            guard self.engine === engine else { return }
        }
        let uploads = libraryInsightSyncPlan().uploads
        guard !fetches.isEmpty || !uploads.isEmpty else { return }
        plog("☁️ CloudKitSync: library insights fetched=\(fetches.count) uploads=\(uploads.count)")
        enqueueLibraryInsights(uploads)
    }

    private func fetchLibraryInsights(_ ids: [String], for engine: CKSyncEngine) async {
        guard let database = configuredDatabase() else { return }
        let recordIDs = ids.compactMap(Self.libraryInsightRecordID)
        for start in stride(from: 0, to: recordIDs.count, by: 100) {
            let chunk = Array(recordIDs[start..<min(start + 100, recordIDs.count)])
            // 离线、限流:账本没变,下次同步再取。
            guard let results = try? await database.records(for: chunk) else { return }
            guard self.engine === engine, library.isUsable else { return }
            applyFetchedLibraryInsights(results)
        }
    }

    func applyFetchedLibraryInsights(_ results: [CKRecord.ID: Result<CKRecord, any Error>]) {
        for (recordID, result) in results {
            switch result {
            case .success(let record):
                applyRemoteRecord(record)
            case .failure(let error):
                guard (error as? CKError)?.code == .unknownItem else { continue }
                removeSystemFields(for: recordID)
                _ = forgetLibraryInsight(recordID)
            }
        }
        flushCoalescedRemoteWrites(forceLibrarySnapshot: true)
    }

    private func mergeLibraryInsight(_ remote: LibraryInsightRecord) {
        let local = library.storedLibraryInsightRecord(id: remote.id)
        // 电视上从手机快照里来的手写简介不算这台设备写的。别的平台不装快照,曲库里的就是自己的。
        let isOwn = library.libraryInsightRecovery?.isLocal(remote.id) ?? true
        let kept = LibraryInsightEditing.mergingCloud(
            remote, into: local, knowsRemote: libraryInsightLedger.holds(remote),
            localIsUnsent: isOwn && (local.map { libraryInsightLedger.isUnsent($0) } ?? false)
        )
        if kept != local {
            if kept == remote { library.libraryInsightRecovery?.note(remote, isLocal: false) }
            library.saveLibraryInsightRecord(kept)
            // 曲库还在排队没落下:不记账,下次核对再取一次。
            guard library.storedLibraryInsightRecord(id: remote.id) == kept else { return }
        }
        libraryInsightLedger.note(remote)
        if !LibraryInsightEditing.isSameVersion(kept, remote), let target = engine(for: Self.zoneID),
           let recordID = Self.libraryInsightRecordID(remote.id) {
            addCoalescedRecordZoneChanges([.saveRecord(recordID)], to: target)
        }
    }

    func acknowledgeLibraryInsight(_ saved: CKRecord) {
        if let insight = decodedLibraryInsight(saved) { libraryInsightLedger.note(insight) }
    }

    /// 云端这条没了(删除是存墓碑,正常不会删记录)。返回 true:本机还有,要传回去。
    func forgetLibraryInsight(_ recordID: CKRecord.ID) -> Bool {
        guard let key = parseLocalID(from: recordID, recordType: RecordType.libraryReview),
              let id = LibraryInsightCloudRecord.id(fromKey: key) else { return false }
        libraryInsightLedger.forget(id)
        return library.storedLibraryInsightRecord(id: id) != nil
    }
}
