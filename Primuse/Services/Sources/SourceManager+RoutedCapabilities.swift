import Foundation
import PrimuseKit

extension RoutedMusicSourceConnector: DestructiveDirectoryListingConfirmingConnector {
    func listFiles(
        at path: String,
        confirmingPreviouslyObservedPaths paths: Set<String>
    ) async throws -> [RemoteFileItem] {
        try await routing.withRead { connector in
            if let confirming = connector as? any DestructiveDirectoryListingConfirmingConnector {
                return try await confirming.listFiles(
                    at: path,
                    confirmingPreviouslyObservedPaths: paths
                )
            }
            return try await connector.listFiles(at: path)
        }
    }
}

extension SourceConnectionRouter {
    func invalidateMetadataWritebackCache(for path: String) async {
        var invalidatedObjects = Set<ObjectIdentifier>()
        for index in candidates.indices {
            if let resolved = resolvedConnectors[index] as? any EmbeddedMetadataWritebackAdapter {
                if !(type(of: resolved) is AnyClass) || invalidatedObjects.insert(ObjectIdentifier(resolved as AnyObject)).inserted {
                    await resolved.invalidateMetadataWritebackCache(for: path)
                }
            }
            if let direct = candidates[index].connector as? any EmbeddedMetadataWritebackAdapter {
                if !(type(of: direct) is AnyClass) || invalidatedObjects.insert(ObjectIdentifier(direct as AnyObject)).inserted {
                    await direct.invalidateMetadataWritebackCache(for: path)
                }
            }
        }
    }
}

extension RoutedConnectorProxy {
    func invalidateRoutedMetadataWritebackCaches(for paths: Set<String>) async {
        for path in paths {
            await routing.invalidateMetadataWritebackCache(for: path)
        }
    }
}

extension SourceManager {
    static func invalidateWritebackReadCaches(
        connector: (any MusicSourceConnector)?,
        paths: [String]
    ) async {
        let uniquePaths = Set(paths)
        guard !uniquePaths.isEmpty, let connector else { return }
        if let routed = connector as? any RoutedConnectorProxy {
            await routed.invalidateRoutedMetadataWritebackCaches(for: uniquePaths)
            return
        }
        guard let adapter = connector as? any EmbeddedMetadataWritebackAdapter else {
            return
        }
        for path in uniquePaths {
            await adapter.invalidateMetadataWritebackCache(for: path)
        }
    }

    struct CredentialScopeTransition: Sendable {
        let currentSources: [String: MusicSource]?
        let previousSources: [String: MusicSource]?

        nonisolated init(_ userInfo: [AnyHashable: Any]?) {
            self.currentSources = userInfo?["sources"] as? [String: MusicSource]
            self.previousSources = userInfo?["previousSources"] as? [String: MusicSource]
        }
    }

    static func stabilizedCredentialScopeFingerprints(
        _ rawFingerprints: [String: String]?,
        transition: CredentialScopeTransition,
        knownFingerprint: (String) -> String?
    ) -> [String: String]? {
        guard var adjusted = rawFingerprints,
              let currentSources = transition.currentSources,
              let previousSources = transition.previousSources else {
            return rawFingerprints
        }
        for (sourceID, current) in currentSources {
            guard let previous = previousSources[sourceID],
                  let known = knownFingerprint(sourceID),
                  MusicSourceScopeFingerprint.sharesCredentialScope(previous: previous, current: current),
                  MusicSourceSecurityRevision.credentialScopedFingerprint(for: previous) == known else {
                continue
            }
            adjusted[sourceID] = known
        }
        return adjusted
    }
}
