import Foundation
import PrimuseKit

#if !os(tvOS)
extension LibrarySnapshotSync {
    /// 采集一个音乐源要放进凭据包的那一项:密码、飞牛访问码、二级凭据、网关凭据、云盘令牌和 client 凭据。
    /// 没有可发的凭据时是 nil;某一项读不出来时返回失败,调用方停下,不把「读不到」当成「没有」发出去。
    static func credentialEntry(
        for source: MusicSource,
        allSources sources: [MusicSource]
    ) async -> Result<CredentialEntry?, AppleTVTransferFailure> {
        var entry = CredentialEntry(username: source.username)
        if source.type.requiresCredentials, source.authType != .none {
            switch KeychainService.passwordLookup(for: source.id) {
            case .found(let password):
                entry.password = password
            case .notFound:
                break
            case .temporarilyUnavailable(let status):
                plog("⏳ LibrarySnapshotSync: skip credential snapshot; Keychain temporarily unavailable source=\(source.id.prefix(8))… status=\(status)")
                return .failure(.credentialReadFailed(
                    sourceName: source.name,
                    component: PMString("send_to_tv_credential_password"),
                    status: status,
                    temporary: true
                ))
            case .failed(let status):
                plog("⛔ LibrarySnapshotSync: skip credential snapshot; Keychain read failed source=\(source.id.prefix(8))… status=\(status)")
                return .failure(.credentialReadFailed(
                    sourceName: source.name,
                    component: PMString("send_to_tv_credential_password"),
                    status: status,
                    temporary: false
                ))
            }
        }
        // Access codes protect both LAN and relay routes; legacy mode may project the LAN route.
        if source.type == .fnMusic {
            let account = FnMusicAPIProtocol.fnConnectAccessCodeAccount(sourceID: source.id)
            switch KeychainService.passwordLookup(for: account) {
            case .found(let accessCode):
                if !accessCode.isEmpty {
                    entry.extra[FnMusicAPIProtocol.fnConnectAccessCodeCredentialKey] = accessCode
                }
            case .notFound:
                break
            case .temporarilyUnavailable(let status):
                return .failure(.credentialReadFailed(
                    sourceName: source.name,
                    component: PMString("fnmusic_access_code"),
                    status: status,
                    temporary: true
                ))
            case .failed(let status):
                return .failure(.credentialReadFailed(
                    sourceName: source.name,
                    component: PMString("fnmusic_access_code"),
                    status: status,
                    temporary: false
                ))
            }
        }
        if let failure = Self.appendSecondaryCredentialExtras(for: source, to: &entry) { return .failure(failure) }
        if source.type != .fnMusic,
           let gatewayCredential = FnConnectGatewayCredentialStore.loadEffectiveCredential(
               for: source,
               allSources: sources
           ),
           let encodedGateway = gatewayCredential.encodedJSONString() {
            entry.extra[FnConnectGatewayProtocol.credentialExtraKey] = encodedGateway
        }
        let tokenManager = CloudTokenManager(sourceID: source.id)
        switch await tokenManager.lookupTokens() {
        case .found(let tokens):
            entry.token = tokens.accessToken
            entry.refreshToken = tokens.refreshToken
            if let tokenExtra = tokens.extra {
                entry.extra.merge(tokenExtra) { _, newValue in newValue }
            }
        case .notFound:
            break
        case .temporarilyUnavailable(let status):
            plog("⏳ LibrarySnapshotSync: skip credential snapshot; cloud tokens temporarily unavailable source=\(source.id.prefix(8))… status=\(status)")
            return .failure(.credentialReadFailed(
                sourceName: source.name,
                component: PMString("send_to_tv_credential_oauth_token"),
                status: status,
                temporary: true
            ))
        case .failed(let status):
            plog("⛔ LibrarySnapshotSync: skip credential snapshot; cloud token read failed source=\(source.id.prefix(8))… status=\(status)")
            return .failure(.credentialReadFailed(
                sourceName: source.name,
                component: PMString("send_to_tv_credential_oauth_token"),
                status: status,
                temporary: false
            ))
        }
        switch await tokenManager.lookupAppCredentials() {
        case .found(let creds):
            entry.clientID = creds.clientId
            entry.clientSecret = creds.clientSecret
        case .notFound:
            break
        case .temporarilyUnavailable(let status):
            plog("⏳ LibrarySnapshotSync: skip credential snapshot; cloud app credentials temporarily unavailable source=\(source.id.prefix(8))… status=\(status)")
            return .failure(.credentialReadFailed(
                sourceName: source.name,
                component: PMString("send_to_tv_credential_app_credentials"),
                status: status,
                temporary: true
            ))
        case .failed(let status):
            plog("⛔ LibrarySnapshotSync: skip credential snapshot; cloud app credential read failed source=\(source.id.prefix(8))… status=\(status)")
            return .failure(.credentialReadFailed(
                sourceName: source.name,
                component: PMString("send_to_tv_credential_app_credentials"),
                status: status,
                temporary: false
            ))
        }
        return .success(entry.isEmpty ? nil : entry)
    }
}
#endif
