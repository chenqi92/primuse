import CloudKit
import Foundation
import PrimuseKit

extension LibrarySnapshotSync {
    struct DownloadedCredentialSnapshot: Sendable, Equatable {
        let bundle: CredentialBundle
        let changeTag: String?
        let modifiedAt: Date?
    }

    enum CredentialSnapshotRefreshOutcome: Sendable, Equatable {
        case unchanged
        case updated(bundle: CredentialBundle, changeTag: String?)
        case unavailable
    }

    private static func credentialRecordModifiedAt(_ record: CKRecord) -> Date? {
        (record["modifiedAt"] as? Date) ?? record.modificationDate
    }

    /// 拉取凭据包并带回 CloudKit 记录的 `recordChangeTag` 与修改时刻,供电视端记住已安装版本并与扫码直传时刻比对。
    func downloadCredentialSnapshot(notOlderThan lastLANInstallAt: Date? = nil) async -> DownloadedCredentialSnapshot? {
        guard let database else {
            plog("LibrarySnapshotSync: CloudKit unavailable in this build, skip credential download")
            return nil
        }
        do {
            let record = try await database.record(for: credRecordID)
            let modifiedAt = Self.credentialRecordModifiedAt(record)
            if TVCloudSnapshotInstallPolicy.credentialDisposition(
                cloudChangeTag: record.recordChangeTag,
                installedChangeTag: nil,
                cloudModifiedAt: modifiedAt,
                lastLANCredentialInstallAt: lastLANInstallAt
            ) == .olderThanLANTransfer {
                plog("LibrarySnapshotSync: skipped cloud credential snapshot older than LAN transfer")
                return nil
            }
            guard let data = record.encryptedValues["credentials"] as? Data,
                  let bundle = CredentialBundle.decode(data) else { return nil }
            plog("LibrarySnapshotSync: downloaded credentials (\(bundle.entries.count))")
            return DownloadedCredentialSnapshot(
                bundle: bundle,
                changeTag: record.recordChangeTag,
                modifiedAt: modifiedAt
            )
        } catch {
            plog("LibrarySnapshotSync: no credentials / download failed — \(error)")
            return nil
        }
    }

    /// 独立核对 `credential-snapshot` 有没有变:先只取记录头看 `recordChangeTag` 与 `modifiedAt`(未变或早于扫码直传时不传加密密文),
    /// 变了且比本机扫码直传更新时才下载解密。解决手机单独重登或轮换网盘 `refresh_token` 后 `library-snapshot`
    /// 未变、Apple TV 跳过凭据包下载的问题,同时防止 iCloud 满额时冻结在云端的旧凭据回盖扫码新凭据。
    func downloadCredentialsIfChanged(
        installedChangeTag: String?,
        notOlderThan lastLANInstallAt: Date? = nil
    ) async -> CredentialSnapshotRefreshOutcome {
        guard let database else { return .unavailable }
        do {
            if (installedChangeTag?.isEmpty == false) || lastLANInstallAt != nil {
                let desiredKeys = lastLANInstallAt == nil ? [] : ["modifiedAt"]
                let headers = try await database.records(for: [credRecordID], desiredKeys: desiredKeys)
                switch headers[credRecordID] {
                case .success(let header):
                    switch TVCloudSnapshotInstallPolicy.credentialDisposition(
                        cloudChangeTag: header.recordChangeTag,
                        installedChangeTag: installedChangeTag,
                        cloudModifiedAt: Self.credentialRecordModifiedAt(header),
                        lastLANCredentialInstallAt: lastLANInstallAt
                    ) {
                    case .alreadyInstalled, .olderThanLANTransfer:
                        return .unchanged
                    case .install:
                        break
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
            if TVCloudSnapshotInstallPolicy.credentialDisposition(
                cloudChangeTag: record.recordChangeTag,
                installedChangeTag: installedChangeTag,
                cloudModifiedAt: Self.credentialRecordModifiedAt(record),
                lastLANCredentialInstallAt: lastLANInstallAt
            ) != .install {
                return .unchanged
            }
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
