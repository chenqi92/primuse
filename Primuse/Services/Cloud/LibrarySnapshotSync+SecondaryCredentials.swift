import Foundation
import PrimuseKit

#if !os(tvOS)
extension LibrarySnapshotSync {
    /// 凭据包里除密码以外的附属秘密。返回非 nil 表示这一项读不出来、这次发送要停下
    /// (和密码读不出来同一种处理:不把"读不到"当成"没有"发给对端)。
    static func appendSecondaryCredentialExtras(
        for source: MusicSource,
        to entry: inout CredentialEntry
    ) -> AppleTVTransferFailure? {
        // Plex 账号 token 只用来让电视在服务器换地址后也能重查线路；读不到就不带，不挡这次发送。
        if source.type == .plex, source.plexServerIdentifier != nil,
           case let .found(accountToken) = KeychainService.passwordLookup(
               for: PlexAccountAPI.accountTokenKeychainAccount(sourceID: source.id)
           ),
           !accountToken.isEmpty {
            entry.extra[PlexAccountAPI.accountTokenCredentialKey] = accountToken
        }
        // 自定义请求头是凭据:和密码一起端到端加密传给 iCloud 与 Apple TV 配对。
        // 它决定服务器认不认请求,所以读不到时不能当成"没配过"悄悄发出去。
        guard SourceCustomHeaders.isSupported(for: source.type) else { return nil }
        switch SourceCustomHeaderCredentialStore.lookup(sourceID: source.id) {
        case .found(let json):
            if !SourceCustomHeaders.decode(json).isEmpty {
                entry.extra[SourceCustomHeaders.credentialExtraKey] = json
            }
            return nil
        case .notFound:
            return nil
        case .temporarilyUnavailable(let status):
            return .credentialReadFailed(
                sourceName: source.name,
                component: PMString("send_to_tv_credential_custom_headers"),
                status: status,
                temporary: true
            )
        case .failed(let status):
            return .credentialReadFailed(
                sourceName: source.name,
                component: PMString("send_to_tv_credential_custom_headers"),
                status: status,
                temporary: false
            )
        }
    }
}
#endif
