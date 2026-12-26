import Foundation
import Testing
@testable import PrimuseKit

@Suite("PodcastLikeSyncBudget")
struct PodcastLikeSyncBudgetTests {
    private let baseTime = Date(timeIntervalSince1970: 1_800_000_000)

    private func makeLargeDocument(count: Int, idPrefix: String = "podcast:show-uuid-0001:episode-guid-") -> PodcastLikeDocument {
        var liked: [String: Date] = [:]
        liked.reserveCapacity(count)
        for idx in 0..<count {
            let id = "\(idPrefix)\(String(format: "%06d", idx))"
            liked[id] = baseTime.addingTimeInterval(TimeInterval(idx))
        }
        return PodcastLikeDocument(liked: liked)
    }

    @Test("Users with >1,500 liked episodes keep all local likes across merge and KVS upload trimming")
    func preservesOver1500LocalLikesWhileTrimmingOnlyUploadCopy() throws {
        #expect(PodcastLikeSync.maximumLiked == 5_000)

        let local = makeLargeDocument(count: 2_000)
        let fullEncodedBytes = local.encoded().utf8.count
        #expect(fullEncodedBytes > PodcastLikeSync.uploadByteBudget)

        // Upload copy trims ONLY the serialized cloud payload to fit the KVS budget,
        // keeping the newest likes and never mutating the local document.
        let upload = PodcastLikeSync.uploadDocument(local)
        let uploadEncoded = upload.encoded()
        #expect(uploadEncoded.utf8.count <= PodcastLikeSync.uploadByteBudget)
        #expect(local.liked.count == 2_000)
        #expect(upload.liked.count < local.liked.count)
        #expect(upload.liked["podcast:show-uuid-0001:episode-guid-001999"] != nil)
        #expect(upload.liked["podcast:show-uuid-0001:episode-guid-000000"] == nil)
        // Idempotent: re-running uploadDocument on an already-trimmed copy is a no-op.
        #expect(PodcastLikeSync.uploadDocument(upload) == upload)

        // Merging local (2,000 likes) against the budget-trimmed KVS copy preserves ALL 2,000
        // local likes (including the very oldest) and does not trigger a redundant push loop.
        let decodedRemote = try #require(PodcastLikeDocument.decode(uploadEncoded))
        let settled = PodcastLikeSync.merge(
            local: local,
            remote: decodedRemote,
            now: baseTime.addingTimeInterval(3_000)
        )
        #expect(settled.document.liked.count == 2_000)
        #expect(settled.document.liked["podcast:show-uuid-0001:episode-guid-000000"] == baseTime)
        #expect(settled.document.liked["podcast:show-uuid-0001:episode-guid-001999"] == baseTime.addingTimeInterval(1_999))
        #expect(!settled.needsPush)

        // Merging against a remote copy carrying a new like from another device keeps ALL
        // 2,000 local likes PLUS the new remote like.
        var remoteWithNew = decodedRemote
        let remoteEpisodeID = "podcast:show-uuid-0002:episode-guid-newest"
        remoteWithNew.liked[remoteEpisodeID] = baseTime.addingTimeInterval(2_500)
        let mergedNew = PodcastLikeSync.merge(
            local: local,
            remote: remoteWithNew,
            now: baseTime.addingTimeInterval(3_000)
        )
        #expect(mergedNew.document.liked.count == 2_001)
        #expect(mergedNew.document.liked["podcast:show-uuid-0001:episode-guid-000000"] == baseTime)
        #expect(mergedNew.document.liked[remoteEpisodeID] == baseTime.addingTimeInterval(2_500))

        // Merging against an empty cloud store preserves all 2,000 local likes and signals
        // a push whose serialized payload stays within the KVS budget.
        let initialPush = PodcastLikeSync.merge(
            local: local,
            remote: PodcastLikeDocument(),
            now: baseTime.addingTimeInterval(3_000)
        )
        #expect(initialPush.document.liked.count == 2_000)
        #expect(initialPush.needsPush)
        #expect(PodcastLikeSync.uploadDocument(initialPush.document).encoded().utf8.count <= PodcastLikeSync.uploadByteBudget)
    }

    @Test("Upload trimming drops oldest unlike tombstones before dropping liked episodes")
    func uploadTrimmingDropsOldestTombstonesFirst() {
        var liked: [String: Date] = [:]
        var unliked: [String: Date] = [:]
        for idx in 0..<40 {
            liked["podcast:liked-\(String(format: "%04d", idx))"] = baseTime.addingTimeInterval(TimeInterval(idx))
            unliked["podcast:unliked-\(String(format: "%04d", idx))"] = baseTime.addingTimeInterval(TimeInterval(idx))
        }
        let doc = PodcastLikeDocument(liked: liked, unliked: unliked)
        let fullSize = doc.encoded().utf8.count
        let likedOnlySize = PodcastLikeDocument(liked: liked).encoded().utf8.count
        let budget = (fullSize + likedOnlySize) / 2

        let trimmed = PodcastLikeSync.uploadDocument(doc, byteBudget: budget)
        #expect(trimmed.encoded().utf8.count <= budget)
        // All liked episodes survive while oldest unliked tombstones are shed first.
        #expect(trimmed.liked.count == 40)
        #expect(trimmed.unliked.count < 40)
        #expect(trimmed.unliked["podcast:unliked-0000"] == nil)
        #expect(trimmed.unliked["podcast:unliked-0039"] != nil)
    }

    @Test("Local merge still enforces the 5,000 liked-episode ceiling while capping upload bytes")
    func localMergeCapsAt5000Newest() {
        let local = makeLargeDocument(count: 5_000)
        let remote = PodcastLikeDocument(liked: [
            "podcast:extra-newest-1": baseTime.addingTimeInterval(6_000),
            "podcast:extra-newest-2": baseTime.addingTimeInterval(6_001),
        ])
        let outcome = PodcastLikeSync.merge(
            local: local,
            remote: remote,
            now: baseTime.addingTimeInterval(7_000)
        )
        #expect(outcome.document.liked.count == 5_000)
        #expect(outcome.document.liked["podcast:extra-newest-2"] != nil)
        #expect(outcome.document.liked["podcast:show-uuid-0001:episode-guid-000000"] == nil)
        #expect(outcome.document.liked["podcast:show-uuid-0001:episode-guid-000001"] == nil)
        #expect(outcome.document.liked["podcast:show-uuid-0001:episode-guid-000002"] != nil)
        #expect(PodcastLikeSync.uploadDocument(outcome.document).encoded().utf8.count <= PodcastLikeSync.uploadByteBudget)
    }
}
