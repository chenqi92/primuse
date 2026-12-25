import Foundation
import PrimuseKit

enum DeviceLocalMountPathSafety {
    private static let volumesPrefix = "/Volumes/"

    /// Returns `true` when `path` targets an external `/Volumes/<MountName>` root
    /// that is not currently present in `mountedVolumePaths`, allowing `@MainActor`
    /// fallback probes to skip synchronous disk/automounter `stat` stalls.
    static func isUnmountedExternalVolumePath(
        _ path: String,
        mountedVolumePaths: Set<String>
    ) -> Bool {
        let standardized = (path as NSString).standardizingPath
        guard standardized.hasPrefix(volumesPrefix) else { return false }
        let remainder = standardized.dropFirst(volumesPrefix.count)
        guard let mountComponent = remainder.split(separator: "/", maxSplits: 1).first,
              !mountComponent.isEmpty else {
            return true
        }
        let volumeRoot = volumesPrefix + mountComponent
        return !mountedVolumePaths.contains(volumeRoot)
    }

    static func currentMountedVolumePaths(fileManager: FileManager = .default) -> Set<String> {
        #if os(macOS)
        let urls = fileManager.mountedVolumeURLs(
            includingResourceValuesForKeys: nil,
            options: []
        ) ?? []
        return Set(urls.map { ($0.path as NSString).standardizingPath })
        #else
        return []
        #endif
    }
}

extension MusicLibrary {
    func prepareIncomingSongsWithDeviceLocalProbe(_ incoming: [Song]) async -> PreparedIncomingSongs {
        let configuration = artistNameConfiguration
        let catalogs = automaticArtistArtworkCatalogsBySource
        let revision = automaticArtistArtworkCatalogRevision
        let tombstonesRev = deletedSongIdentitiesRevision
        let tombstonedCandidates = tombstonedIncomingCandidatesForOffMainProbe(incoming)
        let offMainProbe = offMainDeviceLocalFilePresenceProbe
        let syncFallbackProbe = offMainProbe == nil ? deviceLocalFilePresenceProbe : nil

        let (derived, precomputedPresentIDs) = await Task.detached(priority: .utility) {
            let memo = DerivedIDMemo()
            var artworkMemo = AutomaticArtistArtworkMemo()
            var derived: [Song] = []
            derived.reserveCapacity(incoming.count)
            for var song in incoming {
                Self.fillDerivedIDs(&song, configuration: configuration, memo: memo)
                Self.applyAutomaticArtistArtwork(
                    to: &song,
                    catalogsBySource: catalogs,
                    artistNameConfiguration: configuration,
                    memo: &artworkMemo
                )
                derived.append(song)
            }
            let presentIDs: Set<String>?
            if tombstonedCandidates.isEmpty {
                presentIDs = []
            } else if let offMainProbe {
                presentIDs = await offMainProbe(tombstonedCandidates)
            } else {
                presentIDs = nil
            }
            return (derived, presentIDs)
        }.value

        let resolvedPresentIDs: Set<String>?
        if let precomputedPresentIDs {
            resolvedPresentIDs = precomputedPresentIDs
        } else if !tombstonedCandidates.isEmpty, let syncFallbackProbe {
            resolvedPresentIDs = syncFallbackProbe(tombstonedCandidates)
        } else {
            resolvedPresentIDs = []
        }

        return PreparedIncomingSongs(
            original: incoming,
            derived: derived,
            artistNameConfiguration: configuration,
            automaticArtworkCatalogRevision: revision,
            precomputedDeviceLocalPresentSongIDs: resolvedPresentIDs,
            precomputedTombstonesRevision: tombstonesRev
        )
    }

    private func tombstonedIncomingCandidatesForOffMainProbe(_ incoming: [Song]) -> [Song] {
        let tombstones = deletedSongIdentities
        guard !tombstones.isEmpty,
              offMainDeviceLocalFilePresenceProbe != nil || deviceLocalFilePresenceProbe != nil else {
            return []
        }
        let exclusions = deviceLocalExcludedSongIdentities
        var prefixes: [String: String] = [:]
        for sourceID in Set(incoming.map(\.sourceID)) {
            prefixes[sourceID] = sourceIdentityResolver?(sourceID)
        }
        var seenSongIDs = Set<String>()
        var candidates: [Song] = []
        for song in incoming {
            if case .blockedByTombstone = LibrarySongAdmissionPolicy.verdict(
                for: song,
                prefix: prefixes[song.sourceID],
                tombstones: tombstones,
                deviceExclusions: exclusions
            ), seenSongIDs.insert(song.id).inserted {
                candidates.append(song)
            }
        }
        return candidates
    }
}
