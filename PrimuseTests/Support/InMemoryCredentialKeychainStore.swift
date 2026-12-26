import Foundation
import PrimuseKit
import Security
#if os(tvOS)
@testable import PrimuseTV
#else
@testable import Primuse
#endif

/// 测试用的内存钥匙串。和真机一样,同一个帐号可以有两条:只在这台设备上的本机项,和随 iCloud 钥匙串同步的那条。
/// 每写一次,记下的修改时间往后走一秒。
final class InMemoryCredentialKeychainStore: @unchecked Sendable {
    struct Key: Hashable {
        let service: String
        let account: String
        let synchronizable: Bool
    }

    struct Entry {
        var data: Data
        var marker: Data?
        var accessible: String?
        var modifiedAt: Date?
    }

    private let lock = NSLock()
    private var clock = Date(timeIntervalSinceReferenceDate: 800_000_000)
    var items: [Key: Entry] = [:]
    var failSynchronizableWrites = false
    /// 每次读都回这个错误:锁屏,或者钥匙串服务刚醒。
    var readFailure: OSStatus?
    /// 只有随 iCloud 同步的那条读不了。
    var synchronizableReadFailure: OSStatus?

    /// 直接放一条进去,当作早先写好的;时间照样往后走。
    func put(_ data: Data, for key: Key, marker: Data? = nil) {
        lock.lock(); defer { lock.unlock() }
        items[key] = Entry(data: data, marker: marker, modifiedAt: tick())
    }

    private func tick() -> Date {
        clock = clock.addingTimeInterval(1)
        return clock
    }

    func driver() -> CredentialKeychain.TestDriver {
        CredentialKeychain.TestDriver(
            copy: { [self] query, _ in
                lock.lock(); defer { lock.unlock() }
                guard let key = Self.key(query) else { return (errSecParam, nil) }
                if let failure = readFailure ?? (key.synchronizable ? synchronizableReadFailure : nil) { return (failure, nil) }
                guard let entry = items[key] else { return (errSecItemNotFound, nil) }
                guard query[kSecReturnAttributes as String] as? Bool == true else {
                    return (errSecSuccess, entry.data as NSData)
                }
                var attributes: [String: Any] = [
                    kSecAttrAccount as String: key.account,
                    kSecValueData as String: entry.data,
                ]
                if let marker = entry.marker { attributes[kSecAttrGeneric as String] = marker }
                if let accessible = entry.accessible { attributes[kSecAttrAccessible as String] = accessible }
                if let modifiedAt = entry.modifiedAt { attributes[kSecAttrModificationDate as String] = modifiedAt }
                return (errSecSuccess, attributes as NSDictionary)
            },
            add: { [self] query in
                lock.lock(); defer { lock.unlock() }
                guard let key = Self.key(query), let data = query[kSecValueData as String] as? Data else { return errSecParam }
                if key.synchronizable && failSynchronizableWrites { return errSecMissingEntitlement }
                guard items[key] == nil else { return errSecDuplicateItem }
                items[key] = Entry(
                    data: data,
                    marker: query[kSecAttrGeneric as String] as? Data,
                    accessible: query[kSecAttrAccessible as String] as? String,
                    modifiedAt: tick()
                )
                return errSecSuccess
            },
            update: { [self] query, values in
                lock.lock(); defer { lock.unlock() }
                guard let key = Self.key(query) else { return errSecParam }
                if key.synchronizable && failSynchronizableWrites { return errSecMissingEntitlement }
                guard var entry = items[key] else { return errSecItemNotFound }
                if let data = values[kSecValueData as String] as? Data { entry.data = data }
                if let marker = values[kSecAttrGeneric as String] as? Data { entry.marker = marker }
                if let accessible = values[kSecAttrAccessible as String] as? String { entry.accessible = accessible }
                entry.modifiedAt = tick()
                items[key] = entry
                return errSecSuccess
            },
            delete: { [self] query in
                lock.lock(); defer { lock.unlock() }
                guard let key = Self.key(query) else { return errSecParam }
                let deletesBoth = query[kSecAttrSynchronizable as String] as? String == kSecAttrSynchronizableAny as String
                let keys = deletesBoth
                    ? [false, true].map { Key(service: key.service, account: key.account, synchronizable: $0) }
                    : [key]
                let removed = keys.compactMap { items.removeValue(forKey: $0) }
                return removed.isEmpty ? errSecItemNotFound : errSecSuccess
            }
        )
    }

    private static func key(_ query: CredentialKeychain.Query) -> Key? {
        guard let service = query[kSecAttrService as String] as? String,
              let account = query[kSecAttrAccount as String] as? String else { return nil }
        return Key(
            service: service, account: account,
            synchronizable: (query[kSecAttrSynchronizable as String] as? Bool) ?? false
        )
    }
}

extension InMemoryCredentialKeychainStore {
    /// 一个网盘源的令牌那一条的键。
    static func tokenKey(_ sourceID: String, synchronizable: Bool) -> Key {
        Key(
            service: CloudTokenManager.serviceName,
            account: CloudCredentialStorageKeyPolicy.tokenKey(sourceID: sourceID),
            synchronizable: synchronizable
        )
    }

    func putTokens(_ tokens: CloudTokenManager.Tokens, sourceID: String, synchronizable: Bool, marker: Data? = nil) {
        guard let data = try? JSONEncoder().encode(tokens) else { return }
        put(data, for: Self.tokenKey(sourceID, synchronizable: synchronizable), marker: marker)
    }

    func tokens(_ sourceID: String, synchronizable: Bool) -> CloudTokenManager.Tokens? {
        items[Self.tokenKey(sourceID, synchronizable: synchronizable)]
            .flatMap { try? JSONDecoder().decode(CloudTokenManager.Tokens.self, from: $0.data) }
    }
}
