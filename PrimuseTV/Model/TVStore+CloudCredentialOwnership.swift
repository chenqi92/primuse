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
                await self?.syncedCloudTokens(for: sourceID)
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

    /// 本机凭据包副本里这个源的那一对(不发网络请求;播放失败时另有重拉 iCloud 凭据包的那一步)。
    func syncedCloudTokens(for sourceID: String) -> CloudTokenManager.SyncedTokens? {
        guard let entry = (credentialBundle ?? TVCredentialStore.loadPairedBundle())?.entries[sourceID],
              entry.refreshToken?.isEmpty == false || entry.token?.isEmpty == false else { return nil }
        return CloudTokenManager.SyncedTokens(accessToken: entry.token, refreshToken: entry.refreshToken)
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
