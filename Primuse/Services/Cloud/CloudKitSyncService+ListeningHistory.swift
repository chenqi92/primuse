import CloudKit
import CryptoKit
import Foundation
import PrimuseKit

extension PlayHistoryStore.Entry: ListeningHistorySyncEvent {}

extension CloudKitSyncService {
    @MainActor
    final class ListeningTransfer {
        var pages: [String: ListeningHistorySync.Page<PlayHistoryStore.Entry>] = [:]
        var acknowledged: [PlayHistoryStore.Entry] = []
        var cutoff: Date?
        var preparing = false
        var tailReady = false
        var needsPreparation = false
        var failure: String?
        var pendingWrite: UUID?
        var cache: (revision: Int, payload: StatsPayload)?
    }

    struct StatsPayload: Sendable {
        let payload: Data
        let entryCount: Int
        let fingerprint: Data
    }

    private static let tailFingerprintKey = "primuse.listeningStats.confirmedTail"
    private static let reseedHistoryKey = "primuse.listeningStats.reseedArchive"

    func resetListeningHistorySync() {
        listeningTransfer = ListeningTransfer()
        listeningTransfer.needsPreparation = true
        UserDefaults.standard.removeObject(forKey: Self.tailFingerprintKey)
        // 切账号时总开关也会关闭。只有用户重新启用后才重新播种。
        UserDefaults.standard.set(true, forKey: Self.reseedHistoryKey)
    }

    /// 等待这一批事件的数据库事务。无关的同步通道不必等待历史迁移。
    func flushListeningHistoryWrites() async -> Bool {
        let transfer = listeningTransfer
        guard let write = transfer.pendingWrite else { return true }
        do {
            try await PlayHistoryStore.shared.waitForHistoryWrites()
            guard transfer === listeningTransfer else { return false }
            if transfer.pendingWrite == write { transfer.pendingWrite = nil }
            return transfer.pendingWrite == nil
        } catch {
            transfer.failure = error.localizedDescription
            plog("CloudKitSync: holding cursor until listening history is durable: \(error.localizedDescription)")
            return false
        }
    }

    private func queueStats(_ ids: [String], in syncEngine: CKSyncEngine) {
        guard engine === syncEngine, CloudSyncChannel.isEnabled(.listeningStats) else { return }
        let changes = ids.map {
            CKSyncEngine.PendingRecordZoneChange.saveRecord(CKRecord.ID(
                recordName: "\(RecordType.listeningStats)/\($0)", zoneID: Self.zoneID
            ))
        }
        addCoalescedRecordZoneChanges(changes, to: syncEngine)
    }

    func advanceListeningHistoryIfNeeded(in syncEngine: CKSyncEngine) async {
        guard listeningTransfer.needsPreparation else { return }
        await prepareListeningHistory(in: syncEngine, retry: false)
    }

    /// SQLite 持有待传事件，内存只保留一批压缩结果和等待确认的条目。
    /// 进程退出后引擎里可能还留着页名，重新从未确认事件组页即可。
    func prepareListeningHistory(in syncEngine: CKSyncEngine, retry: Bool = true) async {
        let transfer = listeningTransfer
        func active() -> Bool {
            engine === syncEngine && listeningTransfer === transfer && isStarted
                && CloudSyncChannel.isEnabled(.listeningStats)
        }
        guard active() else { return }
        guard !transfer.preparing else {
            transfer.needsPreparation = true
            return
        }
        transfer.preparing = true
        transfer.tailReady = false
        transfer.needsPreparation = false
        transfer.failure = nil
        defer {
            transfer.preparing = false
            if active(), transfer.needsPreparation {
                Task { [weak self] in await self?.advanceListeningHistoryIfNeeded(in: syncEngine) }
            }
        }

        let store = PlayHistoryStore.shared
        do {
            guard await flushListeningHistoryWrites(), active() else { return }
            if UserDefaults.standard.bool(forKey: Self.reseedHistoryKey) {
                try await store.resetHistorySync()
                guard active() else { return }
                UserDefaults.standard.removeObject(forKey: Self.reseedHistoryKey)
            }
            let confirmed = transfer.acknowledged
            if !confirmed.isEmpty {
                try await store.acknowledgeHistorySync(confirmed)
                guard active() else { return }
                transfer.acknowledged.removeFirst(confirmed.count)
            }
            let cutoff = store.clearedAt
            if transfer.cutoff != cutoff {
                transfer.cutoff = cutoff
                transfer.pages.removeAll()
                transfer.cache = nil
                if let cutoff { enqueueObsoleteHistoryPages(before: cutoff, in: syncEngine) }
            }
            guard transfer.pages.isEmpty else {
                if retry { queueStats(Array(transfer.pages.keys), in: syncEngine) }
                return
            }

            let pending = try await store.pendingHistorySync(
                limit: ListeningHistorySync.batchLimit * ListeningHistorySync.pageLimit
            )
            guard active(), cutoff == store.clearedAt else { return }
            let revision = store.revision
            let tail = Array(store.entriesForSync.prefix(ListeningHistorySync.tailLimit))
            let (recent, pages) = try await Task.detached(priority: .utility) {
                let recent = try Self.encodeListeningTail(tail, cutoff: cutoff)
                let pages = try ListeningHistorySync.pages(
                    pending: pending, tail: Array(tail.prefix(recent.entryCount)), clearedAt: cutoff
                )
                return (recent, pages)
            }.value
            guard active(), cutoff == store.clearedAt else { return }
            guard store.revision == revision else {
                transfer.needsPreparation = true
                return
            }
            transfer.cache = (revision, recent)
            if !pages.isEmpty {
                for page in pages { transfer.pages[page.id] = page }
                queueStats(pages.map(\.id), in: syncEngine)
            } else if (!tail.isEmpty || cutoff != nil),
                      UserDefaults.standard.data(forKey: Self.tailFingerprintKey) != recent.fingerprint {
                // 旧单例中可能还有尚未归档的记录，先把历史页传完再缩短单例。
                transfer.tailReady = true
                queueStats([Self.listeningStatsRecordName], in: syncEngine)
            }
        } catch {
            guard active() else { return }
            transfer.failure = error.localizedDescription
            plog("CloudKitSync: listening archive pending, will retry: \(error.localizedDescription)")
        }
    }

    func acknowledgeListeningStats(_ record: CKRecord, in syncEngine: CKSyncEngine) {
        guard engine === syncEngine, CloudSyncChannel.isEnabled(.listeningStats),
              let id = Self.statsID(record) else { return }
        let cutoff = PlayHistoryStore.shared.clearedAt
        if id == Self.listeningStatsRecordName {
            if let cached = listeningTransfer.cache?.payload, record["payloadGz"] as? Data == cached.payload,
               Self.cutoffMilliseconds(Self.decodeListeningStatsClearedAt(record)) == Self.cutoffMilliseconds(cutoff) {
                UserDefaults.standard.set(cached.fingerprint, forKey: Self.tailFingerprintKey)
            }
            return
        }
        if let page = listeningTransfer.pages.removeValue(forKey: id) {
            listeningTransfer.acknowledged.append(contentsOf: page.entries)
            listeningTransfer.needsPreparation = true
        }
        if ListeningHistorySync.isObsolete(id, clearedAt: cutoff) {
            if record["entryCount"] as? Int == 0 {
                removeSystemFields(for: record.recordID)
            } else {
                // 清空与发送交错：即使旧一轮已经在途，收到回执也要再覆盖。
                queueStats([id], in: syncEngine)
            }
        }
    }

    /// 旧客户端把任何 ListeningStats 删除都解释为清空全部听歌记录。
    /// 已清空的历史页只写空信封，绝不发 deleteRecord。
    func populateListeningStatsRecord(_ record: CKRecord, id: String) -> Bool {
        let store = PlayHistoryStore.shared
        let cutoff = store.clearedAt
        let data: Data
        let count: Int
        if id == Self.listeningStatsRecordName {
            // 引擎重启时可能还排着上一个版本的单例保存，不能在迁移、合并完成前缩短它。
            guard listeningTransfer.tailReady else {
                identityLookupWasUnanswered = true
                return false
            }
            guard listeningTransfer.pendingWrite == nil else {
                listeningTransfer.needsPreparation = true
                identityLookupWasUnanswered = true
                return false
            }
            let revision = store.revision
            let encoded: StatsPayload
            if let cache = listeningTransfer.cache,
               ListeningStatsPayloadCache.isUsable(cachedRevision: cache.revision, currentRevision: revision) {
                encoded = cache.payload
            } else {
                let tail = Array(store.entriesForSync.prefix(ListeningHistorySync.tailLimit))
                guard let fresh = try? Self.encodeListeningTail(tail, cutoff: cutoff) else { return false }
                encoded = fresh
                listeningTransfer.cache = (revision, fresh)
            }
            data = encoded.payload
            count = encoded.entryCount
        } else if ListeningHistorySync.isObsolete(id, clearedAt: cutoff) {
            guard let empty = try? ListeningHistorySync.encode([PlayHistoryStore.Entry]()) else { return false }
            data = empty
            count = 0
        } else {
            guard let page = listeningTransfer.pages[id], listeningTransfer.cutoff == cutoff else { return false }
            data = page.payload
            count = page.entries.count
        }
        record["payloadGz"] = data as CKRecordValue
        record["payload"] = nil
        record["entryCount"] = count
        record["updatedAt"] = Date()
        if let cutoff { record["clearedAt"] = cutoff }
        return true
    }

    private nonisolated static func cutoffMilliseconds(_ date: Date?) -> Double? {
        date.map { ($0.timeIntervalSince1970 * 1_000).rounded() }
    }

    private nonisolated static func tailFingerprint(_ entries: [PlayHistoryStore.Entry], cutoff: Date?) -> Data {
        // 元数据可能在不同设备按曲库补全，不能因此在两边来回改写单例。
        let ids = entries.prefix(ListeningHistorySync.tailLimit).map(\.id).sorted()
        var hash = SHA256()
        hash.update(data: (try? JSONEncoder().encode(ids)) ?? Data())
        if let milliseconds = cutoffMilliseconds(cutoff) { hash.update(data: Data(String(milliseconds).utf8)) }
        return Data(hash.finalize())
    }

    private nonisolated static func encodeListeningTail(
        _ recent: [PlayHistoryStore.Entry], cutoff: Date?
    ) throws -> StatsPayload {
        let signpost = PrimuseSignposts.hitch.beginInterval("sync.statsEncode")
        defer { PrimuseSignposts.hitch.endInterval("sync.statsEncode", signpost) }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        var entries = recent
        while true {
            let raw = try encoder.encode(entries)
            let data = try (raw as NSData).compressed(using: .zlib) as Data
            if data.count <= ListeningHistorySync.byteLimit {
                return StatsPayload(payload: data, entryCount: entries.count, fingerprint: tailFingerprint(entries, cutoff: cutoff))
            }
            guard entries.count > 1 else { throw ListeningHistorySync.Failure.oversizedEvent }
            entries = Array(entries.prefix(entries.count / 2))
        }
    }

    private nonisolated static func statsID(_ record: CKRecord) -> String? {
        let name = record.recordID.recordName
        let prefix = "\(RecordType.listeningStats)/"
        guard record.recordID.zoneID == zoneID, name.hasPrefix(prefix) else { return nil }
        let id = String(name.dropFirst(prefix.count))
        guard id == ListeningHistorySync.singleton || id.hasPrefix(ListeningHistorySync.prefix) else { return nil }
        return id
    }

    private nonisolated static func decodeListeningStatsClearedAt(_ record: CKRecord) -> Date? {
        record["clearedAt"] as? Date
    }

    nonisolated static func decodeListeningStatsEntries(_ record: CKRecord) -> [PlayHistoryStore.Entry]? {
        guard let id = statsID(record) else { return nil }
        let signpost = PrimuseSignposts.hitch.beginInterval("sync.statsDecode")
        defer { PrimuseSignposts.hitch.endInterval("sync.statsDecode", signpost) }
        if id != ListeningHistorySync.singleton {
            guard let data = record["payloadGz"] as? Data else { return nil }
            return try? ListeningHistorySync.decode(
                data, id: id, clearedAt: decodeListeningStatsClearedAt(record), as: PlayHistoryStore.Entry.self
            )
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        if let gz = record["payloadGz"] as? Data {
            guard let raw = try? (Data(gz) as NSData).decompressed(using: .zlib) as Data else { return nil }
            return try? decoder.decode([PlayHistoryStore.Entry].self, from: raw)
        }
        guard let data = record["payload"] as? Data else { return nil }
        return try? decoder.decode([PlayHistoryStore.Entry].self, from: data)
    }

    func applyListeningStatsRecord(_ record: CKRecord, decodedEntries: [PlayHistoryStore.Entry]? = nil) {
        guard let id = Self.statsID(record),
              let entries = decodedEntries ?? Self.decodeListeningStatsEntries(record) else { return }
        let singleton = id == Self.listeningStatsRecordName
        let store = PlayHistoryStore.shared
        let cutoff = Self.decodeListeningStatsClearedAt(record)
        listeningTransfer.pendingWrite = UUID()
        store.mergeRemoteEntries(entries, remoteClearedAt: cutoff, pendingUpload: singleton)
        if singleton {
            let fingerprint = Self.tailFingerprint(entries, cutoff: cutoff)
            UserDefaults.standard.set(fingerprint, forKey: Self.tailFingerprintKey)
            listeningTransfer.needsPreparation = true
        }
        if store.clearedAt != listeningTransfer.cutoff {
            listeningTransfer.needsPreparation = true
        }
        guard let engine else { return }
        // 同名历史页的事件 ID 已经通过摘要校验。冲突与重放都可当作确认，
        // 单例则从本机合并后的近期记录重建，避免把服务器副本覆盖回去。
        engine.state.remove(pendingRecordZoneChanges: [.saveRecord(record.recordID)])
        if listeningTransfer.pages.removeValue(forKey: id) != nil {
            listeningTransfer.needsPreparation = true
        }
        if ListeningHistorySync.isObsolete(id, clearedAt: store.clearedAt) {
            if entries.isEmpty {
                removeSystemFields(for: record.recordID)
            } else {
                queueStats([id], in: engine)
            }
        }
    }
}
