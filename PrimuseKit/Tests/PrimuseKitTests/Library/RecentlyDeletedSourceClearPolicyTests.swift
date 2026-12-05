import Foundation
import Testing
@testable import PrimuseKit

@Suite("Clearing sources from Recently Deleted on Apple TV")
struct RecentlyDeletedSourceClearPolicyTests {
    private let day: TimeInterval = 86_400

    @Test("A cleared source stays hidden until it is deleted again later")
    func clearedUntilDeletedAgain() {
        let deletedAt = Date(timeIntervalSince1970: 1_000_000)
        let marks = ["s": ClearedSourceMark(sourceID: "s", deletedAt: deletedAt, clearedAt: deletedAt.addingTimeInterval(10))]
        #expect(RecentlyDeletedSourceClearPolicy.isCleared(sourceID: "s", deletedAt: deletedAt, marks: marks))
        #expect(!RecentlyDeletedSourceClearPolicy.isCleared(
            sourceID: "s", deletedAt: deletedAt.addingTimeInterval(60), marks: marks
        ))
        #expect(!RecentlyDeletedSourceClearPolicy.isCleared(sourceID: "other", deletedAt: deletedAt, marks: marks))
    }

    @Test("A source removed only on this TV stays cleared")
    func removedHereStaysCleared() {
        let marks = ["s": ClearedSourceMark(sourceID: "s", deletedAt: nil, clearedAt: Date())]
        #expect(RecentlyDeletedSourceClearPolicy.isCleared(sourceID: "s", deletedAt: nil, marks: marks))
        #expect(RecentlyDeletedSourceClearPolicy.isCleared(sourceID: "s", deletedAt: Date(), marks: marks))
    }
}
