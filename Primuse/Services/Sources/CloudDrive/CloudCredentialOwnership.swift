import Foundation

/// 哪些云盘源用的是「这台设备自己登录的那一条令牌链」。只在 Apple TV 上有:在电视上新加、或在电视上重新登录的
/// 网盘源,拿到的令牌只属于这台电视——存在本机(非同步)钥匙串项里,对这个源优先于手机经凭据包同步来的那条,
/// 它自己刷新换来的新一对也不写进凭据包。这条链被服务端判定作废、改用同步来的那条时清掉标记。
/// 标记只记在这台设备上,不同步。iPhone、Mac 上永远是 false。
enum CloudCredentialOwnership {
    static let defaultsKey = "tv.cloudCredentialDeviceOwnedSourceIDs"
    private static let writeLock = NSLock()

    static func ownsChain(sourceID: String, defaults: UserDefaults = .standard) -> Bool {
        #if os(tvOS)
        return (defaults.stringArray(forKey: defaultsKey) ?? []).contains(sourceID)
        #else
        return false
        #endif
    }

    static func setOwnsChain(_ owns: Bool, sourceID: String, defaults: UserDefaults = .standard) {
        #if os(tvOS)
        writeLock.withLock {
            var ids = Set(defaults.stringArray(forKey: defaultsKey) ?? [])
            let changed = owns ? ids.insert(sourceID).inserted : ids.remove(sourceID) != nil
            guard changed else { return }
            defaults.set(ids.sorted(), forKey: defaultsKey)
        }
        #endif
    }
}
