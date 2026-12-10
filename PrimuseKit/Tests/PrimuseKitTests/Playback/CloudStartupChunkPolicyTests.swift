import Foundation
import Testing
@testable import PrimuseKit

struct CloudStartupChunkPolicyTests {
    private let oneMiB: Int64 = 1_024 * 1_024

    @Test func startupWindowSplitsFirstMegabyteThenRejoinsSteadyGrid() {
        let total: Int64 = 4 * oneMiB + 20_000
        let head = CloudStartupChunkPolicy.startupChunkBytes

        let first = CloudStartupChunkPolicy.fetchWindow(
            forOffset: 0,
            totalLength: total,
            steadyChunkBytes: oneMiB,
            startupHeadBytes: head
        )
        #expect(first == 0..<(128 * 1_024))

        let bridge = CloudStartupChunkPolicy.fetchWindow(
            forOffset: 128 * 1_024,
            totalLength: total,
            steadyChunkBytes: oneMiB,
            startupHeadBytes: head
        )
        #expect(bridge == (128 * 1_024)..<oneMiB)

        let steady = CloudStartupChunkPolicy.fetchWindow(
            forOffset: oneMiB + 4_096,
            totalLength: total,
            steadyChunkBytes: oneMiB,
            startupHeadBytes: head
        )
        #expect(steady == oneMiB..<(2 * oneMiB))

        let prefetches = CloudStartupChunkPolicy.nextPrefetchWindows(
            afterReadOffset: 4_096,
            count: 4,
            totalLength: total,
            steadyChunkBytes: oneMiB,
            startupHeadBytes: head
        )
        #expect(prefetches == [
            (128 * 1_024)..<oneMiB,
            oneMiB..<(2 * oneMiB),
            (2 * oneMiB)..<(3 * oneMiB),
            (3 * oneMiB)..<(4 * oneMiB),
        ])
    }

    @Test func compactTailProbeFetchesOnlyLast64KiBAndAlignsWithTailReads() {
        let total: Int64 = 5 * oneMiB
        let tail = CloudStartupChunkPolicy.tailPrefetchRange(
            totalLength: total,
            steadyChunkBytes: oneMiB,
            usesCompactTailProbe: true
        )
        #expect(tail == (total - 64 * 1_024)..<total)

        let id3v1Window = CloudStartupChunkPolicy.fetchWindow(
            forOffset: total - 128,
            totalLength: total,
            steadyChunkBytes: oneMiB,
            startupHeadBytes: CloudStartupChunkPolicy.startupChunkBytes,
            usesCompactTailProbe: true
        )
        #expect(id3v1Window == tail)
    }

    @Test func disabledStartupHeadPreservesUniformGrid() {
        let total: Int64 = 3 * oneMiB
        let first = CloudStartupChunkPolicy.fetchWindow(
            forOffset: 0,
            totalLength: total,
            steadyChunkBytes: oneMiB,
            startupHeadBytes: nil
        )
        #expect(first == 0..<oneMiB)

        let prefetches = CloudStartupChunkPolicy.nextPrefetchWindows(
            afterReadOffset: 4_096,
            count: 2,
            totalLength: total,
            steadyChunkBytes: oneMiB,
            startupHeadBytes: nil
        )
        #expect(prefetches == [
            oneMiB..<(2 * oneMiB),
            (2 * oneMiB)..<(3 * oneMiB),
        ])
    }
}
