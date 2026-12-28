import Foundation

/// Persisted filter defaults and visibility rules for the Albums grid.
public enum AlbumGridFilterPolicy {
    public static let favoritesOnlyStorageKey = "primuse.library.albums.favoritesOnly.v1"

    /// Keeps the favorites-only toggle reachable whenever it is already active,
    /// even if the user unliked their last album, so they can never be trapped in an empty view.
    public static func shouldShowFavoritesFilter(
        isPersistedFavoritesOnly: Bool,
        hasLikedAlbums: Bool
    ) -> Bool {
        isPersistedFavoritesOnly || hasLikedAlbums
    }
}
