#if os(tvOS)
import Foundation
import PrimuseKit

/// 电视上网盘令牌的两条链(见 `CloudCredentialOwnership`):手机经凭据包同步来的共用链,和在这台电视上
/// 登录得到的自有链。`CloudTokenManager`(扫描、115 播放)刷新令牌之后往哪儿回写、被拒之后去哪儿拿同步来的
/// 那一对,都经这里按归属决定。
extension TVStore {
    func installCloudTokenSyncHooks() {
        CloudTokenSyncHooks.install(.init(
            syncedTokens: { [weak self] sourceID in
                await self?.resolveSyncedCloudTokens(for: sourceID)
            },
            syncedTokensAdopted: { sourceID in
                guard CloudCredentialOwnership.ownsChain(sourceID: sourceID) else { return }
                CloudCredentialOwnership.setOwnsChain(false, sourceID: sourceID)
                plog("☁️ TV device sign-in rejected; source uses the synced credential again source=\(sourceID.prefix(8))…")
            },
            refreshedTokensPersisted: { [weak self] sourceID, tokens in
                await self?.connectorRefreshedCloudTokens(sourceID: sourceID, tokens: tokens)
            }
        ))
    }

    /// 本机凭据包副本里这个源的那一对(不发网络请求)。
    func syncedCloudTokens(for sourceID: String) -> CloudTokenManager.SyncedTokens? {
        guard let entry = (credentialBundle ?? TVCredentialStore.loadPairedBundle())?.entries[sourceID],
              entry.refreshToken?.isEmpty == false || entry.token?.isEmpty == false else { return nil }
        return CloudTokenManager.SyncedTokens(accessToken: entry.token, refreshToken: entry.refreshToken)
    }

    /// 扫描或连接器刷新被拒时取同步来的那一对:自有链被拒先看本机已有的共用包副本;
    /// 共用链被拒(例如手机刚轮换了 115 `refresh_token`)或本机还没有时,先向 CloudKit 重拉一次最新凭据包。
    func resolveSyncedCloudTokens(for sourceID: String) async -> CloudTokenManager.SyncedTokens? {
        if CloudCredentialOwnership.ownsChain(sourceID: sourceID),
           let cached = syncedCloudTokens(for: sourceID) {
            return cached
        }
        _ = await refreshCloudCredentialsIfNeeded(force: true)
        return syncedCloudTokens(for: sourceID)
    }

    /// 「重新登录」成功之后:清掉这个源的授权失败标记,作废解析器里的旧会话,源页跟着刷新。
    /// Google Drive 的访问方式变了才改源里那一项(那一步照常回传音乐源快照)。
    func didSignInAgainOnThisTV(sourceID: String, googleDriveAccessMode: GoogleDrivePickerPolicy.AccessMode?) {
        sourceAuthenticationFailures.remove(sourceID)
        if let googleDriveAccessMode, var source = sourcesStore.source(id: sourceID),
           source.googleDriveAccessMode != googleDriveAccessMode {
            source.googleDriveAccessMode = googleDriveAccessMode
            _ = updateSource(source, password: nil)
        }
        if let source = sourcesStore.source(id: sourceID) {
            plog("☁️ TV signed in again type=\(source.type.rawValue) source=\(sourceID.prefix(8))… owned=\(CloudCredentialOwnership.ownsChain(sourceID: sourceID))")
            Task { await StreamResolverRegistry.shared.invalidateSession(for: source) }
        }
        sourcesRevision &+= 1
    }

    /// 连接器刷新出的新一对已经在钥匙串里:共用链再把凭据包副本和 iCloud 凭据包跟上;自有链到此为止。
    func connectorRefreshedCloudTokens(sourceID: String, tokens: CloudTokenManager.Tokens) {
        guard !CloudCredentialOwnership.ownsChain(sourceID: sourceID) else { return }
        recordSharedCloudRefresh(
            sourceID: sourceID,
            credential: SourceCredential(
                token: tokens.accessToken,
                refreshToken: tokens.refreshToken,
                extra: tokens.extra ?? [:]
            )
        )
    }
}
#endif
