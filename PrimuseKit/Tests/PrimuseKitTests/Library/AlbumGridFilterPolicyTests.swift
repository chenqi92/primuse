import Foundation
import Testing
@testable import PrimuseKit

@Suite("Album grid filter policy")
struct AlbumGridFilterPolicyTests {
    @Test("Keeps favorites toggle accessible when persisted active even with zero liked albums")
    func favoritesToggleVisibility() {
        #expect(!AlbumGridFilterPolicy.shouldShowFavoritesFilter(isPersistedFavoritesOnly: false, hasLikedAlbums: false))
        #expect(AlbumGridFilterPolicy.shouldShowFavoritesFilter(isPersistedFavoritesOnly: false, hasLikedAlbums: true))
        #expect(AlbumGridFilterPolicy.shouldShowFavoritesFilter(isPersistedFavoritesOnly: true, hasLikedAlbums: false))
        #expect(AlbumGridFilterPolicy.shouldShowFavoritesFilter(isPersistedFavoritesOnly: true, hasLikedAlbums: true))
        #expect(!AlbumGridFilterPolicy.favoritesOnlyStorageKey.isEmpty)
    }
}
