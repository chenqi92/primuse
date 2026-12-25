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
        #expect(PodcastLikeSync.maximumLiked <= 1500)
    }

    @Test func retiredKeysExcludeActiveRegistrationsAndSiblings() {
        let storeKeys = [
            "active_key",
            "active_key__updatedAt",
            "active_key__writerID",
            "retired_legacy_key",
            "retired_legacy_key__updatedAt",
            "retired_legacy_key__writerID",
        ]
        let retired = CloudKVSBudgetPolicy.retiredKeys(
            in: storeKeys,
            registeredKeys: ["active_key"]
        )
        #expect(retired == [
            "retired_legacy_key",
            "retired_legacy_key__updatedAt",
            "retired_legacy_key__writerID",
        ])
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
