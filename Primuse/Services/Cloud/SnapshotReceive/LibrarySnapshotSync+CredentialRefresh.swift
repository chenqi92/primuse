import CloudKit
import Foundation
import PrimuseKit

extension LibrarySnapshotSync {
    enum CredentialSnapshotRefreshOutcome: Sendable, Equatable {
        case unchanged
        case updated(bundle: CredentialBundle, changeTag: String?)
        case unavailable
    }

    /// 拉取凭据包并带回 CloudKit 记录的 `recordChangeTag`,供电视端记住已安装到的版本。
    func downloadCredentialSnapshot() async -> (bundle: CredentialBundle, changeTag: String?)? {
        guard let database else {
            plog("LibrarySnapshotSync: CloudKit unavailable in this build, skip credential download")
            return nil
        }
        do {
            let record = try await database.record(for: credRecordID)
            guard let data = record.encryptedValues["credentials"] as? Data,
                  let bundle = CredentialBundle.decode(data) else { return nil }
            plog("LibrarySnapshotSync: downloaded credentials (\(bundle.entries.count))")
            return (bundle, record.recordChangeTag)
        } catch {
            plog("LibrarySnapshotSync: no credentials / download failed — \(error)")
            return nil
        }
    }

    /// 独立核对 `credential-snapshot` 有没有变:先只取记录头看 `recordChangeTag`(未变时不传加密密文),
    /// 变了或本机还没有标记时才下载解密。解决手机单独重登或轮换网盘 `refresh_token` 后 `library-snapshot`
    /// 未变、Apple TV 跳过凭据包下载的问题。
    func downloadCredentialsIfChanged(installedChangeTag: String?) async -> CredentialSnapshotRefreshOutcome {
        guard let database else { return .unavailable }
        do {
            if let installedChangeTag, !installedChangeTag.isEmpty {
                let headers = try await database.records(for: [credRecordID], desiredKeys: [])
                switch headers[credRecordID] {
                case .success(let header):
                    if header.recordChangeTag == installedChangeTag {
                        return .unchanged
                    }
                case .failure(let error):
                    if let ckError = error as? CKError, ckError.code == .unknownItem {
                        return .unavailable
                    }
                    throw error
                case nil:
                    return .unavailable
                }
            }
            let record = try await database.record(for: credRecordID)
            guard let data = record.encryptedValues["credentials"] as? Data,
                  let bundle = CredentialBundle.decode(data) else {
                return .unavailable
            }
            plog("LibrarySnapshotSync: refreshed changed credential snapshot (\(bundle.entries.count))")
            return .updated(bundle: bundle, changeTag: record.recordChangeTag)
        } catch let error as CKError where error.code == .unknownItem {
            return .unavailable
        } catch {
            plog("LibrarySnapshotSync: credential snapshot check failed — \(error.localizedDescription)")
            return .unavailable
        }
    }
}
