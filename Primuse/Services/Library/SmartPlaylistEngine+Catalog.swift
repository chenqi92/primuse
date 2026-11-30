import Foundation
import PrimuseKit

extension SmartPlaylistEngine {
    static func resolveAIIdentities(_ identities: [SongIdentity], in library: MusicLibrary) -> [Song] {
        guard !identities.isEmpty else { return [] }
        if let host = library.catalogHost, host.pendingWrites.pendingCount > 0 {
            host.flushAuthoritativeWritesSync()
        }
        var byIndex: [Int: Song] = [:]
        var unresolvedIndices: [Int] = []
        for (idx, identity) in identities.enumerated() {
            if let exact = library.unobservedVisibleSong(id: identity.songID) {
                byIndex[idx] = exact
            } else {
                unresolvedIndices.append(idx)
            }
        }
        if !unresolvedIndices.isEmpty,
           let catalog = library.authoritativeCatalogLookup?.catalog
               ?? library.lookupOutsideTheModel?.catalog
               ?? library.catalogHost?.mirror.caughtUpCatalog {
            let unresolved = unresolvedIndices.map { identities[$0] }
            let wantedPaths = Set(unresolved.map(\.filePath).filter { !$0.isEmpty })
            let wantedTitles = Set(unresolved.map(\.title).filter { !$0.isEmpty })
            var pathCandidates: [String: [Song]] = [:]
            var titleCandidates: [String: [Song]] = [:]
            try? catalog.forEachSong(.visible) { _, song in
                if wantedPaths.contains(song.filePath) { pathCandidates[song.filePath, default: []].append(song) }
                if wantedTitles.contains(song.title) { titleCandidates[song.title, default: []].append(song) }
                return true
            }
            let localSources = library.deviceLocalSourceIDsProvider?() ?? []
            for idx in unresolvedIndices {
                let identity = identities[idx]
                if SongIdentityDeviceLocalPathMatch.isEligible(identity), !localSources.isEmpty {
                    let candidates = (pathCandidates[identity.filePath] ?? [])
                        .filter { localSources.contains($0.sourceID) }
                        .map { SongIdentityDeviceLocalPathMatch.Candidate(songID: $0.id, title: $0.title, duration: $0.duration) }
                    if let matchedID = SongIdentityDeviceLocalPathMatch.match(identity, among: candidates),
                       let song = library.unobservedVisibleSong(id: matchedID) {
                        byIndex[idx] = song
                        continue
                    }
                }
                if let account = identity.cloudAccountID, !identity.filePath.isEmpty,
                   let hit = (pathCandidates[identity.filePath] ?? []).first(where: {
                       library.sourceIdentityResolver?($0.sourceID) == account
                   }) {
                    byIndex[idx] = hit
                    continue
                }
                if !identity.title.isEmpty,
                   let hit = (titleCandidates[identity.title] ?? []).first(where: {
                       abs($0.duration - identity.duration) < 1.0
                           && (identity.artistName == nil || $0.artistName == identity.artistName)
                   }) {
                    byIndex[idx] = hit
                }
            }
        }
        var seen = Set<String>()
        return identities.indices.compactMap { idx in
            guard let song = byIndex[idx], seen.insert(song.id).inserted else { return nil }
            return song
        }
    }

    /// 规则编辑器的实时预览:在主线程外流式匹配曲库目录。
    static func preview(
        for smart: SmartPlaylist,
        in library: MusicLibrary,
        history: PlayHistoryStore
    ) async -> PreviewSummary {
        let plan = makeEvaluationPlan(for: smart, in: library, history: history)
        if smart.effectiveKind == .ai {
            let matched = resolveAIIdentities(smart.aiConfiguration?.selections.map(\.identity) ?? [], in: library)
            return PreviewSummary(
                count: matched.count,
                totalDuration: matched.reduce(0) { $0 + $1.duration },
                sourceCount: Set(matched.map(\.sourceID)).count,
                previewCovers: Array(matched.prefix(4))
            )
        }
        guard let host = library.catalogHost else { return .empty }
        let catalog: LibraryCatalog?
        if host.revisions.isReadable, let live = host.mirror.readableCatalog {
            catalog = live
        } else if let reader = await library.catalogReaderCaughtUp(), let live = host.mirror.readableCatalog {
            _ = reader
            catalog = live
        } else {
            let seq = host.pendingWrites.lastSequence
            if seq > 0 { _ = await host.pendingWrites.waitUntilAcknowledged(through: seq, timeout: .seconds(5)) }
            catalog = host.mirror.caughtUpCatalog ?? host.mirror.readableCatalog
        }
        guard let catalog else { return .empty }
        #if os(tvOS)
        let excludedSourceID: String? = nil
        #else
        let excludedSourceID = AppleMusicFeatureSettings.autoAddToSmartPlaylistsEnabled
            ? nil : AppleMusicLibraryIdentity.sourceID
        #endif
        do {
            return try await Task.detached(priority: .userInitiated) {
                var keys = try catalogMatchKeys(plan: plan, excludedSourceID: excludedSourceID) { body in
                    try catalog.forEachSong(.visible) { _, song in
                        try body(song)
                        return true
                    }
                }
                if plan.sortField == .random {
                    keys = Array(keys.shuffled().prefix(max(0, plan.limit ?? Int.max)))
                }
                let coverIDs = keys.prefix(4).map(\.id)
                let covers = try catalog.songs(ids: coverIDs, scope: .visible)
                let coverByID = Dictionary(covers.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                return PreviewSummary(
                    count: keys.count,
                    totalDuration: keys.reduce(0) { $0 + $1.duration },
                    sourceCount: Set(keys.map(\.sourceID)).count,
                    previewCovers: coverIDs.compactMap { coverByID[$0] }
                )
            }.value
        } catch {
            plog("🎯 SmartPlaylist preview catalog match failed (\(error))")
            return .empty
        }
    }
}
