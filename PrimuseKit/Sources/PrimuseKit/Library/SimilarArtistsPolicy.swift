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
    public let isOfflineMode: Bool
    public let allowsAutomaticInternetRequests: Bool
    public let isConstrained: Bool

    public init(
        isFeatureEnabled: Bool,
        isOfflineMode: Bool = false,
        allowsAutomaticInternetRequests: Bool,
        isConstrained: Bool
    ) {
        self.isFeatureEnabled = isFeatureEnabled
        self.isOfflineMode = isOfflineMode
        self.allowsAutomaticInternetRequests = allowsAutomaticInternetRequests
        self.isConstrained = isConstrained
    }

    public static let disabled = SimilarArtistsNetworkConditions(
        isFeatureEnabled: false,
        isOfflineMode: false,
        allowsAutomaticInternetRequests: false,
        isConstrained: false
    )

    public var allowsRemoteLookup: Bool {
        isFeatureEnabled
            && !isOfflineMode
            && allowsAutomaticInternetRequests
            && !isConstrained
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

}
