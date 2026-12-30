import Testing
@testable import PrimuseKit

struct ListeningClockRecoveryTests {
    private typealias History = MergedListeningHistory

    @Test func malformedTimestampsCannotBlockTheNextValidMatch() throws {
        let local: [History.LocalPlay] = [Double.nan, 1_000, 1_600, .infinity].map {
            .init(songKey: "lake", start: $0, listenedSeconds: 90, trackLength: nil)
        }
        let remote: [History.ServerPlay] = [Double.nan, 1_040, 1_040, 1_750, .infinity, -.infinity].enumerated().map {
            .init(ref: $0.offset, songKey: "lake", time: $0.element)
        }
        let result = try History.serverPlaysToKeep(local: local, server: remote)
        #expect(result.keptRefs == [0, 4, 5])
        #expect(result.matchedCount == 2)
        #expect(result.repeatCount == 1)
    }

    @Test func damagedCountersNeverCreateExtraPlaysOrOverflow() {
        let extra = History.allTimeExcess(
            serverCounts: ["sun": Int.max, "moon": Int.min, "rain": 7],
            mergedCounts: ["sun": -1, "moon": 16, "rain": 5]
        )
        #expect(extra == ["sun": Int.max, "rain": 2])
    }

    @Test func cancelledRefreshStopsEvenWhenThereAreNoServerMatches() async {
        let worker = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try History.serverPlaysToKeep(local: [], server: [])
        }
        do {
            _ = try await worker.value
            Issue.record("An already cancelled merge should not publish a result")
        } catch {
            #expect(error is CancellationError)
        }
    }
}
