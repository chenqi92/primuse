#if os(tvOS)
import Foundation
import os
import PrimuseKit

/// 电视端独立拉取与合并 CloudKit `credential-snapshot` 凭据包。
///
/// 手机端新增网盘源、重填 115 `refresh_token` 或后台轮换令牌时,音乐源记录走 `CKSyncEngine` 先到电视,
/// 令牌单独写进 `credential-snapshot`,不会改动 `library-snapshot`。这里按 `credential-snapshot`
/// 自己的 `recordChangeTag` 轻量核对并更新电视本机的凭据包副本。
enum TVCloudCredentialSyncSource {
    typealias Puller = @Sendable (_ installedChangeTag: String?) async -> LibrarySnapshotSync.CredentialSnapshotRefreshOutcome

    private static let overridePuller = OSAllocatedUnfairLock<Puller?>(initialState: nil)

    static func setTestPuller(_ puller: Puller?) {
        overridePuller.withLock { $0 = puller }
    }

    static func pull(installedChangeTag: String?) async -> LibrarySnapshotSync.CredentialSnapshotRefreshOutcome {
        if let custom = overridePuller.withLock({ $0 }) {
            return await custom(installedChangeTag)
        }
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else {
            return .unavailable
        }
        return await LibrarySnapshotSync.shared.downloadCredentialsIfChanged(
            installedChangeTag: installedChangeTag
        )
    }
}

extension TVStore {
    static let installedCredentialSnapshotTagKey = "tv.installedCredentialSnapshotTag"

    var activeCredentialSourceIDs: Set<String> {
        Set(sourcesStore.allSources.map(\.id))
    }

    func lookUpUsableCloudCredential(for source: MusicSource) -> Bool {
        let credential = TVCredentialStore.credential(for: source, bundle: credentialBundle)
        let builtIn = BuiltInCloudCredentials.credentials(for: source.type)
        return TVCloudCredentialUsabilityPolicy.isUsable(
            type: source.type,
            credential: credential,
            hasBuiltInClient: builtIn != nil,
            hasBuiltInSecret: builtIn?.clientSecret?.isEmpty == false
        )
    }

    func configureCloudRefresh(on registry: StreamResolverRegistry) async {
        await registry.setCloudCredentialRefreshHandler { [weak self] sourceID, refresh in
            await self?.persistRefreshedCloudCredential(sourceID: sourceID, refresh: refresh)
        }
        await registry.setCloudTokenRefreshProvider({ sourceID, rejected, synced in
            try await U115Source.sharedTokenRefresh(sourceID: sourceID, rejectedAccessToken: rejected, synced: synced)
        }, for: .pan115)
    }

    /// 核对并拉取云端更新过的凭据包。`force == true`(扫描或测试连接遇到缺凭据 / 旧令牌被拒)时
    /// 忽略已记住的 `changeTag` 直接拉一次最新记录。
    @discardableResult
    func refreshCloudCredentialsIfNeeded(force: Bool = false) async -> Bool {
        guard CloudSyncChannel.isEnabled(.credentials, defaults: defaults) else { return false }
        let hasLocalBundle = credentialBundle != nil || TVCredentialStore.loadPairedBundle() != nil
        let installedTag = (!force && hasLocalBundle)
            ? defaults.string(forKey: Self.installedCredentialSnapshotTagKey)
            : nil
        switch await TVCloudCredentialSyncSource.pull(installedChangeTag: installedTag) {
        case .unchanged, .unavailable:
            return false
        case .updated(let incoming, let changeTag):
            return applyIncomingCloudCredentialBundle(incoming, changeTag: changeTag)
        }
    }

    @discardableResult
    func applyIncomingCloudCredentialBundle(
        _ incoming: CredentialBundle,
        changeTag: String?
    ) -> Bool {
        let persisted = mergeCredentialBundle(incoming, persistAsPaired: false, persistCloudCopy: true)
        if persisted {
            cloudCredentialSourceIDs = Set(incoming.entries.keys)
            if let changeTag, !changeTag.isEmpty {
                defaults.set(changeTag, forKey: Self.installedCredentialSnapshotTagKey)
            }
        }
        return persisted
    }

    @discardableResult
    func mergeCredentialBundle(
        _ incoming: CredentialBundle,
        persistAsPaired: Bool,
        persistCloudCopy: Bool = false
    ) -> Bool {
        let hasSnapshot = sourcesStore.hasCompleteSnapshot
        let activeSourceIDs = hasSnapshot ? activeCredentialSourceIDs : Set(incoming.entries.keys)
        let previous = credentialBundle ?? TVCredentialStore.loadPairedBundle() ?? CredentialBundle()
        let provenanceKey = persistAsPaired ? "tv.credentialSources.paired" : "tv.credentialSources.cloud"
        let oldScope = Set(defaults.stringArray(forKey: provenanceKey) ?? [])
        var baseline = previous
        for sourceID in oldScope where incoming.entries[sourceID] == nil {
            baseline.entries.removeValue(forKey: sourceID)
        }
        baseline.relay = incoming.relay
        var persisted = true
        if persistAsPaired || persistCloudCopy {
            var stored = TVCredentialStore.loadPairedBundle() ?? CredentialBundle()
            for sourceID in oldScope where incoming.entries[sourceID] == nil {
                stored.entries.removeValue(forKey: sourceID)
            }
            stored.relay = incoming.relay
            let updatedStored = hasSnapshot
                ? CredentialBundlePolicy.merging(current: stored, incoming: incoming, activeSourceIDs: activeSourceIDs)
                : CredentialBundlePolicy.merging(
                    current: stored,
                    incoming: incoming,
                    activeSourceIDs: Set(stored.entries.keys).union(incoming.entries.keys)
                )
            persisted = TVCredentialStore.savePairedBundle(updatedStored)
        }
        guard persisted else { return false }
        let merged = hasSnapshot
            ? CredentialBundlePolicy.merging(current: baseline, incoming: incoming, activeSourceIDs: activeSourceIDs)
            : CredentialBundlePolicy.merging(
                current: baseline,
                incoming: incoming,
                activeSourceIDs: Set(baseline.entries.keys).union(incoming.entries.keys)
            )
        let didChange = merged != previous
        credentialBundle = merged
        defaults.set(Array(incoming.entries.keys), forKey: provenanceKey)
        scanner.invalidateFnMusicClients()
        var clearedFailure = false
        for sourceID in merged.entries.keys where previous.entries[sourceID] != merged.entries[sourceID] {
            if sourceAuthenticationFailures.remove(sourceID) != nil {
                clearedFailure = true
            }
            MetadataAssetStore.shared.revalidateArtwork(sourceID: sourceID)
            guard let source = sourcesStore.source(id: sourceID) else { continue }
            Task { await StreamResolverRegistry.shared.invalidateSession(for: source) }
        }
        if didChange || clearedFailure {
            sourcesRevision &+= 1
        }
        return persisted
    }
}
#endif
