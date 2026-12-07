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
