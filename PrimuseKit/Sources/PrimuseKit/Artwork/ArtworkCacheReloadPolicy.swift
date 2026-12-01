import Foundation

/// Decides whether a visible artwork placeholder should retry after another
/// surface persists artwork or the active network route changes. Successful
/// images stay put; explicit replacement uses the invalidation notification.
public enum ArtworkCacheReloadPolicy {
    public static func shouldReload(
        cachedSongID: String?,
        displayedSongID: String?,
        hasResolvedImage: Bool
    ) -> Bool {
        guard !hasResolvedImage,
              let cachedSongID,
              !cachedSongID.isEmpty,
              let displayedSongID,
              !displayedSongID.isEmpty else {
            return false
        }
        return cachedSongID == displayedSongID
    }

    public static func shouldRetryAfterNetworkChange(
        hasResolvedArtwork: Bool,
        hasCompletedAttempt: Bool,
        hasArtworkSource: Bool
    ) -> Bool {
        !hasResolvedArtwork && hasCompletedAttempt && hasArtworkSource
    }

    public static func shouldClearNegativeAnimationCacheAfterNetworkChange(
        isAnimatedHero: Bool,
        hasResolvedAnimation: Bool
    ) -> Bool {
        isAnimatedHero && !hasResolvedAnimation
    }
}
