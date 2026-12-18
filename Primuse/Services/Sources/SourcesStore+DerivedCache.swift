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
}
