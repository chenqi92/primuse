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

    /// 闭包不直接当锁的状态(见 `LibraryCatalogWalks.Pause`)。
    private struct PullerSlot: Sendable { var pull: Puller? }
    private static let overridePuller = OSAllocatedUnfairLock(initialState: PullerSlot())

    static func setTestPuller(_ puller: Puller?) {
        overridePuller.withLock { $0.pull = puller }
    }

    static func pull(
        installedChangeTag: String?,
        notOlderThan lastLANInstallAt: Date? = nil
    ) async -> LibrarySnapshotSync.CredentialSnapshotRefreshOutcome {
        if let custom = overridePuller.withLock({ $0 }).pull {
            return await custom(installedChangeTag)
        }
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else {
            return .unavailable
        }
        return await LibrarySnapshotSync.shared.downloadCredentialsIfChanged(
            installedChangeTag: installedChangeTag,
            notOlderThan: lastLANInstallAt
        )
    }
}

extension TVStore {
    /// 这个源在这台 Apple TV 上是否经 iCloud 同步。
    func sourceSyncsViaICloud(_ id: String) -> Bool {
        sourcesStore.syncsViaICloud(id)
    }

    static let installedCredentialSnapshotTagKey = "tv.installedCredentialSnapshotTag"
    static let lastLANCredentialInstallKey = "tv.lastLANCredentialInstallAt"
    static let credentialRelayProvenanceKey = "tv.credentialRelay.source"

    /// Only blocks older cloud credentials while this TV actually holds a local
    /// credential bundle (preventing a stale UserDefaults timestamp from locking
    /// out cloud recovery after a tvOS Caches/Keychain wipe).
    var lastLANCredentialInstallAt: Date? {
        guard credentialBundle != nil || TVCredentialStore.loadPairedBundle() != nil else { return nil }
        return defaults.object(forKey: Self.lastLANCredentialInstallKey) as? Date
    }

    private func resolvedRelay(
        current: RelayEndpoint?,
        incoming: RelayEndpoint?,
        fromCloud: Bool
    ) -> RelayEndpoint? {
        if let incoming { return incoming }
        let incomingSource = fromCloud ? "cloud" : "paired"
        let currentSource = defaults.string(forKey: Self.credentialRelayProvenanceKey)
        if currentSource == nil || currentSource == incomingSource {
            return nil
        }
        // Preserve a LAN-paired iPhone relay when a cloud snapshot from Mac arrives with relay == nil.
        return current
    }

    private func recordRelayProvenance(incomingRelay: RelayEndpoint?, fromCloud: Bool) {
        let source = fromCloud ? "cloud" : "paired"
        if incomingRelay != nil {
            defaults.set(source, forKey: Self.credentialRelayProvenanceKey)
        } else if defaults.string(forKey: Self.credentialRelayProvenanceKey) == source {
            defaults.removeObject(forKey: Self.credentialRelayProvenanceKey)
        }
    }

    struct StagedCredentials {
        let reference: Data
        let bundle: CredentialBundle
    }

    /// 把收到的凭据并进现有凭据包,先写进一条独立的钥匙串项;只有事务落盘了它的引用才生效。
    func stageIncomingCredentials(_ incoming: CredentialBundle, fromCloud: Bool) -> StagedCredentials? {
        let key = fromCloud ? "tv.credentialSources.cloud" : "tv.credentialSources.paired"
        let oldScope = Set(defaults.stringArray(forKey: key) ?? [])
        var baseline = credentialBundle ?? TVCredentialStore.loadPairedBundle() ?? CredentialBundle()
        for id in oldScope where incoming.entries[id] == nil { baseline.entries.removeValue(forKey: id) }
        baseline.relay = resolvedRelay(current: baseline.relay, incoming: incoming.relay, fromCloud: fromCloud)
        for (id, entry) in incoming.entries { baseline.entries[id] = entry }
        guard let reference = TVCredentialStore.stagePairedBundle(baseline) else { return nil }
        return StagedCredentials(reference: reference, bundle: baseline)
    }

    func commitStagedCredentials(
        _ staged: StagedCredentials,
        incoming: CredentialBundle,
        previousReference: Data?,
        fromCloud: Bool
    ) {
        let previous = credentialBundle ?? TVCredentialStore.loadPairedBundle() ?? CredentialBundle()
        TVCredentialStore.persistActivePairedBundleReference(staged.reference)
        if let previousReference {
            TVCredentialStore.discardInactiveStagedBundle(reference: previousReference)
        }
        credentialBundle = staged.bundle
        recordRelayProvenance(incomingRelay: incoming.relay, fromCloud: fromCloud)
        defaults.set(
            Array(incoming.entries.keys),
            forKey: fromCloud ? "tv.credentialSources.cloud" : "tv.credentialSources.paired"
        )
        if fromCloud {
            cloudCredentialSourceIDs = Set(incoming.entries.keys)
        } else {
            defaults.set(Date(), forKey: Self.lastLANCredentialInstallKey)
        }
        reconcileInstalledCredentials(
            previous: previous,
            current: staged.bundle,
            incoming: incoming,
            fromCloud: fromCloud
        )
    }

    /// 凭据包落地(扫码直传或云端同步)后对齐本机钥匙串与播放会话:
    /// - 扫码直传是用户显式把手机上的源登录推给电视,释放该源的旧自有链归属并更新本机非同步 OAuth 钥匙串项
    ///   (绝不写成 synchronizable 泄露进另一 Apple ID);
    /// - 云端凭据包在不属于电视自有链时同样跟上钥匙串,避免 `CloudTokenManager` 继续读出过期旧令牌;
    /// - 清掉已变更源的失败标记并作废解析器缓存会话。
    func reconcileInstalledCredentials(
        previous: CredentialBundle,
        current: CredentialBundle,
        incoming: CredentialBundle,
        fromCloud: Bool
    ) {
        scanner.invalidateFnMusicClients()
        for (sourceID, entry) in incoming.entries {
            let changed = !fromCloud || previous.entries[sourceID] != current.entries[sourceID]
            if !fromCloud, CloudCredentialOwnership.ownsChain(sourceID: sourceID) {
                CloudCredentialOwnership.setOwnsChain(false, sourceID: sourceID)
            }
            let source = sourcesStore.source(id: sourceID)
            let isOAuthSource = source?.type.requiresOAuth
                ?? (entry.refreshToken?.isEmpty == false || entry.clientID?.isEmpty == false)
            if changed, isOAuthSource, !CloudCredentialOwnership.ownsChain(sourceID: sourceID) {
                let useSynchronizable = fromCloud
                    && CloudSyncChannel.usesSynchronizableKeychain(defaults: defaults)
                    && !SourceCloudSyncOptOutRegistry.isOptedOut(account: sourceID)
                TVCredentialStore.syncIncomingOAuthCredential(
                    sourceID: sourceID,
                    sourceType: source?.type,
                    entry: entry,
                    synchronizable: useSynchronizable,
                    transferred: !fromCloud
                )
            }
            guard changed else { continue }
            _ = sourceAuthenticationFailures.remove(sourceID)
            MetadataAssetStore.shared.revalidateArtwork(sourceID: sourceID)
            if let source {
                Task { await StreamResolverRegistry.shared.invalidateSession(for: source) }
            }
        }
    }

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
        // OpenList 的播放与列目录共用本机存的登录令牌和文件夹密码(`OpenListSessionStore`),不各登各的。
        await registry.register(OpenListStreamResolver(hooks: { OpenListSessionStore.hooks(sourceID: $0.id, username: $0.username ?? "") }), for: [.openList])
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
        switch await TVCloudCredentialSyncSource.pull(
            installedChangeTag: installedTag,
            notOlderThan: lastLANCredentialInstallAt
        ) {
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
        let fromCloud = !persistAsPaired
        let provenanceKey = persistAsPaired ? "tv.credentialSources.paired" : "tv.credentialSources.cloud"
        let oldScope = Set(defaults.stringArray(forKey: provenanceKey) ?? [])
        var baseline = previous
        for sourceID in oldScope where incoming.entries[sourceID] == nil {
            baseline.entries.removeValue(forKey: sourceID)
        }
        baseline.relay = resolvedRelay(current: baseline.relay, incoming: incoming.relay, fromCloud: fromCloud)
        var persisted = true
        if persistAsPaired || persistCloudCopy {
            var stored = TVCredentialStore.loadPairedBundle() ?? CredentialBundle()
            for sourceID in oldScope where incoming.entries[sourceID] == nil {
                stored.entries.removeValue(forKey: sourceID)
            }
            stored.relay = resolvedRelay(current: stored.relay, incoming: incoming.relay, fromCloud: fromCloud)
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
        recordRelayProvenance(incomingRelay: incoming.relay, fromCloud: fromCloud)
        defaults.set(Array(incoming.entries.keys), forKey: provenanceKey)
        scanner.invalidateFnMusicClients()
        var clearedFailure = false
        for (sourceID, entry) in merged.entries where previous.entries[sourceID] != entry {
            let source = sourcesStore.source(id: sourceID)
            let isOAuthSource = source?.type.requiresOAuth
                ?? (entry.refreshToken?.isEmpty == false || entry.clientID?.isEmpty == false)
            if isOAuthSource, !CloudCredentialOwnership.ownsChain(sourceID: sourceID) {
                let useSynchronizable = fromCloud
                    && CloudSyncChannel.usesSynchronizableKeychain(defaults: defaults)
                    && !SourceCloudSyncOptOutRegistry.isOptedOut(account: sourceID)
                TVCredentialStore.syncIncomingOAuthCredential(
                    sourceID: sourceID,
                    sourceType: source?.type,
                    entry: entry,
                    synchronizable: useSynchronizable,
                    transferred: !fromCloud
                )
            }
            if sourceAuthenticationFailures.remove(sourceID) != nil {
                clearedFailure = true
            }
            MetadataAssetStore.shared.revalidateArtwork(sourceID: sourceID)
            guard let source else { continue }
            Task { await StreamResolverRegistry.shared.invalidateSession(for: source) }
        }
        if didChange || clearedFailure {
            sourcesRevision &+= 1
        }
        return persisted
    }
}
#endif
