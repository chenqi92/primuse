import Foundation
import PrimuseKit
import Security

extension CloudTokenManager {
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
        guard CredentialKeychain.copy(query, &result) == errSecSuccess,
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
        let isDeviceOwnedToken = key == CloudCredentialStorageKeyPolicy.tokenKey(sourceID: sourceID)
            && CloudCredentialOwnership.ownsChain(sourceID: sourceID)
        if SourceCloudSyncOptOutRegistry.isOptedOut(account: sourceID)
            || isDeviceOwnedToken
            || isTransferredLocalItem(key: key) {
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
        false
        #else
        true
        #endif
    }
}
