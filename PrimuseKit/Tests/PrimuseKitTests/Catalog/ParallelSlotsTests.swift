import Foundation
import os
import Testing
@testable import PrimuseKit

@Suite("Parallel slots")
struct ParallelSlotsTests {
    @Test("Every index is computed by exactly one slice and comes back in order", arguments: [0, 1, 63, 64, 1_000, 10_007])
    func mapsEveryIndexOnceInOrder(count: Int) {
        let slices = OSAllocatedUnfairLock(initialState: [Range<Int>]())
        let offset = 7
        let values = ParallelSlots<Int>.map(count: count, minimumSlice: 16) { range, out in
            slices.withLock { $0.append(range) }
            for index in range { out.set(index, index &* 3 &+ offset) }
        }
        #expect(values == (0..<count).map { $0 &* 3 &+ offset })

        var next = 0
        for range in slices.withLock({ $0 }).sorted(by: { $0.lowerBound < $1.lowerBound }) {
            #expect(range.lowerBound == next, "slices are contiguous and do not overlap")
            next = range.upperBound
        }
        #expect(next == count)
    }

    @Test("A large input is still split into several slices")
    func largeInputIsSplit() {
        let slices = OSAllocatedUnfairLock(initialState: 0)
        _ = ParallelSlots<Int>.map(count: 10_007, minimumSlice: 16) { range, out in
            slices.withLock { $0 += 1 }
            for index in range { out.set(index, index) }
        }
        #expect(slices.withLock { $0 } > 1)
    }
}
