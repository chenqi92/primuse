import Foundation
import Testing
@testable import PrimuseKit

/// `#expect` 里不能直接调用变异方法:先把结果取出来再断言。
@Suite("Keyed prefetch state")
struct KeyedPrefetchStateTests {
    /// 依次发出请求,记下每一次是否开了读。
    private func requests(_ keys: [Int], on state: inout KeyedPrefetchState<Int>) -> [Bool] {
        keys.map { state.request($0) }
    }

    @Test func readsOnceForAKeyAndAgainOnlyWhenItChanges() {
        var state = KeyedPrefetchState<Int>()
        let first = requests([1], on: &state)
        let next = state.finish(1, succeeded: true)
        let repeated = requests(Array(repeating: 1, count: 20), on: &state)
        #expect(first == [true])
        #expect(next == nil)
        #expect(!repeated.contains(true))
        #expect(state.startedReads == 1)

        let changed = requests([2], on: &state)
        let afterChange = state.finish(2, succeeded: true)
        #expect(changed == [true])
        #expect(afterChange == nil)
        #expect(state.loadedKey == 2)
        #expect(state.startedReads == 2)
    }

    @Test func changesDuringAReadCoalesceIntoOneMoreRead() {
        var state = KeyedPrefetchState<Int>()
        let started = requests([1, 2, 3], on: &state)
        let next = state.finish(1, succeeded: true)
        let inFlight = state.inFlightKey
        let again = requests([3], on: &state)
        let last = state.finish(3, succeeded: true)
        #expect(started == [true, false, false])
        #expect(next == 3)
        #expect(inFlight == 3)
        #expect(again == [false])
        #expect(last == nil)
        #expect(state.loadedKey == 3)
        #expect(state.startedReads == 2)
    }

    @Test func aKeyThatComesBackDuringAReadNeedsNoSecondRead() {
        var state = KeyedPrefetchState<Int>()
        let started = requests([1, 2, 1], on: &state)
        let next = state.finish(1, succeeded: true)
        #expect(started == [true, false, false])
        #expect(next == nil)
        #expect(state.startedReads == 1)
    }

    @Test func aFailedReadKeepsTheOldKeyAndRetriesOnTheNextRequest() {
        var state = KeyedPrefetchState<Int>()
        _ = requests([1], on: &state)
        _ = state.finish(1, succeeded: true)
        let changed = requests([2], on: &state)
        let afterFailure = state.finish(2, succeeded: false)
        let loadedAfterFailure = state.loadedKey
        let inFlightAfterFailure = state.inFlightKey
        let retried = requests([2], on: &state)
        let afterRetry = state.finish(2, succeeded: true)
        #expect(changed == [true])
        #expect(afterFailure == nil)
        #expect(loadedAfterFailure == 1)
        #expect(inFlightAfterFailure == nil)
        #expect(retried == [true])
        #expect(afterRetry == nil)
        #expect(state.loadedKey == 2)
    }

    @Test func aFailedReadWithANewerWantedKeyReadsTheNewerOne() {
        var state = KeyedPrefetchState<Int>()
        _ = requests([1, 2], on: &state)
        let next = state.finish(1, succeeded: false)
        let last = state.finish(2, succeeded: true)
        #expect(next == 2)
        #expect(last == nil)
        #expect(state.loadedKey == 2)
    }

    @Test func aStaleFinishIsIgnored() {
        var state = KeyedPrefetchState<Int>()
        _ = requests([1], on: &state)
        let stale = state.finish(7, succeeded: true)
        #expect(stale == nil)
        #expect(state.inFlightKey == 1)
        #expect(state.loadedKey == nil)
    }
}
