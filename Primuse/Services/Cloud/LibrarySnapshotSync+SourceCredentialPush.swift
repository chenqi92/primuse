import CloudKit
import Foundation
import PrimuseKit

#if !os(tvOS)
/// 用户在这台 iPhone / Mac 上改了某个源的登录信息之后,马上把凭据包里这个源的那一项推上去:
/// Apple TV 不用等下一次整库快照,播放失败重拉凭据包时就能拿到新的密码或令牌。
/// 同一个源两秒内多次保存只推一次。
actor SourceCredentialBundlePusher {
    static let shared = SourceCredentialBundlePusher()
    private static let debounce: Duration = .seconds(2)
    private var pending: [String: Task<Void, Never>] = [:]

    nonisolated func schedule(sourceID: String) {
        Task { await self.enqueue(sourceID) }
    }

    private func enqueue(_ sourceID: String) {
        pending[sourceID]?.cancel()
        pending[sourceID] = Task {
            try? await Task.sleep(for: Self.debounce)
            guard !Task.isCancelled else { return }
            pending[sourceID] = nil
            _ = await LibrarySnapshotSync.shared.pushSourceCredential(sourceID: sourceID)
        }
    }
}

extension LibrarySnapshotSync {
    /// 只替换凭据包里这一个源的条目(条目空了就删掉),别的源和中继不动;冲突时在服务器胜出的那份上重放一次。
    /// 钥匙串暂时读不出来就不推,不拿半份去盖服务器上的。
    @discardableResult
    func pushSourceCredential(sourceID: String) async -> Bool {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let data = try? Data(contentsOf: sourcesURL),
              let sources = try? decoder.decode([MusicSource].self, from: data) else { return false }
        let source = sources.first { $0.id == sourceID }
        guard CredentialBundlePushPolicy.shouldPush(
            source: source,
            credentialsSyncEnabled: CloudSyncChannel.isEnabled(.credentials),
            optedOut: SourceCloudSyncOptOutRegistry.isOptedOut(account: sourceID),
            isTestProcess: ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        ), let source else { return false }
        let entry: CredentialEntry?
        switch await Self.credentialEntry(for: source, allSources: sources) {
        case .success(let value):
            entry = value
        case .failure(let failure):
            plog("LibrarySnapshotSync: source credential push skipped source=\(sourceID.prefix(8))… — \(failure.diagnosticCode)")
            return false
        }
        return await withCloudMutationLock { [self] in
            await performPushSourceCredential(entry, sourceID: sourceID)
        }
    }

    private func performPushSourceCredential(_ entry: CredentialEntry?, sourceID: String) async -> Bool {
        guard let database else { return false }
        let record: CKRecord
        let current: CredentialBundle
        do {
            record = try await database.record(for: credRecordID)
            guard let data = record.encryptedValues["credentials"] as? Data,
                  let decoded = CredentialBundle.decode(data) else {
                // 读不出来不等于云端没有:不拿这一项去盖掉别的设备的凭据。
                plog("LibrarySnapshotSync: source credential push skipped; cloud payload unavailable source=\(sourceID.prefix(8))…")
                return false
            }
            current = decoded
        } catch let error as CKError where error.code == .unknownItem {
            guard entry != nil else { return true }
            record = CKRecord(recordType: credRecordType, recordID: credRecordID)
            current = CredentialBundle()
        } catch {
            plog("LibrarySnapshotSync: source credential push fetch failed source=\(sourceID.prefix(8))… — \(error.localizedDescription)")
            return false
        }
        return await saveUpsertedCredential(
            entry, sourceID: sourceID, current: current, record: record, in: database, conflictRetriesRemaining: 1
        )
    }

    private func saveUpsertedCredential(
        _ entry: CredentialEntry?,
        sourceID: String,
        current: CredentialBundle,
        record: CKRecord,
        in database: CKDatabase,
        conflictRetriesRemaining: Int
    ) async -> Bool {
        let updated = CredentialBundlePolicy.upserting(sourceID: sourceID, entry: entry, in: current)
        guard updated != current else { return true }
        guard let data = try? updated.jsonData() else { return false }
        record.encryptedValues["credentials"] = data
        record["modifiedAt"] = Date() as CKRecordValue
        switch await saveChangedRecord(record, in: database, savePolicy: .ifServerRecordUnchanged) {
        case .success:
            plog("LibrarySnapshotSync: pushed source credential source=\(sourceID.prefix(8))… removed=\(entry == nil)")
            return true
        case .conflict(let serverRecord):
            guard conflictRetriesRemaining > 0,
                  let serverData = serverRecord.encryptedValues["credentials"] as? Data,
                  let serverBundle = CredentialBundle.decode(serverData) else { return false }
            return await saveUpsertedCredential(
                entry, sourceID: sourceID, current: serverBundle, record: serverRecord,
                in: database, conflictRetriesRemaining: conflictRetriesRemaining - 1
            )
        case .failure(let error):
            plog("LibrarySnapshotSync: source credential push failed source=\(sourceID.prefix(8))… — \(error?.localizedDescription ?? "unknown")")
            return false
        }
    }
}
#endif
