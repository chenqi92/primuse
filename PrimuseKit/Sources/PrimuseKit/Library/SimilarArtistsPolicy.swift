import Foundation

public enum SimilarArtistsPreferences {
    public static let enabledKey = "primuse.discovery.similarArtistsEnabled.v1"
    public static let defaultEnabled = false

    public static func isEnabled(defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: enabledKey) as? Bool ?? defaultEnabled
    }

    public static func setEnabled(_ enabled: Bool, defaults: UserDefaults = .standard) {
        defaults.set(enabled, forKey: enabledKey)
    }
}

public struct SimilarArtistsNetworkConditions: Sendable, Equatable {
    public let isFeatureEnabled: Bool
    public let allowsAutomaticInternetRequests: Bool
    public let isConstrained: Bool
    public let isMeteredNetwork: Bool
    public let wifiOnlyOnCellular: Bool

    public init(
        isFeatureEnabled: Bool,
        allowsAutomaticInternetRequests: Bool,
        isConstrained: Bool,
        isMeteredNetwork: Bool,
        wifiOnlyOnCellular: Bool
    ) {
        self.isFeatureEnabled = isFeatureEnabled
        self.allowsAutomaticInternetRequests = allowsAutomaticInternetRequests
        self.isConstrained = isConstrained
        self.isMeteredNetwork = isMeteredNetwork
        self.wifiOnlyOnCellular = wifiOnlyOnCellular
    }

    public static let disabled = SimilarArtistsNetworkConditions(
        isFeatureEnabled: false,
        allowsAutomaticInternetRequests: false,
        isConstrained: false,
        isMeteredNetwork: false,
        wifiOnlyOnCellular: true
    )

    public var allowsRemoteLookup: Bool {
        guard isFeatureEnabled,
              allowsAutomaticInternetRequests,
              !isConstrained else { return false }
        if wifiOnlyOnCellular && isMeteredNetwork {
            return false
        }
        return true
    }
}

public enum SimilarArtistsPolicy {
    public static let maxCandidateLimit = 50
    public static let defaultResultLimit = 12
    public static let defaultCacheLimit = 60
    public static let defaultFailureCacheLimit = 120

    public static func normalizedArtistName(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !PlaceholderArtistPolicy.isPlaceholder(trimmed),
              !TagCleanupPolicy.isPlaceholder(trimmed),
              !ArtistIdentityPolicy.groupingKey(trimmed).isEmpty else { return nil }
        return trimmed
    }

    public static func cacheKey(for artistName: String) -> String? {
        guard let normalized = normalizedArtistName(artistName) else { return nil }
        let key = ArtistIdentityPolicy.groupingKey(normalized)
        return key.isEmpty ? nil : key
    }

    public static func boundedCandidateLookupIDs(
        from candidateNames: [String],
        excludingArtistID: String? = nil,
        excludingArtistName: String? = nil,
        maxCandidates: Int = maxCandidateLimit
    ) -> [String] {
        let cap = min(max(0, maxCandidates), maxCandidateLimit)
        guard cap > 0, !candidateNames.isEmpty else { return [] }

        var seenKeys = Set<String>()
        var seenIDs = Set<String>()
        if let excludingArtistID, !excludingArtistID.isEmpty {
            seenIDs.insert(excludingArtistID)
        }
        if let excludingArtistName {
            let selfKey = ArtistIdentityPolicy.groupingKey(excludingArtistName)
            if !selfKey.isEmpty {
                seenKeys.insert(selfKey)
                seenIDs.insert(LibraryGroupingReference.hashID(selfKey))
            }
        }

        var orderedIDs: [String] = []
        orderedIDs.reserveCapacity(min(candidateNames.count, cap))
        for rawName in candidateNames.prefix(cap) {
            guard let normalized = normalizedArtistName(rawName) else { continue }
            let key = ArtistIdentityPolicy.groupingKey(normalized)
            guard !key.isEmpty, seenKeys.insert(key).inserted else { continue }
            let id = LibraryGroupingReference.hashID(key)
            guard seenIDs.insert(id).inserted else { continue }
            orderedIDs.append(id)
        }
        return orderedIDs
    }
}
