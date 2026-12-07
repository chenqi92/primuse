import Foundation
import Testing
@testable import PrimuseKit

struct PalveniConnectDirectPathMemoTests {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func aFailedDirectPathIsSkippedOnTheSameNetworkUntilTheRetryTime() {
        var memo = PalveniConnectDirectPathMemo()
        #expect(!memo.shouldSkip(nodeID: "n1", network: "cellular", now: start))
        memo.recordFailure(nodeID: "n1", network: "cellular", now: start)
        #expect(memo.shouldSkip(nodeID: "n1", network: "cellular", now: start.addingTimeInterval(60)))
        // Other nodes are not affected.
        #expect(!memo.shouldSkip(nodeID: "n2", network: "cellular", now: start.addingTimeInterval(60)))
        // After the interval it is tried again.
        let later = start.addingTimeInterval(PalveniConnectDirectPathMemo.retryInterval)
        #expect(!memo.shouldSkip(nodeID: "n1", network: "cellular", now: later))
    }

    @Test func anotherNetworkTriesAgainAtOnce() {
        var memo = PalveniConnectDirectPathMemo()
        memo.recordFailure(nodeID: "n1", network: "cellular", now: start)
        #expect(!memo.shouldSkip(nodeID: "n1", network: "wifi", now: start))
        memo.networkChanged(to: "wifi")
        // Back on the first network, the old failure no longer counts either.
        memo.networkChanged(to: "cellular")
        #expect(!memo.shouldSkip(nodeID: "n1", network: "cellular", now: start))
        // The same network reported again keeps the record.
        memo.recordFailure(nodeID: "n1", network: "cellular", now: start)
        memo.networkChanged(to: "cellular")
        #expect(memo.shouldSkip(nodeID: "n1", network: "cellular", now: start))
    }

    @Test func forgettingRetriesAtOnce() {
        var memo = PalveniConnectDirectPathMemo()
        memo.recordFailure(nodeID: "n1", network: "cellular", now: start)
        memo.recordFailure(nodeID: "n2", network: "cellular", now: start)
        memo.forget(nodeID: "n1")
        #expect(!memo.shouldSkip(nodeID: "n1", network: "cellular", now: start))
        #expect(memo.shouldSkip(nodeID: "n2", network: "cellular", now: start))
        memo.forgetAll()
        #expect(!memo.shouldSkip(nodeID: "n2", network: "cellular", now: start))
    }
}
