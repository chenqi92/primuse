import Foundation
import PrimuseKit

/// 自定义请求头的钥匙串存取。它和密码放在同一个地方、走同一套规则:
/// 本机项 / iCloud 钥匙串由 `KeychainService` 按通道与「这台设备关了同步」决定,
/// 删除音乐源时一起删。名字和值合成一份 JSON 存在派生账号 `custom-headers.<id>` 下,
/// 不进 `MusicSource`(`sources.json` 与 CloudKit 载荷都不加密)。
enum SourceCustomHeaderCredentialStore {
    /// 钥匙串之外的另一个后端只给测试用:未签名的模拟器测试宿主没有钥匙串权限(-34018)。
    struct Backend: Sendable {
        var lookup: @Sendable (String) -> NetworkCredentialPolicy.LookupResult
        var save: @Sendable (String, String) -> Bool
        var delete: @Sendable (String) -> Bool

        static let keychain = Backend(
            lookup: { KeychainService.passwordLookup(for: $0) },
            save: { KeychainService.setPassword($1, for: $0) },
            delete: { KeychainService.deletePassword(for: $0) }
        )
    }

    nonisolated(unsafe) static var backend = Backend.keychain

    static func lookup(sourceID: String) -> NetworkCredentialPolicy.LookupResult {
        backend.lookup(SourceCustomHeaders.keychainAccount(sourceID: sourceID))
    }

    /// 读不到(钥匙串暂时不可用或失败)与"没有"必须分开:前者不能当成"用户没配过"。
    static func headers(sourceID: String) -> (headers: [SourceCustomHeader], readable: Bool) {
        switch lookup(sourceID: sourceID) {
        case .found(let json): return (SourceCustomHeaders.decode(json), true)
        case .notFound: return ([], true)
        case .temporarilyUnavailable, .failed: return ([], false)
        }
    }

    /// 空列表等于删除。
    @discardableResult
    static func save(_ headers: [SourceCustomHeader], sourceID: String) -> Bool {
        let account = SourceCustomHeaders.keychainAccount(sourceID: sourceID)
        guard let json = SourceCustomHeaders.encode(SourceCustomHeaders.normalized(headers)) else {
            return backend.delete(account)
        }
        return backend.save(account, json)
    }

    @discardableResult
    static func delete(sourceID: String) -> Bool {
        SourceCustomHeaderStore.shared.unregister(sourceID: sourceID)
        return backend.delete(SourceCustomHeaders.keychainAccount(sourceID: sourceID))
    }

    /// 构建连接器之前调用:把这个源当前的头登记进进程内注册表(没有就注销)。
    /// 钥匙串读不到时返回一个拒绝一切请求的连接器,和密码读不到时同一种处理 ——
    /// 否则请求会不带头发出去,表现成莫名其妙的 302 / 403。
    static func prepare(_ source: MusicSource) -> (any MusicSourceConnector)? {
        guard SourceCustomHeaders.isSupported(for: source.type) else { return nil }
        switch lookup(sourceID: source.id) {
        case .found(let json):
            SourceCustomHeaders.register(source: source, headers: SourceCustomHeaders.decode(json))
            return nil
        case .notFound:
            SourceCustomHeaderStore.shared.unregister(sourceID: source.id)
            return nil
        case .temporarilyUnavailable(let status):
            plog("⏳ Source '\(source.id)' custom headers temporarily unavailable status=\(status)")
            return CredentialUnavailableSourceConnector(
                sourceID: source.id,
                failure: .temporarilyUnavailable(status)
            )
        case .failed(let status):
            plog("⛔ Source '\(source.id)' custom headers read failed status=\(status)")
            return CredentialUnavailableSourceConnector(sourceID: source.id, failure: .failed(status))
        }
    }
}
