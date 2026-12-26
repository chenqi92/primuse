import Foundation
import PrimuseKit

actor SourceCredentialPurgeExecutor {
    static let shared = SourceCredentialPurgeExecutor()

    func purge(_ source: MusicSource, remainingSources: [MusicSource]) -> Bool {
        #if os(iOS) || os(macOS)
        let requiredStores = SourcePermanentDeletionPolicy.requiredCredentialStores(
            for: source.type,
            authType: source.authType
        )
        let passwordDeleted = !requiredStores.contains(.password)
            || KeychainService.deletePassword(for: source.id)
        let fnConnectAccessCodeDeleted = source.type != .fnMusic
            || KeychainService.deletePassword(for: FnMusicAPIProtocol.fnConnectAccessCodeAccount(sourceID: source.id))
        let customHeadersDeleted = !SourceCustomHeaders.isSupported(for: source.type)
            || SourceCustomHeaderCredentialStore.delete(sourceID: source.id)
        let fnConnectGatewayDeleted = FnConnectGatewayCredentialStore.deleteCredentialsOnPermanentDelete(
            source,
            remainingSources: remainingSources
        )
        let plexAccountTokenDeleted = source.type != .plex
            || KeychainService.deletePassword(
                for: PlexAccountAPI.accountTokenKeychainAccount(sourceID: source.id)
            )
        let cloudCredentialsDeleted = !requiredStores.contains(.cloudCredentials)
            || SourceCloudSyncOptOutRegistry.isOptedOut(account: source.id)
            || CloudTokenManager.deleteStoredCredentials(for: source.id)
        guard SourcePermanentDeletionPolicy.canRemoveTombstone(
            requiredStores: requiredStores,
            passwordDeleted: passwordDeleted,
            cloudCredentialsDeleted: cloudCredentialsDeleted
        ), fnConnectAccessCodeDeleted, fnConnectGatewayDeleted, plexAccountTokenDeleted,
          customHeadersDeleted else { return false }
        LocalBookmarkStore.remove(sourceID: source.id)
        CloudDirectoryNameStore.deleteAll(for: source.id)
        if source.type == .openList { OpenListSessionStore.deleteAll(sourceID: source.id) }
        #endif
        SourceLoginSessionStore.removePersistedSessions(forSourceID: source.id)
        Task { await SourceLoginSessionStore.shared.forgetSource(source.id) }
        return true
    }
}

extension SourcesStore {
    /// Live (non-deleted) sources for normal UI use, cached across repeated SwiftUI body evaluations.
    var sources: [MusicSource] {
        let all = allSources
        if let cachedLiveSources { return cachedLiveSources }
        let live = all.filter { !$0.isDeleted }
        cachedLiveSources = live
        return live
    }

    /// Enabled live source IDs, cached to avoid copying `[MusicSource]` in view body hot paths.
    var enabledSourceIDs: Set<String> {
        let all = allSources
        if let cachedEnabledSourceIDs { return cachedEnabledSourceIDs }
        var ids = Set<String>()
        ids.reserveCapacity(all.count)
        for source in all where !source.isDeleted && source.isEnabled {
            ids.insert(source.id)
        }
        cachedEnabledSourceIDs = ids
        return ids
    }

    static func sourceClock(_ source: MusicSource) -> Date {
        MusicSourceLifecyclePolicy.lifecycleClock(source)
    }

    /// 本机落盘用 ISO-8601 整秒, CloudKit 载荷带小数秒: 重启之后同一条记录的
    /// 时间戳就差那么一点。比较「是不是同一份」时把一秒以内的差别抹掉。
    static func isSameIgnoringSubsecondDates(_ lhs: MusicSource, _ rhs: MusicSource) -> Bool {
        func snapped(_ date: Date?, to reference: Date?) -> Date? {
            guard let date, let reference, abs(date.timeIntervalSince(reference)) < 1 else { return date }
            return reference
        }
        var normalized = lhs
        normalized.modifiedAt = snapped(lhs.modifiedAt, to: rhs.modifiedAt) ?? lhs.modifiedAt
        normalized.deletedAt = snapped(lhs.deletedAt, to: rhs.deletedAt)
        normalized.restoredAt = snapped(lhs.restoredAt, to: rhs.restoredAt)
        return normalized == rhs
    }
}
