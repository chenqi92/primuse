import Foundation
import PrimuseKit

/// 没填完的添加 / 编辑音乐源表单。普通字段进 UserDefaults; 密码、私钥、
/// FN Connect 访问码只进不同步的本机钥匙串, 表单关掉或草稿过期就一起删掉。
@MainActor
enum AddSourceDraftStore {
    private static let recordKey = "primuse.addSourceDraft.v1"
    private static let passwordItem = "primuse.addSourceDraft.password"
    private static let sshKeyItem = "primuse.addSourceDraft.sshKey"
    private static let accessCodeItem = "primuse.addSourceDraft.fnAccessCode"
    private static let gatewayPasswordItem = "primuse.addSourceDraft.fnGatewayPassword"
    private static let gatewayAccessCodeItem = "primuse.addSourceDraft.fnGatewayAccessCode"

    /// 先写记录再写密钥, 清除时反过来: 有密钥就一定有记录, 清除只看记录在不在,
    /// 不用每次关表单都去敲三次钥匙串。
    static func save(_ draft: AddSourceDraft, secrets: AddSourceDraftSecrets, now: Date = Date()) {
        guard let data = AddSourceDraftPolicy.encode(draft, savedAt: now) else { return }
        UserDefaults.standard.set(data, forKey: recordKey)
        storeSecret(secrets.password, item: passwordItem)
        storeSecret(secrets.sshKey, item: sshKeyItem)
        storeSecret(secrets.fnConnectAccessCode, item: accessCodeItem)
        storeSecret(secrets.fnConnectGatewayPassword, item: gatewayPasswordItem)
        storeSecret(secrets.fnConnectGatewayAccessCode, item: gatewayAccessCodeItem)
    }

    /// 还值得接着填的那份; 过期或读不出来的当场连密钥一起删掉。
    static func restorable(now: Date = Date()) -> AddSourceDraftRestoration.Pending? {
        guard let data = UserDefaults.standard.data(forKey: recordKey) else { return nil }
        guard let draft = AddSourceDraftPolicy.restorableDraft(from: data, now: now),
              MusicSourceType(rawValue: draft.sourceType) != nil else {
            clear()
            return nil
        }
        return AddSourceDraftRestoration.Pending(
            draft: draft,
            secrets: AddSourceDraftSecrets(
                password: readSecret(passwordItem),
                sshKey: readSecret(sshKeyItem),
                fnConnectAccessCode: readSecret(accessCodeItem),
                fnConnectGatewayPassword: readSecret(gatewayPasswordItem),
                fnConnectGatewayAccessCode: readSecret(gatewayAccessCodeItem)
            )
        )
    }

    static func clear() {
        guard UserDefaults.standard.object(forKey: recordKey) != nil else { return }
        for item in [passwordItem, sshKeyItem, accessCodeItem, gatewayPasswordItem, gatewayAccessCodeItem] {
            _ = KeychainService.deletePassword(for: item)
        }
        UserDefaults.standard.removeObject(forKey: recordKey)
    }

    private static func storeSecret(_ value: String, item: String) {
        if value.isEmpty {
            _ = KeychainService.deletePassword(for: item)
        } else {
            KeychainService.setLocalOnlyPassword(value, for: item)
        }
    }

    private static func readSecret(_ item: String) -> String {
        if case .found(let value) = KeychainService.localOnlyPasswordLookup(for: item) {
            return value
        }
        return ""
    }
}
