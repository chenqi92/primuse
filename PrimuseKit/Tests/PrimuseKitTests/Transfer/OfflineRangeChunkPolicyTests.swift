import Foundation
import Testing
@testable import PrimuseKit

@Suite("Offline download chunk size")
struct OfflineRangeChunkPolicyTests {
    /// 按固定网速下载，`budget` 秒后被打断；返回写进文件的字节数和发出的请求数。
    private func download(total: Int64, bytesPerSecond: Double, latency: TimeInterval = 0.2, budget: TimeInterval)
        -> (saved: Int64, requests: Int) {
        var policy = OfflineRangeChunkPolicy()
        var now: TimeInterval = 1_000
        let deadline = now + budget
        var saved: Int64 = 0
        var requests = 0
        while saved < total {
            let length = policy.begin(remaining: total - saved, now: now)
            requests += 1
            now += latency + Double(length) / bytesPerSecond
            guard now <= deadline else { break }
            saved += length
            policy.finish(now: now)
        }
        return (saved, requests)
    }

    /// 报告里的情形：每秒 27 KB，前台停留 25 秒，固定 2 MB 一段时一点进度都留不下。
    @Test func slowConnectionKeepsItsProgressBetweenInterruptions() {
        let file: Int64 = 240_759 * 1024
        let short = download(total: file, bytesPerSecond: 27 * 1024, budget: 25)
        #expect(short.saved >= 2 * OfflineRangeChunkPolicy.minimumLength)
        let long = download(total: file, bytesPerSecond: 27 * 1024, budget: 74)
        #expect(Double(long.saved) >= 0.8 * 27 * 1024 * 74, "an interruption costs at most one small chunk")
    }

    @Test func fastConnectionSoonUsesTheLargestChunk() {
        let file: Int64 = 100 * 1024 * 1024
        let run = download(total: file, bytesPerSecond: 20 * 1024 * 1024, budget: 600)
        #expect(run.saved == file)
        #expect(run.requests <= Int(file / OfflineRangeChunkPolicy.maximumLength) + 4)
    }

    @Test func chunksShrinkAgainWhenTheConnectionSlowsDown() {
        var policy = OfflineRangeChunkPolicy()
        for _ in 0..<5 { _ = policy.begin(remaining: .max, now: 0); policy.finish(now: 0.1) }
        #expect(policy.begin(remaining: .max, now: 0) == OfflineRangeChunkPolicy.maximumLength)
        policy.finish(now: 4)
        #expect(policy.begin(remaining: .max, now: 0) == OfflineRangeChunkPolicy.maximumLength, "steady speed keeps its size")
        for _ in 0..<5 { _ = policy.begin(remaining: .max, now: 0); policy.finish(now: 30) }
        #expect(policy.begin(remaining: .max, now: 0) == OfflineRangeChunkPolicy.minimumLength)
    }

    @Test func theLastChunkStopsAtTheEndOfTheFile() {
        var policy = OfflineRangeChunkPolicy()
        #expect(policy.begin(remaining: 1_000, now: 0) == 1_000)
        #expect(policy.begin(remaining: 0, now: 0) == 0)
    }
}
