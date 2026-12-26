import Foundation
import PrimuseKit
import Security

extension CloudTokenManager {
    /// 普通网盘登录项的标记。局域网带来的登录用 `KeychainService.transferredSecretMarker`。
    static let ordinaryItemMarker = Data("primuse.cloud-token".utf8)

    /// Extracts the `sourceID` from `cloud_tokens_<id>` or `cloud_creds_<id>`.
    nonisolated static func sourceID(fromCloudKey account: String) -> String? {
        let tokenPrefix = CloudCredentialStorageKeyPolicy.tokenKey(sourceID: "")
        if account.hasPrefix(tokenPrefix) {
            return String(account.dropFirst(tokenPrefix.count))
        }
        let credsPrefix = CloudCredentialStorageKeyPolicy.appCredentialsKey(sourceID: "")
        if account.hasPrefix(credsPrefix) {
            return String(account.dropFirst(credsPrefix.count))
        }
        return nil
    }

    // MARK: - 两条钥匙串项里用哪一条

    /// 一个网盘登录在钥匙串里可能有两条:只在这台设备上的本机项,和随 iCloud 钥匙串同步的那条。
    struct StoredItem: Sendable {
        let data: Data
        let isSynchronizable: Bool
    }

    /// 读一个网盘登录(令牌,或用户自己的 client)。扫描在这里读,Apple TV 的播放解析(`TVCredentialStore`)
    /// 也在这里读,两边才不会各拿一对、把对方的刷新令牌用掉。
    ///
    /// - 这台电视自己登录的令牌、局域网从别的设备带来的登录:只看本机项。
    /// - 关了 iCloud 同步的源:先看本机项。关之前就在用的登录只在 iCloud 钥匙串里,本机没有就接着用那一份。
    /// - 其余的源,登录同步开着时以 iCloud 钥匙串为准,本机项比它新(写同步项没成功时留下的)才用本机项;
    ///   登录同步关着时先看本机项。
    nonisolated static func storedItem(key: String, sourceID: String) -> LookupResult<StoredItem> {
        guard supportsSynchronizableKeychainAttributes, !usesOnlyLocalItem(key: key, sourceID: sourceID) else {
            return storedItem(key: key, synchronizable: false)
        }
        guard !SourceCloudSyncOptOutRegistry.isOptedOut(account: sourceID),
              CloudSyncChannel.usesSynchronizableKeychain() else {
            let local = storedItem(key: key, synchronizable: false)
            guard case .notFound = local else { return local }
            return storedItem(key: key, synchronizable: true)
        }
        switch readKeychainRecord(key: key, synchronizable: true) {
        case .found(let synced):
            return newerLocalItem(key: key, than: synced)
                ?? .found(StoredItem(data: synced.data, isSynchronizable: true))
        case .notFound, .failed(errSecMissingEntitlement):
            return storedItem(key: key, synchronizable: false)
        case .temporarilyUnavailable(let status):
            // 本机项可能是清理没成功留下的旧刷新令牌,iCloud 那份只是暂时读不了时不能拿它顶上。
            return .temporarilyUnavailable(status)
        case .failed(let status):
            return .failed(status)
        }
    }

    private nonisolated static func storedItem(key: String, synchronizable: Bool) -> LookupResult<StoredItem> {
        switch readKeychainRecord(key: key, synchronizable: synchronizable) {
        case .found(let record): return .found(StoredItem(data: record.data, isSynchronizable: synchronizable))
        case .notFound: return .notFound
        case .temporarilyUnavailable(let status): return .temporarilyUnavailable(status)
        case .failed(let status): return .failed(status)
        }
    }

    /// 本机项确实比 iCloud 那份新才用它;没有本机项、分不出先后都还用 iCloud 那份。
    private nonisolated static func newerLocalItem(
        key: String,
        than synced: KeychainRecord
    ) -> LookupResult<StoredItem>? {
        #if os(macOS)
        guard MacCredentialKeychain.shared.localTokenIsNewer(account: key, than: synced.modifiedAt) else { return nil }
        #endif
        switch readKeychainRecord(key: key, synchronizable: false) {
        case .found(let local) where CloudCredentialVariantPolicy.shouldReplaceSynchronizableValue(
            localModifiedAt: local.modifiedAt,
            synchronizableModifiedAt: synced.modifiedAt
        ):
            return .found(StoredItem(data: local.data, isSynchronizable: false))
        #if os(macOS)
        // 已经知道本机项更新,只是这会儿读不出来。
        case .temporarilyUnavailable(let status):
            return .temporarilyUnavailable(status)
        case .failed(let status):
            return .failed(status)
        #endif
        default:
            return nil
        }
    }

    /// iCloud 钥匙串里那份(要是有)是另一个登录,读写都不碰它:这台电视自己登录的令牌,或局域网带来的登录。
    nonisolated static func usesOnlyLocalItem(key: String, sourceID: String) -> Bool {
        let isDeviceOwnedToken = key == CloudCredentialStorageKeyPolicy.tokenKey(sourceID: sourceID)
            && CloudCredentialOwnership.ownsChain(sourceID: sourceID)
        return isDeviceOwnedToken || isTransferredLocalItem(key: key)
    }

    /// 新的值只写进本机项。关了 iCloud 同步的源,在这台设备上重新登录得到的只留在本机;
    /// `renewing`(刷新换来的新一对)跟着原来那份走:还在用 iCloud 钥匙串里共用的登录,就写回那里,
    /// 只存在本机的话,别的设备手里的刷新令牌已经用掉,它们都得重新登录。
    nonisolated static func writesOnlyLocalItem(key: String, sourceID: String, renewing: Bool) -> Bool {
        if usesOnlyLocalItem(key: key, sourceID: sourceID) { return true }
        guard SourceCloudSyncOptOutRegistry.isOptedOut(account: sourceID) else { return false }
        guard renewing, case .found(let current) = storedItem(key: key, sourceID: sourceID) else { return true }
        return !current.isSynchronizable
    }

    /// True when the local non-synchronizable Keychain entry for `key` carries
    /// `KeychainService.transferredSecretMarker` (received via LAN pairing from
    /// another device/Apple ID). Token refreshes and legacy migration must keep
    /// these items local-only so they never leak into the receiving device's
    /// iCloud Keychain (`synchronizable: true`).
    nonisolated static func isTransferredLocalItem(key: String) -> Bool {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: key,
            kSecAttrService as String: serviceName,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        if supportsSynchronizableKeychainAttributes {
            query[kSecAttrSynchronizable as String] = kCFBooleanFalse as Any
        }
        var result: AnyObject?
        #if os(macOS)
        // 这个标记只写在数据保护钥匙串里。令牌每次读写都会问到这里,不能去翻旧登录钥匙串:
        // 那要在整个 app 共用的一把锁上排队。
        let status = MacCredentialKeychain.$modernMigration.withValue(true) { CredentialKeychain.copy(query, &result) }
        #else
        let status = CredentialKeychain.copy(query, &result)
        #endif
        guard status == errSecSuccess,
              let attrs = result as? [String: Any],
              let marker = attrs[kSecAttrGeneric as String] as? Data else {
            return false
        }
        return marker == KeychainService.transferredSecretMarker
    }

    /// True when a local non-synchronizable OAuth Keychain item is eligible for
    /// legacy iCloud Keychain migration. Respects per-source iCloud opt-out,
    /// LAN-transferred secret isolation, and device-owned token chains.
    nonisolated static func shouldMigrateLegacyItem(account: String) -> Bool {
        guard let sourceID = sourceID(fromCloudKey: account) else { return false }
        guard !SourceCloudSyncOptOutRegistry.isOptedOut(account: sourceID) else { return false }
        guard !isTransferredLocalItem(key: account) else { return false }
        if account == CloudCredentialStorageKeyPolicy.tokenKey(sourceID: sourceID),
           CloudCredentialOwnership.ownsChain(sourceID: sourceID) {
            return false
        }
        return true
    }

    @discardableResult
    nonisolated static func keychainDelete(key: String, sourceID: String) -> Bool {
        if SourceCloudSyncOptOutRegistry.isOptedOut(account: sourceID)
            || usesOnlyLocalItem(key: key, sourceID: sourceID) {
            let status = deleteKeychainItem(key: key, synchronizable: false)
            guard status == errSecSuccess || status == errSecItemNotFound else {
                plog("⚠️ Cloud credential local delete failed key=\(key.prefix(24))… status=\(status)")
                return false
            }
            return true
        }
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: key,
            kSecAttrService as String: Self.serviceName,
        ]
        if Self.supportsSynchronizableKeychainAttributes {
            query[kSecAttrSynchronizable as String] = kSecAttrSynchronizableAny
        }
        let status = CredentialKeychain.delete(query)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            plog("⚠️ Cloud credential delete failed key=\(key.prefix(24))… status=\(status)")
            return false
        }
        return true
    }

    @discardableResult
    nonisolated static func deleteKeychainItem(
        key: String,
        synchronizable: Bool
    ) -> OSStatus {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: key,
            kSecAttrService as String: serviceName,
        ]
        if supportsSynchronizableKeychainAttributes {
            query[kSecAttrSynchronizable as String] = synchronizable
                ? kCFBooleanTrue as Any
                : kCFBooleanFalse as Any
        }
        return CredentialKeychain.delete(query)
    }

    nonisolated static var supportsSynchronizableKeychainAttributes: Bool {
        #if targetEnvironment(simulator)
        #if DEBUG
        // 测试装上内存里的钥匙串时,按真机的两条项走。
        return CredentialKeychain.usesTestDriver
        #else
        return false
        #endif
        #else
        return true
        #endif
    }
}
