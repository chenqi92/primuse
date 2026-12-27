import Foundation
import Testing
@testable import PrimuseKit

@Suite("Bounded expiring cache and in-flight coalescer")
struct BoundedExpiringCacheTests {
    @Test("LRU eviction drops the least-recently-used live key and preserves accessed keys")
    func lruEviction() {
        let t0 = Date(timeIntervalSince1970: 1_000)
        var cache = BoundedExpiringCache<String, Int>(capacity: 3)
        cache.insert(1, forKey: "a", ttl: 60, now: t0)
        cache.insert(2, forKey: "b", ttl: 60, now: t0)
        cache.insert(3, forKey: "c", ttl: 60, now: t0)

        // Promote "a" so "b" becomes least recently used.
        #expect(cache.value(forKey: "a", now: t0) == 1)

        cache.insert(4, forKey: "d", ttl: 60, now: t0)
        #expect(cache.count == 3)
        #expect(cache.peek(forKey: "b", now: t0) == nil)
        #expect(cache.peek(forKey: "a", now: t0) == 1)
        #expect(cache.peek(forKey: "c", now: t0) == 3)
        #expect(cache.peek(forKey: "d", now: t0) == 4)
    }

    @Test("Expired entries are purged before evicting live entries and never returned")
    func expirationReclaimedBeforeLiveEviction() {
        let t0 = Date(timeIntervalSince1970: 1_000)
        var cache = BoundedExpiringCache<String, String>(capacity: 2)
        cache.insert("old", forKey: "a", ttl: 10, now: t0)
        cache.insert("fresh", forKey: "b", ttl: 100, now: t0)

        let t1 = t0.addingTimeInterval(20)
        // Inserting "c" at t1 should drop expired "a" rather than live "b".
        cache.insert("newest", forKey: "c", ttl: 100, now: t1)
        #expect(cache.count == 2)
        #expect(cache.value(forKey: "a", now: t1) == nil)
        #expect(cache.value(forKey: "b", now: t1) == "fresh")
        #expect(cache.value(forKey: "c", now: t1) == "newest")
    }

    @Test("An entry is over at the very moment it expires, not before")
    func expiresAtTheVeryMoment() {
        let end = Date(timeIntervalSince1970: 1_010)
        var cache = BoundedExpiringCache<String, String>(capacity: 2)
        cache.insert("link", forKey: "a", expiresAt: end, now: end.addingTimeInterval(-10))
        #expect(cache.peek(forKey: "a", now: end.addingTimeInterval(-0.001)) == "link")
        #expect(cache.peek(forKey: "a", now: end) == nil)
        #expect(cache.value(forKey: "a", now: end) == nil)
        cache.insert("late", forKey: "b", expiresAt: end, now: end)
        #expect(cache.isEmpty)
    }

    @Test("Entries without TTL stay live until evicted or removed")
    func nilExpirationNeverExpires() {
        let t0 = Date(timeIntervalSince1970: 1_000)
        var cache = BoundedExpiringCache<String, String>(capacity: 2)
        cache.insert("proxy", forKey: "track-1", expiresAt: nil, now: t0)
        let farFuture = t0.addingTimeInterval(365 * 24 * 3600)
        #expect(cache.value(forKey: "track-1", now: farFuture) == "proxy")
        #expect(cache.removeValue(forKey: "track-1") == "proxy")
        #expect(cache.isEmpty)
    }

    @Test("Concurrent callers with the same key share one underlying execution")
    func coalescerSharesSingleExecution() async throws {
        actor Counter {
            var executions = 0
            func bump() -> Int {
                executions += 1
                return executions
            }
        }
        let counter = Counter()
        let coalescer = InFlightTaskCoalescer<String, Int>()

        let results = try await withThrowingTaskGroup(of: Int.self) { group in
            for _ in 0..<6 {
                group.addTask {
                    try await coalescer.run(forKey: "same-path") {
                        let id = await counter.bump()
                        try await Task.sleep(for: .milliseconds(40))
                        return id
                    }
                }
            }
            var values: [Int] = []
            for try await value in group { values.append(value) }
            return values
        }

        #expect(results == Array(repeating: 1, count: 6))
        #expect(await counter.executions == 1)
        #expect(await coalescer.inFlightCount == 0)
    }

    @Test("Cancelling one waiter does not cancel other waiters sharing the same operation")
    func cancellingOneWaiterKeepsSharedOperationAlive() async throws {
        let coalescer = InFlightTaskCoalescer<String, String>()
        let (started, startedCont) = AsyncStream<Void>.makeStream()
        let (release, releaseCont) = AsyncStream<Void>.makeStream()

        let first = Task {
            try await coalescer.run(forKey: "k") {
                startedCont.yield()
                startedCont.finish()
                for await _ in release {}
                return "ok"
            }
        }
        for await _ in started {}

        let second = Task {
            try await coalescer.run(forKey: "k") {
                Issue.record("Second caller must join the in-flight operation")
                return "unexpected"
            }
        }
        try await Task.sleep(for: .milliseconds(20))

        first.cancel()
        do {
            _ = try await first.value
            Issue.record("Cancelled waiter should throw CancellationError")
        } catch is CancellationError {}

        releaseCont.finish()
        let secondValue = try await second.value
        #expect(secondValue == "ok")
        #expect(await coalescer.inFlightCount == 0)
    }

    @Test("Cancelling the sole waiter cancels the underlying operation")
    func cancellingLastWaiterCancelsUnderlyingOperation() async throws {
        let coalescer = InFlightTaskCoalescer<String, String>()
        let (started, startedCont) = AsyncStream<Void>.makeStream()
        let (cancelled, cancelledCont) = AsyncStream<Void>.makeStream()

        let task = Task {
            try await coalescer.run(forKey: "solo") {
                startedCont.yield()
                startedCont.finish()
                do {
                    try await Task.sleep(for: .seconds(10))
                } catch is CancellationError {
                    cancelledCont.yield()
                    cancelledCont.finish()
                    throw CancellationError()
                }
                return "never"
            }
        }
        for await _ in started {}
        task.cancel()

        do {
            _ = try await task.value
            Issue.record("Expected CancellationError")
        } catch is CancellationError {}

        for await _ in cancelled {}
        #expect(await coalescer.inFlightCount == 0)
    }

    @Test("Failed execution clears the slot so a subsequent attempt runs fresh")
    func failureClearsSlotForRetry() async throws {
        struct Boom: Error {}
        actor Attempts {
            var count = 0
            func next() -> Int { count += 1; return count }
        }
        let attempts = Attempts()
        let coalescer = InFlightTaskCoalescer<String, Int>()

        do {
            _ = try await coalescer.run(forKey: "retry") {
                _ = await attempts.next()
                throw Boom()
            }
            Issue.record("Expected failure")
        } catch is Boom {}

        let value = try await coalescer.run(forKey: "retry") {
            await attempts.next()
        }
        #expect(value == 2)
    }

    @Test("invalidate(forKey:) resolves existing waiters and starts fresh for subsequent callers")
    func invalidateForKeyResolvesDetachedWaiterAndRunsFreshCaller() async throws {
        let coalescer = InFlightTaskCoalescer<String, String>()
        let (firstStarted, firstStartedCont) = AsyncStream<Void>.makeStream()
        let (releaseFirst, releaseFirstCont) = AsyncStream<Void>.makeStream()

        let first = Task {
            try await coalescer.run(forKey: "k") {
                firstStartedCont.yield()
                firstStartedCont.finish()
                for await _ in releaseFirst {}
                return "stale"
            }
        }
        for await _ in firstStarted {}

        await coalescer.invalidate(forKey: "k")

        let second = Task {
            try await coalescer.run(forKey: "k") {
                return "fresh"
            }
        }
        let secondValue = try await second.value
        #expect(secondValue == "fresh")

        releaseFirstCont.finish()
        let firstValue = try await first.value
        #expect(firstValue == "stale")
        #expect(await coalescer.inFlightCount == 0)
    }

    @Test("invalidateAll() resolves all detached waiters and allows fresh concurrent runs")
    func invalidateAllResolvesDetachedWaiters() async throws {
        let coalescer = InFlightTaskCoalescer<String, String>()
        let (startedA, startedACont) = AsyncStream<Void>.makeStream()
        let (startedB, startedBCont) = AsyncStream<Void>.makeStream()
        let (release, releaseCont) = AsyncStream<Void>.makeStream()

        let taskA = Task {
            try await coalescer.run(forKey: "a") {
                startedACont.yield()
                startedACont.finish()
                for await _ in release {}
                return "old-a"
            }
        }
        let taskB = Task {
            try await coalescer.run(forKey: "b") {
                startedBCont.yield()
                startedBCont.finish()
                for await _ in release {}
                return "old-b"
            }
        }
        for await _ in startedA {}
        for await _ in startedB {}

        await coalescer.invalidateAll()

        let freshA = try await coalescer.run(forKey: "a") { "new-a" }
        #expect(freshA == "new-a")

        releaseCont.finish()
        #expect(try await taskA.value == "old-a")
        #expect(try await taskB.value == "old-b")
        #expect(await coalescer.inFlightCount == 0)
    }

    @Test("Cancelling the sole waiter after invalidate cancels its detached operation")
    func cancellingDetachedWaiterCancelsDetachedTask() async throws {
        let coalescer = InFlightTaskCoalescer<String, String>()
        let (started, startedCont) = AsyncStream<Void>.makeStream()
        let (cancelled, cancelledCont) = AsyncStream<Void>.makeStream()

        let task = Task {
            try await coalescer.run(forKey: "detached") {
                startedCont.yield()
                startedCont.finish()
                do {
                    try await Task.sleep(for: .seconds(10))
                } catch is CancellationError {
                    cancelledCont.yield()
                    cancelledCont.finish()
                    throw CancellationError()
                }
                return "never"
            }
        }
        for await _ in started {}

        await coalescer.invalidate(forKey: "detached")
        task.cancel()

        do {
            _ = try await task.value
            Issue.record("Expected CancellationError")
        } catch is CancellationError {}

        for await _ in cancelled {}
        #expect(await coalescer.inFlightCount == 0)
    }
}
