import Foundation
import Testing
@testable import PrimuseKit

@Suite("AudioCacheQuarantineRetentionPolicy")
struct AudioCacheQuarantineRetentionPolicyTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    @Test("Evicts records at or past the 7-day retention window and keeps newer ones")
    func evictsExpiredRecords() {
        let records = [
            AudioCacheQuarantineRetentionPolicy.Record(
                id: "source-a/just-under",
                sourceID: "source-a",
                quarantinedAt: now.addingTimeInterval(-AudioCacheQuarantineRetentionPolicy.retentionInterval + 1),
                hasMetadata: true
            ),
            AudioCacheQuarantineRetentionPolicy.Record(
                id: "source-b/exact-boundary",
                sourceID: "source-b",
                quarantinedAt: now.addingTimeInterval(-AudioCacheQuarantineRetentionPolicy.retentionInterval),
                hasMetadata: true
            ),
            AudioCacheQuarantineRetentionPolicy.Record(
                id: "source-c/stale-unwritten",
                sourceID: "source-c",
                quarantinedAt: now.addingTimeInterval(-AudioCacheQuarantineRetentionPolicy.retentionInterval - 60),
                hasMetadata: false
            ),
        ]

        let expired = AudioCacheQuarantineRetentionPolicy.expiredRecordIDs(from: records, now: now)
        #expect(expired == ["source-b/exact-boundary", "source-c/stale-unwritten"])
    }

    @Test("Keeps only the newest completed record per source without letting in-flight writes evict it")
    func keepsNewestCompletedRecordPerSource() {
        let records = [
            AudioCacheQuarantineRetentionPolicy.Record(
                id: "source-a/oldest",
                sourceID: "source-a",
                quarantinedAt: now.addingTimeInterval(-3 * 86_400),
                hasMetadata: true
            ),
            AudioCacheQuarantineRetentionPolicy.Record(
                id: "source-a/latest-completed",
                sourceID: "source-a",
                quarantinedAt: now.addingTimeInterval(-3_600),
                hasMetadata: true
            ),
            AudioCacheQuarantineRetentionPolicy.Record(
                id: "source-a/writing",
                sourceID: "source-a",
                quarantinedAt: now.addingTimeInterval(-10),
                hasMetadata: false
            ),
        ]

        let expired = AudioCacheQuarantineRetentionPolicy.expiredRecordIDs(from: records, now: now)
        #expect(expired == ["source-a/oldest"])
    }
}
