import Foundation
import Testing
@testable import PrimuseKit

@Suite("CloudKVSBudgetPolicy")
struct CloudKVSBudgetPolicyTests {
    @Test func combinedStoreBudgetsStayWithinSafeOneMegabyteLimit() {
        #expect(CloudKVSBudgetPolicy.totalAllocatedBytes <= CloudKVSBudgetPolicy.safeAggregateByteBudget)
        #expect(CloudKVSBudgetPolicy.safeAggregateByteBudget < CloudKVSBudgetPolicy.totalByteLimit)
        #expect(AlbumReleaseCategoryStore.SyncDocument.byteBudget <= 256 * 1024)
        #expect(SpokenWordSyncPolicy.uploadByteBudget <= 200 * 1024)
        #expect(SongPlaybackRangeSyncPolicy.uploadByteBudget <= 96 * 1024)
        #expect(SavedSongTransitionPolicy.uploadByteBudget <= 112 * 1024)
        #expect(SongSpeedPitchSyncPolicy.uploadByteBudget <= 96 * 1024)
        #expect(PodcastLikeSync.maximumLiked == 5_000)
        #expect(PodcastLikeSync.uploadByteBudget <= 104 * 1024)
        // Counted once each; a store left out makes the total look smaller than it is.
        let counted = CloudKVSBudgetPolicy.largeDocumentBudgets
        #expect(Set(counted.map(\.name)).count == counted.count)
        #expect(counted.contains { $0.name == "songSpeedPitch" && $0.bytes == SongSpeedPitchSyncPolicy.uploadByteBudget })
        #expect(counted.contains { $0.name == "podcastSmartPlaylists" && $0.bytes == PodcastSmartPlaylistDocument.cloudByteBudget })
    }

    @Test func prunableRetiredKeysDeletesOnlyExplicitRetiredKeysAndPreservesCrossPlatformAndFutureKeys() {
        let storeKeys = [
            "active_key",
            "active_key__updatedAt",
            "active_key__writerID",
            // Unregistered on Apple TV, but owned by iPhone/Mac: MUST be preserved!
            "primuse_favorite_collection_sync_v1",
            "primuse_favorite_collection_sync_v1__updatedAt",
            "primuse_release_categories_sync_v1",
            "primuse.playlistServerLinks.v1",
            "primuse_radio_subscriptions_v1",
            "primuse.home.sectionOrder",
            "primuse.library.sectionOrder",
            // Unregistered on older app versions, owned by newer app versions: MUST be preserved!
            "primuse_future_version_feature_v9",
            "primuse_future_version_feature_v9__updatedAt",
            "primuse_future_version_feature_v9__writerID",
            // Explicitly retired legacy KVS keys: safe to prune with siblings!
            "primuse.player.motionArtworkServiceEndpoint",
            "primuse.player.motionArtworkServiceEndpoint__updatedAt",
            "primuse.player.motionArtworkServiceEndpoint__writerID",
            "primuse_scraper_settings_v2",
            "primuse_scraper_settings_v2__updatedAt",
        ]
        let retired = CloudKVSBudgetPolicy.prunableRetiredKeys(
            in: storeKeys,
            registeredKeys: ["active_key"]
        )
        #expect(retired == [
            "primuse.player.motionArtworkServiceEndpoint",
            "primuse.player.motionArtworkServiceEndpoint__updatedAt",
            "primuse.player.motionArtworkServiceEndpoint__writerID",
            "primuse_scraper_settings_v2",
            "primuse_scraper_settings_v2__updatedAt",
        ])

        // Defense in depth: an explicitly registered key is never pruned even if listed in retiredKeys.
        let defended = CloudKVSBudgetPolicy.prunableRetiredKeys(
            in: ["primuse_scraper_settings_v2", "primuse_scraper_settings_v2__updatedAt"],
            registeredKeys: ["primuse_scraper_settings_v2"]
        )
        #expect(defended.isEmpty)
    }

    @Test func trimOrderRanksLargestTrimmableBlobsFirstWhenOverTarget() {
        let values: [String: Any] = [
            "small": Data(repeating: 1, count: 1_024),
            "huge": Data(repeating: 2, count: 64_000),
            "medium": Data(repeating: 3, count: 16_000),
            "fixed": Data(repeating: 4, count: 80_000),
        ]
        let order = CloudKVSBudgetPolicy.trimOrder(
            for: values,
            trimmableKeys: ["small", "huge", "medium"],
            targetBytes: 50_000
        )
        #expect(order == ["huge", "medium", "small"])
        #expect(CloudKVSBudgetPolicy.trimOrder(
            for: values,
            trimmableKeys: ["small", "huge", "medium"],
            targetBytes: 500_000
        ).isEmpty)
    }

    @Test func releaseClassificationTrimsOldestAlbumEntriesWhenAlbumsAloneExceedBudget() throws {
        var items: [String: AlbumReleaseCategoryStore.SyncDocument.Item] = [:]
        for idx in 0..<200 {
            items["album:artist-\(idx)|album-\(idx)"] = .init(
                categories: [.live],
                updatedAt: Double(idx)
            )
        }
        let doc = AlbumReleaseCategoryStore.SyncDocument(items: items)
        let full = try #require(doc.encoded(byteBudget: 1_000_000))
        let trimmed = try #require(doc.encoded(byteBudget: full.count / 2))
        #expect(trimmed.count <= full.count / 2)
        let decoded = try #require(AlbumReleaseCategoryStore.SyncDocument.decode(trimmed))
        #expect(decoded.items["album:artist-199|album-199"] != nil)
        #expect(decoded.items["album:artist-0|album-0"] == nil)
    }
}
