import Foundation
import PrimuseKit

extension RoutedMusicSourceConnector: DestructiveDirectoryListingConfirmingConnector {
    var requiresDestructiveDirectoryListingConfirmation: Bool {
        routing.candidates.contains {
            ($0.connector as? any DestructiveDirectoryListingConfirmingConnector)?
                .requiresDestructiveDirectoryListingConfirmation == true
        }
    }

    func listFiles(
        at path: String,
        confirmingPreviouslyObservedPaths paths: Set<String>
    ) async throws -> [RemoteFileItem] {
        try await routing.withRead { connector in
            if let confirming = connector as? any DestructiveDirectoryListingConfirmingConnector,
               confirming.requiresDestructiveDirectoryListingConfirmation {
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

    /// 一次源编辑前后的那几行,随 `.primuseSourcesDidChange` 带来。
    struct SourceRowTransition: Sendable {
        let current: [String: MusicSource]
        let previous: [String: MusicSource]

        nonisolated init(_ userInfo: [AnyHashable: Any]?) {
            current = userInfo?["sources"] as? [String: MusicSource] ?? [:]
            previous = userInfo?["previousSources"] as? [String: MusicSource] ?? [:]
        }
    }

    /// 多地址的 WebDAV 源改了地址,只要还有一条地址的目录没动,歌就还是那一份。账号作用域却按排在最前的
    /// 那条地址的目录算,给公网源加一条目录不同的内网地址,值就跟着变:把记着的旧值换成现在这一行的,
    /// 后面的核对才认得出「只换了线路」,不把整源已下载的音频隔离掉、全部重下。
    /// 密码也改了时旧值对不上(凭据版本已经不同),照旧按换了账号处理。
    func carryCredentialScopes(across transition: SourceRowTransition) {
        var movesDurableRecord = false
        for (sourceID, source) in transition.current {
            guard let previous = transition.previous[sourceID],
                  MusicSourceScopeFingerprint.sharesCredentialScope(previous: previous, current: source) else {
                continue
            }
            let before = MusicSourceSecurityRevision.credentialScopedFingerprint(for: previous)
            let after = MusicSourceSecurityRevision.credentialScopedFingerprint(for: source)
            guard before != after else { continue }
            if knownCredentialScopeFingerprints[sourceID] == before {
                knownCredentialScopeFingerprints[sourceID] = after
            }
            if recordedAudioCacheCredentialScopeSignatures[sourceID] == before {
                recordedAudioCacheCredentialScopeSignatures[sourceID] = after
                movesDurableRecord = true
            }
        }
        if movesDurableRecord { persistAudioCacheScopeSignatures() }
    }
}
