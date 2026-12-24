import Foundation
import os
import Testing
@testable import PrimuseKit

/// 扫描收尾的队列:别的自动任务问它「这个源的收尾是不是正在做、马上要做」,是就不必再做同一件事;
/// 停着、失败了在等重试、没有接回来的都不算,否则那件事就没人做了。
@Suite("Source maintenance queue")
@MainActor
struct SourceMaintenanceQueueTests {
    private struct Refused: Error {}
    private final class Log {
        var ran: [String] = []
    }

    private func until(_ condition: () -> Bool) async throws {
        for _ in 0..<500 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
        #expect(condition())
    }

    @Test func queuedAndRunningWorkIsUnderwayUntilItCompletes() async throws {
        let queue = SourceMaintenanceQueue()
        let (gate, open) = AsyncStream<Void>.makeStream()
        let log = Log()
        queue.enqueue(sourceID: "harbor") {
            for await _ in gate { break }
            log.ran.append("harbor")
        }
        queue.enqueue(sourceID: "meadow") { log.ran.append("meadow") }
        #expect(queue.isUnderway(sourceID: "harbor") && queue.isUnderway(sourceID: "meadow"))
        #expect(!queue.isUnderway(sourceID: "elsewhere"))
        try await until { queue.operationToken(for: "harbor") != nil }
        #expect(queue.isUnderway(sourceID: "harbor"))
        #expect(queue.lastCompleted(sourceID: "harbor") == nil)
        let before = Date()
        open.yield()
        try await until { queue.pendingSourceIDs.isEmpty }
        #expect(log.ran == ["harbor", "meadow"])
        #expect(!queue.isUnderway(sourceID: "harbor") && !queue.isUnderway(sourceID: "meadow"))
        let completed = try #require(queue.lastCompleted(sourceID: "meadow"))
        #expect(completed.timeIntervalSince(before) >= 0)
    }

    /// 服务器连不上时要等半分钟再试:这一段只睡一次。原来隔四分之一秒看一眼,锁着屏放歌时一直在醒。
    @Test func waitingForARetryIsOneSleepAndNewWorkDoesNotWaitForIt() async throws {
        let naps = OSAllocatedUnfairLock(initialState: [Duration]())
        let queue = SourceMaintenanceQueue(sleepFor: { duration in
            naps.withLock { $0.append(duration) }
            try await Task.sleep(for: duration)
        })
        defer { queue.stop() }
        let log = Log()
        queue.enqueue(sourceID: "harbor") {
            log.ran.append("harbor")
            throw Refused()
        }
        try await until { !naps.withLock { $0 }.isEmpty }
        try await Task.sleep(for: .milliseconds(700))
        let waited = naps.withLock { $0 }
        #expect(waited.count == 1)
        let length = try #require(waited.first)
        #expect(length > Duration.seconds(25))
        #expect(length <= Duration.seconds(30))

        queue.enqueue(sourceID: "meadow") { log.ran.append("meadow") }
        try await until { log.ran == ["harbor", "meadow"] }
        try await until { naps.withLock { $0 }.count == 2 }
        let stillWaiting: Set<String> = ["harbor"]
        #expect(queue.pendingSourceIDs == stillWaiting, "waits for its own retry")
    }

    @Test func aFailedJobRunsAgainWhenItsDelayIsOver() async throws {
        let queue = SourceMaintenanceQueue()
        defer { queue.stop() }
        let log = Log()
        queue.enqueue(sourceID: "harbor") {
            log.ran.append("harbor")
            if log.ran.count == 1 { throw SourceMaintenanceQueue.Continuation(delay: 0.1) }
        }
        try await until { queue.pendingSourceIDs.isEmpty }
        #expect(log.ran == ["harbor", "harbor"])
    }

    /// 扫描途中停着的队列一次也不醒,放开以后接着做。
    @Test func aPausedQueueNeverWakesAndContinuesAfterwards() async throws {
        let naps = OSAllocatedUnfairLock(initialState: 0)
        let queue = SourceMaintenanceQueue(sleepFor: { duration in
            naps.withLock { $0 += 1 }
            try await Task.sleep(for: duration)
        })
        defer { queue.stop() }
        let log = Log()
        queue.isPaused = true
        queue.enqueue(sourceID: "harbor") { log.ran.append("harbor") }
        try await Task.sleep(for: .milliseconds(700))
        #expect(log.ran.isEmpty)
        #expect(naps.withLock { $0 } == 0)
        queue.isPaused = false
        try await until { queue.pendingSourceIDs.isEmpty }
        #expect(log.ran == ["harbor"])

        // 等着重试的途中停下,也不留一个睡着的在那里。
        queue.enqueue(sourceID: "meadow") { throw Refused() }
        try await until { naps.withLock { $0 } == 1 }
        queue.isPaused = true
        queue.discard(sourceID: "meadow")
        queue.isPaused = false
        queue.enqueue(sourceID: "orchard") { log.ran.append("orchard") }
        try await until { log.ran == ["harbor", "orchard"] }
    }

    @Test func pausedFailedAndUnrestoredWorkIsNotWaitedFor() async throws {
        let queue = SourceMaintenanceQueue()
        queue.markPending("unrestored")
        #expect(!queue.isUnderway(sourceID: "unrestored"))
        let log = Log()
        queue.enqueue(sourceID: "harbor") {
            log.ran.append("harbor")
            throw Refused()
        }
        try await until { log.ran.count == 1 && queue.operationToken(for: "harbor") == nil }
        #expect(!queue.isUnderway(sourceID: "harbor"), "failed, retries later")
        #expect(queue.lastCompleted(sourceID: "harbor") == nil)
        #expect(queue.pendingSourceIDs.contains("harbor"))
        queue.isPaused = true
        queue.enqueue(sourceID: "meadow") {}
        #expect(!queue.isUnderway(sourceID: "meadow"))
        queue.stop()
    }
}
