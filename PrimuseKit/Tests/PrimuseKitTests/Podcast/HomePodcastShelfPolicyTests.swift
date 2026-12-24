import Foundation
import Testing
@testable import PrimuseKit

@Suite("Home podcast shelf")
struct HomePodcastShelfPolicyTests {
    private func day(_ value: Double) -> Date { Date(timeIntervalSinceReferenceDate: value * 86_400) }

    @Test("Library shows alone fill the block; the invitation needs neither subscriptions nor library shows")
    func contentCoversBothSources() {
        func content(_ loaded: Bool, _ subscribed: Bool, _ episodes: Int, _ library: Int?) -> HomePodcastShelfPolicy.Content {
            HomePodcastShelfPolicy.content(
                subscriptionsLoaded: loaded, hasSubscriptions: subscribed, episodeCount: episodes, libraryShowCount: library
            )
        }
        #expect(content(true, false, 0, 2) == .cards)
        #expect(content(false, false, 0, 2) == .cards)
        #expect(content(true, true, 4, 0) == .cards)
        #expect(content(true, true, 4, nil) == .cards)
        #expect(content(true, true, 0, 0) == .caughtUp)
        #expect(content(true, true, 0, nil) == .caughtUp)
        #expect(content(true, false, 0, 0) == .invitation)
        // 资料库还没读到时不能先当成没有。
        #expect(content(true, false, 0, nil) == .loading)
        #expect(content(false, false, 0, 0) == .loading)
    }

    @Test("The limit is shared, and neither side is pushed out")
    func splitKeepsBothSidesWithinTheLimit() {
        func split(_ subscribed: Int, _ library: Int, _ limit: Int) -> [Int] {
            let counts = HomePodcastShelfPolicy.split(subscribed: subscribed, library: library, limit: limit)
            return [counts.subscribed, counts.library]
        }
        #expect(split(4, 3, 10) == [4, 3])
        #expect(split(10, 5, 10) == [7, 3])
        #expect(split(10, 1, 10) == [9, 1])
        #expect(split(2, 30, 10) == [2, 8])
        #expect(split(0, 30, 10) == [0, 10])
        #expect(split(10, 0, 10) == [10, 0])
        #expect(split(5, 5, 3) == [2, 1])
        #expect(split(5, 5, 1) == [1, 0])
        #expect(split(0, 5, 1) == [0, 1])
        #expect(split(5, 5, 0) == [0, 0])
    }

    @Test("Both sources merge newest first; ties and missing dates stay stable")
    func mergeFollowsDates() {
        let merged = HomePodcastShelfPolicy.merged(
            subscribedDates: [day(9), day(7), nil], libraryDates: [day(8), day(7), day(1)], limit: 10
        )
        #expect(merged == [.subscribed(0), .library(0), .subscribed(1), .library(1), .library(2), .subscribed(2)])

        // 订阅的单集更新得勤时,资料库节目仍然留得住位置。
        let crowded = HomePodcastShelfPolicy.merged(
            subscribedDates: (0..<10).map { day(100 - Double($0)) }, libraryDates: [day(3), day(2), day(1)], limit: 6
        )
        #expect(crowded == [.subscribed(0), .subscribed(1), .subscribed(2), .subscribed(3), .library(0), .library(1)])
        #expect(HomePodcastShelfPolicy.merged(subscribedDates: [], libraryDates: [nil, nil], limit: 1) == [.library(0)])
        #expect(HomePodcastShelfPolicy.merged(subscribedDates: [], libraryDates: [], limit: 5).isEmpty)
    }
}
