#if os(tvOS)
import Foundation
import PrimuseKit

/// 电视播放网盘歌曲授权失败(解析器自己刷新过仍不行)后,拿什么凭据再试一次:
/// - 这台电视自己登录的那条链(`CloudCredentialOwnership`)被拒:先换成凭据包里共用的那条,
///   不发网络请求,并把这个源改回共用链;共用链也不行才报需要登录。
/// - 其它情况:从 iCloud 重拉一次凭据包,手机刚推了新的密码或令牌就能用上。
@MainActor
enum TVCloudCredentialRecovery {
    static func credentialForRetry(
        source: MusicSource,
        store: TVStore
    ) async -> SourceCredential {
        if CloudCredentialOwnership.ownsChain(sourceID: source.id) {
            let owned = TVCredentialStore.credential(for: source, bundle: store.credentialBundle)
            let shared = TVCredentialStore.credential(
                for: source, bundle: store.credentialBundle, ignoringDeviceChain: true
            )
            if CloudCredentialOwnershipPolicy.isDifferentChain(shared, from: owned) {
                CloudCredentialOwnership.setOwnsChain(false, sourceID: source.id)
                plog("🔄 TV play: device sign-in rejected; retrying with the synced credential source=\(source.id.prefix(8)) type=\(source.type.rawValue)")
                return shared
            }
        }
        if CloudSyncChannel.isEnabled(.credentials), let incoming = await LibrarySnapshotSync.shared.downloadCredentials() {
            let activeIDs = Set(store.sourcesStore.sources.filter { !$0.isDeleted }.map(\.id))
            let baseline = store.credentialBundle ?? TVCredentialStore.loadPairedBundle() ?? CredentialBundle()
            let merged = CredentialBundlePolicy.merging(current: baseline, incoming: incoming, activeSourceIDs: activeIDs)
            store.credentialBundle = merged
            _ = TVCredentialStore.savePairedBundle(merged)
        } else if store.credentialBundle == nil {
            store.credentialBundle = TVCredentialStore.loadPairedBundle()
        }
        let refreshed = TVCredentialStore.credential(for: source, bundle: store.credentialBundle)
        plog("🔄 TV play: synced credential pull source=\(source.id.prefix(8)) type=\(source.type.rawValue) hasToken=\(refreshed.token?.isEmpty == false) hasRefresh=\(refreshed.refreshToken?.isEmpty == false)")
        return refreshed
    }
}
#endif
