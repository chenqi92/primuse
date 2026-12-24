import Foundation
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
